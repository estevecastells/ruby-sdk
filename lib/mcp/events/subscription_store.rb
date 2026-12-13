# frozen_string_literal: true

module MCP
  module Events
    # Where webhook subscriptions are kept (SEP-3415). This default keeps them in the memory of one process, which is
    # what the extension expects of a server that grants short lifetimes: a subscription is soft state that the client
    # rebuilds on its next refresh, so a restart loses nothing the client cannot restore.
    #
    # A server that runs several processes, or that must keep subscriptions across a restart, passes its own store
    # as `event_store:`. A store implements the methods below and holds no expired subscription as far as its callers
    # can tell: every reader returns live subscriptions only. `MCP::Events::Subscription#to_h` and `.from_h` serialize one.
    #
    # - `find(id)` returns the live subscription with that id, or `nil`.
    # - `write(id) { |current| ... }` yields the live subscription with that id (`nil` when there is none), keeps
    #   the subscription the block returns, and returns it. A block that returns `nil` leaves the store as it is.
    #   The read and the write are one step: no other `write` or `delete` of that id runs in between. A database
    #   store does it in a transaction that locks the row.
    # - `delete(id)` removes the subscription and returns it, or `nil` when there was no live one.
    # - `count(principal, host: nil)` is the number of live subscriptions of a principal, and with `host` those of them
    #   whose callback URL is on that host (`MCP::Events::Subscription#host`).
    # - `each(name) { |subscription| ... }` yields the live subscriptions to an event type, which is how a publisher
    #   finds whom to deliver to. Without a block it returns an Enumerator.
    class SubscriptionStore
      def initialize(clock: -> { Time.now })
        @clock = clock
        @mutex = Mutex.new
        @subscriptions = {}
      end

      def find(id)
        @mutex.synchronize { live(id) }
      end

      def write(id)
        @mutex.synchronize do
          subscription = yield(live(id))
          @subscriptions[id] = subscription unless subscription.nil?
          subscription
        end
      end

      def delete(id)
        @mutex.synchronize do
          subscription = live(id)
          @subscriptions.delete(id)
          subscription
        end
      end

      def count(principal, host: nil)
        @mutex.synchronize do
          prune
          @subscriptions.each_value.count do |subscription|
            subscription.principal == principal && (host.nil? || subscription.host == host)
          end
        end
      end

      # Yields a snapshot, outside the lock, so the block may write to the store.
      def each(name, &block)
        return enum_for(:each, name) unless block

        subscriptions = @mutex.synchronize do
          prune
          @subscriptions.each_value.select { |subscription| subscription.name == name }
        end
        subscriptions.each(&block)
        self
      end

      def size
        @mutex.synchronize do
          prune
          @subscriptions.size
        end
      end

      private

      def live(id)
        subscription = @subscriptions[id]
        return subscription unless subscription&.expired?(@clock.call)

        @subscriptions.delete(id)
        nil
      end

      # Expired subscriptions leave when the store is counted or enumerated, so no reaper thread is needed.
      def prune
        now = @clock.call
        @subscriptions.delete_if { |_id, subscription| subscription.expired?(now) }
      end
    end
  end
end
