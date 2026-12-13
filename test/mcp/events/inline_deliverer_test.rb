# frozen_string_literal: true

require "test_helper"

module MCP
  module Events
    class InlineDelivererTest < ActiveSupport::TestCase
      setup do
        @delivery = Delivery.new(subscription_id: "sub_1", webhook_id: "msg_1", body: "{}")
        @slept = []
        @deliverer = InlineDeliverer.new(sleeper: ->(seconds) { @slept << seconds })
      end

      test "a delivered attempt is the only one" do
        results = [WebhookClient::Result.for_status(200)]

        result = @deliverer.call(@delivery, attempt_returning(results))

        assert_predicate(result, :delivered?)
        assert_empty(results)
        assert_empty(@slept)
      end

      test "a retryable result is tried again after the backoff, with the same delivery" do
        seen = []
        results = [WebhookClient::Result.failed("timeout"), WebhookClient::Result.for_status(503), WebhookClient::Result.for_status(200)]
        attempt = ->(delivery) { seen << delivery && results.shift }

        result = @deliverer.call(@delivery, attempt)

        assert_predicate(result, :delivered?)
        assert_equal([@delivery] * 3, seen)
        assert_equal([0.5, 1.0], @slept)
      end

      test "a final answer is not tried again" do
        results = [WebhookClient::Result.for_status(410), WebhookClient::Result.for_status(200)]

        result = @deliverer.call(@delivery, attempt_returning(results))

        assert_equal(410, result.status)
        assert_equal(1, results.size)
        assert_empty(@slept)
      end

      test "the attempts stop at max_attempts and the last result is returned" do
        results = Array.new(5) { WebhookClient::Result.for_status(500) }
        deliverer = InlineDeliverer.new(max_attempts: 2, backoff: ->(attempt) { attempt * 10 }, sleeper: ->(seconds) { @slept << seconds })

        result = deliverer.call(@delivery, attempt_returning(results))

        assert_equal(500, result.status)
        assert_equal(3, results.size)
        assert_equal([10], @slept)
      end

      test "max_attempts must be a positive Integer" do
        [0, -1, 1.5, nil].each do |value|
          assert_raises(ArgumentError) { InlineDeliverer.new(max_attempts: value) }
        end
      end

      private

      def attempt_returning(results)
        ->(_delivery) { results.shift }
      end
    end
  end
end
