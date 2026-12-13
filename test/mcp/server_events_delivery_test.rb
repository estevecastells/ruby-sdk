# frozen_string_literal: true

require "test_helper"
require "events_test_helper"

module MCP
  # Integration tests for webhook delivery of the SEP-3415 Events extension: endpoint verification,
  # `Server#publish_event`, `Server#deliver_event` and `Server#terminate_event_subscription`.
  class ServerEventsDeliveryTest < ActiveSupport::TestCase
    MODERN_META = {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientInfo": { name: "test_client", version: "1.0" },
      "io.modelcontextprotocol/clientCapabilities": { extensions: { Events::EXTENSION_ID => {} } },
    }.freeze
    CALLBACK_URL = "https://hooks.example.com/mcp/client123"
    SECRET = "whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw"
    OTHER_SECRET = "whsec_#{["b" * 32].pack("m0")}"
    Result = Events::WebhookClient::Result

    setup do
      @now = Time.utc(2026, 2, 19, 15, 30, 0)
      Time.stubs(:now).returns(@now)
      @webhook = EventsTestHelper::RecordingWebhookClient.new
      @incident = Events::EventType.new(
        name: "incident.created",
        description: "Fires when an incident is created",
        input_schema: { properties: { severity: { type: "string" }, redact: { type: "boolean" } } },
        match: ->(data, subscription) { subscription.arguments["severity"].nil? || subscription.arguments["severity"] == data[:severity] },
        transform: ->(data, subscription) { subscription.arguments["redact"] ? data.merge(reporter: nil) : data },
      )
      @deploy = Events::EventType.new(name: "deploy.finished", description: "Fires when a deploy finishes")
      @sleeps = []
      @server = build_server
      @alice = token("alice")
      @bob = token("bob")
    end

    # Endpoint verification

    test "the first subscribe to a callback URL sends a signed verification challenge before anything is stored" do
      stored_when_challenged = nil
      @webhook.respond_with do |request|
        stored_when_challenged = @server.event_manager.store.size
        @webhook.accept(request)
      end
      id = subscribe.dig(:result, :id)
      challenge = @webhook.requests.first

      assert_equal 1, @webhook.requests.size
      assert_equal CALLBACK_URL, challenge.url
      assert_equal ["challenge", "type"], challenge.json.keys.sort
      assert_equal "verification", challenge.json["type"]
      assert_operator challenge.json["challenge"].length, :>=, 43
      assert_match(/\Amsg_verification_[0-9a-f]{32}\z/, challenge.headers["webhook-id"])
      assert_equal @now.to_i.to_s, challenge.headers["webhook-timestamp"]
      assert_equal id, challenge.headers["X-MCP-Subscription-Id"]
      assert verified?(challenge, SECRET)
      assert_equal 0, stored_when_challenged
      assert_equal 1, @server.event_manager.store.size
    end

    test "each challenge is a fresh one" do
      subscribe
      subscribe(url: "https://hooks.example.com/mcp/other")
      challenges = @webhook.verifications.map { |request| request.json["challenge"] }

      assert_equal 2, challenges.uniq.size
    end

    test "an endpoint that does not echo the challenge fails the subscribe with challenge_failed" do
      [
        "",
        "ok",
        "[]",
        JSON.generate(challenge: "another"),
        JSON.generate(challenge: nil),
        JSON.generate(challenge: 42),
      ].each do |body|
        @webhook.respond_with { |_request| Result.for_status(200, body: body) }

        assert_callback_error("challenge_failed", subscribe)
      end
      assert_equal 0, @server.event_manager.store.size
    end

    test "an endpoint that rejects or cannot be reached fails the subscribe with the category of the failure" do
      {
        Result.for_status(404) => "http_4xx",
        Result.for_status(301) => "http_4xx",
        Result.for_status(503) => "http_5xx",
        Result.failed("timeout") => "timeout",
        Result.failed("tls_error") => "tls_error",
        Result.failed("connection_refused") => "connection_refused",
      }.each do |result, reason|
        @webhook.respond_with { |_request| result }

        assert_callback_error(reason, subscribe)
      end
      assert_equal 0, @server.event_manager.store.size
    end

    test "a callback URL the client refuses to send to is answered like a host that is not there" do
      @webhook.respond_with { |_request| Result.unsafe }
      refused = subscribe
      @webhook.respond_with { |_request| Result.failed("connection_refused") }
      unresolved = subscribe

      assert_callback_error("connection_refused", refused)
      assert_equal refused[:error], unresolved[:error]
      assert_equal 0, @server.event_manager.store.size
    end

    test "a callback host gets only so many challenges per window, whoever asks" do
      @webhook.respond_with { |_request| Result.for_status(404) }
      limit = Server::EventManager::DEFAULT_VERIFICATIONS_PER_HOST
      principals = Array.new(limit / 10 + 1) { |n| token("user#{n}") }
      responses = principals.flat_map do |principal|
        Array.new(10) { |n| subscribe(auth_info: principal, url: "https://Victim.example.org/any#{n}") }
      end

      assert_equal limit, @webhook.requests.size
      assert_equal [-32027], responses.first(limit).map { |response| response.dig(:error, :code) }.uniq
      responses.drop(limit).each do |response|
        assert_equal(-32025, response.dig(:error, :code))
        assert_equal({ limit: "verifications", max: limit }, response.dig(:error, :data))
      end
      assert_callback_error("http_4xx", subscribe(auth_info: principals.last, url: "https://elsewhere.example.org/hook"))

      Time.stubs(:now).returns(@now + Server::EventManager::VERIFICATION_WINDOW)

      assert_callback_error("http_4xx", subscribe(auth_info: principals.last, url: "https://victim.example.org/again"))
    end

    test "max_event_verifications_per_host sets the bound of challenges per callback host, and nil sets none" do
      @webhook.respond_with { |_request| Result.for_status(404) }
      strict = build_server(max_event_verifications_per_host: 1)
      open = build_server(max_event_verifications_per_host: nil)
      attempt = ->(server, principal, n) { server.handle(request("events/subscribe", subscribe_params(url: "https://shared.example.org/#{n}")), auth_info: principal) }

      assert_callback_error("http_4xx", attempt.call(strict, @alice, 0))
      assert_equal({ limit: "verifications", max: 1 }, attempt.call(strict, @bob, 1).dig(:error, :data))

      principals = Array.new(7) { |n| token("user#{n}") }
      codes = principals.flat_map { |principal| Array.new(10) { |n| attempt.call(open, principal, n).dig(:error, :code) } }

      assert_equal [-32027], codes.uniq
      assert_raises(ArgumentError) { build_server(max_event_verifications_per_host: 0) }
    end

    test "a subscription that is gone between the lookup and the write is created by the first-subscribe path" do
      store = Events::SubscriptionStore.new
      server = build_server(event_store: store)
      store.stubs(:find).returns(:gone_by_the_time_of_the_write).then.returns(nil)

      result = server.handle(request("events/subscribe", subscribe_params), auth_info: @alice)[:result]

      assert_match(/\Asub_/, result[:id])
      refute result.key?(:deliveryStatus)
      assert_equal 1, @webhook.verifications.size
      assert_equal 1, store.size
    end

    test "a subscription that is gone between the lookup and the write is not created over the bound" do
      store = Events::SubscriptionStore.new
      server = build_server(event_store: store, max_event_subscriptions: 1)
      server.handle(request("events/subscribe", subscribe_params), auth_info: @alice)
      store.stubs(:find).returns(:gone_by_the_time_of_the_write).then.returns(nil)

      response = server.handle(request("events/subscribe", subscribe_params(arguments: { severity: "P2" })), auth_info: @alice)

      assert_equal(-32025, response.dig(:error, :code))
      assert_equal 1, store.size
    end

    test "nothing the endpoint answered reaches the client" do
      @webhook.respond_with { |_request| Result.new(outcome: :rejected, category: "http_5xx", status: 502, body: "internal secret banner") }
      response = subscribe

      assert_equal({ reason: "http_5xx" }, response.dig(:error, :data))
      refute_includes response.to_s, "banner"
      refute_includes response.to_s, "502"
    end

    test "a refresh sends no second challenge" do
      subscribe
      subscribe
      subscribe(secret: OTHER_SECRET)

      assert_equal 1, @webhook.verifications.size
    end

    test "the verification of a principal and URL covers other arguments and event types" do
      subscribe(arguments: { severity: "P1" })
      subscribe(arguments: { severity: "P2" })
      subscribe(name: "deploy.finished", arguments: {})

      assert_equal 1, @webhook.verifications.size
      assert_equal 3, @server.event_manager.store.size
    end

    test "the verification of one principal does not cover another, nor another URL" do
      subscribe(auth_info: @alice)
      subscribe(auth_info: @bob)
      subscribe(auth_info: @alice, url: "https://hooks.example.com/mcp/other")

      assert_equal 3, @webhook.verifications.size
    end

    test "a verification is remembered for the longest lifetime and then asked again" do
      server = build_server(event_ttl_ms: 60_000, event_max_ttl_ms: 600_000)
      server.handle(request("events/subscribe", subscribe_params), auth_info: @alice)

      # The subscription has expired, and the verification that preceded it is still remembered.
      @now += 599
      Time.stubs(:now).returns(@now)
      server.handle(request("events/subscribe", subscribe_params), auth_info: @alice)

      assert_equal 1, @webhook.verifications.size

      # Both have lapsed.
      @now += 61
      Time.stubs(:now).returns(@now)
      server.handle(request("events/subscribe", subscribe_params), auth_info: @alice)

      assert_equal 2, @webhook.verifications.size
    end

    test "a failed verification is not remembered" do
      @webhook.respond_with { |_request| Result.for_status(500) }
      subscribe
      @webhook.respond_with { |request| @webhook.accept(request) }

      assert_match(/\Asub_/, subscribe.dig(:result, :id))
      assert_equal 2, @webhook.verifications.size
    end

    test "a validator answering :verified vouches for the URL and no challenge is sent" do
      server = build_server(event_callback_url_validator: ->(uri, **) { uri.host == "hooks.example.com" ? :verified : true })
      server.handle(request("events/subscribe", subscribe_params), auth_info: @alice)

      assert_empty @webhook.requests

      server.handle(request("events/subscribe", subscribe_params(url: "https://other.example.com/hook")), auth_info: @alice)

      assert_equal ["https://other.example.com/hook"], @webhook.verifications.map(&:url)
    end

    test "a subscribe the server refuses sends no challenge" do
      event_type = Events::EventType.new(name: "private", description: "x", authorize: ->(_arguments, **) { false })
      server = build_server(events: [event_type], max_event_subscriptions: 1, event_callback_url_validator: ->(uri, **) { uri.host != "blocked.example.com" })

      server.handle(request("events/subscribe", subscribe_params(name: "private")), auth_info: @alice)
      server.handle(request("events/subscribe", subscribe_params(name: "nope")), auth_info: @alice)
      server.handle(request("events/subscribe", subscribe_params(name: "private", url: "https://blocked.example.com/hook")), auth_info: @alice)
      server.handle(request("events/subscribe", subscribe_params(name: "private", secret: "nope")), auth_info: @alice)
      server.handle(request("events/subscribe", subscribe_params(name: "private")))

      assert_empty @webhook.requests
    end

    test "a principal at its bound of subscriptions is refused before a challenge is sent" do
      server = build_server(max_event_subscriptions: 1)
      server.handle(request("events/subscribe", subscribe_params), auth_info: @alice)
      response = server.handle(request("events/subscribe", subscribe_params(url: "https://hooks.example.com/mcp/other")), auth_info: @alice)

      assert_equal(-32025, response.dig(:error, :code))
      assert_equal 1, @webhook.verifications.size
    end

    test "a principal may have only so many challenges sent per window" do
      @webhook.respond_with { |_request| Result.for_status(500) }
      responses = Array.new(21) { |n| subscribe(url: "https://victim-#{n}.example.com/hook") }

      assert_equal [-32027], responses.first(20).map { |response| response.dig(:error, :code) }.uniq
      assert_equal(-32025, responses.last.dig(:error, :code))
      assert_equal({ limit: "verifications", max: 20 }, responses.last.dig(:error, :data))
      assert_equal 20, @webhook.requests.size
      assert_equal(-32027, subscribe(auth_info: @bob).dig(:error, :code))

      @now += 600
      Time.stubs(:now).returns(@now)

      assert_equal(-32027, subscribe.dig(:error, :code))
    end

    # Publishing

    test "publish_event POSTs a signed event occurrence to the matching subscription" do
      id = subscribe.dig(:result, :id)
      deliveries = @server.publish_event("incident.created", { incidentId: "INC-1234", severity: "P1" }, event_id: "evt_789")
      sent = @webhook.deliveries.first

      assert_equal 1, @webhook.deliveries.size
      assert_equal CALLBACK_URL, sent.url
      assert_equal(
        {
          "eventId" => "evt_789",
          "name" => "incident.created",
          "timestamp" => "2026-02-19T15:30:00Z",
          "data" => { "incidentId" => "INC-1234", "severity" => "P1" },
          "cursor" => nil,
        },
        sent.json,
      )
      assert_equal ["X-MCP-Subscription-Id", "webhook-id", "webhook-signature", "webhook-timestamp"], sent.headers.keys.sort
      assert_equal id, sent.headers["X-MCP-Subscription-Id"]
      assert_match(/\Amsg_[0-9a-f]{32}\z/, sent.headers["webhook-id"])
      assert verified?(sent, SECRET)

      delivery = deliveries.first

      assert_equal [id, sent.headers["webhook-id"], sent.body, "incident.created", "evt_789"], [delivery.subscription_id, delivery.webhook_id, delivery.body, delivery.event_name, delivery.event_id]
    end

    test "publish_event generates an event id and takes the time of the event" do
      subscribe
      @server.publish_event("incident.created", { severity: "P1" }, timestamp: Time.utc(2026, 2, 19, 15, 29, 58))
      @server.publish_event("incident.created", { severity: "P1" })
      first, second = @webhook.deliveries.map(&:json)

      assert_match(/\Aevt_[0-9a-f]{32}\z/, first["eventId"])
      refute_equal first["eventId"], second["eventId"]
      assert_equal "2026-02-19T15:29:58Z", first["timestamp"]
    end

    test "one event reaches every matching subscription with the same event id and its own webhook id" do
      subscribe(auth_info: @alice)
      subscribe(auth_info: @bob, url: "https://hooks.example.com/mcp/bob")
      subscribe(auth_info: @alice, arguments: {})
      subscribe(auth_info: @alice, arguments: { severity: "P2" })
      subscribe(auth_info: @alice, name: "deploy.finished", arguments: {})
      deliveries = @server.publish_event("incident.created", { incidentId: "INC-1", severity: "P1" })
      sent = @webhook.deliveries

      assert_equal 3, deliveries.size
      assert_equal 3, sent.size
      assert_equal 1, sent.map { |request| request.json["eventId"] }.uniq.size
      assert_equal 3, sent.map { |request| request.headers["webhook-id"] }.uniq.size
      assert_equal 3, sent.map { |request| request.headers["X-MCP-Subscription-Id"] }.uniq.size
      assert_equal ["https://hooks.example.com/mcp/bob", CALLBACK_URL, CALLBACK_URL], sent.map(&:url).sort
    end

    test "event_id is sent as a string, and an empty one is refused" do
      subscribe
      @server.publish_event("incident.created", { severity: "P1" }, event_id: 42)

      assert_equal "42", @webhook.deliveries.last.json["eventId"]
      assert_raises(ArgumentError) { @server.publish_event("incident.created", { severity: "P1" }, event_id: "") }
    end

    test "a transform that does not return a Hash sends nothing and is reported" do
      reported = []
      broken = Events::EventType.new(name: "broken", description: "x", transform: ->(_data, _subscription) {})
      server = build_server(events: [broken], configuration: reporting_to(reported))
      server.handle(request("events/subscribe", subscribe_params(name: "broken", arguments: {})), auth_info: @alice)

      assert_empty server.publish_event("broken", { a: 1 })
      assert_empty @webhook.deliveries
      assert_equal ["transform of broken must return a Hash."], reported.map(&:message)
    end

    test "transform shapes the data per subscription" do
      subscribe(arguments: { severity: "P1", redact: true })
      subscribe(arguments: { severity: "P1" }, url: "https://hooks.example.com/mcp/full")
      @server.publish_event("incident.created", { severity: "P1", reporter: "dana" })
      by_url = @webhook.deliveries.to_h { |request| [request.url, request.json["data"]] }

      assert_equal({ "severity" => "P1", "reporter" => nil }, by_url[CALLBACK_URL])
      assert_equal({ "severity" => "P1", "reporter" => "dana" }, by_url["https://hooks.example.com/mcp/full"])
    end

    test "an event type without match or transform delivers every event as published" do
      subscribe(name: "deploy.finished", arguments: {})
      @server.publish_event("deploy.finished", { version: "1.2.3" })

      assert_equal({ "version" => "1.2.3" }, @webhook.deliveries.first.json["data"])
    end

    test "subscription_id targets one subscription of that event type" do
      first = subscribe.dig(:result, :id)
      subscribe(arguments: {})
      deploy = subscribe(name: "deploy.finished", arguments: {}).dig(:result, :id)

      assert_equal [first], @server.publish_event("incident.created", { severity: "P1" }, subscription_id: first).map(&:subscription_id)
      assert_empty @server.publish_event("incident.created", { severity: "P1" }, subscription_id: deploy)
      assert_empty @server.publish_event("incident.created", { severity: "P1" }, subscription_id: "sub_unknown")
      assert_equal 1, @webhook.deliveries.size
    end

    test "nothing is delivered to an expired or removed subscription" do
      subscribe
      subscribe(arguments: {}, ttlMs: 60_000)
      @server.handle(request("events/unsubscribe", { name: "incident.created", arguments: { severity: "P1" }, delivery: { url: CALLBACK_URL } }), auth_info: @alice)
      @now += 60
      Time.stubs(:now).returns(@now)

      assert_empty @server.publish_event("incident.created", { severity: "P1" })
      assert_empty @webhook.deliveries
    end

    test "publish_event refuses an unknown event type, data that is not a Hash, and a server without events" do
      assert_raises(ArgumentError) { @server.publish_event("nope", {}) }
      assert_raises(ArgumentError) { @server.publish_event("incident.created", "INC-1") }
      assert_raises(ArgumentError) { Server.new(name: "plain").publish_event("incident.created", {}) }
      assert_raises(ArgumentError) { Server.new(name: "plain").deliver_event(nil) }
      assert_raises(ArgumentError) { Server.new(name: "plain").terminate_event_subscription("sub_1") }
    end

    test "a body over 256 KiB is reported and not delivered, and the other subscriptions still get the event" do
      reported = []
      event_type = Events::EventType.new(
        name: "big",
        description: "x",
        transform: ->(data, subscription) { subscription.arguments["full"] ? data.merge(blob: "a" * (256 * 1024)) : data },
      )
      server = build_server(events: [event_type], configuration: reporting_to(reported))
      server.handle(request("events/subscribe", subscribe_params(name: "big", arguments: { full: true })), auth_info: @alice)
      server.handle(request("events/subscribe", subscribe_params(name: "big", arguments: {})), auth_info: @alice)

      assert_equal 1, server.publish_event("big", { id: 1 }).size
      assert_equal [{ "id" => 1 }], @webhook.deliveries.map { |request| request.json["data"] }
      assert_equal 1, reported.size
      assert_match(/exceeds 262144 bytes/, reported.first.message)
    end

    test "a match or deliverer that raises for one subscription is reported and does not stop the fan-out" do
      reported = []
      deliverer = ->(delivery, attempt) {
        raise "queue down" if delivery.body.include?("fail-me")

        attempt.call(delivery)
      }
      event_type = Events::EventType.new(
        name: "x",
        description: "x",
        match: ->(_data, subscription) { subscription.arguments["boom"] ? raise("bad match") : true },
        transform: ->(data, subscription) { data.merge(tag: subscription.arguments["tag"]) },
      )
      server = build_server(events: [event_type], event_deliverer: deliverer, configuration: reporting_to(reported))
      [{ boom: true }, { tag: "fail-me" }, { tag: "fine" }].each do |arguments|
        server.handle(request("events/subscribe", subscribe_params(name: "x", arguments: arguments)), auth_info: @alice)
      end

      assert_equal 1, server.publish_event("x", {}).size
      assert_equal ["fine"], @webhook.deliveries.map { |request| request.json.dig("data", "tag") }
      assert_equal ["bad match", "queue down"], reported.map(&:message).sort
    end

    # Attempts and retries

    test "the default deliverer retries a retryable failure and keeps the webhook id and the body" do
      subscribe
      answers = [Result.for_status(503), Result.failed("timeout"), Result.for_status(200)]
      @webhook.respond_with do |_request|
        @now += 1
        Time.stubs(:now).returns(@now)
        answers.shift
      end
      @server.publish_event("incident.created", { severity: "P1" })
      attempts = @webhook.deliveries

      assert_equal 3, attempts.size
      assert_equal 1, attempts.map { |request| request.headers["webhook-id"] }.uniq.size
      assert_equal 1, attempts.map(&:body).uniq.size
      assert_equal 3, attempts.map { |request| request.headers["webhook-timestamp"] }.uniq.size
      assert_equal 3, attempts.map { |request| request.headers["webhook-signature"] }.uniq.size
      assert(attempts.all? { |request| verified?(request, SECRET, now: Time.at(request.headers["webhook-timestamp"].to_i)) })
      assert_equal [0.5, 1.0], @sleeps
    end

    test "the inline deliverer gives up after its attempts" do
      subscribe
      @webhook.respond_with { |_request| Result.for_status(500) }
      @server.publish_event("incident.created", { severity: "P1" })

      assert_equal 3, @webhook.deliveries.size
    end

    test "a final answer is not retried" do
      subscribe
      [410, 413].each do |status|
        @webhook.requests.clear
        @webhook.respond_with { |_request| Result.for_status(status) }
        @server.publish_event("incident.created", { severity: "P1" })

        assert_equal 1, @webhook.requests.size, "status #{status}"
      end
    end

    test "any other non-2xx answer is retried" do
      subscribe
      [302, 400, 401, 404].each do |status|
        @webhook.requests.clear
        @webhook.respond_with { |_request| Result.for_status(status) }
        @server.publish_event("incident.created", { severity: "P1" })

        assert_equal 3, @webhook.requests.size, "status #{status}"
      end
    end

    test "a delivery is signed with the old and the new secret while a rotation's grace lasts" do
      subscribe
      subscribe(secret: OTHER_SECRET)
      @server.publish_event("incident.created", { severity: "P1" })
      during = @webhook.deliveries.last

      assert_equal 2, during.headers["webhook-signature"].split(" ").size
      assert verified?(during, SECRET)
      assert verified?(during, OTHER_SECRET)

      @now += 300
      Time.stubs(:now).returns(@now)
      @server.publish_event("incident.created", { severity: "P1" })
      after = @webhook.deliveries.last

      assert_equal 1, after.headers["webhook-signature"].split(" ").size
      refute verified?(after, SECRET)
      assert verified?(after, OTHER_SECRET)
    end

    test "the outcome of the deliveries is the deliveryStatus of the next refresh" do
      subscribe
      @server.publish_event("incident.created", { severity: "P1" })
      delivered_at = @now

      assert_equal({ active: true, lastDeliveryAt: "2026-02-19T15:30:00Z", lastError: nil }, subscribe.dig(:result, :deliveryStatus))

      @webhook.respond_with { |request| request.verification? ? @webhook.accept(request) : Result.failed("timeout") }
      @now += 60
      Time.stubs(:now).returns(@now)
      @server.publish_event("incident.created", { severity: "P1" })
      @now += 60
      Time.stubs(:now).returns(@now)
      @webhook.respond_with { |_request| Result.for_status(410) }
      @server.publish_event("incident.created", { severity: "P1" })

      assert_equal(
        { active: true, lastDeliveryAt: delivered_at.iso8601, lastError: "http_4xx", failedSince: "2026-02-19T15:31:00Z" },
        subscribe.dig(:result, :deliveryStatus),
      )

      @webhook.respond_with { |request| @webhook.accept(request) }
      @server.publish_event("incident.created", { severity: "P1" })

      assert_equal({ active: true, lastDeliveryAt: "2026-02-19T15:32:00Z", lastError: nil }, subscribe.dig(:result, :deliveryStatus))
    end

    test "recording an attempt does not undo a rotation that happened meanwhile" do
      id = subscribe.dig(:result, :id)
      @webhook.respond_with do |request|
        subscribe(secret: OTHER_SECRET) unless request.verification?
        Result.for_status(200)
      end
      @server.publish_event("incident.created", { severity: "P1" })
      subscription = @server.event_manager.store.find(id)

      assert_equal OTHER_SECRET, subscription.secret
      assert_equal @now, subscription.last_delivery_at
    end

    test "event_deliverer takes the deliveries, and deliver_event makes one attempt from what a job carries" do
      queue = []
      server = build_server(event_deliverer: ->(delivery, _attempt) { queue << JSON.generate(delivery.to_h) })
      id = server.handle(request("events/subscribe", subscribe_params), auth_info: @alice).dig(:result, :id)
      server.publish_event("incident.created", { severity: "P1" }, event_id: "evt_1")

      assert_equal 1, queue.size
      assert_empty @webhook.deliveries
      refute_includes queue.first, SECRET.delete_prefix("whsec_")
      refute_includes queue.first, CALLBACK_URL

      delivery = Events::Delivery.from_h(JSON.parse(queue.first))
      @webhook.respond_with { |_request| Result.for_status(503) }
      failed = server.deliver_event(delivery)

      assert_predicate failed, :retryable?
      assert_equal "http_5xx", server.event_manager.store.find(id).last_error

      @webhook.respond_with { |request| @webhook.accept(request) }
      delivered = server.deliver_event(delivery)

      assert_predicate delivered, :delivered?
      assert_equal 2, @webhook.deliveries.size
      assert_equal [delivery.webhook_id], @webhook.deliveries.map { |request| request.headers["webhook-id"] }.uniq
      assert_equal "evt_1", @webhook.deliveries.last.json["eventId"]
      assert_nil server.event_manager.store.find(id).last_error
    end

    test "deliver_event sends nothing once the subscription is gone" do
      queue = []
      server = build_server(event_deliverer: ->(delivery, _attempt) { queue << delivery })
      server.handle(request("events/subscribe", subscribe_params), auth_info: @alice)
      server.publish_event("incident.created", { severity: "P1" })
      server.handle(request("events/unsubscribe", { name: "incident.created", arguments: { severity: "P1" }, delivery: { url: CALLBACK_URL } }), auth_info: @alice)
      result = server.deliver_event(queue.first)

      assert_equal :skipped, result.outcome
      refute_predicate result, :retryable?
      assert_empty @webhook.deliveries
    end

    # Termination

    test "terminate_event_subscription removes the subscription and POSTs a signed terminated envelope" do
      id = subscribe.dig(:result, :id)
      removed = @server.terminate_event_subscription(id, data: { reason: "Access revoked" })
      envelope = @webhook.requests.last

      assert_equal id, removed.id
      assert_nil @server.event_manager.store.find(id)
      assert_equal(
        { "type" => "terminated", "error" => { "code" => -32024, "message" => "Forbidden", "data" => { "reason" => "Access revoked" } } },
        envelope.json,
      )
      assert_match(/\Amsg_terminated_[0-9a-f]{32}\z/, envelope.headers["webhook-id"])
      assert_equal id, envelope.headers["X-MCP-Subscription-Id"]
      assert verified?(envelope, SECRET)
      assert_empty @server.publish_event("incident.created", { severity: "P1" })
    end

    test "terminate_event_subscription carries the code of the reason" do
      id = subscribe.dig(:result, :id)
      @server.terminate_event_subscription(id, code: ErrorCodes::NOT_FOUND, message: "NotFound", data: { kind: "event" })

      assert_equal({ "code" => -32023, "message" => "NotFound", "data" => { "kind" => "event" } }, @webhook.requests.last.json["error"])
    end

    test "terminate_event_subscription removes the subscription even when the endpoint does not answer, and is nil for an unknown id" do
      id = subscribe.dig(:result, :id)
      @webhook.respond_with { |_request| Result.failed("timeout") }

      assert_equal id, @server.terminate_event_subscription(id).id
      assert_nil @server.event_manager.store.find(id)
      assert_nil @server.terminate_event_subscription(id)
    end

    test "the terminated envelope is tried again under the same webhook-id while the endpoint asks for it" do
      id = subscribe.dig(:result, :id)
      @webhook.requests.clear
      answers = [Result.for_status(503), Result.for_status(425), Result.for_status(200)]
      @webhook.respond_with { |_request| answers.shift }

      @server.terminate_event_subscription(id)

      assert_equal 3, @webhook.requests.size
      assert_equal 1, @webhook.requests.map { |request| request.headers["webhook-id"] }.uniq.size
      assert_equal 1, @webhook.requests.map(&:body).uniq.size
      assert_equal [1, 1], @sleeps
    end

    test "the terminated envelope is given up after its attempts, and a final answer is not tried again" do
      first = subscribe.dig(:result, :id)
      second = subscribe(arguments: { severity: "P2" }).dig(:result, :id)
      @webhook.requests.clear
      @webhook.respond_with { |_request| Result.for_status(500) }
      @server.terminate_event_subscription(first)

      assert_equal Server::EventManager::TERMINATION_ATTEMPTS, @webhook.requests.size

      @webhook.requests.clear
      @webhook.respond_with { |_request| Result.for_status(410) }
      @server.terminate_event_subscription(second)

      assert_equal 1, @webhook.requests.size
    end

    # The default deliverer

    test "publish_event does not wait for the endpoints by default, and the deliveries are made in the background" do
      server = Server.new(name: "events_test", events: [@deploy], event_webhook_client: @webhook)
      deliverer = server.event_manager.deliverer
      server.handle(request("events/subscribe", subscribe_params(name: "deploy.finished", arguments: {})), auth_info: @alice)
      release = Queue.new
      @webhook.respond_with do |_request|
        release.pop
        Result.for_status(200)
      end

      deliveries = server.publish_event("deploy.finished", { sha: "abc" })

      assert_kind_of Events::BackgroundDeliverer, deliverer
      assert_equal 1, deliveries.size
      assert_equal "hooks.example.com", deliveries.first.host
      assert_match(/\A[0-9a-f]{16}\z/, deliveries.first.owner)
      refute_includes deliveries.first.owner, "alice"
      assert_equal 1, deliverer.pending
      release << true
      assert deliverer.wait_until_idle(5)
      assert_equal 1, @webhook.deliveries.size
    ensure
      deliverer&.shutdown
    end

    private

    def build_server(events: [@incident, @deploy], **options)
      deliverer = Events::InlineDeliverer.new(sleeper: ->(seconds) { @sleeps << seconds })
      server = Server.new(name: "events_test", events: events, event_webhook_client: @webhook, event_deliverer: deliverer, **options)
      server.event_manager.stubs(:sleep).with { |seconds| @sleeps << seconds }
      server
    end

    def reporting_to(reported)
      configuration = Configuration.new
      configuration.exception_reporter = ->(exception, _context) { reported << exception }
      configuration
    end

    def token(subject)
      Server::OAuth::AccessToken.new(token: "token-#{subject}", subject: subject, client_id: "app", issuer: "https://as.example.com")
    end

    def request(method, params = {})
      { jsonrpc: "2.0", id: 1, method: method, params: params.merge(_meta: MODERN_META) }
    end

    def subscribe_params(name: "incident.created", arguments: { severity: "P1" }, url: CALLBACK_URL, secret: SECRET, **rest)
      { name: name, arguments: arguments, delivery: { mode: "webhook", url: url, secret: secret } }.merge(rest)
    end

    def subscribe(auth_info: @alice, **params)
      @server.handle(request("events/subscribe", subscribe_params(**params)), auth_info: auth_info)
    end

    def verified?(request, secret, now: @now)
      Events::Signature.verify(
        secret,
        webhook_id: request.headers["webhook-id"],
        timestamp: request.headers["webhook-timestamp"],
        body: request.body,
        signature_header: request.headers["webhook-signature"],
        now: now,
      )
    end

    def assert_callback_error(reason, response)
      assert_equal(-32027, response.dig(:error, :code))
      assert_equal "Callback endpoint verification failed", response.dig(:error, :message)
      assert_equal({ reason: reason }, response.dig(:error, :data))
    end
  end
end
