# frozen_string_literal: true

require "openssl"

module MCP
  module Events
    # Standard Webhooks signing (https://www.standardwebhooks.com/) as the Events extension profiles it (SEP-3415).
    #
    # The secret is the client's: `whsec_` followed by the base64 of 24 to 64 random bytes. The signature is
    # `HMAC-SHA256(key, "<webhook-id>.<webhook-timestamp>.<body>")` over the exact body bytes, base64 encoded
    # with a `v1,` prefix, so a body is serialized once and sent as signed. `verify` is the receiving side,
    # for tests and for receivers written in Ruby.
    module Signature
      SECRET_PREFIX = "whsec_"
      KEY_BYTES = (24..64).freeze
      VERSION = "v1"
      # How far a `webhook-timestamp` may be from the receiver's clock, in seconds.
      DEFAULT_TOLERANCE = 5 * 60

      ID_HEADER = "webhook-id"
      TIMESTAMP_HEADER = "webhook-timestamp"
      SIGNATURE_HEADER = "webhook-signature"

      class << self
        # Whether `secret` is a signing secret the extension accepts.
        def valid_secret?(secret)
          !key(secret).nil?
        end

        # The HMAC key of a secret: the decoded bytes after the prefix, or `nil` when the secret is not valid.
        def key(secret)
          return unless secret.is_a?(String) && secret.start_with?(SECRET_PREFIX)

          bytes = secret[SECRET_PREFIX.length..-1].unpack1("m0")
          bytes if KEY_BYTES.cover?(bytes.bytesize)
        rescue ArgumentError
          nil
        end

        # One signature, `v1,<base64>`.
        def sign(secret, webhook_id:, timestamp:, body:)
          signing_key = key(secret)
          raise ArgumentError, "invalid signing secret" if signing_key.nil?

          # Built from bytes: a receiver reads the body as binary and the headers in another encoding.
          message = "#{webhook_id}.#{timestamp.to_i}.".b << body.to_s.b
          digest = OpenSSL::HMAC.digest("SHA256", signing_key, message)
          "#{VERSION},#{[digest].pack("m0")}"
        end

        # The `webhook-signature` header value: one signature per secret, separated by a space. During a rotation
        # the server signs with the old and the new secret, and the receiver accepts whichever it holds.
        def header(secrets, webhook_id:, timestamp:, body:)
          Array(secrets).map { |secret| sign(secret, webhook_id: webhook_id, timestamp: timestamp, body: body) }.join(" ")
        end

        # The three Standard Webhooks headers of one attempt.
        def headers(secrets, webhook_id:, timestamp:, body:)
          {
            ID_HEADER => webhook_id,
            TIMESTAMP_HEADER => timestamp.to_i.to_s,
            SIGNATURE_HEADER => header(secrets, webhook_id: webhook_id, timestamp: timestamp, body: body),
          }
        end

        # Whether `signature_header` holds a signature of this message by `secret`, with a timestamp no further
        # than `tolerance` seconds from `now`. `body` is the raw request body, never a re-serialized one.
        def verify(secret, webhook_id:, timestamp:, body:, signature_header:, now: Time.now, tolerance: DEFAULT_TOLERANCE)
          seconds = Integer(timestamp.to_s, 10, exception: false)
          return false if seconds.nil? || !valid_secret?(secret)
          return false if tolerance && (now.to_i - seconds).abs > tolerance

          expected = sign(secret, webhook_id: webhook_id, timestamp: seconds, body: body)
          signature_header.to_s.split(" ").any? { |candidate| secure_compare(candidate, expected) }
        end

        # Constant-time comparison. `OpenSSL.fixed_length_secure_compare` is not available on Ruby 2.7,
        # the project's minimum supported version; comparing digests keeps the lengths equal.
        def secure_compare(left, right)
          left_digest = OpenSSL::Digest.digest("SHA256", left.to_s)
          right_digest = OpenSSL::Digest.digest("SHA256", right.to_s)

          result = 0
          left_digest.bytes.zip(right_digest.bytes) { |a, b| result |= a ^ b }
          result.zero?
        end
      end
    end
  end
end
