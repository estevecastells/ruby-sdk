# frozen_string_literal: true

require "time"
require "uri"

module MCP
  module Events
    # A webhook subscription as the server holds it (SEP-3415): what it listens for, where it delivers,
    # who asked, and until when. Immutable; `with` returns a changed copy for the store to keep.
    #
    # The subscription key is `(principal, url, name, arguments)` and `id` is derived from it, so none of the four
    # ever changes. `secret` is the client's signing secret, which the server needs in the clear to sign deliveries:
    # a store that outlives the process should encrypt it at rest. `to_h` and `from_h` round-trip a subscription
    # through JSON for such a store, secrets included.
    class Subscription
      # How long deliveries are signed with a replaced secret as well as the new one, in seconds.
      SECRET_ROTATION_GRACE = 5 * 60

      ATTRIBUTES = [
        :id,
        :principal,
        :name,
        :arguments,
        :url,
        :secret,
        :previous_secret,
        :previous_secret_expires_at,
        :expires_at,
        :created_at,
        :last_delivery_at,
        :last_error,
        :failed_since,
      ].freeze
      TIME_ATTRIBUTES = [:previous_secret_expires_at, :expires_at, :created_at, :last_delivery_at, :failed_since].freeze

      attr_reader(*ATTRIBUTES)

      def initialize(
        principal:,
        name:,
        url:,
        secret:,
        expires_at:,
        arguments: {},
        id: nil,
        previous_secret: nil,
        previous_secret_expires_at: nil,
        created_at: Time.now,
        last_delivery_at: nil,
        last_error: nil,
        failed_since: nil
      )
        @principal = principal
        @name = name
        @arguments = arguments
        @url = url
        @secret = secret
        @previous_secret = previous_secret
        @previous_secret_expires_at = previous_secret_expires_at
        @expires_at = expires_at
        @created_at = created_at
        @last_delivery_at = last_delivery_at
        @last_error = last_error
        @failed_since = failed_since
        @id = id || Events.subscription_id(principal: principal, url: url, name: name, arguments: arguments)
        freeze
      end

      class << self
        def from_h(hash)
          attributes = ATTRIBUTES.to_h { |name| [name, hash.key?(name) ? hash[name] : hash[name.to_s]] }
          TIME_ATTRIBUTES.each do |name|
            attributes[name] = Time.iso8601(attributes[name]) if attributes[name].is_a?(String)
          end
          attributes[:created_at] ||= Time.now
          new(**attributes)
        end
      end

      def with(**changes)
        self.class.new(**ATTRIBUTES.to_h { |name| [name, public_send(name)] }.merge(changes))
      end

      # The host of the callback URL, lowercased: what the bound on subscriptions to one destination counts by.
      def host
        URI.parse(url).host.to_s.downcase
      rescue URI::InvalidURIError
        ""
      end

      def expired?(now = Time.now)
        expires_at <= now
      end

      # The secrets to sign a delivery with: the current one, and the one it replaced while its grace lasts.
      def signing_secrets(now = Time.now)
        return [secret] if previous_secret.nil? || previous_secret_expires_at.nil? || previous_secret_expires_at <= now

        [secret, previous_secret]
      end

      # The `deliveryStatus` of an `events/subscribe` refresh. `lastError` is a category the extension defines,
      # never anything the endpoint answered.
      def delivery_status
        {
          active: true,
          lastDeliveryAt: last_delivery_at&.utc&.iso8601,
          lastError: last_error,
          failedSince: failed_since&.utc&.iso8601,
        }.reject { |key, value| key == :failedSince && value.nil? }
      end

      def to_h
        ATTRIBUTES.to_h do |name|
          value = public_send(name)
          [name, value.is_a?(Time) ? value.utc.iso8601(6) : value]
        end
      end

      def inspect
        "#<#{self.class.name} id=#{id.inspect} name=#{name.inspect} url=#{url.inspect} expires_at=#{expires_at.inspect}>"
      end
    end
  end
end
