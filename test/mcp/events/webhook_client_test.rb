# frozen_string_literal: true

require "test_helper"
require "webmock/minitest"
require "openssl"
require "socket"

module MCP
  module Events
    class WebhookClientTest < ActiveSupport::TestCase
      URL = "https://hooks.example.com/mcp/client123"
      PUBLIC_ADDRESS = "93.184.216.34"

      setup do
        WebMock.enable!
        @client = WebhookClient.new(resolver: ->(_host) { [PUBLIC_ADDRESS] })
      end

      teardown do
        WebMock.reset!
      end

      test "a 2xx answer is delivered and carries the body" do
        stub_request(:post, URL).to_return(status: 200, body: '{"challenge":"abc"}')

        result = post

        assert_equal(:delivered, result.outcome)
        assert_predicate(result, :delivered?)
        assert_equal(200, result.status)
        assert_equal('{"challenge":"abc"}', result.body)
        assert_nil(result.category)
        refute_predicate(result, :retryable?)
      end

      test "the request carries the given headers, a JSON content type, a user agent and the body" do
        stub = stub_request(:post, URL).with(
          body: '{"a":1}',
          headers: {
            "Content-Type" => "application/json",
            "User-Agent" => "mcp-ruby-sdk/#{MCP::VERSION}",
            "Accept-Encoding" => "identity",
            "Webhook-Id" => "msg_1",
          },
        ).to_return(status: 204)

        result = @client.post(url: URL, headers: { "webhook-id" => "msg_1" }, body: '{"a":1}')

        assert_predicate(result, :delivered?)
        assert_requested(stub)
      end

      test "a 2xx body is cut at max_response_bytes" do
        stub_request(:post, URL).to_return(status: 200, body: "x" * 1000)
        client = WebhookClient.new(resolver: ->(_host) { [PUBLIC_ADDRESS] }, max_response_bytes: 10)

        result = client.post(url: URL, headers: {}, body: "{}")

        assert_predicate(result, :delivered?)
        assert_equal("x" * 10, result.body)
      end

      test "a 4xx answer is rejected as http_4xx, without the body, and may be retried" do
        stub_request(:post, URL).to_return(status: 404, body: "internal detail")

        result = post

        assert_equal(:rejected, result.outcome)
        assert_equal("http_4xx", result.category)
        assert_equal(404, result.status)
        assert_nil(result.body)
        assert_predicate(result, :retryable?)
      end

      test "a 5xx answer is rejected as http_5xx and may be retried" do
        stub_request(:post, URL).to_return(status: 503)

        result = post

        assert_equal(:rejected, result.outcome)
        assert_equal("http_5xx", result.category)
        assert_predicate(result, :retryable?)
      end

      test "a redirect is not followed" do
        stub_request(:post, URL).to_return(status: 302, headers: { "Location" => "https://elsewhere.example.com/" })
        elsewhere = stub_request(:any, "https://elsewhere.example.com/")

        result = post

        assert_equal(:rejected, result.outcome)
        assert_equal("http_4xx", result.category)
        assert_equal(302, result.status)
        assert_predicate(result, :retryable?)
        assert_not_requested(elsewhere)
      end

      test "every non-2xx answer may be retried except 410 and 413" do
        [301, 302, 400, 401, 403, 404, 408, 425, 429, 500, 503].each do |status|
          assert_predicate(WebhookClient::Result.for_status(status), :retryable?, "status #{status}")
        end
        [410, 413].each do |status|
          refute_predicate(WebhookClient::Result.for_status(status), :retryable?, "status #{status}")
        end
      end

      test "a failed attempt may be retried, an unsafe or skipped one may not" do
        assert_predicate(WebhookClient::Result.failed("timeout"), :retryable?)
        refute_predicate(WebhookClient::Result.unsafe, :retryable?)
        refute_predicate(WebhookClient::Result.skipped, :retryable?)
        assert_equal(:skipped, WebhookClient::Result.skipped.outcome)
      end

      test "a timeout is a failed attempt with the timeout category" do
        stub_request(:post, URL).to_timeout

        result = post

        assert_equal(:failed, result.outcome)
        assert_equal("timeout", result.category)
      end

      test "a refused connection is a failed attempt with the connection_refused category" do
        stub_request(:post, URL).to_raise(Errno::ECONNREFUSED)

        result = post

        assert_equal(:failed, result.outcome)
        assert_equal("connection_refused", result.category)
      end

      test "a TLS failure is a failed attempt with the tls_error category" do
        stub_request(:post, URL).to_raise(OpenSSL::SSL::SSLError.new("certificate verify failed"))

        result = post

        assert_equal(:failed, result.outcome)
        assert_equal("tls_error", result.category)
      end

      test "a name that does not resolve is a failed attempt, and nothing is sent" do
        stub = stub_request(:post, URL)
        client = WebhookClient.new(resolver: ->(_host) { [] })

        result = client.post(url: URL, headers: {}, body: "{}")

        assert_equal(:failed, result.outcome)
        assert_equal("connection_refused", result.category)
        assert_not_requested(stub)
      end

      test "the name resolution counts against total_timeout" do
        stub = stub_request(:post, URL)
        client = WebhookClient.new(resolver: ->(_host) { sleep(5) && [PUBLIC_ADDRESS] }, total_timeout: 0.2)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        result = client.post(url: URL, headers: {}, body: "{}")

        assert_operator(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2)
        assert_equal(:failed, result.outcome)
        assert_equal("timeout", result.category)
        assert_not_requested(stub)
      end

      test "the default resolver reads the hosts file and asks DNS with short timeouts" do
        resolver = mock
        dns = mock
        dns.expects(:timeouts=).with(WebhookClient::DNS_TIMEOUTS)
        Resolv::DNS.expects(:open).yields(dns).returns(["127.0.0.1"])
        Resolv.expects(:new).with { |resolvers| resolvers.first.is_a?(Resolv::Hosts) && resolvers.last.equal?(dns) }.returns(resolver)
        resolver.expects(:getaddresses).with("hooks.example.com").returns(["127.0.0.1"])

        assert_equal(:unsafe, WebhookClient.new.post(url: URL, headers: {}, body: "{}").outcome)
        assert_equal([2, 3], WebhookClient::DNS_TIMEOUTS)
      end

      test "a URL that is not https, has no host or carries credentials is unsafe" do
        stub = stub_request(:any, /.*/)

        ["http://hooks.example.com/x", "ftp://hooks.example.com/x", "https:///x", "https://user:pw@hooks.example.com/x", "not a url", ""].each do |url|
          result = @client.post(url: url, headers: {}, body: "{}")

          assert_equal(:unsafe, result.outcome, "url #{url.inspect}")
        end
        assert_not_requested(stub)
      end

      test "a name that resolves to a non-public address is unsafe, and nothing is sent" do
        stub = stub_request(:post, URL)

        ["127.0.0.1", "10.1.2.3", "169.254.169.254", "192.168.1.1", "::1", "fe80::1", "fd00::1", "::ffff:10.0.0.1", "::127.0.0.1"].each do |address|
          client = WebhookClient.new(resolver: ->(_host) { [address] })

          assert_equal(:unsafe, client.post(url: URL, headers: {}, body: "{}").outcome, "address #{address}")
        end
        assert_not_requested(stub)
      end

      test "one non-public address among those a name resolves to makes it unsafe" do
        stub = stub_request(:post, URL)
        client = WebhookClient.new(resolver: ->(_host) { [PUBLIC_ADDRESS, "10.0.0.1"] })

        assert_equal(:unsafe, client.post(url: URL, headers: {}, body: "{}").outcome)
        assert_not_requested(stub)
      end

      test "a literal non-public address is unsafe without asking the resolver" do
        asked = []
        client = WebhookClient.new(resolver: ->(host) { asked << host && [PUBLIC_ADDRESS] })

        assert_equal(:unsafe, client.post(url: "https://127.0.0.1/hook", headers: {}, body: "{}").outcome)
        assert_equal(:unsafe, client.post(url: "https://[::1]/hook", headers: {}, body: "{}").outcome)
        assert_empty(asked)
      end

      test "allow_private_addresses lifts the address check" do
        stub_request(:post, URL).to_return(status: 200)
        client = WebhookClient.new(resolver: ->(_host) { ["127.0.0.1"] }, allow_private_addresses: true)

        assert_predicate(client.post(url: URL, headers: {}, body: "{}"), :delivered?)
      end

      test "public_address? follows the special-purpose registries" do
        ["8.8.8.8", PUBLIC_ADDRESS, "2606:4700:4700::1111", "::ffff:8.8.8.8"].each do |address|
          assert(@client.public_address?(address), "expected #{address} to be public")
        end
        [
          "0.0.0.0",
          "10.0.0.1",
          "100.64.0.1",
          "127.0.0.1",
          "169.254.169.254",
          "172.16.0.1",
          "192.0.2.1",
          "192.168.0.1",
          "198.18.0.1",
          "224.0.0.1",
          "255.255.255.255",
          "::",
          "::1",
          "::ffff:127.0.0.1",
          "64:ff9b::a00:1",
          "2001:db8::1",
          "fc00::1",
          "fe80::1",
          "ff02::1",
          "::127.0.0.1",
          "::169.254.169.254",
          "::ffff:0:127.0.0.1",
          "fec0::1",
          "1::1",
          "4000::1",
          "e000::1",
          "2002:7f00:1::1",
          "not an address",
          "",
        ].each do |address|
          refute(@client.public_address?(address), "expected #{address.inspect} not to be public")
        end
      end

      test "the connection goes to the checked address, with the name kept for TLS" do
        with_real_sockets do
          server = TCPServer.new("127.0.0.1", 0)
          names = Queue.new
          thread = Thread.new do
            context = OpenSSL::SSL::SSLContext.new
            context.cert, context.key = self_signed_certificate
            context.servername_cb = ->((_socket, name)) { names << name && nil }
            OpenSSL::SSL::SSLSocket.new(server.accept, context).accept
          rescue OpenSSL::SSL::SSLError, SystemCallError, IOError
            nil
          end
          client = WebhookClient.new(resolver: ->(_host) { ["127.0.0.1"] }, allow_private_addresses: true, open_timeout: 2)

          result = client.post(url: "https://hooks.example.com:#{server.addr[1]}/hook", headers: {}, body: "{}")

          assert_equal(:failed, result.outcome)
          assert_equal("tls_error", result.category)
          assert_equal("hooks.example.com", Timeout.timeout(2) { names.pop })
        ensure
          thread&.kill
          thread&.join(1)
          server&.close
        end
      end

      test "a certificate valid for the host name is accepted on the pinned address, and the Host header keeps the name" do
        with_real_sockets do
          port, thread, heads = tls_endpoint("hooks.example.com") { '{"challenge":"abc"}' }
          client = WebhookClient.new(resolver: ->(_host) { ["127.0.0.1"] }, allow_private_addresses: true, open_timeout: 2)

          result = client.post(url: "https://hooks.example.com:#{port}/hook", headers: { "webhook-id" => "msg_1" }, body: "{}")

          assert_equal(:delivered, result.outcome)
          assert_equal('{"challenge":"abc"}', result.body)
          head = Timeout.timeout(2) { heads.pop }
          assert_match(/^Host: hooks\.example\.com:#{port}\r$/i, head)
          assert_match(/^Accept-Encoding: identity\r$/i, head)
        ensure
          thread&.kill
          thread&.join(1)
        end
      end

      test "a certificate valid for another name, or only for the pinned address, is a TLS failure" do
        with_real_sockets do
          ["other.example.com", "127.0.0.1"].each do |certified|
            port, thread, = tls_endpoint(certified) { "" }
            client = WebhookClient.new(resolver: ->(_host) { ["127.0.0.1"] }, allow_private_addresses: true, open_timeout: 2)

            result = client.post(url: "https://hooks.example.com:#{port}/hook", headers: {}, body: "{}")

            assert_equal("tls_error", result.category, certified)
          ensure
            thread&.kill
            thread&.join(1)
          end
        end
      end

      test "a closed port is a refused connection" do
        with_real_sockets do
          server = TCPServer.new("127.0.0.1", 0)
          port = server.addr[1]
          server.close
          client = WebhookClient.new(resolver: ->(_host) { ["127.0.0.1"] }, allow_private_addresses: true, open_timeout: 2)

          result = client.post(url: "https://hooks.example.com:#{port}/hook", headers: {}, body: "{}")

          assert_equal(:failed, result.outcome)
          assert_equal("connection_refused", result.category)
        end
      end

      test "an endpoint that never answers is a timeout" do
        with_real_sockets do
          server = TCPServer.new("127.0.0.1", 0)
          client = WebhookClient.new(
            resolver: ->(_host) { ["127.0.0.1"] },
            allow_private_addresses: true,
            open_timeout: 0.3,
            read_timeout: 0.3,
            total_timeout: 2,
          )

          result = client.post(url: "https://hooks.example.com:#{server.addr[1]}/hook", headers: {}, body: "{}")

          assert_equal(:failed, result.outcome)
          assert_equal("timeout", result.category)
        ensure
          server&.close
        end
      end

      private

      def post
        @client.post(url: URL, headers: {}, body: "{}")
      end

      def with_real_sockets
        WebMock.disable!
        yield
      ensure
        WebMock.enable!
      end

      # A TLS endpoint on loopback whose certificate, for `certified`, is signed by a test authority that
      # the process trusts. It answers one request with 200 and the body the block returns.
      def tls_endpoint(certified)
        authority, authority_key = self.class.test_authority
        san = certified.match?(/\A[\d.]+\z/) ? "IP:#{certified}" : "DNS:#{certified}"
        context = OpenSSL::SSL::SSLContext.new
        context.cert, context.key = self.class.certificate(certified, extensions: [["subjectAltName", san, false]], issuer: authority, issuer_key: authority_key)
        server = TCPServer.new("127.0.0.1", 0)
        heads = Queue.new
        thread = Thread.new do
          socket = OpenSSL::SSL::SSLSocket.new(server.accept, context)
          socket.accept
          head = +""
          head << socket.readpartial(4096) until head.include?("\r\n\r\n")
          heads << head
          body = yield
          socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
          socket.close
        rescue OpenSSL::SSL::SSLError, SystemCallError, IOError
          nil
        ensure
          server.close
        end
        [server.addr[1], thread, heads]
      end

      class << self
        # Added once to the store `Net::HTTP` verifies against. Its key never leaves the test process.
        def test_authority
          @test_authority ||= begin
            pair = certificate("mcp ruby sdk test authority", extensions: [["basicConstraints", "CA:TRUE", true]])
            OpenSSL::SSL::SSLContext::DEFAULT_CERT_STORE.add_cert(pair.first)
            pair
          end
        end

        def certificate(common_name, extensions: [], issuer: nil, issuer_key: nil)
          key = OpenSSL::PKey::RSA.new(2048)
          certificate = OpenSSL::X509::Certificate.new
          certificate.version = 2
          certificate.serial = rand(1 << 60)
          certificate.subject = OpenSSL::X509::Name.parse("/CN=#{common_name}")
          certificate.issuer = issuer ? issuer.subject : certificate.subject
          certificate.public_key = key.public_key
          certificate.not_before = Time.now - 60
          certificate.not_after = Time.now + 3600
          factory = OpenSSL::X509::ExtensionFactory.new
          factory.subject_certificate = certificate
          factory.issuer_certificate = issuer || certificate
          extensions.each { |name, value, critical| certificate.add_extension(factory.create_extension(name, value, critical)) }
          certificate.sign(issuer_key || key, OpenSSL::Digest.new("SHA256"))
          [certificate, key]
        end
      end

      def self_signed_certificate
        key = OpenSSL::PKey::RSA.new(2048)
        certificate = OpenSSL::X509::Certificate.new
        certificate.version = 2
        certificate.serial = 1
        certificate.subject = certificate.issuer = OpenSSL::X509::Name.parse("/CN=hooks.example.com")
        certificate.public_key = key.public_key
        certificate.not_before = Time.now - 60
        certificate.not_after = Time.now + 3600
        certificate.sign(key, OpenSSL::Digest.new("SHA256"))
        [certificate, key]
      end
    end
  end
end
