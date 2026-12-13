---
layout: default
title: Server Cards
nav_order: 6
---

# Server Cards

A Server Card (SEP-2127) is a static, public JSON document that describes a remote MCP server, so a client can discover
and configure a connection before opening one: the server's identity (`name`, `version`, `description`, and optionally
`title`, `icons`, `repository`, `websiteUrl`), its HTTP endpoints with the headers and variables they take, and the protocol
versions each endpoint serves. A card is served over plain HTTP, outside the protocol: no capability declares it and no message carries it.
SEP-2127 charters the extension; the wire format is maintained in the
[ext-server-card repository](https://github.com/modelcontextprotocol/ext-server-card) (`schema.ts` and `docs/discovery.md`).

{: .important }
> Server Card support is experimental. The extension repository still marks the format experimental, so `MCP::ServerCard`
> may change with it. Every card carries the `$schema` URL the extension fixes,
> `https://static.modelcontextprotocol.io/schemas/v1/server-card.schema.json`, which does not resolve yet.

## Building a Card

`MCP::ServerCard.from_server` takes the identity the server already publishes in `serverInfo`, so the card and what clients
see once connected agree, as the extension asks. `url:` is the URL clients connect to, where the transport is mounted:

```ruby
server = MCP::Server.new(
  name: "com.example/weather",
  version: "1.0.0",
  title: "Weather",
  description: "Weather forecasts for any city.",
  website_url: "https://example.com/weather",
)

card = MCP::ServerCard.from_server(server, url: "https://mcp.example.com/mcp")
card.to_json
# {
#   "$schema": "https://static.modelcontextprotocol.io/schemas/v1/server-card.schema.json",
#   "name": "com.example/weather",
#   "version": "1.0.0",
#   "description": "Weather forecasts for any city.",
#   "title": "Weather",
#   "websiteUrl": "https://example.com/weather",
#   "remotes": [
#     {
#       "type": "streamable-http",
#       "url": "https://mcp.example.com/mcp",
#       "supportedProtocolVersions": ["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
#     }
#   ]
# }
```

The remote advertises every protocol version the Streamable HTTP transport serves, those of the `initialize` handshake and of
the [stateless lifecycle](/server/discover/) alike. A card needs a reverse-DNS `name` and a `description`, which many servers
do not set. Any keyword of `MCP::ServerCard.new` overrides the server's value:

```ruby
card = MCP::ServerCard.from_server(
  server,
  url: "https://mcp.example.com/mcp",
  name: "com.example/weather",
  description: "Weather forecasts for any city.",
  repository: { url: "https://github.com/example/weather", source: "github" },
)
```

A card whose `name` differs from the server's own name contradicts the `serverInfo` clients see after connecting,
so prefer giving the server a reverse-DNS name. For headers, URL variables, or more than one endpoint, pass `remotes:`
instead of `url:`. `MCP::ServerCard.streamable_http_remote` builds an entry with the transport's protocol versions:

```ruby
remote = MCP::ServerCard.streamable_http_remote(
  url: "https://{tenant}.example.com/mcp",
  variables: { tenant: { description: "Your tenant subdomain.", isRequired: true } },
  headers: [{
    name: "Authorization",
    description: "An access token from the Example authorization server.",
    isRequired: true,
    isSecret: true,
    value: "Bearer {token}",
    variables: { token: { description: "The access token.", isRequired: true, isSecret: true } },
  }],
)

card = MCP::ServerCard.from_server(server, remotes: [remote])
```

`MCP::ServerCard.new` takes every member directly (`name:`, `version:`, `description:`, `title:`, `website_url:`, `icons:`,
`repository:`, `remotes:`, and `meta:` for the card's `_meta`). The Hashes of `repository:` and `remotes:` use the wire names,
with Symbol or String keys. The card is frozen once built.

## Validation

A card is checked when it is built, and one that breaks the extension's schema raises `ArgumentError` instead of being served:
`name` must be reverse-DNS with exactly one slash (3 to 200 characters), `version` an exact version of at most 255 characters
(a range such as `^1.2.3` or `1.x` is refused), `description` and `title` 1 to 100 characters, a remote's `type` `"streamable-http"`
or `"sse"` and its `url` an `http://`, `https://`, or `{variable}` template. A card built at boot therefore stops a misconfigured
application from starting, instead of publishing a card that validating clients reject.

A card is public, so it is also refused when it would publish a credential:

- An input marked `isSecret`, a credential header (`Authorization`, `Proxy-Authorization`, `Cookie`, `X-API-Key`, `Api-Key`, `X-Auth-Token`),
  and every variable of such a header may not carry a `default` or `choices`, and a `value` only as a template whose secret part
  is a variable the user supplies, such as `"Bearer {token}"`.
- No URL may carry userinfo (`https://user:password@host/mcp`).

These checks are a guard, not a guarantee: they cannot recognize a credential placed in a member they do not know about,
such as a query parameter or `_meta`.

## What a Card Does Not Carry

A card describes connectivity only. It lists no tools, prompts, or resources and advertises no capabilities or extensions:
those can depend on the client, the user, and the deployment, so they stay with runtime negotiation through
[`server/discover`](/server/discover/). Where the two disagree, clients prefer the live values. A card describes remote
endpoints only; installable packages belong to the MCP Registry's `server.json`.

## Serving the Card

The extension reserves `GET <streamable-http-url>/server-card` for a server's card: the suffix is appended to the endpoint URL,
not to the domain root, so a server at `https://mcp.example.com/mcp` has its card at `https://mcp.example.com/mcp/server-card`.
A `.well-known` location is not used for a server's card.

`MCP::ServerCard::RackApp` serves a card the way the extension asks: the `application/mcp-server-card+json` media type,
open CORS (`Access-Control-Allow-Origin: *`, since browser-based clients read the card cross-origin before connecting),
`Cache-Control: public, max-age=3600` (tune it with `max_age:`), and a strong `ETag` that a matching `If-None-Match` revalidates
with `304 Not Modified`. HEAD gets the headers of a GET, OPTIONS answers the CORS preflight a conditional GET needs,
and other methods get HTTP 405.

### Streamable HTTP Transport

Pass the card to the transport, and it serves the card at `/server-card` below the path it is mounted at.
A transport run at the root of a Rack app (`run(transport)`, no `map`) serves it at `/server-card`.

```ruby
transport = MCP::Server::Transports::StreamableHTTPTransport.new(server, server_card: card)

# config/routes.rb
Rails.application.routes.draw do
  mount transport => "/mcp" # MCP at /mcp, the card at /mcp/server-card
end

# config.ru
map("/mcp") { run(transport) }
```

The card is public discovery metadata, read before a client holds any credential and from any origin,
so the transport serves it ahead of `token_verifier:` enforcement and the `Origin` check.
Authentication applied above the transport, such as `MCP::Server::OAuth::Middleware` or another Rack middleware in front of it,
still covers this path: exempt the card's path there, or serve the card with `RackApp` outside it.
The `Host` check of the [DNS rebinding protection](/server/transports/#streamable-http-transport) still applies,
so a deployment widens `allowed_hosts:` for its card as it does for its endpoint.

### Rails Controller and Other Routers

With the [Rails controller pattern](/server/transports/#rails-controller), or any other router,
route the card's path to a `RackApp`. Mount it outside any authentication:

```ruby
# config/initializers/mcp_server_card.rb
MCP_SERVER_CARD_APP = MCP::ServerCard::RackApp.new(
  MCP::ServerCard.new(
    name: "com.example/weather",
    version: "1.0.0",
    description: "Weather forecasts for any city.",
    remotes: [MCP::ServerCard.streamable_http_remote(url: "https://mcp.example.com/mcp")],
  ),
)

# config/routes.rb
Rails.application.routes.draw do
  post "/mcp", to: "mcp#create"
  match "/mcp/server-card", to: MCP_SERVER_CARD_APP, via: [:get, :head, :options]
end
```

{: .note }
> The extension asks hosts to serve cards over HTTPS in production and to rate limit their card endpoint;
> both belong to the deployment (a TLS-terminating proxy, and a middleware such as `rack-attack`).

## Advertising the Card

Clients learn where a card is from an [AI Catalog](https://github.com/Agent-Card/ai-catalog), which a domain can publish
at `/.well-known/ai-catalog.json`. An entry of type `application/mcp-server-card+json` (`MCP::ServerCard::MEDIA_TYPE`) gives
the card's `url`, or embeds the card as `data`:

```json
{
  "specVersion": "1.0",
  "entries": [
    {
      "identifier": "urn:air:example.com:mcp:weather",
      "type": "application/mcp-server-card+json",
      "url": "https://mcp.example.com/mcp/server-card"
    }
  ]
}
```

The SDK does not build or serve AI Catalogs, which have their own specification.
