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
The application tells the server what happened with `server.publish_event`, and the server does the rest.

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
- `event_deliverer:` makes the delivery attempts, in the background by default. See [Delivery and retries](#delivery-and-retries).
- `event_webhook_client:` makes the HTTP requests. See [The webhook client](#the-webhook-client).
- `event_ttl_ms:` is the lifetime granted when the client suggests none (1 hour by default).
- `event_max_ttl_ms:` is the longest lifetime granted (1 day by default).
- `max_event_subscriptions:` bounds the live subscriptions of one principal (100 by default; `nil` for no bound). A subscribe over the bound is refused with `ResourceExhausted`; a refresh never is.
- `max_event_subscriptions_per_host:` bounds those one principal holds to one callback host (10 by default; `nil` for no bound), so that a single endpoint cannot be made the target of a principal's whole allowance.
- `max_event_verifications_per_host:` bounds the verification challenges sent to one callback host in 10 minutes (60 by default; `nil` for no bound). See [Endpoint verification](#endpoint-verification).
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

The validator receives the parsed `URI` and the principal, and a falsy answer refuses the subscription:

```ruby
server = MCP::Server.new(
  name: "my_server",
  events: [incident_created],
  event_callback_url_validator: ->(uri, principal:) { uri.host.end_with?(".example.com") },
)
```

### Endpoint verification

A callback URL is chosen by the client, so the server proves that the endpoint wants the deliveries before it keeps a subscription.
On the first subscription of a principal to a URL, the server POSTs a signed `{"type":"verification","challenge":"..."}` envelope to it,
and the endpoint has to answer 2xx with `{"challenge":"..."}` echoing the value. This happens within the `events/subscribe` request.
When it fails, nothing is stored and the request is refused with `CallbackEndpointError`,
whose `data.reason` is one of `connection_refused`, `timeout`, `tls_error`, `http_4xx`, `http_5xx` and `challenge_failed`.

The proof is remembered per principal and URL for `event_max_ttl_ms`, in the process that obtained it,
and a refresh of a live subscription never sends a challenge.
Challenges are rate limited, so that `events/subscribe` cannot be used to send requests at someone else's host:
one principal can have at most 20 sent in 10 minutes, and one callback host receives at most 60 in 10 minutes, whoever asks
(`max_event_verifications_per_host:`, `nil` for no bound).
Past either, a subscribe is refused with `ResourceExhausted` (`limit: "verifications"`). Both counters live in the process.

{: .note }
> The bound per host counts failed challenges too. When many principals share one receiver host, such as a hosted client,
> a few of them can use it up, and the first subscribe of the others to that host is refused until the 10 minutes are over.
> Existing subscriptions and refreshes are not affected. Raise the bound, or lift it, when your clients share a host you trust.

A validator that answers `:verified` vouches for the URL, and no challenge is sent to it.
Use that for an allowlist of endpoints you operate, or when the server confirmed the endpoint some other way:

```ruby
event_callback_url_validator: ->(uri, principal:) { :verified if uri.host == "hooks.internal.example.com" }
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

## Publishing events

Call `publish_event` with the name of an event type and the payload when something happens:

```ruby
server.publish_event("incident.created", { incidentId: "INC-1234", severity: "P1" }, event_id: incident.id)
```

Every live subscription to that event type gets a signed POST of `{ eventId, name, timestamp, data, cursor }`.
`event_id:` is the upstream's stable identifier of the event, which lets a subscriber recognize a repeat; one is generated when it is omitted.
`timestamp:` is when the event occurred (now by default), and `subscription_id:` delivers to a single subscription.
The call returns the `MCP::Events::Delivery` objects it handed to the deliverer, and does not wait for the endpoints.
Keep the payload small, enough to identify the event, and let the client read the rest through tools: a body over 256 KiB is not sent.

Only the author of an event type knows what its arguments mean, so the fan-out is shaped by two callables of the event type.
Both receive the published data and the `MCP::Events::Subscription`:

```ruby
MCP::Events::EventType.new(
  name: "incident.created",
  description: "Fires when an incident is created",
  input_schema: { properties: { severity: { type: "string" } } },
  match: ->(data, subscription) {
    wanted = subscription.arguments["severity"]
    wanted.nil? || wanted == data[:severity]
  },
  transform: ->(data, subscription) { data.slice(:incidentId, :severity) },
)
```

`match` says whether the subscription gets the event, and `transform` returns the `data` delivered to it, a Hash.
Without them, every subscription to the event type gets the event as published.
`match` is also the place to check again that the principal may still see the event, since a subscription can outlive the access it was granted with.

A subscriber whose callable raises, or whose delivery cannot be scheduled, is reported to the server's exception reporter and does not hold up the others.

### Delivery and retries

Each delivery is signed with the subscription's secret and carries the Standard Webhooks headers
(`webhook-id`, `webhook-timestamp`, `webhook-signature`) and `X-MCP-Subscription-Id`.
Every attempt of one delivery sends the same body under the same `webhook-id`, signed anew with a fresh timestamp,
so a receiver recognizes a retry and never refuses one as stale.
For five minutes after a refresh replaced the secret, deliveries are signed with both the new and the old one.

A 2xx answer is a delivery. A timeout, a failed connection and any other answer are tried again,
except 410 and 413, which are final for that delivery, as the extension requires. A redirect is never followed.
How the last attempt went is kept on the subscription and reported in the `deliveryStatus` of its next refresh.

By default the attempts are made in the background, by `MCP::Events::BackgroundDeliverer`, and everything about it is bounded,
because the endpoints are chosen by clients. The bounds apply to a principal as well as to a host, since host names are free:

- Up to four threads make the attempts. They start on demand and end after 30 seconds without work.
- At most two attempts are under way to one callback host, and two for one principal,
  so endpoints that answer slowly never hold all the threads.
- At most 1000 deliveries and 32 MiB of bodies are held, and at most 100 deliveries for one principal.
  A delivery over a bound takes the place of the oldest one waiting, of the same principal when that principal is over its bound.
  Abandoned deliveries are reported to the exception reporter as one `MCP::Events::BackgroundDeliverer::Dropped` with their number, at most once a minute.
- A delivery is tried again 5 seconds, 30 seconds, 2 minutes and 5 minutes after a failure that may be retried:
  five attempts within eight minutes. A timeout is not retried while more deliveries wait for the same principal.

```ruby
server = MCP::Server.new(
  name: "my_server",
  events: [incident_created],
  event_deliverer: MCP::Events::BackgroundDeliverer.new(workers: 8, max_pending: 5_000, max_pending_bytes: 64 * 1024 * 1024, retry_delays: [5, 60, 600]),
)
```

{: .important }
> The deliveries wait in the memory of the process, so those still waiting when it exits are lost.
> The server never calls `shutdown` itself, so the application wires it:
> a shutdown hook can call `server.event_manager.deliverer.wait_until_idle(seconds)` and then `shutdown`.
> A delivery that waits for a retry counts as waiting, and a retry can be minutes away, so `wait_until_idle` answers `false`
> when the time is up and something failed recently. Use a job system when a delivery must survive a restart.

`MCP::Events::InlineDeliverer` makes the attempts on the thread that called `publish_event` instead, which suits tests and scripts.
`publish_event` then returns only once every subscriber was tried, and an endpoint that stalls holds it for as long as
the webhook client allows: with the defaults, three attempts of up to 15 seconds each, about 46 seconds per subscription.

### Delivering from a job system

A server with a job system passes its own `event_deliverer:`.
A deliverer is called with the `MCP::Events::Delivery` and a callable that makes one attempt;
it may make the attempt itself or schedule it. A delivery holds no secret and, of the URL, only the host, with a hash that stands for the principal, and goes through JSON with `to_h` and `from_h`:

```ruby
server = MCP::Server.new(
  name: "my_server",
  events: [incident_created],
  event_store: shared_store,
  event_deliverer: ->(delivery, _attempt) { EventDeliveryJob.perform_later(delivery.to_h) },
)

class EventDeliveryJob < ApplicationJob
  class Retry < StandardError; end
  retry_on Retry, wait: :polynomially_longer, attempts: 8

  def perform(delivery)
    result = MCP_SERVER.deliver_event(MCP::Events::Delivery.from_h(delivery))
    raise Retry if result.retryable?
  end
end
```

`deliver_event` makes one attempt and returns an `MCP::Events::WebhookClient::Result` with an `outcome`
(`:delivered`, `:rejected`, `:failed`, `:unsafe` or `:skipped`), the failure `category`, the `status` and `retryable?`.
The URL and the secrets are read when the attempt is made, so a queued delivery follows a rotation,
and sends nothing once the subscription expired or was removed (`:skipped`).

### The webhook client

The requests are made by `MCP::Events::WebhookClient`, which treats the callback URL as untrusted:

- It sends to `https` only, verifies the certificate, follows no redirect and takes no proxy from the environment.
- It resolves the host name itself, refuses the URL unless every address is a public one, and connects to the address it checked.
  An IPv4 address is public when it is in none of the ranges of the IANA special-purpose registry, such as loopback, link-local and private ranges.
  An IPv6 address has to be global unicast (`2000::/3`) and outside the special-purpose ranges of that block.
  This happens on every request, at subscribe time and at delivery time.
- One request lasts at most 15 seconds, the name resolution included (5 seconds to connect, 5 for each read),
  and only the status is read, plus up to 64 KiB of a 2xx body.

A URL it refuses fails the verification with `CallbackEndpointError` and the reason `connection_refused`, the same answer
as for a host that does not exist, so that a caller cannot learn which internal names resolve where the server runs.
To develop against a receiver on your own machine, lift the address check:

```ruby
event_webhook_client: MCP::Events::WebhookClient.new(allow_private_addresses: true)
```

{: .warning }
> Never set `allow_private_addresses` on a server that untrusted clients can reach:
> a client could have it send requests to services inside your network.

A server that has to send through its own HTTP stack, such as an egress proxy, passes any object with the same
`post(url:, headers:, body:)` that returns an `MCP::Events::WebhookClient::Result`. That object is then responsible for these checks.

## Ending a subscription from the server

When a principal loses access, or an event type is withdrawn, end the subscription instead of letting it expire:

```ruby
server.terminate_event_subscription(subscription.id, code: MCP::ErrorCodes::FORBIDDEN, message: "Access revoked")
```

The subscription is removed, and its endpoint is told with a signed `{"type":"terminated","error":{...}}` envelope.
The envelope is sent from this call, up to three times a second apart while the endpoint asks for it again,
so call it from a job when the endpoint may be slow.
The call returns the removed subscription, or `nil` when there was none.

`server.event_manager.store` gives access to the subscriptions. The store finds them by id and by event type,
so the subscriptions of one principal are found by going through the event types:

```ruby
server.event_manager.event_types.flat_map { |event_type| server.event_manager.store.each(event_type.name).to_a }
  .select { |subscription| subscription.principal == principal }
```

## Verifying deliveries in Ruby

`MCP::Events::Signature` implements the Standard Webhooks signature the extension profiles:
`HMAC-SHA256` over `<webhook-id>.<webhook-timestamp>.<body>` with the decoded secret, base64 encoded with a `v1,` prefix.
`MCP::Events::Signature.verify` is the receiving side, for a receiver written in Ruby and for tests.
Verify the exact bytes received, before parsing them:

```ruby
MCP::Events::Signature.verify(
  secret,
  webhook_id: request.get_header("HTTP_WEBHOOK_ID"),
  timestamp: request.get_header("HTTP_WEBHOOK_TIMESTAMP"),
  body: raw_body,
  signature_header: request.get_header("HTTP_WEBHOOK_SIGNATURE"),
)
```

## Errors

The extension allocates five error codes, which `MCP::ErrorCodes` names. Each carries its specifics in `error.data`.
The methods answer with these:

| Code | Constant | When |
| --- | --- | --- |
| `-32602` | `JsonRpcHandler::ErrorCode::INVALID_PARAMS` | The arguments do not match the `inputSchema`, or the URL, the secret or `ttlMs` is not valid. |
| `-32023` | `MCP::ErrorCodes::NOT_FOUND` | An unknown event name (`kind: "event"`), or no subscription with that key (`kind: "subscription"`). |
| `-32024` | `MCP::ErrorCodes::FORBIDDEN` | The request has no principal, or the principal may not subscribe. |
| `-32025` | `MCP::ErrorCodes::RESOURCE_EXHAUSTED` | The principal holds `max_event_subscriptions` subscriptions (`limit: "subscriptions"`, `max`), or `max_event_subscriptions_per_host` to that callback host (`limit: "subscriptionsPerHost"`, `max`), or too many endpoint verifications were asked for (`limit: "verifications"`). |
| `-32026` | `MCP::ErrorCodes::UNSUPPORTED` | A delivery mode other than `webhook` (`feature: "deliveryMode"`, `value`). |
| `-32027` | `MCP::ErrorCodes::CALLBACK_ENDPOINT_ERROR` | The callback endpoint did not pass the verification (`reason`). |

These refusals answer the client and are not passed to the exception reporter.
