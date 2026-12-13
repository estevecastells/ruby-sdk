# frozen_string_literal: true

module MCP
  module Events
    # An `event_deliverer:` that makes the attempts of a delivery on the thread that published the event, one after
    # the other, until one is delivered, the answer is final, or `max_attempts` were made. It is not the default
    # (see `MCP::Events::BackgroundDeliverer`): use it in tests, in scripts, or inside a job that already runs
    # in the background.
    #
    # `MCP::Server#publish_event` then returns only once every subscriber was tried, and one attempt lasts as long as
    # the webhook client lets it: with the defaults, up to 15 seconds each, so up to three attempts and the two waits
    # between them come to about 46 seconds for each subscription whose endpoint stalls.
    #
    # A deliverer is anything that answers `call(delivery, attempt)`: `delivery` is the `MCP::Events::Delivery`, and
    # `attempt` a callable that makes one attempt and returns its `MCP::Events::WebhookClient::Result`.
    # A server with a job system schedules the attempts there instead:
    #
    #   event_deliverer: ->(delivery, _attempt) { EventDeliveryJob.perform_later(delivery.to_h) }
    #
    # and makes each one in the job with `server.deliver_event(MCP::Events::Delivery.from_h(hash))`,
    # retrying while the result is `retryable?`.
    class InlineDeliverer
      DEFAULT_MAX_ATTEMPTS = 3
      DEFAULT_BACKOFF = ->(attempt) { 0.5 * (2**(attempt - 1)) }

      def initialize(max_attempts: DEFAULT_MAX_ATTEMPTS, backoff: DEFAULT_BACKOFF, sleeper: ->(seconds) { sleep(seconds) })
        raise ArgumentError, "max_attempts must be a positive Integer." unless max_attempts.is_a?(Integer) && max_attempts > 0

        @max_attempts = max_attempts
        @backoff = backoff
        @sleeper = sleeper
      end

      def call(delivery, attempt)
        attempts = 0
        loop do
          attempts += 1
          result = attempt.call(delivery)
          return result unless result.retryable? && attempts < @max_attempts

          @sleeper.call(@backoff.call(attempts))
        end
      end
    end
  end
end
