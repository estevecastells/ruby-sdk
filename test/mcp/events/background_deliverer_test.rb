# frozen_string_literal: true

require "test_helper"

module MCP
  module Events
    class BackgroundDelivererTest < ActiveSupport::TestCase
      Result = WebhookClient::Result

      setup do
        @deliverers = []
      end

      teardown do
        @deliverers.each(&:shutdown)
      end

      test "call returns at once and the attempt is made on another thread" do
        deliverer = build
        release = Queue.new
        made = Queue.new
        attempt = ->(delivery) do
          release.pop
          made << [delivery, Thread.current]
          Result.for_status(200)
        end

        assert_nil(deliverer.call(delivery("a"), attempt))
        assert_equal(1, deliverer.pending)
        release << true
        assert(deliverer.wait_until_idle(5))

        attempted, thread = made.pop
        assert_equal("a", attempted.webhook_id)
        refute_same(Thread.current, thread)
        assert_equal(0, deliverer.pending)
      end

      test "a retryable result is tried again after each delay, and then given up" do
        deliverer = build(retry_delays: [0.01, 0.02])
        attempts = Queue.new
        deliverer.call(delivery("a"), ->(_delivery) { attempts << Process.clock_gettime(Process::CLOCK_MONOTONIC) && Result.for_status(503) })

        assert(deliverer.wait_until_idle(5))
        times = Array.new(attempts.size) { attempts.pop }
        assert_equal(3, times.size)
        assert_operator(times[1] - times[0], :>=, 0.01)
        assert_operator(times[2] - times[1], :>=, 0.02)
      end

      test "a delivered or final result is not tried again" do
        deliverer = build(retry_delays: [0.01])
        attempts = Queue.new
        deliverer.call(delivery("a"), ->(_delivery) { attempts << :a && Result.for_status(200) })
        deliverer.call(delivery("b"), ->(_delivery) { attempts << :b && Result.for_status(410) })

        assert(deliverer.wait_until_idle(5))
        assert_equal([:a, :b], Array.new(attempts.size) { attempts.pop }.sort)
      end

      test "an endpoint that stalls holds per_host workers and the other hosts are still served" do
        deliverer = build(workers: 3, per_host: 2)
        release = Queue.new
        stalled = Queue.new
        served = Queue.new
        4.times { |n| deliverer.call(delivery("slow#{n}", host: "slow.example.com", owner: "owner#{n}"), ->(_delivery) { stalled << true && release.pop && Result.for_status(200) }) }
        deliverer.call(delivery("fast", host: "fast.example.com", owner: "other"), ->(_delivery) { served << true && Result.for_status(200) })

        assert(Timeout.timeout(5) { served.pop })
        2.times { Timeout.timeout(5) { stalled.pop } }
        assert_equal(0, stalled.size)
        assert_equal(4, deliverer.pending)

        4.times { release << true }
        assert(deliverer.wait_until_idle(5))
      end

      test "deliveries without a host are limited per subscription" do
        deliverer = build(workers: 2, per_host: 1)
        release = Queue.new
        started = Queue.new
        2.times { |n| deliverer.call(delivery("a#{n}", host: nil), ->(_delivery) { started << true && release.pop && Result.for_status(200) }) }

        Timeout.timeout(5) { started.pop }
        sleep(0.05)
        assert_equal(0, started.size)
        2.times { release << true }
        assert(deliverer.wait_until_idle(5))
      end

      test "one owner holds per_host workers whatever host names it uses, and the other owners are still served" do
        deliverer = build(workers: 3, per_host: 2)
        release = Queue.new
        stalled = Queue.new
        served = Queue.new
        4.times do |n|
          deliverer.call(delivery("slow#{n}", host: "h#{n}.example.com", owner: "mallory"), ->(_delivery) { stalled << true && release.pop && Result.for_status(200) })
        end
        deliverer.call(delivery("fast", host: "fast.example.com", owner: "honest"), ->(_delivery) { served << true && Result.for_status(200) })

        assert(Timeout.timeout(5) { served.pop })
        2.times { Timeout.timeout(5) { stalled.pop } }
        assert_equal(0, stalled.size)

        4.times { release << true }
        assert(deliverer.wait_until_idle(5))
      end

      test "a free thread goes to the owner with the fewest attempts under way, before an older delivery of a busy owner" do
        deliverer = build(workers: 2, per_host: 2)
        release = { "a1" => Queue.new, "x1" => Queue.new }
        started = Queue.new
        order = Queue.new
        stalling = ->(delivery) { started << true && release.fetch(delivery.webhook_id).pop && Result.for_status(200) }
        recording = ->(delivery) { order << delivery.webhook_id && Result.for_status(200) }
        deliverer.call(delivery("a1", host: "a.example.com", owner: "busy"), stalling)
        deliverer.call(delivery("x1", host: "x.example.com", owner: "leaving"), stalling)
        2.times { Timeout.timeout(5) { started.pop } }
        deliverer.call(delivery("a2", host: "a2.example.com", owner: "busy"), recording)
        deliverer.call(delivery("b1", host: "b.example.com", owner: "idle"), recording)

        release["x1"] << true
        assert_equal(["b1", "a2"], Array.new(2) { Timeout.timeout(5) { order.pop } })

        release["a1"] << true
        assert(deliverer.wait_until_idle(5))
      end

      test "an owner over max_pending_per_owner loses its own oldest waiting delivery, and nobody else's" do
        reported = Queue.new
        deliverer = build(workers: 1, max_pending: 100, max_pending_per_owner: 2, exception_reporter: ->(exception, context) { reported << [exception, context] })
        release = Queue.new
        started = Queue.new
        attempted = Queue.new
        attempt = ->(delivery) do
          started << true
          release.pop
          attempted << delivery.webhook_id
          Result.for_status(200)
        end
        deliverer.call(delivery("running", owner: "mallory"), attempt)
        Timeout.timeout(5) { started.pop }
        deliverer.call(delivery("honest", host: "b.example.com", owner: "honest"), attempt)
        ["first", "second", "third"].each { |id| deliverer.call(delivery(id, owner: "mallory"), attempt) }

        exception, context = Timeout.timeout(5) { reported.pop }
        assert_kind_of(BackgroundDeliverer::Dropped, exception)
        assert_equal({ dropped: 1 }, context)
        assert_equal(3, deliverer.pending)

        4.times { release << true }
        assert(deliverer.wait_until_idle(5))
        assert_equal(["honest", "running", "third"], Array.new(attempted.size) { attempted.pop }.sort)
        assert_equal(10, BackgroundDeliverer.new(max_pending: 100).instance_variable_get(:@max_pending_per_owner))
      end

      test "when max_pending are held, the owner with the most waiting loses its oldest" do
        deliverer = build(workers: 1, max_pending: 4, max_pending_per_owner: 4)
        release = Queue.new
        started = Queue.new
        attempted = Queue.new
        attempt = ->(delivery) do
          started << true
          release.pop
          attempted << delivery.webhook_id
          Result.for_status(200)
        end
        deliverer.call(delivery("running", owner: "honest"), attempt)
        Timeout.timeout(5) { started.pop }
        deliverer.call(delivery("m1", owner: "mallory"), attempt)
        deliverer.call(delivery("m2", owner: "mallory"), attempt)
        deliverer.call(delivery("h1", owner: "honest"), attempt)
        deliverer.call(delivery("h2", owner: "honest"), attempt)

        assert_equal(4, deliverer.pending)
        4.times { release << true }
        assert(deliverer.wait_until_idle(5))
        assert_equal(["h1", "h2", "m2", "running"], Array.new(attempted.size) { attempted.pop }.sort)
      end

      test "the bodies held are bounded by max_pending_bytes" do
        deliverer = build(workers: 1, max_pending_bytes: 250)
        release = Queue.new
        started = Queue.new
        attempted = Queue.new
        attempt = ->(delivery) do
          started << true
          release.pop
          attempted << delivery.webhook_id
          Result.for_status(200)
        end
        deliverer.call(delivery("running", body: "x" * 100), attempt)
        Timeout.timeout(5) { started.pop }
        deliverer.call(delivery("first", body: "x" * 100), attempt)
        deliverer.call(delivery("second", body: "x" * 100), attempt)

        assert_equal(2, deliverer.pending)
        2.times { release << true }
        assert(deliverer.wait_until_idle(5))
        assert_equal(["running", "second"], Array.new(attempted.size) { attempted.pop })
      end

      test "abandoned deliveries are reported together, at most once per interval" do
        reported = Queue.new
        deliverer = build(workers: 1, max_pending: 100, max_pending_per_owner: 1, drop_report_interval: 3600, exception_reporter: ->(exception, context) { reported << [exception.message, context] })
        release = Queue.new
        started = Queue.new
        attempt = ->(_delivery) { started << true && release.pop && Result.for_status(200) }
        deliverer.call(delivery("running", owner: "other"), attempt)
        Timeout.timeout(5) { started.pop }
        6.times { |n| deliverer.call(delivery("d#{n}"), attempt) }

        assert_equal(["1 event delivery was abandoned to make room for newer ones.", { dropped: 1 }], Timeout.timeout(5) { reported.pop })
        assert_equal(0, reported.size)

        deliverer.shutdown(0)
        release << true

        assert_equal(["5 event deliveries were abandoned to make room for newer ones.", { dropped: 5 }], Timeout.timeout(5) { reported.pop })
      end

      test "a timeout is not retried while its owner has other deliveries waiting" do
        deliverer = build(workers: 1, retry_delays: [0.01])
        attempts = Queue.new
        release = Queue.new
        stalling = ->(delivery) { attempts << delivery.webhook_id && release.pop && Result.failed("timeout") }
        deliverer.call(delivery("a", owner: "mallory"), stalling)
        Timeout.timeout(5) { sleep(0.005) until attempts.size == 1 }
        deliverer.call(delivery("b", owner: "mallory"), stalling)
        release << true
        Timeout.timeout(5) { sleep(0.005) until attempts.size == 2 }
        release << true
        Timeout.timeout(5) { sleep(0.005) until attempts.size == 3 }
        release << true

        assert(deliverer.wait_until_idle(5))
        assert_equal(["a", "b", "b"], Array.new(attempts.size) { attempts.pop })
      end

      test "a reporter that raises does not end the worker nor keep the slot of the host" do
        deliverer = build(workers: 1, per_host: 1, exception_reporter: ->(_exception, _context) { raise "tracker down" })
        done = Queue.new
        2.times { |n| deliverer.call(delivery("a#{n}"), ->(_delivery) { raise "boom" }) }
        deliverer.call(delivery("b"), ->(_delivery) { done << true && Result.for_status(200) })

        assert(Timeout.timeout(5) { done.pop })
        assert(deliverer.wait_until_idle(5))
      end

      test "an attempt that raises a ScriptError is reported, and the slot of the host is given back" do
        reported = Queue.new
        deliverer = build(workers: 1, per_host: 1, exception_reporter: ->(exception, _context) { reported << exception.class })
        done = Queue.new
        deliverer.call(delivery("a"), ->(_delivery) { raise NotImplementedError, "no" })
        deliverer.call(delivery("b"), ->(_delivery) { done << true && Result.for_status(200) })

        assert(Timeout.timeout(5) { done.pop })
        assert_equal(NotImplementedError, reported.pop)
        assert(deliverer.wait_until_idle(5))
      end

      test "a worker that is ended from outside gives its slots back and is replaced" do
        deliverer = build(workers: 1, per_host: 1)
        before = Thread.list
        started = Queue.new
        done = Queue.new
        deliverer.call(delivery("a"), ->(_delivery) { started << true && sleep })
        deliverer.call(delivery("b"), ->(_delivery) { done << true && Result.for_status(200) })
        Timeout.timeout(5) { started.pop }

        (Thread.list - before).each(&:kill)

        assert(Timeout.timeout(5) { done.pop })
        assert(deliverer.wait_until_idle(5))
      end

      test "a thread ends after idle_timeout without work, and a later delivery starts another" do
        deliverer = build(idle_timeout: 0.05)
        before = Thread.list
        done = Queue.new
        attempt = ->(_delivery) { done << true && Result.for_status(200) }
        deliverer.call(delivery("a"), attempt)
        Timeout.timeout(5) { done.pop }

        Timeout.timeout(5) { sleep(0.01) until (Thread.list - before).none?(&:alive?) }
        deliverer.call(delivery("b"), attempt)

        assert(Timeout.timeout(5) { done.pop })
        assert(deliverer.wait_until_idle(5))
      end

      test "a forked child does not see what waited in the parent" do
        deliverer = build(workers: 1)
        release = Queue.new
        deliverer.call(delivery("a"), ->(_delivery) { release.pop && Result.for_status(200) })
        deliverer.call(delivery("b"), ->(_delivery) { Result.for_status(200) })
        parent = Process.pid
        Process.stubs(:pid).returns(parent + 1)

        assert_equal(0, deliverer.pending)
        assert(deliverer.wait_until_idle(0))
      ensure
        Process.unstub(:pid)
        release << true
      end

      test "an attempt that raises is reported and does not stop the worker" do
        reported = Queue.new
        deliverer = build(workers: 1, exception_reporter: ->(exception, context) { reported << [exception.message, context] })
        done = Queue.new
        deliverer.call(delivery("a"), ->(_delivery) { raise "boom" })
        deliverer.call(delivery("b"), ->(_delivery) { done << true && Result.for_status(200) })

        assert(Timeout.timeout(5) { done.pop })
        assert_equal(["boom", { subscription_id: "sub_1", webhook_id: "a" }], reported.pop)
      end

      test "wait_until_idle answers false when the time is up" do
        deliverer = build
        release = Queue.new
        deliverer.call(delivery("a"), ->(_delivery) { release.pop && Result.for_status(200) })

        refute(deliverer.wait_until_idle(0.05))
        release << true
        assert(deliverer.wait_until_idle(5))
      end

      test "shutdown abandons what waits, ends the threads and refuses new deliveries" do
        deliverer = build(workers: 2, retry_delays: [60])
        before = Thread.list
        deliverer.call(delivery("a"), ->(_delivery) { Result.for_status(503) })
        Timeout.timeout(5) { sleep(0.01) until deliverer.pending == 1 && (Thread.list - before).size == 1 }

        deliverer.shutdown

        assert_empty((Thread.list - before).select(&:alive?))
        assert_equal(0, deliverer.pending)
        assert_raises(BackgroundDeliverer::Dropped) { deliverer.call(delivery("b"), ->(_delivery) { Result.for_status(200) }) }
      end

      test "the options must be positive Integers" do
        [:workers, :per_host, :max_pending, :max_pending_per_owner, :max_pending_bytes].each do |option|
          [0, -1, 1.5].each do |value|
            assert_raises(ArgumentError) { BackgroundDeliverer.new(option => value) }
          end
        end
      end

      test "the default retries are spread over minutes" do
        assert_equal([5, 30, 120, 300], BackgroundDeliverer::DEFAULT_RETRY_DELAYS)
      end

      private

      def build(**options)
        BackgroundDeliverer.new(**options).tap { |deliverer| @deliverers << deliverer }
      end

      def delivery(webhook_id, host: "hooks.example.com", owner: "owner", body: "{}")
        Delivery.new(subscription_id: "sub_1", webhook_id: webhook_id, body: body, host: host, owner: owner)
      end
    end
  end
end
