# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "rubik/llm/chunk_assembler"
require "rubik/llm/failover_provider"
require "rubik/llm/circuit_breaker"
require "rubik/llm/in_band_error"
require "rubik/llm/router"
require "rubik/llm/anthropic"
require "rubik/llm/openai_compatible"
require "rubik/llm/ollama"
require "rubik/llm/responses_formatter"

# Issues #908 and #910: the provider edge must have one spelling of "no
# tool-call id" and must classify in-band provider errors so failover works
# when a gateway reports an outage inside an HTTP 200 body.
class TestLLMProviderEdgeHardening < Minitest::Test
  include Rubik::LLM

  # ---------- #908: empty tool-call ids ----------

  def test_empty_delta_id_does_not_block_a_later_real_id
    assembler = Chunk::Assembler.new
    assembler.push(Chunk.new(tool_use_delta: { "index" => 0, "id" => "", "tool" => "calc", "arguments_delta" => "{}" }))
    assembler.push(Chunk.new(tool_use_delta: { "index" => 0, "id" => "call_real", "tool" => "calc", "arguments_delta" => "" }))

    assert_equal "call_real", assembler.finish.tool_calls.first["id"]
  end

  def test_whitespace_only_id_is_missing
    assembler = Chunk::Assembler.new
    assembler.push(Chunk.new(tool_use_delta: { "index" => 0, "id" => "   ", "tool" => "calc", "arguments_delta" => "{}" }))

    assert_nil assembler.finish.tool_calls.first["id"]
  end

  def test_empty_string_id_does_not_shadow_a_symbol_key_id_in_a_delta
    assembler = Chunk::Assembler.new
    assembler.push(Chunk.new(tool_use_delta: { "index" => 0, "id" => "", :id => "call_real", "tool" => "calc", "arguments_delta" => "{}" }))

    assert_equal "call_real", assembler.finish.tool_calls.first["id"]
  end

  def test_empty_string_id_does_not_shadow_a_symbol_key_id_in_complete_fallback
    provider = Class.new(BaseProvider) do
      def complete(_messages, _opts = {})
        Response.new(text: "ok", tool_calls: [{ "id" => "", :id => "call_real", "tool" => "calc", "args" => {} }])
      end
    end.new

    chunk = provider.stream_chat([{ role: "user", content: "hi" }]).first
    assert_equal "call_real", chunk.tool_use_delta.first["id"]
  end

  def test_complete_fallback_normalizes_empty_id
    provider = Class.new(BaseProvider) do
      def complete(_messages, _opts = {})
        Response.new(text: "ok", tool_calls: [{ "id" => "", "tool" => "calc", "args" => {} }])
      end
    end.new

    chunk = provider.stream_chat([{ role: "user", content: "hi" }]).first
    assert_nil chunk.tool_use_delta.first["id"]
  end

  def test_content_block_start_raises_the_suspected_second_call_diagnostic
    seen = []
    assembler = Chunk::Assembler.new(on_suspected_second_call: ->(tool, fragment) { seen << [tool, fragment] })
    assembler.push(Chunk.new(tool_use_delta: { "index" => 0, "id" => "call_a", "tool" => "calc", "arguments_delta" => '{"x":1}' }))
    raw = { "type" => "content_block_start", "index" => 0,
            "content_block" => { "type" => "tool_use", "id" => "call_b", "name" => "other" } }
    assembler.push(Chunk.new(raw: raw))

    assert_equal 1, seen.size
    assert_equal "calc", seen.first.first
  end

  def test_empty_id_rows_at_distinct_indexes_both_dispatch
    assembler = Chunk::Assembler.new
    assembler.push(Chunk.new(tool_use_delta: { "index" => 0, "id" => "", "tool" => "calc", "arguments_delta" => '{"x":1}' }))
    assembler.push(Chunk.new(tool_use_delta: { "index" => 1, "id" => "", "tool" => "calc", "arguments_delta" => '{"x":2}' }))

    assert_equal 2, assembler.finish.tool_calls.size
  end

  def test_router_keyword_pattern_is_not_public_api
    assert_raises(NoMethodError) { Router.keyword_pattern(["plan"]) }
  end

  # ---------- #910: in-band error classification ----------

  def test_in_band_status_and_type_classification
    assert InBandError.transient?({ "status" => 503, "type" => "overloaded_error" })
    assert InBandError.transient?({ "status" => "429" })
    assert InBandError.transient?({ "code" => "rate_limit_exceeded" })
    assert InBandError.transient?(%({"error":"service unavailable"}))
    assert InBandError.transient?({ "type" => "api_error" })
    assert InBandError.transient?({ "error" => { "code" => 429 } })
    assert InBandError.transient?({ "code" => "gateway_timeout" })
    assert InBandError.transient?({ "code" => "read_timeout" })
    assert InBandError.transient?({ "code" => "too_many_requests" })
    assert InBandError.transient?({ "code" => "bad_gateway" })
    assert InBandError.transient?({ "error" => "service unavailable" })
    refute InBandError.transient?({ "error" => "invalid request" })
    assert InBandError.transient?({ "type" => "server_error", "error" => { "message" => "busy" } })
    refute InBandError.transient?({ "status" => 400, "type" => "invalid_request_error" })
    refute InBandError.transient?({ "type" => "authentication_error" })
    refute InBandError.transient?({ "code" => "unsupported_timeout_value" })
    refute InBandError.transient?({})
  end

  def test_openai_batch_in_band_503_is_transient
    response = { "error" => { "status" => 503, "type" => "overloaded_error", "message" => "Overloaded" } }
    Rubik::LLM::HTTPClient.stub :post_json, response do
      error = assert_raises(ClientError) do
        OpenAICompatibleProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
      end
      assert error.transient?
    end
  end

  def test_openai_batch_in_band_400_stays_permanent
    response = { "error" => { "status" => 400, "type" => "invalid_request_error", "message" => "bad" } }
    Rubik::LLM::HTTPClient.stub :post_json, response do
      error = assert_raises(ClientError) do
        OpenAICompatibleProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
      end
      refute error.transient?
    end
  end

  def test_ollama_batch_in_band_503_is_transient
    Rubik::LLM::HTTPClient.stub :post_json, { "error" => { "status" => 503, "message" => "busy" } } do
      error = assert_raises(ClientError) do
        OllamaProvider.new.complete([{ role: "user", content: "hi" }])
      end
      assert error.transient?
    end
  end

  def test_anthropic_batch_in_band_503_is_transient
    response = { "type" => "error", "error" => { "type" => "overloaded_error", "status" => 503, "message" => "Overloaded" } }
    Rubik::LLM::HTTPClient.stub :post_json, response do
      error = assert_raises(ClientError) do
        AnthropicProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
      end
      assert error.transient?
      assert_equal "Overloaded", error.message
    end
  end

  def test_streaming_formatters_classify_in_band_errors
    openai = Rubik::LLM::OpenAIFormatter.new
    error = assert_raises(ClientError) do
      openai.parse_stream_event(type: "message", data: '{"error":{"status":503,"message":"busy"}}')
    end
    assert error.transient?

    anthropic = Rubik::LLM::AnthropicFormatter.new
    error = assert_raises(ClientError) do
      anthropic.parse_stream_event(type: "error", data: '{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}')
    end
    assert error.transient?

    ollama = Rubik::LLM::OllamaFormatter.new
    error = assert_raises(ClientError) do
      ollama.parse_stream_event(data: '{"error":{"status":503,"message":"busy"}}')
    end
    assert error.transient?
  end

  def test_responses_formatter_classifies_in_band_errors
    formatter = ResponsesFormatter.new
    nested_failure = {
      "type" => "response.failed",
      "response" => {
        "status" => "failed",
        "error" => { "code" => "server_error", "status" => 503, "message" => "busy" }
      }
    }
    error = assert_raises(ClientError) do
      formatter.parse_stream_event(type: "response.failed", data: JSON.generate(nested_failure))
    end
    assert error.transient?

    error = assert_raises(ClientError) do
      formatter.parse_response({ "error" => { "status" => 400, "message" => "bad" } })
    end
    refute error.transient?
  end

  # ---------- #910: failover behavior ----------

  class FakeProvider < Rubik::LLM::BaseProvider
    attr_reader :calls

    def initialize(error)
      super()
      @error = error
      @calls = 0
    end

    def complete(_messages, _opts = {})
      @calls += 1
      raise @error if @error

      Rubik::LLM::Response.new(text: "ok")
    end
  end

  def test_permanent_error_from_a_fallback_continues_to_the_next_fallback
    breaker = CircuitBreaker.new
    primary = FakeProvider.new(ClientError.new("boom", transient: true))
    fallback_one = FakeProvider.new(ClientError.new("bad key", transient: false))
    fallback_two = FakeProvider.new(nil)
    decorator = FailoverProvider.new(
      primary: primary, primary_key: "primary",
      fallbacks: [["fallback_one", fallback_one], ["fallback_two", fallback_two]],
      circuit_breaker: breaker
    )

    assert_equal "ok", decorator.complete([{ role: "user", content: "hi" }]).text
    assert_equal 1, fallback_two.calls
  end

  def test_permanent_primary_error_still_does_not_fail_over
    breaker = CircuitBreaker.new
    primary = FakeProvider.new(ClientError.new("bad key", transient: false))
    fallback = FakeProvider.new(nil)
    decorator = FailoverProvider.new(
      primary: primary, primary_key: "primary",
      fallbacks: [["fallback", fallback]], circuit_breaker: breaker
    )

    assert_raises(ClientError) { decorator.complete([{ role: "user", content: "hi" }]) }
    assert_equal 0, fallback.calls
  end

  def test_permanent_error_from_the_last_fallback_raises
    breaker = CircuitBreaker.new
    primary = FakeProvider.new(ClientError.new("boom", transient: true))
    fallback = FakeProvider.new(ClientError.new("bad key", transient: false))
    decorator = FailoverProvider.new(
      primary: primary, primary_key: "primary",
      fallbacks: [["fallback", fallback]], circuit_breaker: breaker
    )

    assert_raises(ClientError) { decorator.complete([{ role: "user", content: "hi" }]) }
    assert_equal 1, fallback.calls
  end

  class FakeStreamProvider < Rubik::LLM::BaseProvider
    attr_reader :calls

    def initialize(error)
      super()
      @error = error
      @calls = 0
    end

    def stream_chat(_messages, _opts = {})
      @calls += 1
      raise @error if @error

      [Rubik::LLM::Chunk.new(text_delta: "ok", done: true)].each
    end
  end

  def test_stream_permanent_error_from_a_fallback_continues_to_the_next_fallback
    breaker = CircuitBreaker.new
    primary = FakeStreamProvider.new(ClientError.new("boom", transient: true))
    fallback_one = FakeStreamProvider.new(ClientError.new("bad key", transient: false))
    fallback_two = FakeStreamProvider.new(nil)
    decorator = FailoverProvider.new(
      primary: primary, primary_key: "primary",
      fallbacks: [["fallback_one", fallback_one], ["fallback_two", fallback_two]],
      circuit_breaker: breaker
    )

    chunks = decorator.stream_chat([{ role: "user", content: "hi" }]).to_a
    assert_equal ["ok"], chunks.map(&:text_delta)
    assert_equal 1, fallback_two.calls
  end

  def test_stream_permanent_error_from_the_last_fallback_raises
    breaker = CircuitBreaker.new
    primary = FakeStreamProvider.new(ClientError.new("boom", transient: true))
    fallback = FakeStreamProvider.new(ClientError.new("bad key", transient: false))
    decorator = FailoverProvider.new(
      primary: primary, primary_key: "primary",
      fallbacks: [["fallback", fallback]], circuit_breaker: breaker
    )

    assert_raises(ClientError) do
      decorator.stream_chat([{ role: "user", content: "hi" }]) { |_chunk| nil }
    end
    assert_equal 1, fallback.calls
  end

  def test_request_id_is_written_to_debug_log
    breaker = CircuitBreaker.new
    primary = FakeProvider.new(ClientError.new("boom", transient: true, request_id: "req-42"))
    fallback = FakeProvider.new(nil)
    decorator = FailoverProvider.new(
      primary: primary, primary_key: "primary",
      fallbacks: [["fallback", fallback]], circuit_breaker: breaker
    )

    logged = []
    Rubik::Log.stub(:debug, ->(area, message) { logged << "#{area}: #{message}" }) do
      decorator.complete([{ role: "user", content: "hi" }])
    end
    assert logged.any? { |line| line.include?("req-42") }, "request id must appear on a debug line"
  end

  def test_zero_cooldown_leaves_the_breaker_effectively_disabled
    now = 0
    breaker = CircuitBreaker.new(threshold: 1, cooldown_seconds: 0, clock: -> { now })
    breaker.record_failure("primary")
    now = 1

    refute breaker.open?("primary"), "cooldown_seconds: 0 must allow the next attempt immediately"
  end

  def test_router_explicit_provider_key_uses_the_failover_seam_and_keeps_the_model
    calls = []
    registered = FakeProvider.new(nil)
    def registered.model = "qwen2.5-coder:7b"
    resolved = FakeProvider.new(nil)
    registry = Object.new
    registry.define_singleton_method(:get) { |name| name == "ollama" ? registered : nil }
    registry.define_singleton_method(:get_for) do |spec|
      calls << spec
      resolved
    end
    router = Router.new(config: nil, registry: registry)

    router.stream_chat([{ role: "user", content: "hi" }], provider: "ollama") { |_chunk| nil }
    assert_equal [{ "provider" => "ollama", "name" => "qwen2.5-coder:7b" }], calls
  end

  def test_router_ready_provider_object_bypasses_the_registry
    provider = FakeProvider.new(nil)
    registry = Object.new
    registry.define_singleton_method(:get_for) { |_spec| flunk "a ready provider object must bypass the registry" }
    router = Router.new(config: nil, registry: registry)

    router.stream_chat([{ role: "user", content: "hi" }], provider: provider) { |_chunk| nil }
  end

  # Issue #938 follow-up: when every tool definition is junk the formatters
  # return [], so providers must omit the tools key entirely instead of
  # sending `"tools": []` to strict endpoints. Valid tools still ride along.
  def test_providers_omit_tools_when_all_tool_definitions_are_junk
    providers = {
      openai: OpenAICompatibleProvider.new(endpoint: "https://api.openai.com/v1", api_key: "sk-test", model: "gpt-4o"),
      anthropic: AnthropicProvider.new(api_key: "sk-test"),
      ollama: OllamaProvider.new,
      responses: OpenAIResponsesProvider.new(endpoint: "https://api.openai.com/v1/responses", api_key: "sk-test", model: "gpt-5")
    }
    valid_tools = [{ name: "calc", description: "d", params_schema: { type: "object", properties: {} } }]

    capture_io do
      providers.each do |name, provider|
        [:complete, :stream_chat].each do |method|
          junk_payload = capture_provider_payload(provider, method, tools: ["junk", nil])
          refute junk_payload.key?(:tools), "#{name} #{method} must omit tools when all definitions are junk"

          valid_payload = capture_provider_payload(provider, method, tools: valid_tools)
          assert valid_payload[:tools].is_a?(Array) && !valid_payload[:tools].empty?,
                 "#{name} #{method} must still send valid tools"
        end
      end
    end
  end

  def capture_provider_payload(provider, method, opts)
    payloads = []
    stub = lambda do |_url, **kwargs, &_block|
      payloads << kwargs[:payload]
      {}
    end
    Rubik::LLM::HTTPClient.stub(:post_json, stub) do
      Rubik::LLM::HTTPClient.stub(:post_stream_json, stub) do
        if method == :complete
          provider.complete([{ role: "user", content: "hi" }], opts)
        else
          provider.stream_chat([{ role: "user", content: "hi" }], opts) { |_chunk| nil }
        end
      end
    end
    payloads.first
  end
end
