# frozen_string_literal: true

module MCP
  module Events
    # The default `event_deliverer:`: takes a delivery and returns at once, and a small pool of threads makes
    # the attempts. `MCP::Server#publish_event` therefore never waits for a subscriber's endpoint.
    #
    # Everything is bounded, because the endpoints are chosen by clients, and the bounds are per principal as well
    # as per host, because host names are free (`Delivery#owner` stands for the principal):
    #
    # - Up to `workers` threads make attempts (4). They start on demand and end after `idle_timeout` seconds (30)
    #   without work, so a server that publishes nothing holds no thread.
    # - At most `per_host` attempts (2) are under way to one callback host, and as many for one owner, so endpoints
    #   that answer slowly hold some of the workers and never all of them. A free thread goes to the owner with
    #   the fewest attempts under way, so owners that keep their slots busy do not go ahead of one that holds none.
    # - At most `max_pending` deliveries (1000) and `max_pending_bytes` of bodies (32 MiB) are held, waiting or
    #   under way, and at most `max_pending_per_owner` (a tenth of `max_pending`) for one owner. A delivery over
    #   a bound takes the place of the oldest waiting one: of the same owner when the owner is over its bound,
    #   otherwise of the owner that has the most waiting. When only deliveries under way are in the way it is let
    #   in all the same, so the number of workers is the most a bound is exceeded by.
    # - A delivery that may be retried is tried again after each of `retry_delays` (5 seconds, 30 seconds,
    #   2 minutes, 5 minutes): five attempts within eight minutes, which rides out a receiver's restart.
    #   A timeout is not retried while its owner has other deliveries waiting, so an endpoint that stalls costs
    #   one attempt for each event and not five.
    # - Abandoned deliveries are reported to `exception_reporter` as one `Dropped` with their number, at most once
    #   every `drop_report_interval` seconds (60).
    #
    # The deliveries wait in the memory of this process. Those still waiting when it exits are lost, and the client
    # learns of the gap from the `deliveryStatus` of its next refresh at best. A server that must not lose them
    # passes a deliverer backed by its job system instead (see `MCP::Events::InlineDeliverer` for the interface).
    #
    # After a fork the child starts its own threads on first use and does not inherit what waited in the parent.
    class BackgroundDeliverer
      DEFAULT_WORKERS = 4
      DEFAULT_PER_HOST = 2
      DEFAULT_MAX_PENDING = 1000
      DEFAULT_MAX_PENDING_BYTES = 32 * 1024 * 1024
      DEFAULT_RETRY_DELAYS = [5, 30, 120, 300].freeze
      DEFAULT_IDLE_TIMEOUT = 30
      DEFAULT_DROP_REPORT_INTERVAL = 60

      # Reported when waiting deliveries were abandoned to make room for newer ones.
      class Dropped < StandardError; end

      # What an attempt or a reporter can raise without the process being at fault. A thread carries on after any
      # of them, as `MCP::Server::TaskExecutor::Thread` does.
      BLOCK_ERRORS = [StandardError, ScriptError, SystemStackError].freeze
      private_constant :BLOCK_ERRORS

      Entry = Struct.new(:delivery, :attempt, :attempts, :due, :host, :owner, :bytes)
      private_constant :Entry

      def initialize(
        workers: DEFAULT_WORKERS,
        per_host: DEFAULT_PER_HOST,
        max_pending: DEFAULT_MAX_PENDING,
        max_pending_per_owner: nil,
        max_pending_bytes: DEFAULT_MAX_PENDING_BYTES,
        retry_delays: DEFAULT_RETRY_DELAYS,
        idle_timeout: DEFAULT_IDLE_TIMEOUT,
        drop_report_interval: DEFAULT_DROP_REPORT_INTERVAL,
        exception_reporter: nil
      )
        max_pending_per_owner ||= [max_pending / 10, 1].max if max_pending.is_a?(Integer)
        {
          workers: workers,
          per_host: per_host,
          max_pending: max_pending,
          max_pending_per_owner: max_pending_per_owner,
          max_pending_bytes: max_pending_bytes,
        }.each do |option, value|
          raise ArgumentError, "#{option} must be a positive Integer." unless value.is_a?(Integer) && value > 0
        end

        @workers = workers
        @per_host = per_host
        @max_pending = max_pending
        @max_pending_per_owner = max_pending_per_owner
        @max_pending_bytes = max_pending_bytes
        @retry_delays = retry_delays.dup.freeze
        @idle_timeout = idle_timeout
        @drop_report_interval = drop_report_interval
        @exception_reporter = exception_reporter || ->(_exception, _context) {}
        @mutex = Mutex.new
        @condition = ConditionVariable.new
        @stopped = false
        @pid = Process.pid
        reset
      end

      # Queues the delivery and returns. `attempt` makes one attempt and returns its `WebhookClient::Result`.
      def call(delivery, attempt)
        report = @mutex.synchronize do
          forget_parent
          raise Dropped, "The deliverer was shut down." if @stopped

          entry = Entry.new(delivery, attempt, 0, now, slot(:host, delivery.host, delivery), slot(:owner, delivery.owner, delivery), delivery.body.to_s.bytesize)
          make_room_for(entry)
          add(entry)
          start_worker
          @condition.broadcast
          due_drop_report
        end
        report_dropped(report)
        nil
      end

      # The deliveries that wait or are being attempted.
      def pending
        @mutex.synchronize do
          forget_parent
          @pending.size + @running
        end
      end

      # Waits until nothing waits and nothing is under way, for at most `timeout` seconds. Returns whether that
      # was reached. A delivery waiting for a retry counts as waiting, and a retry can be minutes away.
      def wait_until_idle(timeout)
        deadline = now + timeout
        @mutex.synchronize do
          forget_parent
          until @pending.empty? && @running.zero?
            remaining = deadline - now
            return false if remaining <= 0

            @condition.wait(@mutex, remaining)
          end
          true
        end
      end

      # Abandons what waits and ends the threads once the attempts under way are done, waiting up to `timeout`
      # seconds for each. Later deliveries are refused. For a server's shutdown hook, after `wait_until_idle`.
      def shutdown(timeout = 5)
        threads, report = @mutex.synchronize do
          forget_parent
          @stopped = true
          @pending.dup.each { |entry| drop(entry) }
          @condition.broadcast
          [@threads.dup, due_drop_report(force: true)]
        end
        report_dropped(report)
        threads.each { |thread| thread.join(timeout) }
        nil
      end

      private

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def reset
        @pending = []
        @in_flight = Hash.new(0)
        @held = Hash.new(0)
        @bytes = 0
        @running = 0
        @threads = []
        @dropped = 0
        @last_drop_report = nil
      end

      # A forked child does not have the parent's threads, and must not send what waited in the parent a second
      # time. Called with the lock held, from every public method.
      def forget_parent
        return if @pid == Process.pid

        @pid = Process.pid
        reset
      end

      # What a limit is counted by: the host or the owner, or the subscription for a delivery that names neither.
      def slot(kind, value, delivery)
        value.nil? || value.to_s.empty? ? "#{kind}:subscription:#{delivery.subscription_id}" : "#{kind}:#{value}"
      end

      # The methods below are called with the lock held.

      def add(entry)
        @pending << entry
        @held[entry.owner] += 1
        @bytes += entry.bytes
      end

      def release(entry)
        @held[entry.owner] -= 1
        @held.delete(entry.owner) if @held[entry.owner] <= 0
        @bytes -= entry.bytes
      end

      def drop(entry)
        @pending.delete(entry)
        release(entry)
        @dropped += 1
      end

      # Abandons waiting deliveries until `entry` fits. When only deliveries under way are in the way, it is
      # let in over the bound, which the number of workers limits.
      def make_room_for(entry)
        while @held[entry.owner] >= @max_pending_per_owner
          oldest = @pending.find { |waiting| waiting.owner == entry.owner }
          break if oldest.nil?

          drop(oldest)
        end

        while @pending.size + @running >= @max_pending || @bytes + entry.bytes > @max_pending_bytes
          break if @pending.empty?

          waiting = @pending.group_by(&:owner)
          drop(waiting.max_by { |_owner, entries| entries.size }.last.first)
        end
      end

      def start_worker
        @threads.select!(&:alive?)
        return if @threads.size >= @workers

        @threads << Thread.new { work }
      rescue ThreadError
        # The delivery waits for a thread that is already running, or for the next `call`.
        nil
      end

      # The number of deliveries abandoned since the last report, when a report is due.
      def due_drop_report(force: false)
        return if @dropped.zero?
        return unless force || @last_drop_report.nil? || now - @last_drop_report >= @drop_report_interval

        count = @dropped
        @dropped = 0
        @last_drop_report = now
        count
      end

      # The methods below are called without the lock.

      def work
        left = false
        while (entry = take)
          result = nil
          begin
            result = make_attempt(entry)
          ensure
            # Also when the thread is ending on an exception that is not the attempt's own: the slots of the host
            # and of the owner are given back whatever happens, or nothing would be delivered to them again.
            finish(entry, result)
          end
        end
        left = true
      ensure
        replace unless left
      end

      # A thread that ends without having left through `take` makes way for another when deliveries wait.
      def replace
        @mutex.synchronize do
          @threads.delete(Thread.current)
          start_worker unless @stopped || @pending.empty?
        end
      end

      # A due delivery whose host and owner have a free slot, the earliest of the owner with the fewest attempts
      # under way, waiting for one when there is none.
      # `nil` once stopped, or when nothing at all waited for `idle_timeout`, which ends the thread.
      def take
        @mutex.synchronize do
          loop do
            return leave if @stopped

            free = @pending.select { |entry| @in_flight[entry.host] < @per_host && @in_flight[entry.owner] < @per_host }
            time = now
            # Among those that are due, the owner with the fewest attempts under way goes first, so owners that
            # keep their slots busy do not get the next free thread ahead of one that holds none.
            entry = free.select { |waiting| waiting.due <= time }.min_by { |waiting| [@in_flight[waiting.owner], waiting.due] }
            if entry
              @pending.delete(entry)
              @in_flight[entry.host] += 1
              @in_flight[entry.owner] += 1
              @running += 1
              return entry
            end

            if @pending.empty?
              @condition.wait(@mutex, @idle_timeout)
              return leave if @pending.empty?
            else
              # Wait for a new delivery, a freed slot, or the next retry to come due.
              upcoming = free.min_by(&:due)
              @condition.wait(@mutex, upcoming && [upcoming.due - now, 0.001].max)
            end
          end
        end
      end

      def leave
        @threads.delete(Thread.current)
        nil
      end

      def make_attempt(entry)
        entry.attempt.call(entry.delivery)
      rescue *BLOCK_ERRORS => e
        report(e, { subscription_id: entry.delivery.subscription_id, webhook_id: entry.delivery.webhook_id })
        nil
      end

      def finish(entry, result)
        report = @mutex.synchronize do
          [entry.host, entry.owner].each do |key|
            @in_flight[key] -= 1
            @in_flight.delete(key) if @in_flight[key] <= 0
          end
          @running -= 1

          if retry?(entry, result)
            entry.attempts += 1
            entry.due = now + @retry_delays[entry.attempts - 1]
            @pending << entry
          else
            release(entry)
          end
          @condition.broadcast
          due_drop_report
        end
        report_dropped(report)
      end

      # Called with the lock held.
      def retry?(entry, result)
        return false if @stopped || @retry_delays[entry.attempts].nil?
        return false unless result.respond_to?(:retryable?) && result.retryable?
        # An endpoint that stalls is not asked again while more is waiting for the same owner.
        return false if result.category == "timeout" && @pending.any? { |waiting| waiting.owner == entry.owner }

        true
      end

      def report_dropped(count)
        return if count.nil?

        message = "#{count} event #{count == 1 ? "delivery was" : "deliveries were"} abandoned to make room for newer ones."
        report(Dropped.new(message), { dropped: count })
      end

      # A reporter that raises must not end the thread that reports.
      def report(exception, context)
        @exception_reporter.call(exception, context)
      rescue *BLOCK_ERRORS
        nil
      end
    end
  end
end
