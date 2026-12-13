# frozen_string_literal: true

require "test_helper"

module MCP
  module Events
    class SignatureTest < ActiveSupport::TestCase
      # The fixture of the Standard Webhooks reference libraries (`DEFAULT_MSG_ID`, `DEFAULT_PAYLOAD`, `DEFAULT_SECRET`
      # in their test suites), at the timestamp of the published worked example, with the signature that example gives.
      MESSAGE_ID = "msg_p5jXN8AQM9LWM0D4loKWxJek"
      PAYLOAD = '{"test": 2432232314}'
      SECRET = "whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw"
      TIMESTAMP = 1614265330
      SIGNATURE = "v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE="

      test "sign produces the Standard Webhooks reference signature" do
        assert_equal SIGNATURE, Signature.sign(SECRET, webhook_id: MESSAGE_ID, timestamp: TIMESTAMP, body: PAYLOAD)
      end

      test "sign is HMAC-SHA256 over id.timestamp.body with the decoded secret" do
        key = "MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw".unpack1("m0")
        expected = [OpenSSL::HMAC.digest("SHA256", key, "#{MESSAGE_ID}.#{TIMESTAMP}.#{PAYLOAD}")].pack("m0")

        assert_equal "v1,#{expected}", Signature.sign(SECRET, webhook_id: MESSAGE_ID, timestamp: Time.at(TIMESTAMP), body: PAYLOAD)
      end

      test "sign covers the exact body bytes" do
        reserialized = JSON.generate(JSON.parse(PAYLOAD))

        refute_equal PAYLOAD, reserialized
        refute_equal SIGNATURE, Signature.sign(SECRET, webhook_id: MESSAGE_ID, timestamp: TIMESTAMP, body: reserialized)
      end

      test "sign refuses a secret that is not valid" do
        assert_raises(ArgumentError) { Signature.sign("secret", webhook_id: MESSAGE_ID, timestamp: TIMESTAMP, body: PAYLOAD) }
      end

      test "headers carries the three Standard Webhooks headers of one attempt" do
        headers = Signature.headers([SECRET], webhook_id: MESSAGE_ID, timestamp: Time.at(TIMESTAMP), body: PAYLOAD)

        assert_equal(
          { "webhook-id" => MESSAGE_ID, "webhook-timestamp" => TIMESTAMP.to_s, "webhook-signature" => SIGNATURE },
          headers,
        )
      end

      test "header signs once per secret, separated by a space" do
        other = secret_of(32)
        header = Signature.header([SECRET, other], webhook_id: MESSAGE_ID, timestamp: TIMESTAMP, body: PAYLOAD)

        assert_equal [SIGNATURE, Signature.sign(other, webhook_id: MESSAGE_ID, timestamp: TIMESTAMP, body: PAYLOAD)], header.split(" ")
      end

      test "valid_secret? accepts whsec_ and the base64 of 24 to 64 bytes" do
        assert Signature.valid_secret?(SECRET)
        assert Signature.valid_secret?(secret_of(24))
        assert Signature.valid_secret?(secret_of(64))
      end

      test "valid_secret? refuses every other value" do
        refute Signature.valid_secret?(secret_of(23))
        refute Signature.valid_secret?(secret_of(65))
        refute Signature.valid_secret?(SECRET.delete_prefix("whsec_"))
        refute Signature.valid_secret?("whsec_")
        refute Signature.valid_secret?("whsec_not base64!!")
        refute Signature.valid_secret?("whsec_#{[("a" * 32)].pack("m0").tr("+/", "-_")}-_")
        refute Signature.valid_secret?("WHSEC_#{SECRET.delete_prefix("whsec_")}")
        refute Signature.valid_secret?(nil)
        refute Signature.valid_secret?(42)
      end

      test "verify accepts the reference signature within the tolerance" do
        assert verify(SIGNATURE)
        assert verify(SIGNATURE, now: Time.at(TIMESTAMP + 299))
        assert verify(SIGNATURE, now: Time.at(TIMESTAMP - 299))
      end

      test "verify accepts a header in which any signature matches" do
        # The multi-signature header of the reference libraries' tests: unknown versions and wrong signatures around the valid one.
        header = [
          "v1,Ceo5qEr07ixe2NLpvHk3FH9bwy/WavXrAFQ/9tdO6mc=",
          "v2,Ceo5qEr07ixe2NLpvHk3FH9bwy/WavXrAFQ/9tdO6mc=",
          SIGNATURE,
          "v1,Ceo5qEr07ixe2NLpvHk3FH9bwy/WavXrAFQ/9tdO6mc=",
        ].join(" ")

        assert verify(header)
      end

      test "verify refuses a wrong signature, body, id, timestamp or secret" do
        refute verify("v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLawdd")
        refute verify(SIGNATURE.sub("v1,", "v2,"))
        refute verify(SIGNATURE, body: '{"test":2432232314}')
        refute verify(SIGNATURE, webhook_id: "msg_other")
        refute verify(SIGNATURE, timestamp: TIMESTAMP + 1, now: Time.at(TIMESTAMP))
        refute verify(SIGNATURE, secret: secret_of(24))
        refute verify(SIGNATURE, secret: "not a secret")
        refute verify("")
        refute verify(nil)
      end

      test "verify refuses a timestamp outside the tolerance or one that is not a number" do
        refute verify(SIGNATURE, now: Time.at(TIMESTAMP + 301))
        refute verify(SIGNATURE, now: Time.at(TIMESTAMP - 301))
        refute verify(SIGNATURE, timestamp: "teadwd")
        assert verify(SIGNATURE, now: Time.at(TIMESTAMP + 86_400), tolerance: nil)
      end

      test "secure_compare is true for equal strings only, whatever their lengths" do
        assert Signature.secure_compare("abc", "abc")
        refute Signature.secure_compare("abc", "abd")
        refute Signature.secure_compare("abc", "abcd")
        refute Signature.secure_compare("", "a")
      end

      private

      def secret_of(bytes)
        "whsec_#{[SecureRandom.random_bytes(bytes)].pack("m0")}"
      end

      def verify(signature_header, secret: SECRET, webhook_id: MESSAGE_ID, timestamp: TIMESTAMP, body: PAYLOAD, now: Time.at(TIMESTAMP), **options)
        Signature.verify(secret, webhook_id: webhook_id, timestamp: timestamp, body: body, signature_header: signature_header, now: now, **options)
      end

      test "verify answers false, and never raises, for a binary body with a header in another encoding" do
        body = "{\"a\":\"\xC3\xA9\"}".b
        webhook_id = "msg_\u00e9"
        timestamp = Time.now.to_i

        refute Signature.verify(SECRET, webhook_id: webhook_id, timestamp: timestamp, body: body, signature_header: "v1,AAAA")

        signature = Signature.sign(SECRET, webhook_id: webhook_id, timestamp: timestamp, body: body)

        assert Signature.verify(SECRET, webhook_id: webhook_id, timestamp: timestamp, body: body, signature_header: signature)
        assert_equal signature, Signature.sign(SECRET, webhook_id: webhook_id, timestamp: timestamp, body: body.dup.force_encoding("UTF-8"))
      end
    end
  end
end
