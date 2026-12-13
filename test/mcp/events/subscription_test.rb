# frozen_string_literal: true

require "test_helper"

module MCP
  module Events
    class SubscriptionTest < ActiveSupport::TestCase
      NOW = Time.utc(2026, 2, 19, 16, 0, 0)

      test "the id is derived from the subscription key" do
        subscription = build

        assert_equal(
          Events.subscription_id(principal: "alice", url: "https://hooks.example/a", name: "incident.created", arguments: { "severity" => "P1" }),
          subscription.id,
        )
        assert_predicate subscription, :frozen?
      end

      test "expired? is true from the expiry on" do
        subscription = build(expires_at: NOW + 60)

        refute subscription.expired?(NOW + 59)
        assert subscription.expired?(NOW + 60)
        assert subscription.expired?(NOW + 61)
      end

      test "with returns a changed copy and keeps the id" do
        subscription = build
        refreshed = subscription.with(expires_at: NOW + 7200, last_error: "timeout")

        assert_equal subscription.id, refreshed.id
        assert_equal NOW + 7200, refreshed.expires_at
        assert_equal "timeout", refreshed.last_error
        assert_equal NOW + 3600, subscription.expires_at
        assert_nil subscription.last_error
      end

      test "signing_secrets adds the replaced secret while its grace lasts" do
        subscription = build(secret: "whsec_new", previous_secret: "whsec_old", previous_secret_expires_at: NOW + 300)

        assert_equal ["whsec_new", "whsec_old"], subscription.signing_secrets(NOW + 299)
        assert_equal ["whsec_new"], subscription.signing_secrets(NOW + 300)
        assert_equal ["whsec_secret"], build.signing_secrets(NOW)
      end

      test "delivery_status of a subscription nothing was delivered to yet" do
        assert_equal({ active: true, lastDeliveryAt: nil, lastError: nil }, build.delivery_status)
      end

      test "delivery_status reports the last delivery and the failure category" do
        subscription = build(last_delivery_at: NOW - 900, last_error: "http_5xx", failed_since: NOW - 600)

        assert_equal(
          { active: true, lastDeliveryAt: "2026-02-19T15:45:00Z", lastError: "http_5xx", failedSince: "2026-02-19T15:50:00Z" },
          subscription.delivery_status,
        )
      end

      test "to_h and from_h round-trip a subscription through JSON" do
        subscription = build(
          previous_secret: "whsec_old",
          previous_secret_expires_at: NOW + 300,
          last_delivery_at: NOW - 900,
          last_error: "timeout",
          failed_since: NOW - 600,
        )
        restored = Subscription.from_h(JSON.parse(JSON.generate(subscription.to_h)))

        assert_equal subscription.to_h, restored.to_h
        assert_equal subscription.id, restored.id
        assert_equal NOW + 3600, restored.expires_at
        assert_equal({ "severity" => "P1" }, restored.arguments)
      end

      test "inspect leaves the secrets out" do
        refute_includes build(previous_secret: "whsec_old").inspect, "whsec_"
      end

      private

      def build(**overrides)
        Subscription.new(
          principal: "alice",
          name: "incident.created",
          arguments: { "severity" => "P1" },
          url: "https://hooks.example/a",
          secret: "whsec_secret",
          expires_at: NOW + 3600,
          created_at: NOW,
          **overrides,
        )
      end
    end
  end
end
