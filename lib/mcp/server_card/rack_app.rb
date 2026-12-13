# frozen_string_literal: true

require "digest"
require "json"

module MCP
  class ServerCard
    # A Rack application that serves a Server Card with what the extension's discovery rules ask of a hosted card:
    # the `application/mcp-server-card+json` media type, open CORS (the card is public, read-only metadata that
    # browser-based clients fetch cross-origin before connecting), `Cache-Control`, and a strong `ETag` that
    # a matching `If-None-Match` revalidates with `304 Not Modified`. HEAD gets the headers of a GET, and OPTIONS
    # answers the preflight a cross-origin conditional GET needs, since `If-None-Match` is not a CORS-safelisted header.
    #
    # `StreamableHTTPTransport.new(server, server_card:)` serves the card through this app. Use the app directly where
    # the transport is not mounted at its endpoint, such as the Rails controller pattern, routing
    # `<streamable-http-url>/server-card` to it:
    #
    #   # config/routes.rb
    #   match "/mcp/server-card", to: MCP::ServerCard::RackApp.new(card), via: [:get, :head, :options]
    #
    #   # config.ru
    #   map("/mcp/server-card") { run(MCP::ServerCard::RackApp.new(card)) }
    #
    # The card is public: mount the app outside any authentication. The extension asks hosts to rate limit discovery
    # endpoints, which belongs to the application's middleware (such as `rack-attack`).
    class RackApp
      DEFAULT_MAX_AGE = 3600

      ALLOWED_METHODS = "GET, HEAD, OPTIONS"
      # The values the extension's discovery rules give for a hosted Server Card.
      CORS_HEADERS = {
        "access-control-allow-origin" => "*",
        "access-control-allow-methods" => "GET",
        "access-control-allow-headers" => "Content-Type, If-None-Match",
        "access-control-expose-headers" => "ETag",
      }.freeze
      private_constant :ALLOWED_METHODS, :CORS_HEADERS

      # @param server_card [MCP::ServerCard] the card to serve, serialized once
      # @param max_age [Integer] seconds a client or cache may reuse the card without revalidating it
      def initialize(server_card, max_age: DEFAULT_MAX_AGE)
        unless server_card.is_a?(ServerCard)
          raise ArgumentError, "server_card must be an MCP::ServerCard (got #{server_card.class}), so that what is served is a validated card."
        end
        raise ArgumentError, "max_age must be a non-negative Integer (got #{max_age.inspect})." unless max_age.is_a?(Integer) && max_age >= 0

        @body = JSON.generate(server_card.to_h).freeze
        @etag = %("#{Digest::SHA256.hexdigest(@body)[0, 32]}")
        @cache_control = "public, max-age=#{max_age}"
      end

      def call(env)
        case env["REQUEST_METHOD"]
        when "GET", "HEAD"
          return not_modified_response if not_modified?(env["HTTP_IF_NONE_MATCH"])

          card_response(head: env["REQUEST_METHOD"] == "HEAD")
        when "OPTIONS"
          [204, CORS_HEADERS.dup, []]
        else
          method_not_allowed_response
        end
      end

      private

      def card_response(head:)
        headers = validator_headers.merge("content-type" => MEDIA_TYPE)

        [200, headers, head ? [] : [@body]]
      end

      def not_modified_response
        [304, validator_headers, []]
      end

      def validator_headers
        CORS_HEADERS.merge("cache-control" => @cache_control, "etag" => @etag)
      end

      # `If-None-Match` uses the weak comparison (RFC 9110, Section 13.1.2): a `W/` prefix does not stop a match,
      # and `*` matches the one representation there is.
      def not_modified?(if_none_match)
        return false if if_none_match.nil?

        if_none_match.split(",").any? do |candidate|
          tag = candidate.strip
          tag == "*" || tag.delete_prefix("W/") == @etag
        end
      end

      def method_not_allowed_response
        headers = { "content-type" => "application/json", "allow" => ALLOWED_METHODS }

        [405, headers, [{ error: "method_not_allowed" }.to_json]]
      end
    end
  end
end
