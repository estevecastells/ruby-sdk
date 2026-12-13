# frozen_string_literal: true

require "test_helper"
require "events_test_helper"

module MCP
  # Integration tests for the SEP-3415 Events extension over `Server#handle`.
  class ServerEventsExtensionTest < ActiveSupport::TestCase
    MODERN_META = {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientInfo": { name: "test_client", version: "1.0" },
      "io.modelcontextprotocol/clientCapabilities": { extensions: { Events::EXTENSION_ID => {} } },
    }.freeze
    CALLBACK_URL = "https://hooks.example.com/mcp/client123"
    SECRET = "whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw"

    setup do
      @now = Time.utc(2026, 2, 19, 15, 30, 0)
      Time.stubs(:now).returns(@now)
      @incident = Events::EventType.new(
        name: "incident.created",
        title: "Incident created",
        description: "Fires when an incident is created",
        input_schema: { properties: { severity: { type: "string", enum: ["P1", "P2"] } }, additionalProperties: false },
        payload_schema: { properties: { incidentId: { type: "string" } } },
      )
      @deploy = Events::EventType.new(name: "deploy.finished", description: "Fires when a deploy finishes")
      @webhook = EventsTestHelper::RecordingWebhookClient.new
      @server = build_server
      @alice = token(subject: "alice")
      @bob = token(subject: "bob")
    end

    # Capability negotiation

    test "a server with events declares the extension in server/discover" do
      capabilities = @server.handle(request("server/discover")).dig(:result, :capabilities)

      assert_equal({ Events::EXTENSION_ID => {} }, capabilities[:extensions])
    end

    test "the extension is not declared in initialize, which negotiates a lifecycle it is not defined for" do
      server = build_server(capabilities: { tools: {}, extensions: { "com.example/other" => {} } })

      refute initialize_capabilities(@server).key?(:extensions)
      assert_equal({ "com.example/other" => {} }, initialize_capabilities(server)[:extensions])
    end

    test "event_legacy_lifecycle declares the extension in initialize" do
      server = build_server(event_legacy_lifecycle: true)

      assert_equal({ Events::EXTENSION_ID => {} }, initialize_capabilities(server)[:extensions])
    end

    test "the declaration is kept alongside other extensions and capabilities assigned later" do
      server = build_server(capabilities: { tools: {}, extensions: { "com.example/other" => { a: 1 } } })

      assert_equal({ "com.example/other" => { a: 1 }, Events::EXTENSION_ID => {} }, server.capabilities[:extensions])

      server.capabilities = { prompts: {} }

      assert_equal({ prompts: {}, extensions: { Events::EXTENSION_ID => {} } }, server.capabilities)
    end

    test "a server without events declares nothing and answers events methods with Method not found" do
      server = Server.new(name: "plain")

      refute server.capabilities.key?(:extensions)
      assert_nil server.event_manager
      ["events/list", "events/subscribe", "events/unsubscribe"].each do |method|
        assert_equal(-32601, server.handle(request(method, subscribe_params), auth_info: @alice).dig(:error, :code))
      end
    end

    test "the poll and push methods are not served" do
      ["events/poll", "events/stream"].each do |method|
        assert_equal(-32601, @server.handle(request(method, { name: "incident.created" }), auth_info: @alice).dig(:error, :code))
      end
    end

    test "an empty catalog still serves the extension" do
      server = build_server(events: [])

      assert_equal({ Events::EXTENSION_ID => {} }, server.capabilities[:extensions])
      assert_empty server.handle(request("events/list")).dig(:result, :events)
    end

    test "the tuning options are refused without events" do
      assert_raises(ArgumentError) { Server.new(name: "plain", event_store: Events::SubscriptionStore.new) }
      assert_raises(ArgumentError) { Server.new(name: "plain", event_principal: ->(_context) { "p" }) }
      assert_raises(ArgumentError) { Server.new(name: "plain", event_callback_url_validator: ->(_uri, principal:) { principal }) }
      assert_raises(ArgumentError) { Server.new(name: "plain", event_deliverer: Events::InlineDeliverer.new) }
      assert_raises(ArgumentError) { Server.new(name: "plain", event_webhook_client: @webhook) }
    end

    test "events must be event types with unique names" do
      assert_raises(ArgumentError) { build_server(events: [{ name: "x" }]) }
      assert_raises(ArgumentError) { build_server(events: "incident.created") }
      assert_raises(ArgumentError) { build_server(events: [@incident, @incident]) }
    end

    test "the lifetime options are checked at construction" do
      assert_raises(ArgumentError) { build_server(event_ttl_ms: 0) }
      assert_raises(ArgumentError) { build_server(event_ttl_ms: 59_999) }
      assert_raises(ArgumentError) { build_server(event_ttl_ms: 7_200_000, event_max_ttl_ms: 3_600_000) }
      assert_raises(ArgumentError) { build_server(event_max_ttl_ms: 1000) }
      assert_raises(ArgumentError) { build_server(max_event_subscriptions: 0) }
      assert_raises(ArgumentError) { build_server(event_principal: "alice") }
      assert_raises(ArgumentError) { build_server(event_deliverer: :inline) }
      assert_raises(ArgumentError) { Server.new(name: "events_test", events: [], event_webhook_client: Object.new) }
    end

    # events/list

    test "events/list returns the descriptors of the event types" do
      result = @server.handle(request("events/list"))[:result]

      assert_equal "complete", result[:resultType]
      assert_equal [@incident.to_h, @deploy.to_h], result[:events]
      assert_equal ["webhook"], result.dig(:events, 0, :delivery)
      refute result.key?(:nextCursor)
      refute result.key?(:ttlMs)
    end

    test "events/list needs no principal" do
      result = @server.handle(request("events/list"))[:result]

      assert_equal ["incident.created", "deploy.finished"], result[:events].map { |event| event[:name] }
    end

    test "the methods answer Method not found on a lifecycle older than 2026-07-28" do
      [["events/list", {}], ["events/subscribe", subscribe_params], ["events/unsubscribe", unsubscribe_params]].each do |method, params|
        response = @server.handle({ jsonrpc: "2.0", id: 1, method: method, params: params }, auth_info: @alice)

        assert_equal(-32601, response.dig(:error, :code), method)
        assert_includes response.dig(:error, :data).to_s + response.dig(:error, :message).to_s, "Method not found"
      end
      assert_equal 0, @server.event_manager.store.size
    end

    test "event_legacy_lifecycle serves the methods on the 2025-11-25 lifecycle too" do
      server = build_server(event_legacy_lifecycle: true)

      listed = server.handle({ jsonrpc: "2.0", id: 1, method: "events/list" })[:result]
      subscribed = server.handle({ jsonrpc: "2.0", id: 1, method: "events/subscribe", params: subscribe_params }, auth_info: @alice)[:result]

      assert_equal ["incident.created", "deploy.finished"], listed[:events].map { |event| event[:name] }
      refute listed.key?(:resultType)
      assert_match(/\Asub_/, subscribed[:id])
      refute subscribed.key?(:resultType)
    end

    test "events/list paginates with the server's page size" do
      server = build_server(page_size: 1)
      first = server.handle(request("events/list"))[:result]
      second = server.handle(request("events/list", { cursor: first[:nextCursor] }))[:result]

      assert_equal ["incident.created"], first[:events].map { |event| event[:name] }
      assert_equal ["deploy.finished"], second[:events].map { |event| event[:name] }
      refute second.key?(:nextCursor)
      assert_equal(-32602, server.handle(request("events/list", { cursor: "nope" })).dig(:error, :code))
    end

    # events/subscribe

    test "events/subscribe creates a subscription and grants the default lifetime" do
      result = subscribe[:result]

      assert_equal(
        {
          id: Events.subscription_id(
            principal: Events.principal_for(@alice),
            url: CALLBACK_URL,
            name: "incident.created",
            arguments: { "severity" => "P1" },
          ),
          refreshBefore: "2026-02-19T16:30:00Z",
          cursor: nil,
          truncated: false,
          resultType: "complete",
        },
        result,
      )

      subscription = @server.event_manager.store.find(result[:id])

      assert_equal "incident.created", subscription.name
      assert_equal({ "severity" => "P1" }, subscription.arguments)
      assert_equal CALLBACK_URL, subscription.url
      assert_equal SECRET, subscription.secret
      assert_equal @now + 3600, subscription.expires_at
      assert_equal @now, subscription.created_at
    end

    test "arguments may be omitted and delivery.mode defaults to webhook" do
      params = { name: "deploy.finished", delivery: { url: CALLBACK_URL, secret: SECRET } }
      result = @server.handle(request("events/subscribe", params), auth_info: @alice)[:result]

      assert_equal({}, @server.event_manager.store.find(result[:id]).arguments)
    end

    test "subscribing again with the same key refreshes the lifetime and reports the delivery status" do
      first = subscribe[:result]
      @now += 1800
      Time.stubs(:now).returns(@now)
      second = subscribe[:result]

      assert_equal first[:id], second[:id]
      assert_equal "2026-02-19T17:00:00Z", second[:refreshBefore]
      assert_equal({ active: true, lastDeliveryAt: nil, lastError: nil }, second[:deliveryStatus])
      refute first.key?(:deliveryStatus)
      assert_equal 1, @server.event_manager.store.size
      assert_equal @now - 1800, @server.event_manager.store.find(first[:id]).created_at
    end

    test "the same arguments in another key order are the same subscription" do
      event_type = Events::EventType.new(name: "x", description: "x")
      server = build_server(events: [event_type])
      first = server.handle(request("events/subscribe", subscribe_params(name: "x", arguments: { a: 1, b: { c: 2, d: 3 } })), auth_info: @alice)
      second = server.handle(request("events/subscribe", subscribe_params(name: "x", arguments: { b: { d: 3, c: 2 }, a: 1 })), auth_info: @alice)

      assert_equal first.dig(:result, :id), second.dig(:result, :id)
      assert_equal 1, server.event_manager.store.size
    end

    test "a different url, name or arguments is a different subscription" do
      ids = [
        subscribe_params,
        subscribe_params(url: "https://hooks.example.com/mcp/other"),
        subscribe_params(arguments: { severity: "P2" }),
        subscribe_params(arguments: {}),
        subscribe_params(name: "deploy.finished", arguments: {}),
      ].map { |params| @server.handle(request("events/subscribe", params), auth_info: @alice).dig(:result, :id) }

      assert_equal 5, ids.compact.uniq.size
      assert_equal 5, @server.event_manager.store.size
    end

    test "a refresh that carries another secret rotates it and keeps the old one for the grace period" do
      id = subscribe.dig(:result, :id)
      rotated = "whsec_#{["b" * 32].pack("m0")}"
      subscribe(secret: rotated)
      subscription = @server.event_manager.store.find(id)

      assert_equal rotated, subscription.secret
      assert_equal SECRET, subscription.previous_secret
      assert_equal @now + 300, subscription.previous_secret_expires_at
      assert_equal [rotated, SECRET], subscription.signing_secrets(@now + 299)
      assert_equal [rotated], subscription.signing_secrets(@now + 300)
    end

    test "a refresh with the same secret leaves the previous one as it was" do
      id = subscribe.dig(:result, :id)
      subscribe

      assert_nil @server.event_manager.store.find(id).previous_secret
    end

    test "an expired subscription is created afresh by the next subscribe" do
      first = subscribe[:result]
      @now += 3600
      Time.stubs(:now).returns(@now)

      assert_nil @server.event_manager.store.find(first[:id])

      second = subscribe[:result]

      assert_equal first[:id], second[:id]
      refute second.key?(:deliveryStatus)
      assert_equal @now, @server.event_manager.store.find(first[:id]).created_at
    end

    # Subscription lifetime

    test "a suggested ttlMs within the bounds is granted" do
      assert_equal "2026-02-19T15:40:00Z", subscribe(ttlMs: 600_000).dig(:result, :refreshBefore)
    end

    test "a ttlMs below the floor is raised to it and one above the cap is lowered to it" do
      assert_equal "2026-02-19T15:31:00Z", subscribe(ttlMs: 1).dig(:result, :refreshBefore)
      assert_equal "2026-02-20T15:30:00Z", subscribe(ttlMs: 30 * 86_400_000).dig(:result, :refreshBefore)
    end

    test "a null ttlMs asks for no expiry and is answered with the longest finite grant" do
      assert_equal "2026-02-20T15:30:00Z", subscribe(ttlMs: nil).dig(:result, :refreshBefore)
    end

    test "the default and the longest lifetime are the server's options" do
      server = build_server(event_ttl_ms: 300_000, event_max_ttl_ms: 900_000)

      assert_equal "2026-02-19T15:35:00Z", server.handle(request("events/subscribe", subscribe_params), auth_info: @alice).dig(:result, :refreshBefore)
      assert_equal "2026-02-19T15:45:00Z", server.handle(request("events/subscribe", subscribe_params(ttlMs: nil)), auth_info: @alice).dig(:result, :refreshBefore)
    end

    test "a ttlMs that is not a number is invalid" do
      assert_error(-32602, subscribe(ttlMs: "3600000"), message: "ttlMs must be a number of milliseconds")
    end

    # Validation

    test "an unknown event is NotFound with kind event" do
      assert_error(-32023, subscribe(name: "nope"), message: "Unknown event: nope", data: { kind: "event" })
    end

    test "a missing name is invalid" do
      assert_error(-32602, subscribe(name: nil), message: "name is required")
      assert_error(-32602, subscribe(name: 42), message: "name is required")
    end

    test "arguments that do not match the input schema are invalid" do
      assert_error(-32602, subscribe(arguments: { severity: "P9" }))
      assert_error(-32602, subscribe(arguments: { other: true }))
      assert_error(-32602, subscribe(arguments: ["P1"]), message: "arguments must be an object")
      assert_equal 0, @server.event_manager.store.size
    end

    test "a delivery mode other than webhook is Unsupported" do
      response = @server.handle(request("events/subscribe", subscribe_params.merge(delivery: { mode: "push", url: CALLBACK_URL, secret: SECRET })), auth_info: @alice)

      assert_error(-32026, response, data: { feature: "deliveryMode", value: "push" })
    end

    test "a missing delivery is invalid" do
      assert_error(-32602, @server.handle(request("events/subscribe", { name: "incident.created" }), auth_info: @alice), message: "delivery is required")
    end

    test "a callback URL that is not https is invalid" do
      [
        "http://hooks.example.com/mcp",
        "ftp://hooks.example.com/mcp",
        "hooks.example.com/mcp",
        "https:///mcp",
        "https://exa mple.com/mcp",
        "javascript:alert(1)",
      ].each do |url|
        assert_error(-32602, subscribe(url: url), message: "delivery.url must be an https URL")
      end
    end

    test "a callback URL that is missing, too long or carries credentials is invalid" do
      assert_error(-32602, subscribe(url: nil), message: "delivery.url is required")
      assert_error(-32602, subscribe(url: ""), message: "delivery.url is required")
      assert_error(-32602, subscribe(url: "https://hooks.example.com/#{"a" * 2048}"), message: "delivery.url must be at most 2048 characters")
      assert_error(-32602, subscribe(url: "https://user:pass@hooks.example.com/mcp"), message: "delivery.url must not carry credentials")
    end

    test "a secret that is not a Standard Webhooks secret is invalid" do
      [nil, "", "secret", "whsec_", "whsec_c2hvcnQ=", "whsec_#{["a" * 65].pack("m0")}", SECRET.delete_prefix("whsec_")].each do |secret|
        assert_error(-32602, subscribe(secret: secret), message: "delivery.secret must be whsec_ followed by the base64 of 24 to 64 bytes")
      end
    end

    test "params that are not an object are invalid" do
      server = build_server(event_legacy_lifecycle: true)

      assert_equal(-32602, server.handle({ jsonrpc: "2.0", id: 1, method: "events/subscribe", params: ["x"] }, auth_info: @alice).dig(:error, :code))
      assert_equal(-32602, server.handle({ jsonrpc: "2.0", id: 1, method: "events/unsubscribe" }, auth_info: @alice).dig(:error, :code))
    end

    test "a non-null cursor is accepted and answered with a null one, since nothing is replayed" do
      result = subscribe(cursor: "cursor_123", maxAgeMs: 300_000)[:result]

      assert_nil result[:cursor]
      refute result[:truncated]
    end

    # Principal scoping

    test "a request without a token is Forbidden" do
      assert_error(-32024, @server.handle(request("events/subscribe", subscribe_params)))
      assert_error(-32024, @server.handle(request("events/unsubscribe", unsubscribe_params)))
      assert_equal 0, @server.event_manager.store.size
    end

    test "a token that names no subject and no client is Forbidden" do
      anonymous = Server::OAuth::AccessToken.new(token: "t", issuer: "https://as.example.com")

      assert_error(-32024, @server.handle(request("events/subscribe", subscribe_params), auth_info: anonymous))
    end

    test "two principals subscribing with the same url, name and arguments hold distinct subscriptions" do
      alice = subscribe(auth_info: @alice).dig(:result, :id)
      bob = subscribe(auth_info: @bob).dig(:result, :id)

      refute_equal alice, bob
      assert_equal 2, @server.event_manager.store.size
      assert_equal Events.principal_for(@alice), @server.event_manager.store.find(alice).principal
      assert_equal Events.principal_for(@bob), @server.event_manager.store.find(bob).principal
    end

    test "a principal can neither rotate the secret of another's subscription nor remove it" do
      alice = subscribe(auth_info: @alice).dig(:result, :id)
      rotated = "whsec_#{["b" * 32].pack("m0")}"
      bob = subscribe(auth_info: @bob, secret: rotated).dig(:result, :id)

      assert_equal SECRET, @server.event_manager.store.find(alice).secret

      # Bob's unsubscribe with the same url, name and arguments removes his own subscription, and a second one finds nothing.
      assert_equal({ resultType: "complete" }, @server.handle(request("events/unsubscribe", unsubscribe_params), auth_info: @bob)[:result])
      assert_error(-32023, @server.handle(request("events/unsubscribe", unsubscribe_params), auth_info: @bob), data: { kind: "subscription" })
      assert_nil @server.event_manager.store.find(bob)
      assert_equal SECRET, @server.event_manager.store.find(alice).secret
    end

    test "the same subject under another client or issuer is another principal" do
      ids = [
        @alice,
        token(subject: "alice", client_id: "other_app"),
        token(subject: "alice", issuer: "https://other.example.com"),
      ].map { |auth_info| subscribe(auth_info: auth_info).dig(:result, :id) }

      assert_equal 3, ids.uniq.size
    end

    test "event_principal names the principal on a server that verifies no token" do
      contexts = []
      server = build_server(
        server_context: { api_key_id: "key_1" },
        event_principal: ->(server_context) {
          contexts << server_context
          server_context[:api_key_id]
        },
      )
      result = server.handle(request("events/subscribe", subscribe_params))[:result]

      assert_equal Events.subscription_id(principal: "key_1", url: CALLBACK_URL, name: "incident.created", arguments: { "severity" => "P1" }), result[:id]
      assert_kind_of ServerContext, contexts.first
      assert_equal "key_1", server.event_manager.store.find(result[:id]).principal
    end

    test "event_principal answering nil or an empty value is Forbidden" do
      [nil, ""].each do |principal|
        server = build_server(event_principal: ->(_server_context) { principal })

        assert_error(-32024, server.handle(request("events/subscribe", subscribe_params), auth_info: @alice))
      end
    end

    # Authorization and callback URL hooks

    test "authorize refuses a subscription with Forbidden" do
      seen = nil
      event_type = Events::EventType.new(
        name: "incident.created",
        description: "x",
        authorize: ->(arguments, principal:, server_context:) {
          seen = [arguments, principal, server_context.auth_info]
          server_context.auth_info.scope?("incidents:read")
        },
      )
      server = build_server(events: [event_type])

      assert_error(-32024, server.handle(request("events/subscribe", subscribe_params), auth_info: @alice), message: "Not permitted to subscribe to incident.created with these arguments")
      assert_equal [{ "severity" => "P1" }, Events.principal_for(@alice), @alice], seen
      assert_equal 0, server.event_manager.store.size

      permitted = token(subject: "alice", scopes: ["incidents:read"])

      assert_match(/\Asub_/, server.handle(request("events/subscribe", subscribe_params), auth_info: permitted).dig(:result, :id))
    end

    test "authorize may raise the refusal itself" do
      event_type = Events::EventType.new(
        name: "incident.created",
        description: "x",
        authorize: ->(_arguments, principal:, server_context:) {
          raise Events::Error.new("Plan does not include incidents", code: ErrorCodes::FORBIDDEN, data: { principal: principal, modern: server_context.modern? })
        },
      )
      server = build_server(events: [event_type])
      response = server.handle(request("events/subscribe", subscribe_params), auth_info: @alice)

      assert_error(-32024, response, message: "Plan does not include incidents", data: { principal: Events.principal_for(@alice), modern: true })
    end

    test "authorize is not asked for arguments the schema refuses" do
      event_type = Events::EventType.new(
        name: "incident.created",
        description: "x",
        input_schema: { properties: { severity: { type: "string" } } },
        authorize: ->(_arguments, principal:, server_context:) { flunk("asked with #{principal} #{server_context}") },
      )
      server = build_server(events: [event_type])

      assert_error(-32602, server.handle(request("events/subscribe", subscribe_params(arguments: { severity: 1 })), auth_info: @alice))
    end

    test "event_callback_url_validator decides which callback URLs are accepted" do
      seen = []
      server = build_server(
        event_callback_url_validator: ->(uri, principal:) {
          seen << [uri, principal]
          uri.host.end_with?(".example.com")
        },
      )

      assert_match(/\Asub_/, server.handle(request("events/subscribe", subscribe_params), auth_info: @alice).dig(:result, :id))
      assert_equal [[URI.parse(CALLBACK_URL), Events.principal_for(@alice)]], seen
      assert_error(
        -32602,
        server.handle(request("events/subscribe", subscribe_params(url: "https://169.254.169.254/latest")), auth_info: @alice),
        message: "delivery.url is not an allowed callback URL",
      )
      assert_equal 1, server.event_manager.store.size
    end

    # Limits

    test "a principal over its bound of subscriptions is ResourceExhausted, and a refresh is not" do
      server = build_server(max_event_subscriptions: 2, events: [Events::EventType.new(name: "x", description: "x")])
      subscribe_to = ->(n, auth_info) { server.handle(request("events/subscribe", subscribe_params(name: "x", arguments: { n: n })), auth_info: auth_info) }

      assert subscribe_to.call(1, @alice)[:result]
      assert subscribe_to.call(2, @alice)[:result]
      assert_error(-32025, subscribe_to.call(3, @alice), message: "Too many event subscriptions", data: { limit: "subscriptions", max: 2 })
      assert subscribe_to.call(1, @alice)[:result]
      assert subscribe_to.call(3, @bob)[:result]
      assert_equal 3, server.event_manager.store.size
    end

    test "an expired subscription frees its place" do
      server = build_server(max_event_subscriptions: 1)
      server.handle(request("events/subscribe", subscribe_params), auth_info: @alice)
      @now += 3601
      Time.stubs(:now).returns(@now)

      assert server.handle(request("events/subscribe", subscribe_params(arguments: { severity: "P2" })), auth_info: @alice)[:result]
    end

    test "max_event_subscriptions nil sets no bound" do
      server = build_server(max_event_subscriptions: nil, max_event_subscriptions_per_host: nil, events: [Events::EventType.new(name: "x", description: "x")])
      150.times { |n| server.handle(request("events/subscribe", subscribe_params(name: "x", arguments: { n: n })), auth_info: @alice) }

      assert_equal 150, server.event_manager.store.size
    end

    # events/unsubscribe

    test "events/unsubscribe removes the subscription and answers an empty result" do
      id = subscribe.dig(:result, :id)
      response = @server.handle(request("events/unsubscribe", unsubscribe_params), auth_info: @alice)

      assert_equal({ resultType: "complete" }, response[:result])
      assert_nil @server.event_manager.store.find(id)
    end

    test "events/unsubscribe for a subscription that does not exist is NotFound with kind subscription" do
      response = @server.handle(request("events/unsubscribe", unsubscribe_params), auth_info: @alice)

      assert_error(-32023, response, message: "Subscription not found", data: { kind: "subscription" })
    end

    test "events/unsubscribe resolves by the key, so other arguments or another url name another subscription" do
      subscribe

      assert_error(-32023, @server.handle(request("events/unsubscribe", unsubscribe_params(arguments: { severity: "P2" })), auth_info: @alice))
      assert_error(-32023, @server.handle(request("events/unsubscribe", unsubscribe_params(url: "https://hooks.example.com/other")), auth_info: @alice))
      assert_equal 1, @server.event_manager.store.size
    end

    test "events/unsubscribe needs a name and a delivery url" do
      assert_error(-32602, @server.handle(request("events/unsubscribe", { delivery: { url: CALLBACK_URL } }), auth_info: @alice), message: "name is required")
      assert_error(-32602, @server.handle(request("events/unsubscribe", { name: "incident.created" }), auth_info: @alice), message: "delivery.url is required")
    end

    test "events/unsubscribe still works for an event type the server no longer offers" do
      store = Events::SubscriptionStore.new
      build_server(event_store: store).handle(request("events/subscribe", subscribe_params), auth_info: @alice)
      server = build_server(event_store: store, events: [@deploy])

      assert_equal({ resultType: "complete" }, server.handle(request("events/unsubscribe", unsubscribe_params), auth_info: @alice)[:result])
      assert_equal 0, store.size
    end

    # Store and reporting

    test "event_store replaces the in-memory store" do
      store = Events::SubscriptionStore.new
      server = build_server(event_store: store)
      id = server.handle(request("events/subscribe", subscribe_params), auth_info: @alice).dig(:result, :id)

      assert_same store, server.event_manager.store
      assert_equal id, store.find(id).id
    end

    test "a refusal is answered without being reported as an exception" do
      reported = []
      configuration = Configuration.new
      configuration.exception_reporter = ->(exception, _context) { reported << exception }
      server = build_server(configuration: configuration)

      assert_error(-32023, server.handle(request("events/subscribe", subscribe_params(name: "nope")), auth_info: @alice))
      assert_error(-32024, server.handle(request("events/subscribe", subscribe_params)))
      assert_empty reported
    end

    test "an exception of a hook is reported and answered as an internal error" do
      reported = []
      configuration = Configuration.new
      configuration.exception_reporter = ->(exception, _context) { reported << exception }
      server = build_server(configuration: configuration, event_callback_url_validator: ->(_uri, principal:) { raise "boom #{principal}" })
      response = server.handle(request("events/subscribe", subscribe_params), auth_info: @alice)

      assert_equal(-32603, response.dig(:error, :code))
      refute_includes response.to_s, "boom"
      assert_equal 1, reported.size
    end

    test "the signing secret is filtered from what the exception reporter is given" do
      reported = []
      configuration = Configuration.new
      configuration.exception_reporter = ->(exception, context) { reported << [exception, context] }
      failing = Events::EventType.new(name: "failing", description: "x", authorize: ->(_arguments, **) { raise "acl backend down" })
      server = build_server(configuration: configuration, events: [failing])

      response = server.handle(request("events/subscribe", subscribe_params(name: "failing", arguments: {})), auth_info: @alice)

      assert_equal(-32603, response.dig(:error, :code))
      assert_equal 1, reported.size
      exception, context = reported.first
      assert_equal "acl backend down", exception.message
      assert_equal({ mode: "webhook", url: CALLBACK_URL, secret: "[FILTERED]" }, context.dig(:request, :params, :delivery))
      assert_equal "failing", context.dig(:request, :params, :name)
      refute_includes reported.inspect, SECRET
    end

    test "a request that is not events/subscribe is reported as it came" do
      reported = []
      configuration = Configuration.new
      configuration.exception_reporter = ->(_exception, context) { reported << context }
      server = build_server(configuration: configuration, event_principal: ->(_server_context) { raise "boom" })
      params = unsubscribe_params.merge(delivery: { url: CALLBACK_URL, secret: "kept" })

      server.handle(request("events/unsubscribe", params), auth_info: @alice)

      assert_equal "kept", reported.first.dig(:request, :params, :delivery, :secret)
    end

    test "a principal over its bound of subscriptions to one callback host is ResourceExhausted, and a refresh is not" do
      server = build_server(max_event_subscriptions_per_host: 2, events: [Events::EventType.new(name: "x", description: "x")])
      subscribe_to = ->(url, n) { server.handle(request("events/subscribe", subscribe_params(name: "x", arguments: { n: n }, url: url)), auth_info: @alice) }

      2.times { |n| assert subscribe_to.call("https://HOOKS.example.com/a#{n}", n)[:result] }

      assert_error(-32025, subscribe_to.call("https://hooks.example.com/other", 2), data: { limit: "subscriptionsPerHost", max: 2 })
      assert subscribe_to.call("https://HOOKS.example.com/a0", 0)[:result]
      assert subscribe_to.call("https://elsewhere.example.com/a", 2)[:result]
      assert server.handle(request("events/subscribe", subscribe_params(name: "x", arguments: { n: 0 }, url: "https://hooks.example.com/b")), auth_info: @bob)[:result]
    end

    test "max_event_subscriptions_per_host nil sets no bound, and anything but a positive Integer is refused" do
      server = build_server(max_event_subscriptions_per_host: nil, events: [Events::EventType.new(name: "x", description: "x")])

      12.times { |n| assert server.handle(request("events/subscribe", subscribe_params(name: "x", arguments: { n: n })), auth_info: @alice)[:result] }
      assert_raises(ArgumentError) { build_server(max_event_subscriptions_per_host: 0) }
    end

    private

    def build_server(events: [@incident, @deploy], **options)
      Server.new(name: "events_test", events: events, event_webhook_client: @webhook, **options)
    end

    def token(subject:, client_id: "app", issuer: "https://as.example.com", scopes: [])
      Server::OAuth::AccessToken.new(token: "token-#{subject}", subject: subject, client_id: client_id, issuer: issuer, scopes: scopes)
    end

    def initialize_capabilities(server)
      server.handle({
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: { protocolVersion: "2025-11-25", capabilities: {}, clientInfo: { name: "c", version: "1" } },
      }).dig(:result, :capabilities)
    end

    def request(method, params = {})
      { jsonrpc: "2.0", id: 1, method: method, params: params.merge(_meta: MODERN_META) }
    end

    def subscribe_params(name: "incident.created", arguments: { severity: "P1" }, url: CALLBACK_URL, secret: SECRET, **rest)
      { name: name, arguments: arguments, delivery: { mode: "webhook", url: url, secret: secret } }.merge(rest)
    end

    def unsubscribe_params(name: "incident.created", arguments: { severity: "P1" }, url: CALLBACK_URL)
      { name: name, arguments: arguments, delivery: { url: url } }
    end

    def subscribe(auth_info: @alice, **params)
      @server.handle(request("events/subscribe", subscribe_params(**params)), auth_info: auth_info)
    end

    def assert_error(code, response, message: nil, data: nil)
      assert_nil response[:result]
      assert_equal code, response.dig(:error, :code)
      assert_equal message, response.dig(:error, :message) if message
      assert_equal data, response.dig(:error, :data) if data
    end
  end
end
