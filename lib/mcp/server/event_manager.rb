# frozen_string_literal: true

require "json"
require "uri"
require_relative "../../json_rpc_handler"
require_relative "../error_codes"
require_relative "../events"

module MCP
  class Server
    # Serves the webhook half of the MCP Events extension (SEP-3415): the catalog `events/list` returns, and
    # the subscriptions `events/subscribe` and `events/unsubscribe` keep.
    #
    # A subscription belongs to the principal that made it. The subscription key is
    # `(principal, delivery.url, name, arguments)`, so a caller can only ever refresh, rotate or remove its own
    # subscription, and a request without a principal is refused: without one the rest of the key is guessable.
    # The principal comes from the verified access token (`MCP::Events.principal_for`), or from the `principal:` callable
    # of a server that authenticates another way.
    #
    # Lifetimes are the server's choice (the client only suggests): a grant lies between `MIN_TTL_MS` and `max_ttl_ms`,
    # and is `ttl_ms` when the client suggests nothing. No subscription is granted without an expiry.
    class EventManager
      # The lifetime granted when the client suggests none (1 hour).
      DEFAULT_TTL_MS = 60 * 60 * 1000
      # The longest lifetime granted (1 day), which the extension recommends as the top of the usual range.
      DEFAULT_MAX_TTL_MS = 24 * 60 * 60 * 1000
      # The shortest lifetime granted (1 minute): a shorter suggestion is raised to it, to keep refreshes apart.
      MIN_TTL_MS = 60 * 1000
      # Default bound on the live subscriptions of one principal.
      DEFAULT_MAX_SUBSCRIPTIONS = 100
      # Default bound on the live subscriptions one principal holds to one callback host, so that a single endpoint
      # cannot be made the target of a principal's whole allowance.
      DEFAULT_MAX_SUBSCRIPTIONS_PER_HOST = 10
      MAX_URL_LENGTH = 2048

      attr_reader :store, :ttl_ms, :max_ttl_ms, :max_subscriptions, :max_subscriptions_per_host

      def initialize(
        event_types:,
        store: nil,
        principal: nil,
        callback_url_validator: nil,
        ttl_ms: DEFAULT_TTL_MS,
        max_ttl_ms: DEFAULT_MAX_TTL_MS,
        max_subscriptions: DEFAULT_MAX_SUBSCRIPTIONS,
        max_subscriptions_per_host: DEFAULT_MAX_SUBSCRIPTIONS_PER_HOST,
        clock: -> { Time.now }
      )
        @event_types = index_event_types(event_types)
        @clock = clock
        @store = store || Events::SubscriptionStore.new(clock: clock)
        @principal = principal
        @callback_url_validator = callback_url_validator
        @max_ttl_ms = positive_integer!(max_ttl_ms, "event_max_ttl_ms")
        @ttl_ms = positive_integer!(ttl_ms, "event_ttl_ms")
        @max_subscriptions = max_subscriptions.nil? ? nil : positive_integer!(max_subscriptions, "max_event_subscriptions")
        @max_subscriptions_per_host = max_subscriptions_per_host.nil? ? nil : positive_integer!(max_subscriptions_per_host, "max_event_subscriptions_per_host")

        raise ArgumentError, "event_max_ttl_ms must be at least #{MIN_TTL_MS}." if @max_ttl_ms < MIN_TTL_MS
        raise ArgumentError, "event_ttl_ms must lie between #{MIN_TTL_MS} and event_max_ttl_ms." unless @ttl_ms.between?(MIN_TTL_MS, @max_ttl_ms)

        [principal, callback_url_validator].compact.each do |callable|
          raise ArgumentError, "event_principal and event_callback_url_validator must respond to call." unless callable.respond_to?(:call)
        end
      end

      def event_types
        @event_types.values
      end

      def event_type(name)
        @event_types[name]
      end

      # `events/subscribe`: an idempotent upsert on the subscription key. A first call creates the subscription;
      # a later one with the same key grants a new lifetime, replaces the secret and reports how deliveries went.
      def subscribe(params, server_context: nil)
        params = string_keyed(params)
        principal = principal!(server_context)
        name = name!(params)
        event_type = event_type!(name)
        delivery = delivery!(params)
        arguments = arguments!(params, event_type)
        url = callback_url!(delivery)
        secret = secret!(delivery)
        ttl_ms = granted_ttl_ms(params)

        authorize!(event_type, arguments, principal, server_context)
        allow_callback_url!(url, principal)

        id = Events.subscription_id(principal: principal, url: url, name: name, arguments: arguments)
        ensure_capacity!(principal, url) if @store.find(id).nil?

        refreshed = nil
        subscription = @store.write(id) do |current|
          refreshed = current
          now = @clock.call
          expires_at = now + ttl_ms / 1000.0
          next current.with(expires_at: expires_at, **rotation(current, secret, now)) if current

          Events::Subscription.new(
            id: id,
            principal: principal,
            name: name,
            arguments: arguments,
            url: url,
            secret: secret,
            expires_at: expires_at,
            created_at: now,
          )
        end

        result = { id: subscription.id, refreshBefore: subscription.expires_at.utc.iso8601, cursor: nil, truncated: false }
        result[:deliveryStatus] = refreshed.delivery_status if refreshed
        result
      end

      # `events/unsubscribe`: resolves the subscription with the same key as `events/subscribe`. It needs only the principal:
      # cleanup keeps working after the event type is gone or the caller lost access to it.
      def unsubscribe(params, server_context: nil)
        params = string_keyed(params)
        principal = principal!(server_context)
        name = name!(params)
        arguments = arguments!(params, nil)
        delivery = params["delivery"]
        url = delivery["url"] if delivery.is_a?(Hash)
        raise invalid_params("delivery.url is required") unless url.is_a?(String) && !url.empty?

        id = Events.subscription_id(principal: principal, url: url, name: name, arguments: arguments)
        raise error(ErrorCodes::NOT_FOUND, "Subscription not found", kind: "subscription") if @store.delete(id).nil?

        {}
      end

      private

      def index_event_types(event_types)
        unless event_types.is_a?(Array) && event_types.all?(Events::EventType)
          raise ArgumentError, "events must be an Array of MCP::Events::EventType."
        end

        duplicates = event_types.map(&:name).tally.select { |_name, count| count > 1 }.keys
        raise ArgumentError, "Event type names must be unique (duplicated: #{duplicates.join(", ")})." unless duplicates.empty?

        event_types.to_h { |event_type| [event_type.name, event_type] }.freeze
      end

      def positive_integer!(value, option)
        return value if value.is_a?(Integer) && value > 0

        raise ArgumentError, "#{option} must be a positive Integer."
      end

      # Arguments reach the subscription key and the store as JSON would carry them, whatever the keys of the Hash
      # the transport parsed them into.
      def string_keyed(params)
        params.is_a?(Hash) ? JSON.parse(JSON.generate(params)) : {}
      end

      def principal!(server_context)
        principal = if @principal
          @principal.call(server_context)
        else
          Events.principal_for(server_context.respond_to?(:auth_info) ? server_context.auth_info : nil)
        end
        principal = principal.to_s unless principal.nil?
        return principal unless principal.nil? || principal.empty?

        raise error(ErrorCodes::FORBIDDEN, "Webhook subscriptions require an authenticated principal")
      end

      def name!(params)
        name = params["name"]
        return name if name.is_a?(String) && !name.empty?

        raise invalid_params("name is required")
      end

      def event_type!(name)
        @event_types[name] || raise(error(ErrorCodes::NOT_FOUND, "Unknown event: #{name}", kind: "event"))
      end

      def delivery!(params)
        delivery = params["delivery"]
        raise invalid_params("delivery is required") unless delivery.is_a?(Hash)

        # The schema requires `mode`. Leaving it out is accepted as the one mode served, which costs nothing.
        mode = delivery.fetch("mode", Events::DELIVERY_WEBHOOK)
        return delivery if mode == Events::DELIVERY_WEBHOOK

        raise error(ErrorCodes::UNSUPPORTED, "Only webhook delivery is supported", feature: "deliveryMode", value: mode)
      end

      def arguments!(params, event_type)
        arguments = params["arguments"]
        arguments = {} if arguments.nil?
        raise invalid_params("arguments must be an object") unless arguments.is_a?(Hash)

        event_type&.validate_arguments(arguments)
        arguments
      rescue Tool::InputSchema::ValidationError => e
        raise invalid_params(e.message)
      end

      def callback_url!(delivery)
        url = delivery["url"]
        raise invalid_params("delivery.url is required") unless url.is_a?(String) && !url.empty?
        raise invalid_params("delivery.url must be at most #{MAX_URL_LENGTH} characters") if url.length > MAX_URL_LENGTH

        uri = URI.parse(url)
        raise invalid_params("delivery.url must be an https URL") unless uri.is_a?(URI::HTTPS) && !uri.host.to_s.empty?
        raise invalid_params("delivery.url must not carry credentials") unless uri.userinfo.nil?

        url
      rescue URI::InvalidURIError
        raise invalid_params("delivery.url must be an https URL")
      end

      def secret!(delivery)
        secret = delivery["secret"]
        return secret if Events::Signature.valid_secret?(secret)

        raise invalid_params("delivery.secret must be whsec_ followed by the base64 of 24 to 64 bytes")
      end

      # The client suggests and the server decides, so no suggestion is refused for its size: one outside the bounds
      # is clamped, and `null` (no expiry) is answered with the longest finite grant.
      def granted_ttl_ms(params)
        return @ttl_ms unless params.key?("ttlMs")

        suggested = params["ttlMs"]
        return @max_ttl_ms if suggested.nil?
        raise invalid_params("ttlMs must be a number of milliseconds") unless suggested.is_a?(Numeric) && suggested.finite?

        suggested.clamp(MIN_TTL_MS, @max_ttl_ms)
      end

      def authorize!(event_type, arguments, principal, server_context)
        return if event_type.authorized?(arguments, principal: principal, server_context: server_context)

        raise error(ErrorCodes::FORBIDDEN, "Not permitted to subscribe to #{event_type.name} with these arguments")
      end

      def allow_callback_url!(url, principal)
        return if @callback_url_validator.nil?
        return if @callback_url_validator.call(URI.parse(url), principal: principal)

        raise invalid_params("delivery.url is not an allowed callback URL")
      end

      # Checked before the write rather than within it, so two first subscribes racing each other can leave
      # a principal one over the bound; a refresh is never refused.
      def ensure_capacity!(principal, url)
        unless @max_subscriptions.nil? || @store.count(principal) < @max_subscriptions
          raise error(ErrorCodes::RESOURCE_EXHAUSTED, "Too many event subscriptions", limit: "subscriptions", max: @max_subscriptions)
        end
        return if @max_subscriptions_per_host.nil?
        return if @store.count(principal, host: URI.parse(url).host.to_s.downcase) < @max_subscriptions_per_host

        raise error(
          ErrorCodes::RESOURCE_EXHAUSTED,
          "Too many event subscriptions to this callback host",
          limit: "subscriptionsPerHost",
          max: @max_subscriptions_per_host,
        )
      end

      # A refresh that carries another secret replaces it, and keeps the old one for a grace period
      # so that deliveries already under way still verify.
      def rotation(current, secret, now)
        return {} if current.secret == secret

        {
          secret: secret,
          previous_secret: current.secret,
          previous_secret_expires_at: now + Events::Subscription::SECRET_ROTATION_GRACE,
        }
      end

      def invalid_params(message)
        Events::Error.new(message, code: JsonRpcHandler::ErrorCode::INVALID_PARAMS)
      end

      def error(code, message, **data)
        Events::Error.new(message, code: code, data: data.empty? ? nil : data)
      end
    end
  end
end
