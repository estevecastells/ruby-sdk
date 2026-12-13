# frozen_string_literal: true

require "test_helper"

module MCP
  class EventsTest < ActiveSupport::TestCase
    test "capability declares the extension under extensions with empty settings" do
      assert_equal({ extensions: { "io.modelcontextprotocol/events" => {} } }, Events.capability)
    end

    test "declared_in? reads either key spelling" do
      assert Events.declared_in?(extensions: { Events::EXTENSION_ID => {} })
      assert Events.declared_in?("extensions" => { Events::EXTENSION_ID.to_sym => {} })
      refute Events.declared_in?(extensions: { "io.modelcontextprotocol/tasks" => {} })
      refute Events.declared_in?(extensions: [])
      refute Events.declared_in?(nil)
    end

    test "principal_for names the token's issuer, subject and client" do
      token = Server::OAuth::AccessToken.new(token: "t", issuer: "https://as.example", subject: "alice", client_id: "app")

      assert_equal '["https://as.example","alice","app"]', Events.principal_for(token)
    end

    test "principal_for tells apart tokens that differ in any member" do
      base = { token: "t", issuer: "https://as.example", subject: "alice", client_id: "app" }
      principals = [
        base,
        base.merge(issuer: "https://other.example"),
        base.merge(subject: "bob"),
        base.merge(client_id: "other"),
        base.merge(client_id: nil),
      ].map { |attributes| Events.principal_for(Server::OAuth::AccessToken.new(**attributes)) }

      assert_equal principals.size, principals.uniq.size
    end

    test "principal_for is nil without a token, or with one that names no subject and no client" do
      assert_nil Events.principal_for(nil)
      assert_nil Events.principal_for(Server::OAuth::AccessToken.new(token: "t", issuer: "https://as.example"))
      assert_nil Events.principal_for(Server::OAuth::AccessToken.new(token: "t", subject: "", client_id: ""))
    end

    test "subscription_id is stable for the key whatever the order or the spelling of the argument keys" do
      first = Events.subscription_id(principal: "p", url: "https://hooks.example/a", name: "x", arguments: { "a" => 1, "b" => { "c" => [1, 2] } })
      second = Events.subscription_id(principal: "p", url: "https://hooks.example/a", name: "x", arguments: { b: { c: [1, 2] }, a: 1 })

      assert_equal first, second
      assert_match(/\Asub_[0-9a-f]{32}\z/, first)
    end

    test "subscription_id differs when any member of the key differs" do
      key = { principal: "p", url: "https://hooks.example/a", name: "x", arguments: { "a" => 1 } }
      ids = [
        key,
        key.merge(principal: "q"),
        key.merge(url: "https://hooks.example/b"),
        key.merge(name: "y"),
        key.merge(arguments: { "a" => 2 }),
        key.merge(arguments: { "a" => "1" }),
        key.merge(arguments: {}),
      ].map { |members| Events.subscription_id(**members) }

      assert_equal ids.size, ids.uniq.size
    end

    test "subscription_id cannot be collided by moving a separator between members" do
      first = Events.subscription_id(principal: "a", url: "b\",\"c", name: "d", arguments: {})
      second = Events.subscription_id(principal: "a\",\"b", url: "c", name: "d", arguments: {})

      refute_equal first, second
    end

    test "Error carries the code and the data of the refusal" do
      error = Events::Error.new("Unknown event: x", code: ErrorCodes::NOT_FOUND, data: { kind: "event" })

      assert_equal "Unknown event: x", error.message
      assert_equal(-32023, error.code)
      assert_equal({ kind: "event" }, error.data)
    end

    test "the extension's error codes are the five SEP-3415 allocates" do
      assert_equal(
        [-32023, -32024, -32025, -32026, -32027],
        [
          ErrorCodes::NOT_FOUND,
          ErrorCodes::FORBIDDEN,
          ErrorCodes::RESOURCE_EXHAUSTED,
          ErrorCodes::UNSUPPORTED,
          ErrorCodes::CALLBACK_ENDPOINT_ERROR,
        ],
      )
    end
  end
end
