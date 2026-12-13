# frozen_string_literal: true

module MCP
  module Events
    # One event on its way to one subscription (SEP-3415): the frozen body and the `webhook-id` of the message.
    # Every attempt sends the same body under the same `webhook-id`, and is signed anew with a fresh timestamp,
    # so a receiver recognizes a retry and never refuses one as stale.
    #
    # A delivery holds no secret and no URL: those are read from the subscription when an attempt is made, so
    # a delivery can sit in a job queue. `to_h` and `from_h` carry one through JSON. Of the destination it holds
    # only the `host`, as it was when the event was published, and an `owner` that stands for the principal of
    # the subscription without naming it, for a deliverer that limits what one host or one principal can hold.
    class Delivery
      ATTRIBUTES = [:subscription_id, :webhook_id, :body, :event_name, :event_id, :host, :owner].freeze

      attr_reader(*ATTRIBUTES)

      def initialize(subscription_id:, webhook_id:, body:, event_name: nil, event_id: nil, host: nil, owner: nil)
        @subscription_id = subscription_id
        @webhook_id = webhook_id
        @body = body
        @event_name = event_name
        @event_id = event_id
        @host = host
        @owner = owner
        freeze
      end

      class << self
        def from_h(hash)
          new(**ATTRIBUTES.to_h { |name| [name, hash.key?(name) ? hash[name] : hash[name.to_s]] })
        end
      end

      def to_h
        ATTRIBUTES.to_h { |name| [name, public_send(name)] }
      end
    end
  end
end
