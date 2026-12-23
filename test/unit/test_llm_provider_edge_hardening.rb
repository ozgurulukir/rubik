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

  # Issue #1155: empty or truncated SSE error/response.failed frames must
  # raise ClientError instead of being silently dropped as partial success.
  def test_responses_formatter_surfaces_empty_and_truncated_sse_error_events
    formatter = ResponsesFormatter.new

    [
      { type: "error", data: "" },
      { type: "response.failed", data: "   " },
      { type: "error", data: '{"error":{"mes' },
      { type: "response.failed", data: '{"response":{"error":' }
    ].each do |event|
      err = assert_raises(ClientError) { formatter.parse_stream_event(event) }
      assert_includes err.message, "OpenAI Responses error"
      refute err.transient?
    end

    transient_err = assert_raises(ClientError) do
      formatter.parse_stream_event(type: "error", data: "service unavailable")
    end
    assert transient_err.transient?
  end

  # Issue #1155: stream_chat surfaces an empty SSE error frame after partial
  # text instead of succeeding with partial output.
  def test_responses_stream_chat_raises_client_error_on_empty_sse_error_event
    require "rubik/llm/openai_responses"
    require "rubik/llm/sse_parser"

    primary = OpenAIResponsesProvider.new(
      name: "responses", endpoint: "https://api.openai.com/v1/responses",
      model: "gpt-5", api_key: "test-key"
    )
    fallback = FakeProvider.new(nil)
    decorator = FailoverProvider.new(
      primary: primary, primary_key: "primary",
      fallbacks: [["fallback", fallback]],
      circuit_breaker: CircuitBreaker.new
    )

    stub = lambda do |_url, **_kwargs, &on_event|
      on_event.call(type: "response.output_text.delta", data: '{"output_index":0,"delta":"partial"}')
      on_event.call(type: "error", data: "")
    end
    seen = []
    err = assert_raises(ClientError) do
      Rubik::LLM::HTTPClient.stub(:post_stream_json, stub) do
        decorator.stream_chat([{ role: "user", content: "hi" }]) { |chunk| seen << chunk }
      end
    end
    assert_equal "partial", seen.map(&:text_delta).compact.join
    assert_includes err.message, "empty error event"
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

  # Issue #960: Response is the provider-response boundary — scalar or
  # junk-entry tool_calls degrade to no calls instead of crashing
  # #tool_calls? or the stream fallback's #map.
  def test_response_drops_junk_tool_calls
    assert_equal [], Response.new(text: "hi", tool_calls: 42).tool_calls
    refute Response.new(text: "hi", tool_calls: 42).tool_calls?
    assert_equal [], Response.new(text: "hi", tool_calls: "junk").tool_calls
    assert_equal [], Response.new(text: "hi", tool_calls: { "id" => "c1" }).tool_calls
    assert_equal [], Response.new(text: "hi", tool_calls: nil).tool_calls

    valid = { "id" => "c1", "tool" => "calc", "args" => {} }
    res = Response.new(text: "hi", tool_calls: [42, "x", nil, valid])
    assert_equal [valid], res.tool_calls
    assert res.tool_calls?

    # Issue #969: malformed-inside shells drop at the Response boundary
    # too; id-only entries stay (any-of id/tool/name).
    assert_equal [], Response.new(text: "hi", tool_calls: [{}]).tool_calls
    assert_equal [{ "id" => "c1" }], Response.new(text: "hi", tool_calls: [{ "id" => "c1" }]).tool_calls

    # Issue #975: tool_call_id/call_id identity spellings stay too —
    # the same any-of identity set extract_call_id resolves.
    assert_equal [{ "tool_call_id" => "c1", "args" => {} }],
                 Response.new(text: "hi", tool_calls: [{ "tool_call_id" => "c1", "args" => {} }]).tool_calls
    assert_equal [{ call_id: "c1" }], Response.new(text: "hi", tool_calls: [{ call_id: "c1" }]).tool_calls
  end

  def test_stream_fallback_tolerates_junk_tool_calls_in_response
    provider = Class.new(BaseProvider) do
      def complete(_messages, _opts = {})
        Response.new(text: "ok", tool_calls: [42, { "id" => "c1", "tool" => "calc", "args" => {} }])
      end
    end.new

    chunk = provider.stream_chat([{ role: "user", content: "hi" }]).first
    assert_equal 1, chunk.tool_use_delta.size
    assert_equal "calc", chunk.tool_use_delta.first["name"]
  end

  # The fallback renumbers deltas after Response drops junk, while the
  # assembler re-ingests raw tool_calls at wire indexes — a nil-id call
  # after a junk entry would land in two slots and dispatch twice.
  def test_stream_fallback_does_not_double_dispatch_nil_id_call_after_junk_entry
    wire_valid = { "function" => { "name" => "calc", "arguments" => { "x" => 1 } } }
    response = Response.new(
      text: "ok",
      tool_calls: [42, { "tool" => "calc", "args" => { "x" => 1 } }],
      raw: { "message" => { "tool_calls" => [42, wire_valid] } }
    )
    provider = Class.new(BaseProvider) do
      define_method(:complete) { |_messages, _opts = {}| response }
    end.new

    chunks = provider.stream_chat([{ role: "user", content: "hi" }]).to_a
    refute chunks.first.raw["message"].key?("tool_calls"), "fallback chunk raw must not re-ingest tool_calls"

    assembler = Chunk::Assembler.new
    chunks.each { |chunk| assembler.push(chunk) }
    calls = assembler.finish.tool_calls
    assert_equal 1, calls.size
    assert_equal "calc", calls.first["tool"]
    assert_equal({ "x" => 1 }, calls.first["args"])
    assert_equal [42, wire_valid], response.raw["message"]["tool_calls"], "res.raw must not be mutated"
  end

  # Issue #960: raw assembler payloads are untrusted — junk entries, a
  # scalar message, and a non-Hash function skip instead of crashing.
  def test_assembler_raw_tool_calls_tolerate_junk_entries
    assembler = Chunk::Assembler.new
    assembler.push(Chunk.new(raw: { "message" => { "tool_calls" => [42, nil,
                                                                    { "id" => "c1", "function" => { "name" => "calc", "arguments" => "{}" } }] } }))
    assert_equal(["calc"], assembler.finish.tool_calls.map { |tc| tc["tool"] })

    scalar_message = Chunk::Assembler.new
    scalar_message.push(Chunk.new(raw: { "message" => 42 }))
    assert_empty scalar_message.finish.tool_calls

    bad_function = Chunk::Assembler.new
    bad_function.push(Chunk.new(raw: { "message" => { "tool_calls" => [{ "id" => "c1", "function" => 42 }] } }))
    assert_empty bad_function.finish.tool_calls
  end

  # Issue #960: batch provider parsing tolerates junk wire shapes.
  def test_batch_providers_tolerate_junk_tool_calls
    ollama_wire = { "message" => { "content" => "hi",
                                   "tool_calls" => [42, { "id" => "c1", "function" => { "name" => "calc", "arguments" => "{}" } }] } }
    Rubik::LLM::HTTPClient.stub(:post_json, ollama_wire) do
      res = OllamaProvider.new.complete([{ role: "user", content: "hi" }])
      assert_equal "hi", res.text
      assert_equal(["calc"], res.tool_calls.map { |tc| tc["tool"] })
    end

    ollama_scalar = { "message" => { "content" => "hi", "tool_calls" => 42 } }
    Rubik::LLM::HTTPClient.stub(:post_json, ollama_scalar) do
      res = OllamaProvider.new.complete([{ role: "user", content: "hi" }])
      assert_empty res.tool_calls
    end

    openai_wire = { "choices" => [{ "message" => { "content" => "hi",
                                                   "tool_calls" => [nil, { "id" => "c1", "function" => { "name" => "calc", "arguments" => "{}" } }] } }] }
    Rubik::LLM::HTTPClient.stub(:post_json, openai_wire) do
      res = OpenAICompatibleProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
      assert_equal(["calc"], res.tool_calls.map { |tc| tc["tool"] })
    end

    openai_scalar = { "choices" => [{ "message" => { "content" => "hi", "tool_calls" => "junk" } }] }
    Rubik::LLM::HTTPClient.stub(:post_json, openai_scalar) do
      res = OpenAICompatibleProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
      assert_empty res.tool_calls
    end
  end

  # Issue #960 (same family): junk Anthropic content blocks degrade to
  # the valid blocks instead of crashing on b["type"].
  def test_anthropic_batch_tolerates_junk_content_blocks
    wire = { "content" => [42, { "type" => "text", "text" => "hi" }, nil] }
    Rubik::LLM::HTTPClient.stub(:post_json, wire) do
      res = AnthropicProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
      assert_equal "hi", res.text
      assert_empty res.tool_calls
    end

    Rubik::LLM::HTTPClient.stub(:post_json, { "content" => 42 }) do
      res = AnthropicProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
      assert_equal "", res.text
    end
  end

  # Issue #968: adjacent scalar shapes (message/choices/choice/usage and
  # non-Hash top levels) degrade to an empty response instead of crashing
  # on dig/Integer#[] before the tool_calls guards run. #raw is preserved.
  def test_batch_providers_tolerate_scalar_adjacent_shapes
    Rubik::LLM::HTTPClient.stub(:post_json, { "message" => 42 }) do
      res = OllamaProvider.new.complete([{ role: "user", content: "hi" }])
      assert_equal "", res.text
      assert_empty res.tool_calls
      assert_equal({ "message" => 42 }, res.raw, "raw payload must be preserved verbatim")
    end

    [[42], nil, "junk"].each do |top|
      Rubik::LLM::HTTPClient.stub(:post_json, top) do
        res = OllamaProvider.new.complete([{ role: "user", content: "hi" }])
        assert_equal "", res.text
        assert_same top, res.raw
      end
    end

    [{ "choices" => 42 }, { "choices" => [42] }, { "choices" => [{ "message" => 42 }] }].each do |wire|
      Rubik::LLM::HTTPClient.stub(:post_json, wire) do
        res = OpenAICompatibleProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
        assert_equal "", res.text
        assert_empty res.tool_calls
      end
    end

    [[42], nil, "junk"].each do |top|
      Rubik::LLM::HTTPClient.stub(:post_json, top) do
        res = OpenAICompatibleProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
        assert_equal "", res.text
        assert_empty res.tool_calls
        assert_same top, res.raw
      end
    end

    scalar_usage = { "choices" => [{ "message" => { "content" => "hi" } }], "usage" => 42 }
    Rubik::LLM::HTTPClient.stub(:post_json, scalar_usage) do
      res = OpenAICompatibleProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
      assert_equal "hi", res.text
    end

    [[{ "type" => "text", "text" => "hi" }], 42, nil].each do |top|
      Rubik::LLM::HTTPClient.stub(:post_json, top) do
        res = AnthropicProvider.new(api_key: "sk-test").complete([{ role: "user", content: "hi" }])
        assert_equal "", res.text
        assert_empty res.tool_calls
        assert_same top, res.raw
      end
    end
  end

  # Issue #968: a usage-only OpenAI streaming chunk whose choices is
  # scalar still surfaces usage and finishes instead of dropping the
  # chunk (scalar choices degrade to no choices, not to no chunk).
  def test_openai_streaming_usage_only_chunk_with_scalar_choices_preserves_usage_and_finishes
    formatter = Rubik::LLM::OpenAIFormatter.new
    ["junk", 42].each do |scalar_choices|
      data = JSON.generate(
        "choices" => scalar_choices,
        "usage" => { "prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15 }
      )
      chunk = formatter.parse_stream_event(type: "message", data: data)
      assert_kind_of Chunk, chunk
      assert chunk.done?
      assert_equal 10, chunk.usage[:input_tokens]
      assert_equal 5, chunk.usage[:output_tokens]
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
