# frozen_string_literal: true

require_relative "../tool"

module MCP
  module Events
    # An event type a server offers, as `events/list` returns it (SEP-3415).
    #
    #   MCP::Events::EventType.new(
    #     name: "incident.created",
    #     description: "Fires when an incident is created",
    #     input_schema: { properties: { severity: { type: "string", enum: ["P1", "P2"] } } },
    #     payload_schema: { properties: { incidentId: { type: "string" }, severity: { type: "string" } } },
    #     authorize: ->(arguments, principal:, server_context:) { server_context[:user].can_see_incidents? },
    #   )
    #
    # `input_schema` describes the subscription arguments and `payload_schema` the `data` of a delivered event;
    # both default to an unconstrained object. A subscription outlives the listing it was made from, so evolve
    # both additively for as long as the name is served, and publish a breaking change under a new name.
    #
    # `authorize` is the subscribe-time permission check the extension requires: it receives the validated arguments,
    # the caller's principal and the `MCP::ServerContext` of the request, and a falsy answer refuses the subscription
    # with `Forbidden`. It may raise an `MCP::Events::Error` to choose the refusal itself.
    #
    # `match` and `transform` shape the fan-out of a published event, since only the author knows what the arguments
    # mean. Both receive the published `data` and the `MCP::Events::Subscription`: `match` says whether
    # the subscription gets the event (its arguments filter it, or its principal may no longer see it), and
    # `transform` returns the `data` to deliver to it. Without them every subscription gets the event as published.
    class EventType
      attr_reader :name, :title, :description, :input_schema, :payload_schema, :meta, :authorize, :match, :transform

      def initialize(name:, description:, title: nil, input_schema: nil, payload_schema: nil, meta: nil, authorize: nil, match: nil, transform: nil)
        raise ArgumentError, "An event type needs a name." unless name.is_a?(String) && !name.empty?
        raise ArgumentError, "Event type #{name} needs a description." unless description.is_a?(String)
        { authorize: authorize, match: match, transform: transform }.each do |option, callable|
          raise ArgumentError, "#{option} must respond to call." unless callable.nil? || callable.respond_to?(:call)
        end

        @name = name.dup.freeze
        @title = title
        @description = description
        @input_schema = input_schema.is_a?(Tool::InputSchema) ? input_schema : Tool::InputSchema.new(input_schema || {})
        @payload_schema = payload_schema.is_a?(Tool::OutputSchema) ? payload_schema : Tool::OutputSchema.new(payload_schema || {})
        @meta = meta
        @authorize = authorize
        @match = match
        @transform = transform
      end

      # The delivery modes the event type supports. Webhook is the one this SDK serves.
      def delivery
        [DELIVERY_WEBHOOK]
      end

      # Raises `MCP::Tool::InputSchema::ValidationError` when the arguments do not match `input_schema`.
      def validate_arguments(arguments)
        input_schema.validate_arguments(arguments)
      end

      def authorized?(arguments, principal:, server_context:)
        return true if authorize.nil?

        !!authorize.call(arguments, principal: principal, server_context: server_context)
      end

      def match?(data, subscription)
        match.nil? || !!match.call(data, subscription)
      end

      def data_for(data, subscription)
        transform.nil? ? data : transform.call(data, subscription)
      end

      def to_h
        {
          name: name,
          title: title,
          description: description,
          delivery: delivery,
          inputSchema: input_schema.to_h,
          payloadSchema: payload_schema.to_h,
          _meta: meta,
        }.compact
      end
    end
  end
end
