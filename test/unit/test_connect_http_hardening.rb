# frozen_string_literal: true

require_relative "../test_helper"
require "minitest/mock"
require "rubik/connect/http"

# Issue #675: the connect wizard's GET helper must follow a bounded number of
# same-scheme-or-upgrade redirects, strip credentials across hosts and cap the
# body it reads. All HTTP happens through in-memory fakes at the transport
# boundary — no sockets are opened.
class TestConnectHttpHardening < Minitest::Test
  FakeResponse = Struct.new(:code, :body, :headers) do
    def [](name)
      headers[name]
    end
  end

  # Net::HTTPHeader#to_hash exposes header values as arrays; Location must
  # still resolve through that shape.
  class NetStyleResponse
    def initialize(code, body, headers)
      @code = code
      @body = body
      @headers = headers
    end

    attr_reader :code, :body

    def to_hash = @headers.transform_values { |value| Array(value) }
  end

  class FakeHttp
    attr_reader :requests

    def initialize(responses)
      @responses = responses
      @requests = []
    end

    def use_ssl=(_value); end

    def open_timeout=(_value); end

    def read_timeout=(_value); end

    def request(req)
      @requests << req
      response = @responses.shift
      raise "no fake response left" unless response

      block_given? ? yield(response) : response
    end
  end

  def stub_http(responses)
    fake = FakeHttp.new(responses)
    Net::HTTP.stub(:new, ->(_host, _port) { fake }) { yield fake }
  end

  # Real Net::HTTP yields the response but RETURNS it, not the block's value.
  # The in-memory fake above returns the block value, so this pair exercises
  # the real contract without opening a socket.
  class BlockStyleResponse
    attr_reader :code

    def initialize(code, chunks, headers = {})
      @code = code
      @chunks = chunks
      @headers = headers
    end

    def read_body(&)
      @chunks.each(&)
    end

    def [](name)
      @headers[name]
    end

    def to_hash
      @headers.transform_values { |value| Array(value) }
    end
  end

  class BlockStyleHttp
    def initialize(responses)
      @responses = responses
    end

    def use_ssl=(_value); end
    def open_timeout=(_value); end
    def read_timeout=(_value); end

    def request(_req)
      response = @responses.shift
      yield response if block_given?
      response
    end
  end

  # A response whose read_body yields chunks without sleeping; the injected
  # clock advances per call so the total-deadline path is deterministic.
  class ChunkedResponse
    attr_reader :code, :body

    def initialize(code, chunks, headers = {})
      @code = code
      @body = nil # read_body is the source; #body only satisfies the transport guard
      @chunks = chunks
      @headers = headers
    end

    def read_body(&)
      @chunks.each(&)
    end

    def [](name)
      @headers[name]
    end

    def to_hash
      @headers.transform_values { |value| Array(value) }
    end
  end

  class RecordingHttp
    attr_reader :read_timeouts

    def initialize(responses)
      @responses = responses
      @read_timeouts = []
    end

    def use_ssl=(_value); end
    def open_timeout=(_value); end

    def read_timeout=(value)
      @read_timeouts << value
    end

    def request(_req)
      response = @responses.shift
      yield response if block_given?
      response
    end
  end

  def test_get_json_reads_body_with_real_net_http_block_semantics
    response = BlockStyleResponse.new("200", ['{"ok":true}'])
    Net::HTTP.stub(:new, ->(_host, _port) { BlockStyleHttp.new([response]) }) do
      result = Rubik::Connect::Http.get_json("https://gw.example.com/v1/models")
      assert result[:ok]
      assert_equal true, result[:json]["ok"]
    end
  end

  def test_get_json_follows_redirect_and_parses_final_body
    responses = [
      FakeResponse.new("301", "", { "location" => "https://gw.example.com/v1/models" }),
      FakeResponse.new("200", '{"data":[]}', {})
    ]

    stub_http(responses) do |fake|
      result = Rubik::Connect::Http.get_json("http://gw.example.com/v1/models")

      assert result[:ok]
      assert_equal({ "data" => [] }, result[:json])
      assert_equal 2, fake.requests.size
    end
  end

  def test_get_json_follows_redirect_with_net_http_style_headers
    responses = [
      NetStyleResponse.new("302", "", { "location" => "https://gw.example.com/v1/models" }),
      NetStyleResponse.new("200", '{"data":[]}', {})
    ]

    stub_http(responses) do |fake|
      result = Rubik::Connect::Http.get_json("http://gw.example.com/v1/models")

      assert result[:ok]
      assert_equal 2, fake.requests.size
    end
  end

  def test_get_json_strips_authorization_on_cross_host_redirect
    responses = [
      FakeResponse.new("302", "", { "location" => "https://other.example.net/v1/models" }),
      FakeResponse.new("200", '{"data":[]}', {})
    ]

    stub_http(responses) do |fake|
      Rubik::Connect::Http.get_json("https://first.example.com/v1/models",
                                    headers: { "Authorization" => "Bearer DUMMY-TOKEN", "X-Title" => "Rubik" })

      assert_equal "Bearer DUMMY-TOKEN", fake.requests.first["Authorization"]
      assert_nil fake.requests.last["Authorization"]
      assert_equal "Rubik", fake.requests.last["X-Title"]
    end
  end

  def test_get_json_bounds_redirect_count
    calls = 0
    fetcher = lambda do |_uri|
      calls += 1
      FakeResponse.new("307", "", { "location" => "https://gw.example.com/v1/models" })
    end

    result = Rubik::Connect::Http.get_json("https://gw.example.com/v1/models", fetcher: fetcher, max_redirects: 2)

    refute result[:ok]
    assert_equal :http_error, result[:reason]
    assert_equal 3, calls, "initial request plus at most two redirects"
  end

  def test_get_json_caps_response_body
    fetcher = lambda do |_uri|
      FakeResponse.new("200", "x" * 4096, {})
    end

    result = Rubik::Connect::Http.get_json("https://gw.example.com/v1/models", fetcher: fetcher, max_body_bytes: 64)

    refute result[:ok]
    assert_equal :bad_response, result[:reason]
    assert_includes result[:error], "exceeds"
  end

  def test_get_json_does_not_follow_https_to_http_downgrade
    calls = 0
    fetcher = lambda do |_uri|
      calls += 1
      FakeResponse.new("301", "", { "location" => "http://gw.example.com/v1/models" })
    end

    result = Rubik::Connect::Http.get_json("https://gw.example.com/v1/models", fetcher: fetcher)

    refute result[:ok]
    assert_equal 1, calls
  end

  # Issue #1024: a slow-drip body (read_timeout resets per chunk) used to
  # hold the wizard open indefinitely. One shared monotonic budget stops it.
  def test_slow_drip_body_is_bounded_by_the_total_deadline
    ticks = 0
    clock = lambda do
      ticks += 1
      ticks * 0.1
    end
    chunks = Array.new(20) { "x" }

    result = Rubik::Connect::Http.get_json(
      "https://gw.example.com/v1/models",
      fetcher: ->(_uri) { ChunkedResponse.new("200", chunks) },
      total_timeout: 0.15,
      clock: clock
    )

    refute result[:ok]
    assert_equal :unreachable, result[:reason]
    assert_equal "timeout", result[:error]
    assert_operator ticks, :<, 20, "must stop reading before consuming all chunks"
  end

  def test_redirect_chain_shares_one_total_deadline
    calls = 0
    ticks = 0
    clock = lambda do
      ticks += 1
      ticks * 0.1
    end
    fetcher = lambda do |_uri|
      calls += 1
      ChunkedResponse.new("302", [], { "location" => "https://gw.example.com/next" })
    end

    result = Rubik::Connect::Http.get_json(
      "https://gw.example.com/v1/models",
      fetcher: fetcher, total_timeout: 0.25, clock: clock
    )

    refute result[:ok]
    assert_equal :unreachable, result[:reason]
    assert_equal "timeout", result[:error]
    assert_operator calls, :<, 4, "deadline must stop the chain before the redirect cap"
  end

  def test_real_net_http_read_timeout_is_clamped_to_remaining_budget
    fake = RecordingHttp.new([FakeResponse.new("200", '{"ok":true}', {})])
    Net::HTTP.stub(:new, ->(_host, _port) { fake }) do
      result = Rubik::Connect::Http.get_json(
        "https://gw.example.com/v1/models", timeout: 10, deadline: 3.0, clock: -> { 1.0 }
      )

      assert result[:ok]
      assert_equal 2.0, fake.read_timeouts.first
    end
  end
end
