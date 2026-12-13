# frozen_string_literal: true

module MCP
  # MCP-specific JSON-RPC error codes, complementing the generic codes in `JsonRpcHandler::ErrorCode`.
  #
  # The first three constants below are introduced by the stateless lifecycle of the MCP 2026-07-28 draft (SEP-2575):
  #
  # - `HEADER_MISMATCH` rejects an HTTP request whose headers do not match the corresponding body values,
  #   or whose required headers are missing or malformed (no `error.data`). It is reserved for
  #   the Streamable HTTP transport, since headers do not exist on stdio.
  # - `MISSING_REQUIRED_CLIENT_CAPABILITY` rejects a request that requires a client capability
  #   the request did not declare (`error.data: { requiredCapabilities: {...} }`).
  #   Raised via `Server::MissingRequiredClientCapabilityError`.
  # - `UNSUPPORTED_PROTOCOL_VERSION` rejects a request whose `_meta`-carried protocol version the server
  #   does not support (`error.data: { supported: [...], requested: "..." }`). Raised via
  #   `Server::UnsupportedProtocolVersionError`.
  #
  # The values come from the spec's MCP-specific error code block, which is allocated sequentially from `-32020`
  # toward `-32099`.
  #
  # https://github.com/modelcontextprotocol/modelcontextprotocol/pull/2575
  #
  # The next five are allocated by the Events extension (SEP-3415). They are general-purpose, named for reuse across MCP,
  # and each conveys its specifics through a typed `error.data`:
  #
  # - `NOT_FOUND`: a referenced entity does not exist (`data: { kind: "event" | "subscription" }`).
  # - `FORBIDDEN`: the principal is not permitted, or the request carried none.
  # - `RESOURCE_EXHAUSTED`: a server-imposed limit was reached (`data: { limit: "...", max: n }`).
  # - `UNSUPPORTED`: a well-formed request asks for an option that is not supported here (`data: { feature: "...", value: ... }`).
  # - `CALLBACK_ENDPOINT_ERROR`: a client-supplied callback endpoint failed verification or could not be reached
  #   (`data: { reason: "..." }`).
  #
  # https://github.com/modelcontextprotocol/modelcontextprotocol/blob/main/seps/3415-events-extension.md
  module ErrorCodes
    HEADER_MISMATCH = -32020
    MISSING_REQUIRED_CLIENT_CAPABILITY = -32021
    UNSUPPORTED_PROTOCOL_VERSION = -32022
    NOT_FOUND = -32023
    FORBIDDEN = -32024
    RESOURCE_EXHAUSTED = -32025
    UNSUPPORTED = -32026
    CALLBACK_ENDPOINT_ERROR = -32027
  end
end
