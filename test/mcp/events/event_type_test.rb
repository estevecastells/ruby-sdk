# frozen_string_literal: true

require "test_helper"

module MCP
  module Events
    class EventTypeTest < ActiveSupport::TestCase
      test "to_h is the events/list descriptor" do
        event_type = EventType.new(
          name: "incident.created",
          title: "Incident created",
          description: "Fires when an incident is created",
          input_schema: { properties: { severity: { type: "string" } } },
          payload_schema: { properties: { incidentId: { type: "string" } }, required: ["incidentId"] },
          meta: { "example.com/team" => "sre" },
        )

        assert_equal(
          {
            name: "incident.created",
            title: "Incident created",
            description: "Fires when an incident is created",
            delivery: ["webhook"],
            inputSchema: {
              "$schema": "https://json-schema.org/draft/2020-12/schema",
              properties: { severity: { type: "string" } },
              type: "object",
            },
            payloadSchema: {
              "$schema": "https://json-schema.org/draft/2020-12/schema",
              properties: { incidentId: { type: "string" } },
              required: ["incidentId"],
              type: "object",
            },
            _meta: { "example.com/team" => "sre" },
          },
          event_type.to_h,
        )
      end

      test "the schemas default to an unconstrained object and the optional members are left out" do
        descriptor = EventType.new(name: "tick", description: "Fires every minute").to_h

        assert_equal [:name, :description, :delivery, :inputSchema, :payloadSchema], descriptor.keys
        assert_equal "object", descriptor.dig(:inputSchema, :type)
        assert_equal "object", descriptor.dig(:payloadSchema, :type)
      end

      test "a name and a description are required" do
        assert_raises(ArgumentError) { EventType.new(name: "", description: "x") }
        assert_raises(ArgumentError) { EventType.new(name: :tick, description: "x") }
        assert_raises(ArgumentError) { EventType.new(name: "tick", description: nil) }
      end

      test "an invalid schema is refused at construction" do
        assert_raises(ArgumentError) { EventType.new(name: "tick", description: "x", input_schema: { type: "nope" }) }
        assert_raises(ArgumentError) { EventType.new(name: "tick", description: "x", payload_schema: { "$ref": "https://example.com/s.json" }) }
      end

      test "validate_arguments raises for arguments the input schema refuses" do
        event_type = EventType.new(
          name: "incident.created",
          description: "x",
          input_schema: { properties: { severity: { type: "string", enum: ["P1", "P2"] } }, required: ["severity"], additionalProperties: false },
        )

        assert_nil event_type.validate_arguments({ "severity" => "P1" })
        assert_raises(Tool::InputSchema::ValidationError) { event_type.validate_arguments({ "severity" => "P9" }) }
        assert_raises(Tool::InputSchema::ValidationError) { event_type.validate_arguments({}) }
        assert_raises(Tool::InputSchema::ValidationError) { event_type.validate_arguments({ "severity" => "P1", "other" => 1 }) }
      end

      test "authorized? is true without an authorize callable" do
        assert EventType.new(name: "tick", description: "x").authorized?({}, principal: "p", server_context: nil)
      end

      test "authorized? asks the callable with the arguments, the principal and the server context" do
        seen = nil
        event_type = EventType.new(
          name: "tick",
          description: "x",
          authorize: ->(arguments, principal:, server_context:) {
            seen = [arguments, principal, server_context]
            arguments["team"] == "sre"
          },
        )

        assert event_type.authorized?({ "team" => "sre" }, principal: "p", server_context: :context)
        assert_equal [{ "team" => "sre" }, "p", :context], seen
        refute event_type.authorized?({ "team" => "web" }, principal: "p", server_context: :context)
      end

      test "authorize, match and transform must be callable" do
        [:authorize, :match, :transform].each do |option|
          assert_raises(ArgumentError) { EventType.new(name: "tick", description: "x", option => true) }
        end
      end

      test "match? is true and data_for is the published data without the callables" do
        event_type = EventType.new(name: "tick", description: "x")

        assert event_type.match?({ n: 1 }, :subscription)
        assert_equal({ n: 1 }, event_type.data_for({ n: 1 }, :subscription))
      end

      test "match? asks the callable with the data and the subscription" do
        seen = []
        event_type = EventType.new(
          name: "tick",
          description: "x",
          match: ->(data, subscription) {
            seen << [data, subscription]
            data[:severity] == "P1" ? :yes : nil
          },
        )

        assert_same true, event_type.match?({ severity: "P1" }, :subscription)
        assert_same false, event_type.match?({ severity: "P2" }, :subscription)
        assert_equal [[{ severity: "P1" }, :subscription], [{ severity: "P2" }, :subscription]], seen
      end

      test "data_for is what transform returns for the data and the subscription" do
        event_type = EventType.new(
          name: "tick",
          description: "x",
          transform: ->(data, subscription) { data.merge(for: subscription) },
        )

        assert_equal({ n: 1, for: :subscription }, event_type.data_for({ n: 1 }, :subscription))
      end
    end
  end
end
