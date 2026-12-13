# frozen_string_literal: true

require "test_helper"
require "rack"
require "rack/lint"
require "rack/mock"

module MCP
  class ServerCard
    class RackAppTest < ActiveSupport::TestCase
      setup do
        @card = ServerCard.new(
          name: "com.example/weather",
          version: "1.0.0",
          description: "Weather forecasts.",
          remotes: [ServerCard.streamable_http_remote(url: "https://example.com/mcp")],
        )
        @app = RackApp.new(@card)
      end

      test "GET serves the card under its media type with the CORS and caching headers of the extension" do
        status, headers, body = call("GET")

        assert_equal(200, status)
        assert_equal("application/mcp-server-card+json", headers["content-type"])
        assert_equal("public, max-age=3600", headers["cache-control"])
        assert_equal("*", headers["access-control-allow-origin"])
        assert_equal("GET", headers["access-control-allow-methods"])
        assert_equal("Content-Type, If-None-Match", headers["access-control-allow-headers"])
        assert_equal("ETag", headers["access-control-expose-headers"])
        assert_match(/\A"[0-9a-f]{32}"\z/, headers["etag"])
        assert_equal(JSON.parse(@card.to_json), JSON.parse(body.join))
      end

      test "responses satisfy the Rack specification" do
        app = Rack::Lint.new(@app)

        ["GET", "HEAD", "OPTIONS", "POST"].each do |method|
          response = Rack::MockRequest.new(app).request(method, "/server-card")

          refute_nil(response.status)
        end

        response = Rack::MockRequest.new(app).get("/server-card", "HTTP_IF_NONE_MATCH" => etag)

        assert_equal(304, response.status)
      end

      test "the ETag is stable for the same card and changes with it" do
        assert_equal(etag, RackApp.new(@card).call(env_for("GET"))[1]["etag"])

        other = ServerCard.new(name: "com.example/weather", version: "1.0.1", description: "Weather forecasts.")

        refute_equal(etag, RackApp.new(other).call(env_for("GET"))[1]["etag"])
      end

      test "a matching If-None-Match is answered with 304 and no body, keeping the validators and CORS headers" do
        [etag, "W/#{etag}", "\"other\", #{etag}", "*"].each do |if_none_match|
          status, headers, body = call("GET", "HTTP_IF_NONE_MATCH" => if_none_match)

          assert_equal(304, status, if_none_match)
          assert_equal(etag, headers["etag"])
          assert_equal("public, max-age=3600", headers["cache-control"])
          assert_equal("*", headers["access-control-allow-origin"])
          assert_equal("ETag", headers["access-control-expose-headers"])
          refute(headers.key?("content-type"))
          assert_empty(body)
        end
      end

      test "a stale If-None-Match gets the full card" do
        status, _headers, body = call("GET", "HTTP_IF_NONE_MATCH" => "\"stale\"")

        assert_equal(200, status)
        refute_empty(body.join)
      end

      test "HEAD returns the GET headers without a body" do
        status, headers, body = call("HEAD")

        assert_equal(200, status)
        assert_equal("application/mcp-server-card+json", headers["content-type"])
        assert_equal(etag, headers["etag"])
        assert_empty(body)
      end

      test "OPTIONS answers the CORS preflight a cross-origin conditional GET needs" do
        status, headers, body = call("OPTIONS")

        assert_equal(204, status)
        assert_equal("*", headers["access-control-allow-origin"])
        assert_equal("GET", headers["access-control-allow-methods"])
        assert_equal("Content-Type, If-None-Match", headers["access-control-allow-headers"])
        assert_empty(body)
      end

      test "other methods are not allowed" do
        ["POST", "PUT", "DELETE", "PATCH"].each do |method|
          status, headers, body = call(method)

          assert_equal(405, status)
          assert_equal("GET, HEAD, OPTIONS", headers["allow"])
          assert_equal("method_not_allowed", JSON.parse(body.join)["error"])
        end
      end

      test "each response gets its own headers Hash" do
        first = call("GET")[1]
        first["x-extra"] = "1"

        refute(call("GET")[1].key?("x-extra"))
      end

      test "max_age tunes Cache-Control" do
        headers = RackApp.new(@card, max_age: 60).call(env_for("GET"))[1]

        assert_equal("public, max-age=60", headers["cache-control"])
        assert_raises(ArgumentError) { RackApp.new(@card, max_age: -1) }
        assert_raises(ArgumentError) { RackApp.new(@card, max_age: "60") }
      end

      test "only an MCP::ServerCard is served" do
        error = assert_raises(ArgumentError) { RackApp.new(@card.to_h) }

        assert_includes(error.message, "MCP::ServerCard")
      end

      test "works as a Rack endpoint behind a router, at <streamable-http-url>/server-card" do
        card_app = @app
        builder = Rack::Builder.new do
          map("/mcp/server-card") { run(card_app) }
          map("/mcp") { run(->(_env) { [200, { "content-type" => "text/plain" }, ["mcp endpoint"]] }) }
        end

        card_response = Rack::MockRequest.new(builder).get("/mcp/server-card")
        endpoint_response = Rack::MockRequest.new(builder).get("/mcp")

        assert_equal(200, card_response.status)
        assert_equal("com.example/weather", JSON.parse(card_response.body)["name"])
        assert_equal("mcp endpoint", endpoint_response.body)
      end

      private

      def etag
        @app.call(env_for("GET"))[1]["etag"]
      end

      def call(method, headers = {})
        @app.call(env_for(method, headers))
      end

      def env_for(method, headers = {})
        Rack::MockRequest.env_for("https://example.com/mcp/server-card", { method: method }.merge(headers))
      end
    end
  end
end
