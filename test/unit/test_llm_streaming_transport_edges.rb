# frozen_string_literal: true

require_relative "../test_helper"
require "openssl"
require "socket"
require "json"
require "rubik/llm/client"
require "rubik/llm/formatter"
require "rubik/llm/anthropic"
# Issue #674: transport, retry and connection-pool edge cases in LLM streaming.
class TestLLMStreamingTransportEdges < Minitest::Test
  # Minimal stand-in for a Net::HTTP response delivered in block form.
  class FakeStreamResponse
    attr_reader :code, :body_text, :headers

    def initialize(code, body_text, headers = {})
      @code = code
      @body_text = body_text
      @headers = headers
    end

    def key?(name) = @headers.key?(name)
    def [](name) = @headers[name]

    def read_body
      yield body_text if block_given?
      body_text
    end
  end

  # Transport double: returns scripted responses in order (last repeats).
  class ScriptedHttp
    attr_reader :requests

    def initialize(responses)
      @responses = responses.dup
      @requests = []
    end

    def request(req)
      @requests << req
      response = @responses.size > 1 ? @responses.shift : @responses.first
      raise response if response.is_a?(Exception) || response.is_a?(Class)

      yield response if block_given?
      response
    end
  end

  def stream_with(responses, formatter: nil, terminator: Rubik::LLM::SSEParser::SSE_TERMINATOR, **)
    http = ScriptedHttp.new(responses)
    chunks = []
    Rubik::LLM::HTTPClient.post_stream_json(
      "http://127.0.0.1:1/v1/chat", http_factory: ->(_uri) { http }, terminator: terminator, **
    ) do |event|
      chunk = formatter ? formatter.parse_stream_event(event) : event
      chunks << chunk if chunk
    end
    [chunks, http]
  end

  # ── Finding 5: pre-event 429/5xx retries ──────────────────────────────

  def test_streaming_retries_429_before_the_first_event
    ok = FakeStreamResponse.new("200", %(data: {"choices":[{"delta":{"content":"Hi"}}]}\n\n))
    responses = [FakeStreamResponse.new("429", "slow", "Retry-After" => "0"), ok]

    chunks, http = stream_with(
      responses, formatter: Rubik::LLM::OpenAIFormatter.new,
                 max_429_retries: 2, backoff_base: 0
    )

    assert_equal 2, http.requests.size
    assert_equal "Hi", chunks.map(&:text_delta).compact.join
  end

  def test_streaming_retries_5xx_before_the_first_event
    ok = FakeStreamResponse.new("200", %(data: {"choices":[{"delta":{"content":"Hi"}}]}\n\n))
    responses = [FakeStreamResponse.new("503", "boom"), ok]

    chunks, http = stream_with(
      responses, formatter: Rubik::LLM::OpenAIFormatter.new,
                 max_retries: 2, backoff_base: 0
    )

    assert_equal 2, http.requests.size
    assert_equal "Hi", chunks.map(&:text_delta).compact.join
  end

  # Issue #744: a 429/5xx retry must not spend the one clean fresh-socket
  # retry, so a transport reset on the next attempt still reaches the queued
  # 200 instead of surfacing "Connection reset by peer".
  def test_streaming_server_error_then_transport_reset_reaches_success
    ok = FakeStreamResponse.new("200", %(data: {"choices":[{"delta":{"content":"Hi"}}]}\n\n))
    responses = [FakeStreamResponse.new("503", "boom"), Errno::ECONNRESET, ok]

    chunks, http = stream_with(
      responses, formatter: Rubik::LLM::OpenAIFormatter.new,
                 max_retries: 3, backoff_base: 0
    )

    assert_equal 3, http.requests.size
    assert_equal "Hi", chunks.map(&:text_delta).compact.join
  end

  def test_streaming_rate_limit_then_transport_reset_reaches_success
    ok = FakeStreamResponse.new("200", %(data: {"choices":[{"delta":{"content":"Hi"}}]}\n\n))
    responses = [FakeStreamResponse.new("429", "slow", "Retry-After" => "0"), Errno::ECONNRESET, ok]

    chunks, http = stream_with(
      responses, formatter: Rubik::LLM::OpenAIFormatter.new,
                 max_429_retries: 3, backoff_base: 0
    )

    assert_equal 3, http.requests.size
    assert_equal "Hi", chunks.map(&:text_delta).compact.join
  end

  def test_streaming_does_not_retry_after_an_event_has_been_delivered
    body = "data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}\n\ndata: {\"error\":{\"message\":\"quota exceeded\"}}\n\n"
    http = ScriptedHttp.new([FakeStreamResponse.new("200", body)])

    error = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.post_stream_json(
        "http://127.0.0.1:1/v1/chat", http_factory: ->(_uri) { http },
                                      max_429_retries: 2, backoff_base: 0
      ) do |event|
        Rubik::LLM::OpenAIFormatter.new.parse_stream_event(event)
      end
    end

    assert_equal "quota exceeded", error.message
    assert_equal 1, http.requests.size, "an in-band error after a delivered event must not be retried"
  end

  # ── Issue #1388: TLS handshake errors are wrapped once, without retry ──

  def test_ssl_handshake_failure_wraps_with_sslerror_cause
    http = ScriptedHttp.new([OpenSSL::SSL::SSLError.new("certificate verify failed")])

    error = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.post_stream_json(
        "https://127.0.0.1:1/v1/chat", http_factory: ->(_uri) { http }, max_retries: 2, backoff_base: 0
      ) { |_event| nil }
    end

    refute error.transient?, "streaming.rb deliberately wraps TLS failures as non-transient"
    assert_instance_of OpenSSL::SSL::SSLError, error.cause
    assert Rubik::LLM.transient_error?(error.cause), "the cause must be recognized as a transport hiccup"
    assert_equal 1, http.requests.size, "TLS failures must not be retried by the streaming client"
  end

  def test_ssl_handshake_failure_from_http_factory_wraps_with_sslerror_cause
    factory_calls = 0
    http_factory = lambda do |_uri|
      factory_calls += 1
      raise OpenSSL::SSL::SSLError, "certificate verify failed"
    end

    error = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.post_stream_json(
        "https://127.0.0.1:1/v1/chat", http_factory: http_factory, max_retries: 2, backoff_base: 0
      ) { |_event| nil }
    end

    refute error.transient?, "streaming.rb deliberately wraps TLS failures as non-transient"
    assert_instance_of OpenSSL::SSL::SSLError, error.cause
    assert Rubik::LLM.transient_error?(error.cause), "the cause must be recognized as a transport hiccup"
    assert_equal 1, factory_calls, "TLS failures must not be retried by the streaming client"
  end

  # ── Finding 7: userinfo in invalid-URL errors ─────────────────────────

  def test_invalid_url_error_redacts_userinfo
    error = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.parse_and_validate_uri("ftp://user:DUMMYPASS@api.example.com/v1/chat")
    end
    refute_includes error.message, "DUMMYPASS"
    assert_includes error.message, "[REDACTED]@api.example.com"
  end

  # ── Issue #1382/#587: consumer faults on the post-body flush path ──────

  # The trailing event has no SSE terminator, so it is emitted only by
  # parser.flush after read_body closes. Without a narrow rescue there,
  # the outer rescue wraps the consumer's RuntimeError in a plain
  # non-transient ClientError and FailoverProvider blames the provider.
  def test_flush_consumer_failure_becomes_stream_callback_error
    body = %(data: {"choices":[{"delta":{"content":"Hi"}}]})
    http = ScriptedHttp.new([FakeStreamResponse.new("200", body)])

    error = assert_raises(Rubik::LLM::StreamCallbackError) do
      Rubik::LLM::HTTPClient.post_stream_json(
        "http://127.0.0.1:1/v1/chat", http_factory: ->(_uri) { http }
      ) { |_event| raise "consumer blew up" }
    end

    assert_includes error.message, "consumer blew up"
    assert_equal 1, http.requests.size
  end

  def test_flush_interrupt_propagates_untouched
    body = %(data: {"choices":[{"delta":{"content":"Hi"}}]})
    http = ScriptedHttp.new([FakeStreamResponse.new("200", body)])

    assert_raises(Interrupt) do
      Rubik::LLM::HTTPClient.post_stream_json(
        "http://127.0.0.1:1/v1/chat", http_factory: ->(_uri) { http }
      ) { |_event| raise Interrupt }
    end
    assert_equal 1, http.requests.size
  end

  def test_malformed_url_error_redacts_userinfo_in_parse_exception_message
    error = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.parse_and_validate_uri("ht!tp://user:DUMMYPASS@api.example.com/v1/chat")
    end
    refute_includes error.message, "DUMMYPASS"
  end
end

class TestLLMStreamingPoolParallelism < Minitest::Test
  # Accepts connections and holds each response until every client has
  # connected. A serialized pool can never satisfy the barrier.
  class BarrierServer
    def initialize(client_count)
      @client_count = client_count
      @server = TCPServer.new("127.0.0.1", 0)
      @accepted = Queue.new
      @release = Queue.new
      @thread = Thread.new { run }
      Thread.current.report_on_exception = false
    end

    def port = @server.addr[1]
    def accepted_count = @accepted.size
    def release_clients! = @client_count.times { @release << true }

    def shutdown
      @thread&.kill
      @thread&.join(0.5)
      @server&.close
    rescue StandardError
      nil
    end

    private

    def run
      loop do
        client = @server.accept
        @accepted << true
        Thread.new(client) { |socket| serve(socket) }
      end
    rescue IOError, Errno::EBADF
      nil
    end

    def serve(socket)
      head = +""
      while (line = socket.gets)
        head << line
        break if ["\r\n", "\n"].include?(line)
      end
      length = head[/Content-Length:\s*(\d+)/i, 1].to_i
      socket.read(length) if length.positive?
      @release.pop
      body = '{"ok":true}'
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" \
                   "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      socket.close
    rescue StandardError
      nil
    end
  end

  def setup
    @socket_error = begin
      TCPServer.new("127.0.0.1", 0).close
      nil
    rescue StandardError => e
      e
    end
  end

  def teardown
    Rubik::LLM::ConnectionPool.instance_variable_get(:@pool).clear
  end

  def test_parallel_same_endpoint_calls_do_not_share_one_mutex
    skip("localhost sockets unavailable: #{@socket_error}") if @socket_error

    server = BarrierServer.new(3)
    url = "http://127.0.0.1:#{server.port}/v1/chat"
    threads = 3.times.map do
      Thread.new { Rubik::LLM::HTTPClient.post_json(url, payload: {}) }
    end

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    sleep 0.01 while server.accepted_count < 3 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    observed = server.accepted_count
    server.release_clients!
    results = threads.map(&:value)
    server.shutdown

    assert_equal 3, observed, "all three calls must reach the server concurrently, not queue behind one pooled mutex"
    assert_equal [{ "ok" => true }] * 3, results
  end
end
