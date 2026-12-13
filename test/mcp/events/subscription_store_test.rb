# frozen_string_literal: true

require "test_helper"

module MCP
  module Events
    class SubscriptionStoreTest < ActiveSupport::TestCase
      setup do
        @now = Time.utc(2026, 2, 19, 16, 0, 0)
        @store = SubscriptionStore.new(clock: -> { @now })
      end

      test "write keeps what the block returns and returns it" do
        subscription = build
        written = @store.write(subscription.id) do |current|
          assert_nil current
          subscription
        end

        assert_same subscription, written
        assert_same subscription, @store.find(subscription.id)
      end

      test "write yields the live subscription and replaces it" do
        subscription = save(build)
        @store.write(subscription.id) { |current| current.with(last_error: "timeout") }

        assert_equal "timeout", @store.find(subscription.id).last_error
      end

      test "write leaves the store as it is when the block returns nil" do
        subscription = save(build)

        assert_nil @store.write(subscription.id) { |_current| nil }
        assert_same subscription, @store.find(subscription.id)
        assert_nil @store.write("sub_unknown") { |_current| nil }
        assert_equal 1, @store.size
      end

      test "an expired subscription is not found, not yielded and not counted" do
        subscription = save(build(expires_at: @now + 60))
        @now += 60

        assert_nil @store.find(subscription.id)
        @store.write(subscription.id) do |current|
          assert_nil current
          nil
        end
        assert_equal 0, @store.count("alice")
        assert_equal 0, @store.size
      end

      test "delete removes the subscription and returns it" do
        subscription = save(build)

        assert_same subscription, @store.delete(subscription.id)
        assert_nil @store.find(subscription.id)
        assert_nil @store.delete(subscription.id)
      end

      test "delete returns nil for an expired subscription and removes it" do
        subscription = save(build(expires_at: @now + 60))
        @now += 61

        assert_nil @store.delete(subscription.id)
        assert_equal 0, @store.size
      end

      test "count is the number of live subscriptions of one principal" do
        save(build(name: "a"))
        save(build(name: "b"))
        save(build(name: "c", expires_at: @now + 60))
        save(build(name: "a", principal: "bob"))

        assert_equal 3, @store.count("alice")
        assert_equal 1, @store.count("bob")
        assert_equal 0, @store.count("carol")

        @now += 61

        assert_equal 2, @store.count("alice")
      end

      test "count with a host is the number of live subscriptions of one principal to that callback host" do
        save(build(name: "a", url: "https://Hooks.Example.com/one"))
        save(build(name: "b", url: "https://hooks.example.com/two"))
        save(build(name: "c", url: "https://other.example.com/one"))
        save(build(name: "a", principal: "bob", url: "https://hooks.example.com/one"))

        assert_equal 2, @store.count("alice", host: "hooks.example.com")
        assert_equal 1, @store.count("alice", host: "other.example.com")
        assert_equal 0, @store.count("alice", host: "nowhere.example.com")
        assert_equal 3, @store.count("alice")
      end

      test "each yields the live subscriptions to an event type" do
        first = save(build(name: "a"))
        second = save(build(name: "a", principal: "bob"))
        save(build(name: "a", url: "https://hooks.example/gone", expires_at: @now + 60))
        save(build(name: "b"))
        @now += 61

        assert_equal [first.id, second.id].sort, @store.each("a").map(&:id).sort
        assert_empty @store.each("c").to_a
      end

      test "each lets the block write to the store" do
        subscription = save(build)
        @store.each("incident.created") { |current| @store.write(current.id) { current.with(last_error: "timeout") } }

        assert_equal "timeout", @store.find(subscription.id).last_error
      end

      test "concurrent writes of one id never lose an update" do
        subscription = save(build(arguments: { "n" => 0 }))
        threads = Array.new(8) do
          Thread.new do
            50.times { @store.write(subscription.id) { |current| current.with(arguments: { "n" => current.arguments["n"] + 1 }) } }
          end
        end
        threads.each(&:join)

        assert_equal 400, @store.find(subscription.id).arguments["n"]
      end

      private

      def save(subscription)
        @store.write(subscription.id) { subscription }
      end

      def build(**overrides)
        Subscription.new(
          principal: "alice",
          name: "incident.created",
          url: "https://hooks.example/a",
          secret: "whsec_secret",
          expires_at: @now + 3600,
          created_at: @now,
          **overrides,
        )
      end
    end
  end
end
