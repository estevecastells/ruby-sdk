# frozen_string_literal: true

require "test_helper"

module MCP
  class ServerCardTest < ActiveSupport::TestCase
    # `examples/ServerCard/valid/templated-remote.json` of the extension repository
    # (https://github.com/modelcontextprotocol/ext-server-card, at 28db12c).
    TEMPLATED_REMOTE_EXAMPLE = <<~JSON
      {
        "$schema": "https://static.modelcontextprotocol.io/schemas/v1/server-card.schema.json",
        "name": "example-org/with-remote",
        "version": "2.1.0",
        "description": "Server Card with a templated remote endpoint and headers.",
        "title": "Example Remote Server",
        "websiteUrl": "https://example.com",
        "remotes": [
          {
            "type": "streamable-http",
            "url": "https://{tenant}.example.com/mcp",
            "headers": [
              {
                "name": "Authorization",
                "description": "Bearer token for the remote endpoint.",
                "isRequired": true,
                "isSecret": true,
                "value": "Bearer {token}",
                "variables": {
                  "token": {
                    "description": "API token issued by Example Inc.",
                    "isRequired": true,
                    "isSecret": true
                  }
                }
              }
            ],
            "variables": {
              "tenant": {
                "description": "Tenant subdomain.",
                "isRequired": true,
                "default": "default"
              }
            },
            "supportedProtocolVersions": ["2025-06-18", "2025-11-25"]
          }
        ]
      }
    JSON

    def minimal_card(**overrides)
      ServerCard.new(name: "com.example/weather", version: "1.0.0", description: "Weather forecasts.", **overrides)
    end

    def bearer_header(**overrides)
      {
        name: "Authorization",
        isRequired: true,
        isSecret: true,
        value: "Bearer {token}",
        variables: { token: { isRequired: true, isSecret: true } },
      }.merge(overrides)
    end

    def assert_card_error(fragment, &block)
      error = assert_raises(ArgumentError, &block)
      assert_includes(error.message, fragment)
    end

    test "a minimal card carries the fixed schema URL and the three other required members" do
      assert_equal(
        {
          "$schema" => "https://static.modelcontextprotocol.io/schemas/v1/server-card.schema.json",
          "name" => "com.example/weather",
          "version" => "1.0.0",
          "description" => "Weather forecasts.",
        },
        JSON.parse(minimal_card.to_json),
      )
      assert_equal(ServerCard::SCHEMA_URL, minimal_card.to_h[:"$schema"])
    end

    test "the extension's templated remote example builds to the same document" do
      example = JSON.parse(TEMPLATED_REMOTE_EXAMPLE, symbolize_names: true)

      card = ServerCard.new(
        name: example[:name],
        version: example[:version],
        description: example[:description],
        title: example[:title],
        website_url: example[:websiteUrl],
        remotes: example[:remotes],
      )

      assert_equal(JSON.parse(TEMPLATED_REMOTE_EXAMPLE), JSON.parse(card.to_json))
    end

    test "every optional member is serialized under its wire name" do
      card = minimal_card(
        title: "Weather",
        website_url: "https://example.com/weather",
        icons: [{ src: "https://example.com/icon.png", mimeType: "image/png", sizes: ["48x48"] }],
        repository: { url: "https://github.com/example/weather", source: "github", subfolder: "server", id: "42" },
        remotes: [{ type: "streamable-http", url: "https://example.com/mcp" }],
        meta: { "com.example/region": "eu" },
      )

      document = JSON.parse(card.to_json)

      assert_equal("Weather", document["title"])
      assert_equal("https://example.com/weather", document["websiteUrl"])
      assert_equal([{ "src" => "https://example.com/icon.png", "mimeType" => "image/png", "sizes" => ["48x48"] }], document["icons"])
      assert_equal({ "url" => "https://github.com/example/weather", "source" => "github", "subfolder" => "server", "id" => "42" }, document["repository"])
      assert_equal([{ "type" => "streamable-http", "url" => "https://example.com/mcp" }], document["remotes"])
      assert_equal({ "com.example/region" => "eu" }, document["_meta"])
    end

    test "string keys are accepted and members outside the schema are kept, since its objects are open" do
      card = minimal_card(
        remotes: [{ "type" => "streamable-http", "url" => "https://example.com/mcp", "x-region" => "eu" }],
      )

      assert_equal([{ type: "streamable-http", url: "https://example.com/mcp", "x-region": "eu" }], card.remotes)
    end

    test "the card is immutable, including the Hashes it was given" do
      remotes = [{ type: "streamable-http", url: "https://example.com/mcp" }]
      card = minimal_card(remotes: remotes)

      remotes.first[:url] = "https://attacker.example/mcp"

      assert_equal("https://example.com/mcp", card.remotes.first[:url])
      assert_predicate(card.to_h, :frozen?)
      assert_predicate(card.remotes.first, :frozen?)
    end

    test "empty icons are left out of the document" do
      refute(minimal_card(icons: []).to_h.key?(:icons))
    end

    test "name must be reverse-DNS with exactly one slash" do
      ["no-slash-in-name", "com.example/weather/extra", "com example/weather", "com.example/", "/weather", "my_server"].each do |name|
        assert_card_error("reverse-DNS") { minimal_card(name: name) }
      end
    end

    test "name must be 3 to 200 characters" do
      assert_card_error("3 to 200") { minimal_card(name: "a/") }
      assert_card_error("3 to 200") { minimal_card(name: "#{"a" * 195}/abcde") }

      assert_equal("a/b", minimal_card(name: "a/b").name)
      assert_equal(200, minimal_card(name: "#{"a" * 195}/abcd").name.length)
    end

    test "description must be 1 to 100 characters" do
      assert_card_error("description") { minimal_card(description: nil) }
      assert_card_error("description") { minimal_card(description: "") }
      assert_card_error("1 to 100") { minimal_card(description: "a" * 101) }

      assert_equal(100, minimal_card(description: "é" * 100).description.length)
    end

    test "title is optional, but 1 to 100 characters when given" do
      assert_card_error("title") { minimal_card(title: "") }
      assert_card_error("title") { minimal_card(title: "a" * 101) }
      assert_card_error("title") { minimal_card(title: 42) }
    end

    test "version must be an exact version of at most 255 characters" do
      assert_card_error("version") { minimal_card(version: nil) }
      assert_card_error("version") { minimal_card(version: "") }
      assert_card_error("255") { minimal_card(version: "1.#{"0" * 254}") }

      ["^1.2.3", "~1.2.3", ">=1.2.3", "<2", "1.x", "1.*", "1.2.X", "1 || 2", "1.0.0 - 2.0.0"].each do |range|
        assert_card_error("range") { minimal_card(version: range) }
      end

      ["1.0.2", "2.1.0-alpha", "1.0.0+build.5", "2026.12.13", "v1", "1.0.0-x.7", "1.0~rc1"].each do |version|
        assert_equal(version, minimal_card(version: version).version)
      end
    end

    test "website_url and the repository url must be absolute URIs" do
      assert_card_error("website_url") { minimal_card(website_url: "example.com") }
      assert_card_error("repository.url") { minimal_card(repository: { url: "/example/weather", source: "github" }) }
    end

    test "repository needs a url and a source" do
      assert_card_error("repository.source") { minimal_card(repository: { url: "https://github.com/example/weather" }) }
      assert_card_error("repository.url") { minimal_card(repository: { source: "github" }) }
      assert_card_error("repository") { minimal_card(repository: "https://github.com/example/weather") }
    end

    test "icons go through MCP::Icon" do
      assert_card_error("icons[0]") { minimal_card(icons: [{ src: "" }]) }
      assert_card_error("icons[0]") { minimal_card(icons: [{ src: "https://example.com/icon.png", theme: "blue" }]) }
    end

    test "meta must be a Hash" do
      assert_card_error("meta") { minimal_card(meta: "eu") }
    end

    test "a remote needs a known type and a URL that starts with http://, https:// or a {variable}" do
      assert_card_error("remotes[0].type") { minimal_card(remotes: [{ type: "stdio", url: "https://example.com/mcp" }]) }
      assert_card_error("remotes[0].type") { minimal_card(remotes: [{ url: "https://example.com/mcp" }]) }
      assert_card_error("remotes[0].url") { minimal_card(remotes: [{ type: "streamable-http", url: "example.com/mcp" }]) }
      assert_card_error("remotes[0].url") { minimal_card(remotes: [{ type: "streamable-http", url: "https://example.com/m cp" }]) }
      assert_card_error("remotes[0].url") { minimal_card(remotes: [{ type: "streamable-http" }]) }
      assert_card_error("remotes") { minimal_card(remotes: { type: "streamable-http", url: "https://example.com/mcp" }) }

      assert_equal("sse", minimal_card(remotes: [{ type: "sse", url: "https://example.com/sse" }]).remotes.first[:type])
      assert_equal("{base_url}/mcp", minimal_card(remotes: [{ type: "streamable-http", url: "{base_url}/mcp" }]).remotes.first[:url])
    end

    test "a remote's headers, variables and protocol versions are checked against the schema" do
      remote = { type: "streamable-http", url: "https://example.com/mcp" }

      assert_card_error("headers[0].name") { minimal_card(remotes: [remote.merge(headers: [{ value: "x" }])]) }
      assert_card_error("headers") { minimal_card(remotes: [remote.merge(headers: { name: "X-Region" })]) }
      assert_card_error("isRequired") { minimal_card(remotes: [remote.merge(headers: [{ name: "X-Region", isRequired: "yes" }])]) }
      assert_card_error("format") { minimal_card(remotes: [remote.merge(variables: { region: { format: "date" } })]) }
      assert_card_error("choices") { minimal_card(remotes: [remote.merge(variables: { region: { choices: "eu" } })]) }
      assert_card_error("variables") { minimal_card(remotes: [remote.merge(variables: ["region"])]) }
      assert_card_error("supportedProtocolVersions") { minimal_card(remotes: [remote.merge(supportedProtocolVersions: "2025-11-25")]) }
    end

    test "extensionsInfo is keyed by prefixed extension identifiers and holds objects" do
      remote = { type: "streamable-http", url: "https://example.com/mcp" }
      events = { "io.modelcontextprotocol/events": { webhooks: { egressIpRanges: ["203.0.113.0/24"] } } }

      assert_equal(events, minimal_card(remotes: [remote.merge(extensionsInfo: events)]).remotes.first[:extensionsInfo])

      assert_card_error("extensionsInfo") do
        minimal_card(remotes: [remote.merge(extensionsInfo: { "io.modelcontextprotocol/tasks": true })])
      end
      assert_card_error("extensionsInfo") { minimal_card(remotes: [remote.merge(extensionsInfo: { events: {} })]) }
    end

    test "a secret input never carries a literal value, a default, or choices" do
      remote = { type: "streamable-http", url: "https://example.com/mcp" }

      assert_card_error("secret") { minimal_card(remotes: [remote.merge(headers: [bearer_header(value: "Bearer sk-live-1234")])]) }
      assert_card_error("secret") do
        minimal_card(remotes: [remote.merge(headers: [{ name: "X-Session", isSecret: true, default: "abc" }])])
      end
      assert_card_error("secret") do
        minimal_card(remotes: [remote.merge(headers: [{ name: "X-Session", isSecret: true, choices: ["abc", "def"] }])])
      end
      assert_card_error("secret") do
        minimal_card(remotes: [remote.merge(variables: { password: { isSecret: true, default: "hunter2" } })])
      end
    end

    test "a variable feeding a secret header is held to the same rule" do
      remote = { type: "streamable-http", url: "https://example.com/mcp" }
      header = bearer_header(variables: { token: { isRequired: true, default: "sk-live-1234" } })

      assert_card_error("secret") { minimal_card(remotes: [remote.merge(headers: [header])]) }
    end

    test "credential headers count as secret even when isSecret is not set" do
      remote = { type: "streamable-http", url: "https://example.com/mcp" }

      ["Authorization", "proxy-authorization", "Cookie", "X-API-Key"].each do |name|
        assert_card_error("secret") { minimal_card(remotes: [remote.merge(headers: [{ name: name, value: "literal-credential" }])]) }
      end

      header = { name: "Authorization", value: "Bearer {token}", variables: { token: { isRequired: true } } }

      assert_equal([header], minimal_card(remotes: [remote.merge(headers: [header])]).remotes.first[:headers])
    end

    test "a header name must be an HTTP header name, so padding cannot slip a credential header past the check" do
      remote = { type: "streamable-http", url: "https://example.com/mcp" }

      [" Authorization", "Authorization ", "X Region", "X-Region:", ""].each do |name|
        assert_card_error("headers[0].name") { minimal_card(remotes: [remote.merge(headers: [{ name: name, value: "Bearer sk-live-1234" }])]) }
      end
    end

    test "a URL never carries credentials in its userinfo" do
      assert_card_error("userinfo") { minimal_card(remotes: [{ type: "streamable-http", url: "https://user:pass@example.com/mcp" }]) }
      assert_card_error("userinfo") { minimal_card(remotes: [{ type: "streamable-http", url: "{scheme}://user:pass@example.com/mcp" }]) }
      assert_card_error("userinfo") { minimal_card(website_url: "https://user:pass@example.com") }

      assert_equal("{base_url}/mcp?owner=a@b", minimal_card(remotes: [{ type: "streamable-http", url: "{base_url}/mcp?owner=a@b" }]).remotes.first[:url])
    end

    test "unknown keywords are refused instead of being dropped" do
      assert_raises(ArgumentError) { minimal_card(capabilities: { tools: {} }) }
      assert_raises(ArgumentError) { minimal_card(packages: []) }
    end

    test "from_server takes the identity the server already publishes in serverInfo" do
      server = Server.new(
        name: "com.example/weather",
        version: "2.0.0",
        title: "Weather",
        description: "Weather forecasts.",
        website_url: "https://example.com/weather",
        icons: [{ src: "https://example.com/icon.png" }],
      )

      card = ServerCard.from_server(server, url: "https://example.com/mcp")

      assert_equal("com.example/weather", card.name)
      assert_equal("2.0.0", card.version)
      assert_equal("Weather", card.title)
      assert_equal("Weather forecasts.", card.description)
      assert_equal("https://example.com/weather", card.website_url)
      assert_equal(["https://example.com/icon.png"], card.icons.map(&:src))
      assert_equal(
        [{
          type: "streamable-http",
          url: "https://example.com/mcp",
          supportedProtocolVersions: Configuration::SUPPORTED_STABLE_PROTOCOL_VERSIONS,
        }],
        card.remotes,
      )
    end

    test "from_server advertises every protocol version the Streamable HTTP transport serves, in both eras" do
      card = ServerCard.from_server(Server.new(name: "com.example/weather", description: "Weather."), url: "https://example.com/mcp")

      assert_equal(
        Configuration::SUPPORTED_MODERN_PROTOCOL_VERSIONS + Configuration::SUPPORTED_HANDSHAKE_PROTOCOL_VERSIONS,
        card.remotes.first[:supportedProtocolVersions],
      )
    end

    test "from_server takes explicit overrides for a server whose own name or description does not fit a card" do
      server = Server.new(name: "weather_server", description: "a" * 300)

      error = assert_raises(ArgumentError) { ServerCard.from_server(server, url: "https://example.com/mcp") }
      assert_includes(error.message, "name:")

      card = ServerCard.from_server(server, url: "https://example.com/mcp", name: "com.example/weather", description: "Weather.")

      assert_equal("com.example/weather", card.name)
      assert_equal("Weather.", card.description)
    end

    test "from_server explains a missing description" do
      error = assert_raises(ArgumentError) do
        ServerCard.from_server(Server.new(name: "com.example/weather"), url: "https://example.com/mcp")
      end

      assert_includes(error.message, "description")
    end

    test "from_server takes remotes for full control, but not together with url" do
      remote = ServerCard.streamable_http_remote(url: "https://example.com/mcp", headers: [bearer_header])
      server = Server.new(name: "com.example/weather", description: "Weather.")

      card = ServerCard.from_server(server, remotes: [remote])

      assert_equal([bearer_header], card.remotes.first[:headers])
      assert_equal(Configuration::SUPPORTED_STABLE_PROTOCOL_VERSIONS, card.remotes.first[:supportedProtocolVersions])

      assert_card_error("url:") { ServerCard.from_server(server, url: "https://example.com/mcp", remotes: [remote]) }
    end

    test "streamable_http_remote omits what it is not given" do
      assert_equal(
        { type: "streamable-http", url: "https://example.com/mcp", supportedProtocolVersions: ["2026-07-28"] },
        ServerCard.streamable_http_remote(url: "https://example.com/mcp", supported_protocol_versions: ["2026-07-28"]),
      )
    end
  end
end
