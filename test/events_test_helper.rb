# frozen_string_literal: true

require "json"

module MCP
  module EventsTestHelper
    # Stands in for `MCP::Events::WebhookClient`: records every POST and answers it without a network.
    # By default it behaves like a receiver that wants the deliveries: it echoes a verification challenge and
    # answers 200 to everything else. `respond_with` replaces the answer.
    class RecordingWebhookClient
      Request = Struct.new(:url, :headers, :body, keyword_init: true) do
        def json
          JSON.parse(body)
        end

        def verification?
          json["type"] == "verification"
        end
      end

      attr_reader :requests

      def initialize
        @requests = []
        @responder = nil
      end

      def respond_with(&block)
        @responder = block
        self
      end

      def post(url:, headers:, body:)
        request = Request.new(url: url, headers: headers, body: body)
        @requests << request
        @responder ? @responder.call(request) : accept(request)
      end

      def accept(request)
        body = request.verification? ? JSON.generate(challenge: request.json["challenge"]) : ""
        Events::WebhookClient::Result.for_status(200, body: body)
      end

      def verifications
        requests.select(&:verification?)
      end

      def deliveries
        requests.reject { |request| request.json.key?("type") }
      end
    end
  end
end
