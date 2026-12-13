# frozen_string_literal: true

require "json"
require "uri"
require_relative "configuration"
require_relative "icon"

module MCP
  # An MCP Server Card (SEP-2127): a static, public JSON document that describes a remote MCP server (its identity,
  # its HTTP endpoints, and the protocol versions they serve) so that a client can discover and configure a connection
  # before opening one. `RackApp` serves a card, and `StreamableHTTPTransport.new(server, server_card:)` serves it
  # at `<streamable-http-url>/server-card`, the location the extension reserves for it.
  #
  # Experimental: SEP-2127 charters the extension, whose wire format is maintained in the extension repository and still
  # marked experimental there, so this API may change with it. The `$schema` URL every card must carry is fixed by the
  # extension even though it does not resolve yet.
  #
  # A card describes connectivity only. It lists no tools, prompts, or resources and advertises no capabilities or extensions:
  # those depend on the client and the user, so they stay with runtime negotiation (`server/discover`). It describes remote
  # endpoints only; installable packages belong to the MCP Registry's `server.json`.
  #
  # Every member is checked when the card is built, and a card that breaks the extension's schema raises `ArgumentError`
  # instead of being served. A card is public, so it is also refused when it would publish a credential:
  # a secret input (one marked `isSecret`, a header such as `Authorization`, or a variable of either) may not carry
  # a literal `value`, a `default`, or `choices`, and no URL may carry userinfo. That check is a guard, not a guarantee:
  # it cannot tell a credential placed in a member it does not know about.
  #
  # @example A card built from the server's own identity, served by the transport
  #   server = MCP::Server.new(name: "com.example/weather", version: "1.0.0", description: "Weather forecasts.")
  #   card = MCP::ServerCard.from_server(server, url: "https://mcp.example.com/mcp")
  #   transport = MCP::Server::Transports::StreamableHTTPTransport.new(server, server_card: card)
  #   # mounted at /mcp, the card is served at https://mcp.example.com/mcp/server-card
  #
  # https://github.com/modelcontextprotocol/modelcontextprotocol/blob/main/seps/2127-mcp-server-cards.md
  # https://github.com/modelcontextprotocol/ext-server-card
  class ServerCard
    autoload :RackApp, "mcp/server_card/rack_app"

    # The extension requires this exact string in every card, versioned by its `v1` segment.
    SCHEMA_URL = "https://static.modelcontextprotocol.io/schemas/v1/server-card.schema.json"
    MEDIA_TYPE = "application/mcp-server-card+json"
    # Appended to the Streamable HTTP endpoint URL, not to the domain root: `https://host/mcp` has its card at
    # `https://host/mcp/server-card`. The extension rejects a `.well-known` location for a server's card.
    PATH = "/server-card"
    STREAMABLE_HTTP = "streamable-http"
    REMOTE_TYPES = [STREAMABLE_HTTP, "sse"].freeze
    INPUT_FORMATS = ["string", "number", "boolean", "filepath"].freeze

    NAME_PATTERN = %r{\A[a-zA-Z0-9.-]+/[a-zA-Z0-9._-]+\z}.freeze
    NAME_LENGTH = (3..200).freeze
    MAX_VERSION_LENGTH = 255
    TEXT_LENGTH = (1..100).freeze
    REMOTE_URL_PATTERN = %r{\A(?:https?://[^[:space:]]+|\{[a-zA-Z_][a-zA-Z0-9_]*\}[^[:space:]]*)\z}.freeze
    private_constant :NAME_PATTERN, :NAME_LENGTH, :MAX_VERSION_LENGTH, :TEXT_LENGTH, :REMOTE_URL_PATTERN

    # The extension rejects version ranges (`^1.2.3`, `~1.2.3`, `>=1.2.3`, `1 || 2`, `1.x`, `1.*`), as the other SDKs do.
    # An operator counts only where a range puts it, so a pre-release such as `1.0~rc1` is still an exact version.
    VERSION_RANGE_OPERATOR = /(?:\A|[[:space:]|])[\^~<>=]|\|\|/.freeze
    VERSION_WILDCARD_SEGMENT = /(?:\A|\.)[xX*](?:\.|\z)/.freeze
    VERSION_HYPHEN_RANGE = /\d[[:space:]]+-[[:space:]]+[vV]?\d/.freeze
    private_constant :VERSION_RANGE_OPERATOR, :VERSION_WILDCARD_SEGMENT, :VERSION_HYPHEN_RANGE

    # A `{variable}` reference, which a client substitutes with a value the user supplies.
    PLACEHOLDER = /\{[a-zA-Z_][a-zA-Z0-9_]*\}/.freeze
    # Headers whose value is a credential whether or not the card marks them `isSecret`.
    CREDENTIAL_HEADERS = ["authorization", "proxy-authorization", "cookie", "x-api-key", "api-key", "x-auth-token"].freeze
    # An `extensionsInfo` key follows the `_meta` key rules with a mandatory prefix, such as `io.modelcontextprotocol/events`.
    EXTENSION_KEY = %r{\A(?:[a-zA-Z](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?\.)*[a-zA-Z](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?/(?:[a-zA-Z0-9](?:[a-zA-Z0-9._-]*[a-zA-Z0-9])?)?\z}.freeze
    private_constant :PLACEHOLDER, :CREDENTIAL_HEADERS, :EXTENSION_KEY

    class << self
      # Builds a card from the identity the server already publishes in `serverInfo` (name, version, title, description,
      # website URL, and icons), so the card and the live `server/discover` answer agree, as the extension asks.
      # `url:` is the URL clients connect to, where the Streamable HTTP transport is mounted, and becomes one
      # `streamable_http_remote`; pass `remotes:` instead for full control. Any other keyword of `new` overrides
      # the server's value, for a server whose own name is not reverse-DNS or whose description is too long for a card.
      def from_server(server, url: nil, remotes: nil, **overrides)
        raise ArgumentError, "Pass url: or remotes:, not both." if url && remotes

        fields = {
          name: server.name,
          version: server.version,
          description: server.description,
          title: server.title,
          website_url: server.website_url,
          icons: server.icons,
          remotes: url ? [streamable_http_remote(url: url)] : remotes,
        }

        new(**fields.merge(overrides))
      end

      # A remote for an endpoint served by `StreamableHTTPTransport`. It advertises every protocol version the transport
      # serves by default, those of the `initialize` handshake and of the stateless lifecycle alike.
      def streamable_http_remote(url:, headers: nil, variables: nil,
        supported_protocol_versions: Configuration::SUPPORTED_STABLE_PROTOCOL_VERSIONS)
        {
          type: STREAMABLE_HTTP,
          url: url,
          headers: headers,
          variables: variables,
          supportedProtocolVersions: supported_protocol_versions,
        }.compact
      end
    end

    attr_reader :name, :version, :description, :title, :website_url, :icons, :repository, :remotes, :meta

    # Keyword names follow Ruby conventions (`website_url`, `meta`); the Hashes of `repository` and `remotes`
    # use the wire names (`supportedProtocolVersions`, `isSecret`) with Symbol or String keys.
    #
    # @param name [String] reverse-DNS namespace and server name, such as `"com.example/weather"`
    # @param version [String] the exact version of the server, not a range
    # @param description [String] 1 to 100 characters
    # @param title [String, nil] 1 to 100 characters
    # @param website_url [String, nil] absolute URI of the server's homepage or documentation
    # @param icons [Array<MCP::Icon, Hash>, nil] converted through `MCP::Icon.from_list`
    # @param repository [Hash, nil] `url` and `source`, optionally `subfolder` and `id`
    # @param remotes [Array<Hash>, nil] the HTTP endpoints of the server; see `streamable_http_remote`
    # @param meta [Hash, nil] the card's `_meta`, for namespaced vendor data
    def initialize(name:, version:, description:, title: nil, website_url: nil, icons: nil, repository: nil, remotes: nil, meta: nil)
      @name = validate_name(name)
      @version = validate_version(version)
      @description = validate_text(description, "description", required: true)
      @title = validate_text(title, "title")
      @website_url = validate_uri(website_url, "website_url")
      @icons = Icon.from_list(icons)
      @repository = validate_repository(json_copy(repository, "repository"))
      @remotes = validate_remotes(json_copy(remotes, "remotes"))
      raise ArgumentError, "meta must be a Hash (got #{meta.class})." unless meta.nil? || meta.is_a?(Hash)

      @meta = json_copy(meta, "meta")
      @document = json_copy(build_document, "card")
    end

    # The card as a frozen Hash with Symbol keys, as it goes on the wire.
    def to_h
      @document
    end

    def to_json(*args)
      @document.to_json(*args)
    end

    private

    def build_document
      {
        "$schema": SCHEMA_URL,
        name: name,
        version: version,
        description: description,
        title: title,
        websiteUrl: website_url,
        repository: repository,
        icons: icons.nil? || icons.empty? ? nil : icons.map(&:to_h),
        remotes: remotes,
        _meta: meta,
      }.compact
    end

    # A deep, frozen copy with Symbol keys, made through JSON: the card holds only what serializes to JSON, and a caller
    # changing a Hash it passed in cannot change the card afterwards.
    def json_copy(value, label)
      return if value.nil?

      JSON.parse(JSON.generate(value), symbolize_names: true, freeze: true)
    rescue JSON::GeneratorError, JSON::NestingError => e
      raise ArgumentError, "#{label} must be JSON-serializable (#{e.message})."
    end

    def validate_name(name)
      unless name.is_a?(String) && NAME_PATTERN.match?(name) && NAME_LENGTH.cover?(name.length)
        raise ArgumentError, "name must be a reverse-DNS namespace and a server name separated by exactly one slash, " \
          "3 to 200 characters, such as \"com.example/weather\" (got #{name.inspect}). " \
          "MCP::ServerCard.from_server takes the server's name; pass name: when that is not in this form."
      end

      name
    end

    def validate_version(version)
      unless version.is_a?(String) && !version.empty?
        raise ArgumentError, "version must be a non-empty String (got #{version.inspect})."
      end

      if version.length > MAX_VERSION_LENGTH
        raise ArgumentError, "version must be at most #{MAX_VERSION_LENGTH} characters (got #{version.length})."
      end

      if VERSION_RANGE_OPERATOR.match?(version) || VERSION_WILDCARD_SEGMENT.match?(version) || VERSION_HYPHEN_RANGE.match?(version)
        raise ArgumentError, "version must be an exact version, not a range (got #{version.inspect})."
      end

      version
    end

    def validate_text(value, label, required: false)
      return if value.nil? && !required

      unless value.is_a?(String) && TEXT_LENGTH.cover?(value.length)
        hint = label == "description" ? " MCP::ServerCard.from_server takes the server's description; pass description: to give the card its own." : ""
        got = value.is_a?(String) ? "#{value.length} characters" : value.inspect
        raise ArgumentError, "#{label} must be a String of 1 to 100 characters (got #{got}).#{hint}"
      end

      value
    end

    def validate_uri(value, label)
      return if value.nil?

      uri = begin
        URI.parse(value) if value.is_a?(String)
      rescue URI::InvalidURIError
        nil
      end
      raise ArgumentError, "#{label} must be an absolute URI (got #{value.inspect})." unless uri&.absolute?
      raise ArgumentError, "#{label} must not carry userinfo: a card is public (got #{value.inspect})." if uri.userinfo

      value
    end

    def validate_repository(repository)
      return if repository.nil?
      raise ArgumentError, "repository must be a Hash with url and source (got #{repository.class})." unless repository.is_a?(Hash)

      validate_uri(repository[:url], "repository.url")
      raise ArgumentError, "repository.url is required." if repository[:url].nil?

      validate_string(repository[:source], "repository.source", required: true)
      validate_string(repository[:subfolder], "repository.subfolder")
      validate_string(repository[:id], "repository.id")

      repository
    end

    def validate_remotes(remotes)
      return if remotes.nil?
      raise ArgumentError, "remotes must be an Array of Hashes (got #{remotes.class})." unless remotes.is_a?(Array)

      remotes.each_with_index { |remote, index| validate_remote(remote, "remotes[#{index}]") }
    end

    def validate_remote(remote, label)
      raise ArgumentError, "#{label} must be a Hash (got #{remote.class})." unless remote.is_a?(Hash)

      unless REMOTE_TYPES.include?(remote[:type])
        raise ArgumentError, "#{label}.type must be \"streamable-http\" or \"sse\" (got #{remote[:type].inspect})."
      end

      validate_remote_url(remote[:url], "#{label}.url")

      headers = remote[:headers]
      unless headers.nil?
        raise ArgumentError, "#{label}.headers must be an Array (got #{headers.class})." unless headers.is_a?(Array)

        headers.each_with_index { |header, index| validate_header(header, "#{label}.headers[#{index}]") }
      end

      validate_variables(remote[:variables], "#{label}.variables")

      versions = remote[:supportedProtocolVersions]
      unless versions.nil? || (versions.is_a?(Array) && versions.all?(String))
        raise ArgumentError, "#{label}.supportedProtocolVersions must be an Array of Strings (got #{versions.inspect})."
      end

      validate_extensions_info(remote[:extensionsInfo], "#{label}.extensionsInfo")
    end

    def validate_remote_url(url, label)
      unless url.is_a?(String) && REMOTE_URL_PATTERN.match?(url)
        raise ArgumentError, "#{label} must start with http://, https://, or a {variable} and hold no whitespace (got #{url.inspect})."
      end

      authority = url[%r{://([^/?#]*)}, 1]
      return unless authority&.include?("@")

      raise ArgumentError, "#{label} must not carry userinfo: a card is public, so describe credentials as a header."
    end

    def validate_header(header, label)
      raise ArgumentError, "#{label} must be a Hash (got #{header.class})." unless header.is_a?(Hash)
      unless header[:name].is_a?(String) && McpParamHeaders::RFC9110_TOKEN.match?(header[:name])
        raise ArgumentError, "#{label}.name must be an HTTP header name (got #{header[:name].inspect})."
      end

      secret = CREDENTIAL_HEADERS.include?(header[:name].downcase)
      validate_input(header, label, secret: secret)
      validate_variables(header[:variables], "#{label}.variables", secret: secret || header[:isSecret] == true)
    end

    def validate_variables(variables, label, secret: false)
      return if variables.nil?
      raise ArgumentError, "#{label} must be a Hash of inputs (got #{variables.class})." unless variables.is_a?(Hash)

      variables.each { |key, input| validate_input(input, "#{label}.#{key}", secret: secret) }
    end

    # A secret input reaches the card only as a template the user fills in: what it would publish otherwise is the secret itself.
    def validate_input(input, label, secret: false)
      raise ArgumentError, "#{label} must be a Hash (got #{input.class})." unless input.is_a?(Hash)

      [:description, :default, :placeholder, :value].each { |key| validate_string(input[key], "#{label}.#{key}") }
      [:isRequired, :isSecret].each do |key|
        next if input[key].nil? || input[key] == true || input[key] == false

        raise ArgumentError, "#{label}.#{key} must be true or false (got #{input[key].inspect})."
      end

      unless input[:format].nil? || INPUT_FORMATS.include?(input[:format])
        raise ArgumentError, "#{label}.format must be one of #{INPUT_FORMATS.join(", ")} (got #{input[:format].inspect})."
      end

      choices = input[:choices]
      unless choices.nil? || (choices.is_a?(Array) && choices.all?(String))
        raise ArgumentError, "#{label}.choices must be an Array of Strings (got #{choices.inspect})."
      end

      return unless secret || input[:isSecret] == true

      if input.key?(:default) || input.key?(:choices)
        raise ArgumentError, "#{label} is secret, so it must have no default and no choices: a card is public."
      end
      return if input[:value].nil? || PLACEHOLDER.match?(input[:value])

      raise ArgumentError, "#{label} is secret, so its value must be a template such as \"Bearer {token}\", " \
        "whose secret part is a variable the user supplies: a card is public."
    end

    def validate_extensions_info(extensions_info, label)
      return if extensions_info.nil?
      raise ArgumentError, "#{label} must be a Hash (got #{extensions_info.class})." unless extensions_info.is_a?(Hash)

      extensions_info.each do |key, value|
        unless EXTENSION_KEY.match?(key.to_s)
          raise ArgumentError, "#{label} keys must be prefixed extension identifiers such as \"io.modelcontextprotocol/events\" (got #{key.to_s.inspect})."
        end
        raise ArgumentError, "#{label}.#{key} must be a Hash (got #{value.class})." unless value.is_a?(Hash)
      end
    end

    def validate_string(value, label, required: false)
      return if value.nil? && !required
      return if value.is_a?(String) && !(required && value.empty?)

      raise ArgumentError, "#{label} must be a#{" non-empty" if required} String (got #{value.inspect})."
    end
  end
end
