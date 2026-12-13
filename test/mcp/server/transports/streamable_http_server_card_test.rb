# frozen_string_literal: true

require "test_helper"
require "rack"
require "rack/mock"

module MCP
  class Server
    module Transports
      class StreamableHTTPServerCardTest < ActiveSupport::TestCase
        include InitializeParamsTestHelper

        class StubVerifier
          attr_reader :calls

          def initialize
            @calls = []
          end

          def verify(token)
            @calls << token
            nil
          end
        end

        setup do
          @server = Server.new(name: "com.example/weather", version: "1.0.0", description: "Weather forecasts.")
          @card = ServerCard.from_server(@server, url: "https://mcp.example.com/mcp")
          @transports = []
        end

        teardown do
          @transports.each(&:close)
        end

        test "serves the card at <streamable-http-url>/server-card when mounted at the endpoint path" do
          app = mounted(transport(server_card: @card))

          response = Rack::MockRequest.new(app).get("/mcp/server-card", "HTTP_HOST" => "localhost")

          assert_equal(200, response.status)
          assert_equal("application/mcp-server-card+json", response.headers["content-type"])
          assert_equal("*", response.headers["access-control-allow-origin"])
          assert_equal(JSON.parse(@card.to_json), JSON.parse(response.body))
        end

        test "keeps serving MCP at the endpoint itself" do
          app = mounted(transport(server_card: @card))

          response = Rack::MockRequest.new(app).post(
            "/mcp",
            "HTTP_HOST" => "localhost",
            "HTTP_ACCEPT" => "application/json, text/event-stream",
            "CONTENT_TYPE" => "application/json",
            input: { jsonrpc: "2.0", id: "1", method: "initialize", params: initialize_params }.to_json,
          )

          assert_equal(200, response.status)
          assert(response.headers["mcp-session-id"])
        end

        test "answers HEAD, OPTIONS and conditional GETs at the card path, and refuses other methods" do
          card_transport = transport(server_card: @card)

          etag = card_transport.handle_request(card_request("GET"))[1]["etag"]

          assert_equal(304, card_transport.handle_request(card_request("GET", "HTTP_IF_NONE_MATCH" => etag))[0])
          assert_equal(200, card_transport.handle_request(card_request("HEAD"))[0])
          assert_equal(204, card_transport.handle_request(card_request("OPTIONS"))[0])

          status, headers, = card_transport.handle_request(card_request("POST"))

          assert_equal(405, status)
          assert_equal("GET, HEAD, OPTIONS", headers["allow"])
        end

        test "the card is public: bearer enforcement does not apply to it" do
          verifier = StubVerifier.new
          card_transport = transport(server_card: @card, token_verifier: verifier)

          status, = card_transport.handle_request(card_request("GET"))

          assert_equal(200, status)
          assert_empty(verifier.calls)

          status, = card_transport.handle_request(
            Rack::Request.new(
              Rack::MockRequest.env_for(
                "/",
                :method => "POST",
                "HTTP_ACCEPT" => "application/json, text/event-stream",
                :input => { jsonrpc: "2.0", id: "1", method: "ping" }.to_json,
              ),
            ),
          )

          assert_equal(401, status)
        end

        test "browser clients on any origin can read the card, while the MCP endpoint keeps checking Origin" do
          card_transport = transport(server_card: @card)

          status, headers, = card_transport.handle_request(card_request("GET", "HTTP_ORIGIN" => "https://app.example.org"))

          assert_equal(200, status)
          assert_equal("*", headers["access-control-allow-origin"])

          status, = card_transport.handle_request(
            Rack::Request.new(
              Rack::MockRequest.env_for(
                "/",
                :method => "POST",
                "HTTP_HOST" => "localhost",
                "HTTP_ORIGIN" => "https://app.example.org",
                "HTTP_ACCEPT" => "application/json, text/event-stream",
                :input => { jsonrpc: "2.0", id: "1", method: "initialize", params: initialize_params }.to_json,
              ),
            ),
          )

          assert_equal(403, status)
        end

        test "the Host check still applies to the card" do
          card_transport = transport(server_card: @card)

          assert_equal(403, card_transport.handle_request(card_request("GET", "HTTP_HOST" => "rebound.example.net"))[0])

          widened = transport(server_card: @card, allowed_hosts: ["mcp.example.com"])

          assert_equal(200, widened.handle_request(card_request("GET", "HTTP_HOST" => "mcp.example.com"))[0])

          unprotected = transport(server_card: @card, dns_rebinding_protection: false)

          assert_equal(200, unprotected.handle_request(card_request("GET", "HTTP_HOST" => "rebound.example.net"))[0])
        end

        test "only the exact card path is the card" do
          card_transport = transport(server_card: @card)

          ["/server-card/", "/server-card/extra", "/other/server-card"].each do |path|
            status, headers, = card_transport.handle_request(card_request("GET", path: path))

            refute_equal(200, status, path)
            refute_equal("application/mcp-server-card+json", headers["content-type"], path)
          end
        end

        test "without a card the path is not intercepted" do
          status, headers, = transport.handle_request(card_request("GET"))

          refute_equal(200, status)
          refute_equal("application/mcp-server-card+json", headers["content-type"])
        end

        test "server_card must be an MCP::ServerCard" do
          error = assert_raises(ArgumentError) { transport(server_card: @card.to_h) }

          assert_includes(error.message, "MCP::ServerCard")
        end

        private

        def transport(**options)
          StreamableHTTPTransport.new(@server, listen_keepalive_interval: nil, **options).tap { |t| @transports << t }
        end

        def mounted(card_transport)
          Rack::Builder.new do
            map("/mcp") { run(card_transport) }
          end
        end

        def card_request(method, headers = {})
          path = headers.delete(:path) || "/server-card"

          Rack::Request.new(Rack::MockRequest.env_for(path, { :method => method, "HTTP_HOST" => "localhost" }.merge(headers)))
        end
      end
    end
  end
end
