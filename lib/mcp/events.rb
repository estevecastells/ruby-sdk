# frozen_string_literal: true

require "digest"
require "json"

module MCP
  # Wire vocabulary and helpers for the MCP Events extension (SEP-3415).
  #
  # Events lets a client subscribe to things that happen in the system a server fronts. A server lists its event types
  # with `events/list`; each has a name, an `inputSchema` for the subscription arguments, a `payloadSchema` and
  # the delivery modes it supports. The SDK serves the webhook mode: a client registers an `https` callback URL and
  # its own signing secret with `events/subscribe`, and refreshes the subscription before the granted `refreshBefore`
  # or removes it with `events/unsubscribe`. Each event the server publishes reaches the matching subscriptions as
  # a Standard Webhooks POST. The poll (`events/poll`) and push (`events/stream`) modes are not served.
  #
  # The normative specification lives in the ext-events repository:
  # https://github.com/modelcontextprotocol/ext-events
  # https://github.com/modelcontextprotocol/modelcontextprotocol/blob/main/seps/3415-events-extension.md
  module Events
    autoload :BackgroundDeliverer, "mcp/events/background_deliverer"
    autoload :Delivery, "mcp/events/delivery"
    autoload :EventType, "mcp/events/event_type"
    autoload :InlineDeliverer, "mcp/events/inline_deliverer"
    autoload :Signature, "mcp/events/signature"
    autoload :Subscription, "mcp/events/subscription"
    autoload :SubscriptionStore, "mcp/events/subscription_store"
    autoload :WebhookClient, "mcp/events/webhook_client"

    EXTENSION_ID = "io.modelcontextprotocol/events"

    # The one delivery mode this SDK serves, as it appears in an event type's `delivery` list and in `delivery.mode`.
    DELIVERY_WEBHOOK = "webhook"

    # The header that carries the subscription `id` on every webhook POST, so a receiver can select the signing secret
    # before it parses the body. It is the only header the extension adds to Standard Webhooks.
    SUBSCRIPTION_ID_HEADER = "X-MCP-Subscription-Id"

    # What stands in for the signing secret in a request handed to the exception reporter.
    FILTERED = "[FILTERED]"

    # A refusal the extension defines, carrying the JSON-RPC `code` and the typed `data` that goes with it.
    # `MCP::Server` answers the request with it. A hook given to an event type or to the server may raise one
    # to choose the answer itself.
    class Error < StandardError
      attr_reader :code, :data

      def initialize(message, code:, data: nil)
        super(message)
        @code = code
        @data = data
      end
    end

    class << self
      # The `extensions` capability fragment declaring events support, for merging into server capabilities
      # or into the capabilities a client declares:
      #
      #   client.connect(mode: :modern, capabilities: MCP::Events.capability)
      def capability
        { extensions: { EXTENSION_ID => {} } }
      end

      # Whether the given capabilities declare the events extension. Tolerates symbol or string keys on both levels.
      def declared_in?(capabilities)
        return false unless capabilities.is_a?(Hash)

        extensions = capabilities[:extensions] || capabilities["extensions"]
        return false unless extensions.is_a?(Hash)

        !(extensions[EXTENSION_ID] || extensions[EXTENSION_ID.to_sym]).nil?
      end

      # The default principal of a request: the verified token's issuer, subject and client, as one String.
      # `nil` when the request carried no token, or a token that names neither a subject nor a client, since
      # such a caller cannot be told apart from any other.
      def principal_for(auth_info)
        return if auth_info.nil?

        members = [:issuer, :subject, :client_id].map { |member| auth_info.public_send(member) if auth_info.respond_to?(member) }
        return if members.drop(1).all? { |member| member.nil? || member.to_s.empty? }

        canonical_json(members.map { |member| member&.to_s })
      end

      # The subscription `id` the extension derives from the subscription key `(principal, delivery.url, name, arguments)`:
      # stable across refreshes and restarts, and a routing handle only. It is never accepted as input.
      def subscription_id(principal:, url:, name:, arguments:)
        "sub_#{Digest::SHA256.hexdigest(canonical_json([principal, url, name, arguments]))[0, 32]}"
      end

      # JSON with object keys sorted, so two spellings of the same arguments name the same subscription.
      def canonical_json(value)
        case value
        when Hash
          pairs = value.map { |key, nested| [key.to_s, nested] }.sort_by(&:first)
          "{#{pairs.map { |key, nested| "#{key.to_json}:#{canonical_json(nested)}" }.join(",")}}"
        when Array
          "[#{value.map { |element| canonical_json(element) }.join(",")}]"
        when Symbol
          value.to_s.to_json
        else
          value.to_json
        end
      end

      # A copy of an `events/subscribe` request, or of its params, with `delivery.secret` replaced by `FILTERED`.
      # The secret is the one credential the extension puts in request params, and exception reporters are
      # usually error trackers. Symbol and String keys are both handled.
      def reportable_request(request)
        return request unless request.is_a?(Hash)

        request.each_with_object({}) do |(key, value), copy|
          copy[key] = if value.is_a?(Hash) && key.to_s == "params"
            reportable_request(value)
          elsif value.is_a?(Hash) && key.to_s == "delivery"
            value.to_h { |member, content| [member, member.to_s == "secret" ? FILTERED : content] }
          else
            value
          end
        end
      end
    end
  end
end
