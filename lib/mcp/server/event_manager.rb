# frozen_string_literal: true

require "digest"
require "json"
require "securerandom"
require "uri"
require_relative "../../json_rpc_handler"
require_relative "../error_codes"
require_relative "../events"

module MCP
  class Server
    # Serves the webhook mode of the MCP Events extension (SEP-3415): the catalog `events/list` returns,
    # the subscriptions `events/subscribe` and `events/unsubscribe` keep, and the delivery of published events to them.
    #
    # A subscription belongs to the principal that made it. The subscription key is
    # `(principal, delivery.url, name, arguments)`, so a caller can only ever refresh, rotate or remove its own
    # subscription, and a request without a principal is refused: without one the rest of the key is guessable.
    # The principal comes from the verified access token (`MCP::Events.principal_for`), or from the `principal:` callable
    # of a server that authenticates another way.
    #
    # Lifetimes are the server's choice (the client only suggests): a grant lies between `MIN_TTL_MS` and `max_ttl_ms`,
    # and is `ttl_ms` when the client suggests nothing. No subscription is granted without an expiry.
    #
    # Nothing is delivered to an endpoint that did not ask for it. Before the first subscription of a principal to
    # a callback URL is kept, the endpoint has to echo a signed challenge, and a subscription is only ever stored
    # once that succeeded (or the server's `callback_url_validator` vouched for the URL). The proof is remembered
    # per principal and URL for as long as the longest lifetime, in this process: other arguments, or a refresh,
    # send no second challenge.
    #
    # `publish` turns one event into one `Events::Delivery` per matching subscription and hands each to the `deliverer`,
    # which makes the attempts (in the background by default, see `Events::BackgroundDeliverer`) through `attempt_delivery`.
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
      # The extension asks servers to keep a delivery body at or under 256 KiB.
      MAX_BODY_BYTES = 256 * 1024
      # Challenges one principal may have the server send per window, so that `events/subscribe` cannot be used
      # to make it POST to a stream of URLs.
      VERIFICATIONS_PER_WINDOW = 20
      # Challenges the server sends to one callback host per window, whoever asks, so that many principals together
      # cannot turn `events/subscribe` against one host either. The extension asks for a limit per destination.
      DEFAULT_VERIFICATIONS_PER_HOST = 60
      VERIFICATION_WINDOW = 10 * 60
      # Attempts at the `terminated` envelope, which the receiver may ask to have repeated like any delivery.
      TERMINATION_ATTEMPTS = 3
      # Bound on the remembered verifications and on the principals whose challenges are counted, in this process.
      MAX_REMEMBERED = 10_000
      CHALLENGE_BYTES = 32
      # What a validator answers for a callback URL it vouches for, such as one on the server's allowlist or one
      # the server confirmed out of band: no challenge is sent to it.
      VERIFIED = :verified

      attr_reader :store, :ttl_ms, :max_ttl_ms, :max_subscriptions, :max_subscriptions_per_host, :max_verifications_per_host, :deliverer, :webhook_client

      def initialize(
        event_types:,
        store: nil,
        principal: nil,
        callback_url_validator: nil,
        ttl_ms: DEFAULT_TTL_MS,
        max_ttl_ms: DEFAULT_MAX_TTL_MS,
        max_subscriptions: DEFAULT_MAX_SUBSCRIPTIONS,
        max_subscriptions_per_host: DEFAULT_MAX_SUBSCRIPTIONS_PER_HOST,
        max_verifications_per_host: DEFAULT_VERIFICATIONS_PER_HOST,
        deliverer: nil,
        webhook_client: nil,
        exception_reporter: nil,
        sleeper: ->(seconds) { sleep(seconds) },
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

        @max_verifications_per_host = max_verifications_per_host.nil? ? nil : positive_integer!(max_verifications_per_host, "max_event_verifications_per_host")
        @exception_reporter = exception_reporter || ->(_exception, _context) {}
        @deliverer = deliverer || Events::BackgroundDeliverer.new(exception_reporter: @exception_reporter)
        @webhook_client = webhook_client || Events::WebhookClient.new
        raise ArgumentError, "event_deliverer must respond to call." unless @deliverer.respond_to?(:call)
        raise ArgumentError, "event_webhook_client must respond to post." unless @webhook_client.respond_to?(:post)

        @termination_deliverer = Events::InlineDeliverer.new(max_attempts: TERMINATION_ATTEMPTS, backoff: ->(_attempt) { 1 }, sleeper: sleeper)
        @verification_mutex = Mutex.new
        @verified = {}
        @verification_counts = {}
      end

      def event_types
        @event_types.values
      end

      def event_type(name)
        @event_types[name]
      end

      # `events/subscribe`: an idempotent upsert on the subscription key. A first call creates the subscription,
      # after the callback endpoint answered the verification challenge; a later one with the same key grants
      # a new lifetime, replaces the secret and reports how deliveries went.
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
        vouched = allow_callback_url!(url, principal)

        id = Events.subscription_id(principal: principal, url: url, name: name, arguments: arguments)

        refreshed = nil
        subscription = nil
        # A subscription is only ever created by a pass that checked the capacity and verified the endpoint. When
        # the one a refresh found is gone by the time of the write (it expired or was removed in between),
        # nothing is written and the next pass takes the path of a first subscribe.
        while subscription.nil?
          first = @store.find(id).nil?
          if first
            ensure_capacity!(principal, url)
            verify_endpoint!(id, principal, url, secret) unless vouched
          end

          subscription = @store.write(id) do |current|
            refreshed = current
            now = @clock.call
            expires_at = now + ttl_ms / 1000.0
            next current.with(expires_at: expires_at, **rotation(current, secret, now)) if current
            next unless first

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

      # Publishes one event: every live subscription to `name` that the event type's `match` accepts gets a delivery,
      # with the `data` its `transform` returns. Returns the deliveries that were handed to the deliverer.
      #
      # `event_id` is the upstream's identifier of the event when it has one, so that a subscriber can tell a repeat;
      # one is generated otherwise. `subscription_id` targets a single subscription, for a server that already knows
      # whom the event is for. A delivery the deliverer raises on is reported and does not stop the others.
      def publish(name, data, event_id: nil, timestamp: nil, subscription_id: nil)
        event_type = @event_types[name]
        raise ArgumentError, "Unknown event type: #{name}" if event_type.nil?
        raise ArgumentError, "Event data must be a Hash." unless data.is_a?(Hash)

        event_id = event_id.nil? ? "evt_#{SecureRandom.hex(16)}" : event_id.to_s
        raise ArgumentError, "event_id must not be empty." if event_id.empty?

        occurred_at = (timestamp || @clock.call).utc.iso8601
        subscriptions = subscription_id ? [@store.find(subscription_id)].compact.select { |subscription| subscription.name == name } : @store.each(name)

        subscriptions.each_with_object([]) do |subscription, deliveries|
          delivery = build_delivery(event_type, subscription, data, event_id, occurred_at)
          next if delivery.nil?

          @deliverer.call(delivery, method(:attempt_delivery))
          deliveries << delivery
        rescue StandardError => e
          @exception_reporter.call(e, { event: name, subscription_id: subscription.id })
        end
      end

      # Makes one attempt at a delivery and records how it went on the subscription, for the `deliveryStatus` of
      # its next refresh. The URL and the secrets are read now, so an attempt made from a job queue follows
      # a rotation, and sends nothing once the subscription expired or was removed (`:skipped`).
      def attempt_delivery(delivery)
        subscription = @store.find(delivery.subscription_id)
        return Events::WebhookClient::Result.skipped if subscription.nil?

        result = post(subscription.url, subscription.signing_secrets(@clock.call), delivery.webhook_id, subscription.id, delivery.body)
        record_attempt(subscription.id, result)
        result
      end

      # Ends a subscription from the server's side, as when the principal lost access or the event type is withdrawn:
      # removes it and tells the endpoint with a signed `terminated` envelope. `code` is the reason in the extension's
      # terms, `ErrorCodes::FORBIDDEN` for revoked access, `ErrorCodes::NOT_FOUND` for a removed type.
      # Returns the removed subscription, or `nil` when there was none.
      #
      # The envelope is sent from this call, since the URL and the secret are gone with the subscription: up to
      # `TERMINATION_ATTEMPTS` attempts under one `webhook-id` while the answer asks for another, a second apart.
      # The call therefore lasts as long as the webhook client lets those attempts last.
      def terminate(subscription_id, code: ErrorCodes::FORBIDDEN, message: "Forbidden", data: nil)
        subscription = @store.delete(subscription_id)
        return if subscription.nil?

        body = JSON.generate(type: "terminated", error: { code: code, message: message, data: data }.compact)
        webhook_id = "msg_terminated_#{SecureRandom.hex(16)}"
        notice = Events::Delivery.new(subscription_id: subscription.id, webhook_id: webhook_id, body: body, host: subscription.host)
        @termination_deliverer.call(notice, ->(_notice) { post(subscription.url, subscription.signing_secrets(@clock.call), webhook_id, subscription.id, body) })
        subscription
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

      # Whether the validator vouched for the URL (see `VERIFIED`); any other truthy answer only accepts it.
      def allow_callback_url!(url, principal)
        return false if @callback_url_validator.nil?

        answer = @callback_url_validator.call(URI.parse(url), principal: principal)
        raise invalid_params("delivery.url is not an allowed callback URL") unless answer

        answer == VERIFIED
      end

      # The extension's anti-flooding rule: a signed verification envelope carrying a single-use challenge, which
      # the endpoint has to echo in a 2xx body. Without it, anyone with an account could point deliveries at
      # a third party's URL. Runs within the `events/subscribe` request, before anything is stored.
      def verify_endpoint!(id, principal, url, secret)
        return if verification_remembered?(principal, url)

        count_verification!(principal, URI.parse(url).host.to_s.downcase)
        challenge = SecureRandom.urlsafe_base64(CHALLENGE_BYTES)
        result = post(url, [secret], "msg_verification_#{SecureRandom.hex(16)}", id, JSON.generate(type: "verification", challenge: challenge))

        # A URL the client refuses to send to is answered like a host that is not there. Telling the two apart
        # would let a caller learn which internal names resolve from where the server runs.
        raise callback_error(result.category) unless result.delivered?
        raise callback_error("challenge_failed") unless Events::Signature.secure_compare(echoed_challenge(result.body), challenge)

        remember_verification(principal, url)
      end

      def echoed_challenge(body)
        parsed = JSON.parse(body.to_s)
        parsed.is_a?(Hash) && parsed["challenge"].is_a?(String) ? parsed["challenge"] : ""
      rescue JSON::ParserError
        ""
      end

      def verification_remembered?(principal, url)
        @verification_mutex.synchronize do
          verified_until = @verified[[principal, url]]
          !verified_until.nil? && verified_until > @clock.call
        end
      end

      def remember_verification(principal, url)
        @verification_mutex.synchronize do
          @verified.delete([principal, url])
          @verified[[principal, url]] = @clock.call + @max_ttl_ms / 1000.0
          @verified.shift while @verified.size > MAX_REMEMBERED
        end
      end

      # Counted per principal and per destination host. A refusal for the host does not use up the principal's
      # allowance, and both counters live in this process.
      def count_verification!(principal, host)
        @verification_mutex.synchronize do
          window = @clock.call.to_i / VERIFICATION_WINDOW
          @verification_counts.delete_if { |(_kind, _counted, counted_window), _count| counted_window != window }
          @verification_counts.shift while @verification_counts.size >= MAX_REMEMBERED

          by_host = [:host, host, window]
          by_principal = [:principal, principal, window]
          too_many!(@max_verifications_per_host) if @max_verifications_per_host && @verification_counts.fetch(by_host, 0) >= @max_verifications_per_host
          too_many!(VERIFICATIONS_PER_WINDOW) if @verification_counts.fetch(by_principal, 0) >= VERIFICATIONS_PER_WINDOW

          @verification_counts[by_host] = @verification_counts.fetch(by_host, 0) + 1
          @verification_counts[by_principal] = @verification_counts.fetch(by_principal, 0) + 1
        end
      end

      def too_many!(max)
        raise error(ErrorCodes::RESOURCE_EXHAUSTED, "Too many callback verifications, try again later", limit: "verifications", max: max)
      end

      def build_delivery(event_type, subscription, data, event_id, occurred_at)
        return unless event_type.match?(data, subscription)

        payload = event_type.data_for(data, subscription)
        raise ArgumentError, "transform of #{event_type.name} must return a Hash." unless payload.is_a?(Hash)

        body = JSON.generate(eventId: event_id, name: event_type.name, timestamp: occurred_at, data: payload, cursor: nil)
        raise ArgumentError, "The delivery body exceeds #{MAX_BODY_BYTES} bytes." if body.bytesize > MAX_BODY_BYTES

        Events::Delivery.new(
          subscription_id: subscription.id,
          webhook_id: "msg_#{SecureRandom.hex(16)}",
          body: body,
          event_name: event_type.name,
          event_id: event_id,
          host: subscription.host,
          owner: Digest::SHA256.hexdigest(subscription.principal.to_s)[0, 16],
        )
      end

      # One signed POST. Each call signs with the current time, so a retry is never refused as stale.
      def post(url, secrets, webhook_id, subscription_id, body)
        headers = Events::Signature.headers(secrets, webhook_id: webhook_id, timestamp: @clock.call, body: body)
        @webhook_client.post(url: url, headers: headers.merge(Events::SUBSCRIPTION_ID_HEADER => subscription_id), body: body)
      end

      def record_attempt(id, result)
        now = @clock.call
        @store.write(id) do |current|
          next if current.nil?
          next current.with(last_delivery_at: now, last_error: nil, failed_since: nil) if result.delivered?

          current.with(last_error: result.category, failed_since: current.failed_since || now)
        end
      end

      def callback_error(reason)
        error(ErrorCodes::CALLBACK_ENDPOINT_ERROR, "Callback endpoint verification failed", reason: reason)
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
