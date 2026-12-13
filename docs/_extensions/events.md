---
layout: default
title: Events
nav_order: 6
---

# Events

The SDK implements the server side of the [MCP Events extension](https://github.com/modelcontextprotocol/ext-events) (`io.modelcontextprotocol/events`, SEP-3415),
which lets a client subscribe to things that happen in the system a server fronts, such as a new incident or a finished deploy.
A server lists its event types with `events/list`. Each has a name, an `inputSchema` for the subscription arguments,
a `payloadSchema` and the delivery modes it supports.
The [Events specification](https://github.com/modelcontextprotocol/ext-events/blob/main/specification/beta/events/events.mdx) describes the protocol.

{: .important }
> The extension is Beta and may change with its specification, and so may this API.
> The SDK serves the webhook delivery mode only: `events/list`, `events/subscribe` and `events/unsubscribe`.
> The poll (`events/poll`) and push (`events/stream`) modes are not served, and those methods answer Method not found.

In the webhook mode, a client registers an `https` callback URL and its own signing secret with `events/subscribe`.
The server grants the subscription a lifetime, and the client subscribes again before it ends to keep the subscription, or calls `events/unsubscribe` to remove it.
Each event is a [Standard Webhooks](https://www.standardwebhooks.com/) POST to the callback URL, signed with the client's secret.

## Serving events

Enable the extension by passing `events:`, the event types clients may subscribe to:

```ruby
incident_created = MCP::Events::EventType.new(
  name: "incident.created",
  title: "Incident created",
  description: "Fires when an incident is created",
  input_schema: {
    properties: { severity: { type: "string", enum: ["P1", "P2", "P3"] } },
    additionalProperties: false,
  },
  payload_schema: {
    properties: { incidentId: { type: "string" }, severity: { type: "string" } },
    required: ["incidentId"],
  },
)

server = MCP::Server.new(name: "my_server", events: [incident_created])
```

This registers the three methods and declares the extension under `capabilities.extensions` in `server/discover`.
An empty Array serves an empty catalog; `nil` (the default) serves no events, and the methods answer Method not found.

`input_schema` describes the `arguments` of a subscription, which the server validates on `events/subscribe`,
and `payload_schema` describes the `data` of a delivered event. Both default to an unconstrained object.
A subscription outlives the listing it was made from, so change both additively for as long as the name is served,
and publish a breaking change under a new name.

These options tune the feature:

- `event_store:` is where subscriptions are kept. See [Keeping subscriptions](#keeping-subscriptions).
- `event_principal:` names the caller a subscription belongs to, on a server that verifies no access token. See [Who a subscription belongs to](#who-a-subscription-belongs-to).
- `event_callback_url_validator:` decides which callback URLs are accepted. See [Callback URLs](#callback-urls).
- `event_ttl_ms:` is the lifetime granted when the client suggests none (1 hour by default).
- `event_max_ttl_ms:` is the longest lifetime granted (1 day by default).
- `max_event_subscriptions:` bounds the live subscriptions of one principal (100 by default; `nil` for no bound). A subscribe over the bound is refused with `ResourceExhausted`; a refresh never is.
- `max_event_subscriptions_per_host:` bounds those one principal holds to one callback host (10 by default; `nil` for no bound), so that a single endpoint cannot be made the target of a principal's whole allowance.
- `event_legacy_lifecycle:` serves the extension to clients on an older protocol revision too. See [Protocol revisions](#protocol-revisions).

The server reads the catalog once, at construction, so it never sends `notifications/events/list_changed`.

## Protocol revisions

The extension is defined for protocol revision 2026-07-28 and later, and that is where the SDK serves it.
A client that negotiated an older revision with `initialize` does not see the extension among the capabilities,
and the three methods answer Method not found.

The webhook mode needs nothing that the 2025-11-25 revision lacks. To serve clients that have not moved yet, opt in:

```ruby
server = MCP::Server.new(name: "my_server", events: [incident_created], event_legacy_lifecycle: true)
```

## Subscription lifetime

The client suggests a lifetime with `ttlMs` and the server decides. The grant is the `refreshBefore` of the result:

- No `ttlMs` is answered with `event_ttl_ms`.
- A `ttlMs` is granted as suggested when it lies between 1 minute and `event_max_ttl_ms`, and is otherwise raised or lowered to the nearer of the two.
- `ttlMs: null` asks for no expiry. The server never grants that, and answers with `event_max_ttl_ms`.

`events/subscribe` is an upsert on the subscription key, `(principal, delivery.url, name, arguments)`.
A call with the key of a live subscription grants a new lifetime, replaces the secret if another one is sent,
and reports how deliveries went in `deliveryStatus`. The subscription `id` in the result is derived from the key,
so it is the same on every refresh. It is a routing handle and is not accepted as input by any method.

When a refresh carries another secret, the old one stays valid for five minutes:
`MCP::Events::Subscription#signing_secrets` returns both during that time, so that a delivery already under way still verifies.

No event type replays past events, so the `cursor` of every result is `null` and `truncated` is `false`.

## Who a subscription belongs to

A subscription belongs to the principal that made it, and the principal is part of the subscription key.
Two callers that subscribe with the same URL, event name and arguments hold two subscriptions,
and neither can refresh, rotate or remove the other's.

By default the principal is the issuer, subject and client of the access token that authenticated the request,
as `server_context.auth_info` reports them (see [Authorization](/server/authorization/)).
A request without a token, or with a token that names neither a subject nor a client, is refused with `Forbidden`:
without a principal the rest of the key is guessable, and any caller could remove another's subscription.

A server that authenticates its callers another way names the principal itself.
The callable receives the `MCP::ServerContext` of the request and returns a stable identifier, or `nil` to refuse:

```ruby
server = MCP::Server.new(
  name: "my_server",
  events: [incident_created],
  event_principal: ->(server_context) { server_context[:api_key_id] },
)
```

`events/list` needs no principal.

### Authorizing a subscription

The extension requires a server to check that the principal may subscribe to the event type with the given arguments.
Pass `authorize:` to the event type. It receives the validated arguments, the principal and the `MCP::ServerContext`,
and a falsy answer refuses the subscription with `Forbidden`:

```ruby
MCP::Events::EventType.new(
  name: "incident.created",
  description: "Fires when an incident is created",
  authorize: ->(arguments, principal:, server_context:) {
    server_context.auth_info.scope?("incidents:read")
  },
)
```

The callable may raise an `MCP::Events::Error` to choose the code, the message and the `data` of the refusal itself.
`events/unsubscribe` asks only for the principal, so that a caller can still remove a subscription after it lost access to the event type.

## Callback URLs

`delivery.url` has to be an `https` URL of at most 2048 characters without credentials, and `delivery.secret` a Standard Webhooks secret:
`whsec_` followed by the base64 of 24 to 64 bytes. Anything else is refused with Invalid params.

{: .important }
> A callback URL is chosen by the client, and the server will send requests to it.
> The checks above do not look at where the URL leads: a host name can resolve to a loopback, link-local or private address.
> Decide which destinations you accept with `event_callback_url_validator:`, and check the resolved address again when you deliver,
> since a name can resolve differently then.

The validator receives the parsed `URI` and the principal, and a falsy answer refuses the subscription:

```ruby
server = MCP::Server.new(
  name: "my_server",
  events: [incident_created],
  event_callback_url_validator: ->(uri, principal:) { uri.host.end_with?(".example.com") },
)
```

## Keeping subscriptions

Subscriptions are kept in memory by default, in an `MCP::Events::SubscriptionStore`.
That is what the extension expects of a server that grants short lifetimes: a subscription is soft state,
and after a restart the client restores it with its next refresh.

A server that runs as several processes, such as Puma with workers or several instances behind a load balancer,
needs a store the processes share, or a refresh that reaches another process creates a second subscription.
Pass one as `event_store:`. A store implements five methods, and every reader returns live subscriptions only:

- `find(id)` returns the live subscription with that id, or `nil`.
- `write(id) { |current| ... }` yields the live subscription with that id (`nil` when there is none), keeps the subscription the block returns, and returns it. A block that returns `nil` changes nothing. The read and the write are one step, so a database store does them in a transaction that locks the row.
- `delete(id)` removes the subscription and returns it, or `nil` when there was no live one.
- `count(principal, host: nil)` is the number of live subscriptions of a principal, and with `host` those whose callback URL is on that host (`MCP::Events::Subscription#host`).
- `each(name) { |subscription| ... }` yields the live subscriptions to an event type.

`MCP::Events::Subscription#to_h` and `MCP::Events::Subscription.from_h` turn a subscription into a Hash of JSON values and back.

{: .important }
> A subscription holds the client's signing secret in the clear, because the server signs deliveries with it.
> A store that outlives the process should encrypt it at rest.
> The SDK replaces `delivery.secret` with `[FILTERED]` in the request it hands to the exception reporter.
> Filter it from your own request logs as well.

## Signing deliveries

`MCP::Events::Signature` implements the Standard Webhooks signature the extension profiles:
`HMAC-SHA256` over `<webhook-id>.<webhook-timestamp>.<body>` with the decoded secret, base64 encoded with a `v1,` prefix.
The body is signed as the exact bytes sent, so serialize it once.

```ruby
subscription = server.event_manager.store.find(id)
body = JSON.generate(eventId: "evt_1", name: subscription.name, timestamp: Time.now.utc.iso8601, data: { incidentId: "INC-1" }, cursor: nil)

headers = MCP::Events::Signature.headers(
  subscription.signing_secrets,
  webhook_id: "msg_#{SecureRandom.hex(16)}",
  timestamp: Time.now,
  body: body,
).merge("Content-Type" => "application/json", MCP::Events::SUBSCRIPTION_ID_HEADER => subscription.id)
```

`MCP::Events::Signature.verify` is the receiving side, for a receiver written in Ruby and for tests.

## Errors

The extension allocates five error codes, which `MCP::ErrorCodes` names. Each carries its specifics in `error.data`.
The methods answer with these:

| Code | Constant | When |
| --- | --- | --- |
| `-32602` | `JsonRpcHandler::ErrorCode::INVALID_PARAMS` | The arguments do not match the `inputSchema`, or the URL, the secret or `ttlMs` is not valid. |
| `-32023` | `MCP::ErrorCodes::NOT_FOUND` | An unknown event name (`kind: "event"`), or no subscription with that key (`kind: "subscription"`). |
| `-32024` | `MCP::ErrorCodes::FORBIDDEN` | The request has no principal, or the principal may not subscribe. |
| `-32025` | `MCP::ErrorCodes::RESOURCE_EXHAUSTED` | The principal holds `max_event_subscriptions` subscriptions (`limit: "subscriptions"`, `max`), or `max_event_subscriptions_per_host` to that callback host (`limit: "subscriptionsPerHost"`, `max`). |
| `-32026` | `MCP::ErrorCodes::UNSUPPORTED` | A delivery mode other than `webhook` (`feature: "deliveryMode"`, `value`). |

These refusals answer the client and are not passed to the exception reporter.
