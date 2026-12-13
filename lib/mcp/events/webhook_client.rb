# frozen_string_literal: true

require "ipaddr"
require "net/http"
require "openssl"
require "resolv"
require "timeout"
require "uri"

module MCP
  module Events
    # The HTTP side of webhook delivery (SEP-3415): one POST to a callback URL a client supplied, and the outcome
    # as one of the categories the extension defines. It never raises for what the endpoint did.
    #
    # The URL is the client's choice, so the request is hardened the way the extension requires:
    #
    # - Only `https`, with the certificate verified.
    # - The host name is resolved here, every address it resolves to has to be a public one (see `public_address?`),
    #   and the connection goes to the address that was checked, with the name kept for the `Host` header and for
    #   TLS. A name cannot resolve to something else between the check and the connection.
    # - Never through a proxy taken from the environment, which would resolve the name again on its own.
    # - No redirect is followed, and of the answer only the status is read, plus at most `max_response_bytes` of
    #   a 2xx body (the verification challenge is echoed there).
    # - One request, the name resolution included, lasts at most `total_timeout` seconds.
    #
    # `allow_private_addresses: true` lifts the address check, for development against a local receiver.
    #
    # A server that must send through its own HTTP stack (an egress proxy, another resolver) passes
    # `event_webhook_client:` an object with the same `post(url:, headers:, body:)`, answering a `Result`.
    class WebhookClient
      # What became of one POST.
      #
      # - `:delivered`: the endpoint answered 2xx.
      # - `:rejected`: it answered another status.
      # - `:failed`: it did not answer (no connection, a TLS failure, a timeout).
      # - `:unsafe`: the URL is not one this client sends to.
      # - `:skipped`: nothing was sent, because the subscription is gone.
      #
      # `category` is the extension's name for a failure (`connection_refused`, `timeout`, `tls_error`, `http_4xx`,
      # `http_5xx`), the only thing about the endpoint's answer that is ever shown to a client.
      class Result
        # The answers after which the same delivery is not tried again. The extension retries on any other non-2xx
        # answer, and names these two as final: 410 Gone, a receiver that does not want the delivery, and
        # 413 Payload Too Large.
        NON_RETRYABLE_STATUSES = [410, 413].freeze

        attr_reader :outcome, :category, :status, :body

        def initialize(outcome:, category: nil, status: nil, body: nil)
          @outcome = outcome
          @category = category
          @status = status
          @body = body
        end

        class << self
          def for_status(status, body: nil)
            return new(outcome: :delivered, status: status, body: body) if status.between?(200, 299)

            new(outcome: :rejected, category: status >= 500 ? "http_5xx" : "http_4xx", status: status)
          end

          def failed(category)
            new(outcome: :failed, category: category)
          end

          def unsafe
            new(outcome: :unsafe, category: "connection_refused")
          end

          def skipped
            new(outcome: :skipped)
          end
        end

        def delivered?
          outcome == :delivered
        end

        # Whether another attempt at the same delivery may succeed. The extension retries on every non-2xx answer
        # (a redirect included, which is never followed) except 410 Gone and 413 Payload Too Large, which are
        # final for that delivery.
        def retryable?
          return true if outcome == :failed

          outcome == :rejected && !NON_RETRYABLE_STATUSES.include?(status)
        end
      end

      DEFAULT_OPEN_TIMEOUT = 5
      DEFAULT_READ_TIMEOUT = 5
      DEFAULT_TOTAL_TIMEOUT = 15
      DEFAULT_MAX_RESPONSE_BYTES = 64 * 1024

      # How long the default resolver waits for a name server, per try. The host is the subscriber's choice, and so
      # are the name servers that are asked about it.
      DNS_TIMEOUTS = [2, 3].freeze

      # The one IPv6 block global unicast addresses are allocated from. Anything outside it is refused.
      GLOBAL_UNICAST_V6 = IPAddr.new("2000::/3")

      # The ranges of the IANA IPv4 and IPv6 special-purpose address registries, plus multicast and the reserved
      # IPv4 block. An IPv4 address is public when it is in none of them; an IPv6 address when it also lies in
      # `GLOBAL_UNICAST_V6`.
      NON_PUBLIC_RANGES = [
        "0.0.0.0/8",
        "10.0.0.0/8",
        "100.64.0.0/10",
        "127.0.0.0/8",
        "169.254.0.0/16",
        "172.16.0.0/12",
        "192.0.0.0/24",
        "192.0.2.0/24",
        "192.88.99.0/24",
        "192.168.0.0/16",
        "198.18.0.0/15",
        "198.51.100.0/24",
        "203.0.113.0/24",
        "224.0.0.0/4",
        "240.0.0.0/4",
        "::/128",
        "::1/128",
        "64:ff9b::/96",
        "64:ff9b:1::/48",
        "100::/64",
        "2001::/23",
        "2001:db8::/32",
        "2002::/16",
        "3fff::/20",
        "5f00::/16",
        "fc00::/7",
        "fe80::/10",
        "ff00::/8",
      ].map { |range| IPAddr.new(range) }.freeze

      CONNECTION_ERRORS = [SocketError, SystemCallError, IOError, EOFError, Net::HTTPBadResponse, Net::ProtocolError].freeze

      class UnsafeDestination < StandardError; end
      private_constant :UnsafeDestination

      def initialize(
        open_timeout: DEFAULT_OPEN_TIMEOUT,
        read_timeout: DEFAULT_READ_TIMEOUT,
        total_timeout: DEFAULT_TOTAL_TIMEOUT,
        max_response_bytes: DEFAULT_MAX_RESPONSE_BYTES,
        allow_private_addresses: false,
        user_agent: "mcp-ruby-sdk/#{MCP::VERSION}",
        resolver: nil
      )
        @open_timeout = open_timeout
        @read_timeout = read_timeout
        @total_timeout = total_timeout
        @max_response_bytes = max_response_bytes
        @allow_private_addresses = allow_private_addresses
        @user_agent = user_agent
        @resolver = resolver || method(:resolve)
      end

      # POSTs `body` to `url` with `headers` and returns a `Result`.
      def post(url:, headers:, body:)
        uri = URI.parse(url)
        raise UnsafeDestination unless uri.is_a?(URI::HTTPS) && !uri.hostname.to_s.empty? && uri.userinfo.nil?

        # The name is resolved within the budget: a name server that does not answer must not hold the request.
        status, text = Timeout.timeout(@total_timeout) do
          address = connect_address(uri.hostname)
          next if address.nil?

          exchange(uri, address, headers, body)
        end
        return Result.failed("connection_refused") if status.nil?

        Result.for_status(status, body: text)
      rescue UnsafeDestination, URI::InvalidURIError
        Result.unsafe
      rescue OpenSSL::SSL::SSLError
        Result.failed("tls_error")
      rescue Timeout::Error
        Result.failed("timeout")
      rescue *CONNECTION_ERRORS
        Result.failed("connection_refused")
      end

      # Whether `address` is one this client connects to. An IPv4 address has to be outside the special-purpose
      # ranges. An IPv6 address has to be global unicast (`2000::/3`) and outside the special-purpose ranges within
      # that block, which refuses the IPv4-compatible and IPv4-translated forms and the deprecated site-local range
      # along with everything unallocated. An IPv4-mapped IPv6 address is judged as the IPv4 one.
      def public_address?(address)
        ip = IPAddr.new(address.to_s)
        ip = ip.native if ip.ipv4_mapped?
        return false if ip.ipv6? && !GLOBAL_UNICAST_V6.include?(ip)

        NON_PUBLIC_RANGES.none? { |range| range.include?(ip) }
      rescue IPAddr::Error
        false
      end

      private

      # The address to connect to: the first the name resolves to, once all of them are known to be allowed.
      # `nil` when the name does not resolve right now, which is a failed attempt rather than a refused URL.
      def connect_address(host)
        addresses = literal_address?(host) ? [host] : Array(@resolver.call(host)).map(&:to_s)
        return if addresses.empty?
        raise UnsafeDestination unless @allow_private_addresses || addresses.all? { |address| public_address?(address) }

        addresses.first
      end

      # The default resolver: the hosts file, then DNS with short timeouts.
      def resolve(host)
        Resolv::DNS.open do |dns|
          dns.timeouts = DNS_TIMEOUTS
          Resolv.new([Resolv::Hosts.new, dns]).getaddresses(host)
        end
      end

      def literal_address?(host)
        IPAddr.new(host)
        true
      rescue IPAddr::Error
        false
      end

      # Stops reading as soon as it has what it needs, so an endpoint cannot hold the delivery with a long body.
      def exchange(uri, address, headers, body)
        status = nil
        text = +""
        catch(:answered) do
          connection(uri, address).start do |http|
            http.request(build_request(uri, headers, body)) do |response|
              status = response.code.to_i
              throw :answered unless status.between?(200, 299)

              response.read_body do |chunk|
                text << chunk.byteslice(0, @max_response_bytes - text.bytesize)
                throw :answered if text.bytesize >= @max_response_bytes
              end
            end
          end
        end
        [status, text]
      end

      def connection(uri, address)
        # An explicit nil proxy: `Net::HTTP.new` would otherwise take one from the environment.
        http = Net::HTTP.new(uri.hostname, uri.port, nil)
        http.ipaddr = address
        http.use_ssl = true
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
        http.open_timeout = @open_timeout
        http.read_timeout = @read_timeout
        http.write_timeout = @read_timeout
        http.max_retries = 0
        http
      end

      def build_request(uri, headers, body)
        request = Net::HTTP::Post.new(uri.request_uri)
        request["Content-Type"] = "application/json"
        request["User-Agent"] = @user_agent
        # Only a status and a short JSON body are wanted, so no compressed answer is invited.
        request["Accept-Encoding"] = "identity"
        headers.each { |name, value| request[name] = value }
        request.body = body
        request
      end
    end
  end
end
