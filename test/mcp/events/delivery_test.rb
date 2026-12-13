# frozen_string_literal: true

require "test_helper"
require "json"

module MCP
  module Events
    class DeliveryTest < ActiveSupport::TestCase
      setup do
        @delivery = Delivery.new(
          subscription_id: "sub_1",
          webhook_id: "msg_1",
          body: '{"eventId":"evt_1"}',
          event_name: "incident.created",
          event_id: "evt_1",
          host: "hooks.example.com",
          owner: "0123456789abcdef",
        )
      end

      test "is frozen" do
        assert_predicate(@delivery, :frozen?)
      end

      test "to_h holds no secret and, of the URL, only the host" do
        assert_equal(
          {
            subscription_id: "sub_1",
            webhook_id: "msg_1",
            body: '{"eventId":"evt_1"}',
            event_name: "incident.created",
            event_id: "evt_1",
            host: "hooks.example.com",
            owner: "0123456789abcdef",
          },
          @delivery.to_h,
        )
      end

      test "from_h restores a delivery from symbol keys" do
        assert_equal(@delivery.to_h, Delivery.from_h(@delivery.to_h).to_h)
      end

      test "from_h restores a delivery that went through JSON" do
        assert_equal(@delivery.to_h, Delivery.from_h(JSON.parse(JSON.generate(@delivery.to_h))).to_h)
      end

      test "event_name, event_id, host and owner are optional" do
        delivery = Delivery.from_h("subscription_id" => "sub_1", "webhook_id" => "msg_1", "body" => "{}")

        assert_nil(delivery.event_name)
        assert_nil(delivery.event_id)
        assert_nil(delivery.host)
        assert_nil(delivery.owner)
      end
    end
  end
end
