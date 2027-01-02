# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/llm/chunk_assembler"
require "rubik/llm/empty_response_log"

# Issue #1390: empty provider responses must leave a payload-free warn record
# at the single Response-finalization seam (both #complete and streaming end).
class TestLLMEmptyResponseLog < Minitest::Test
  CONTEXT = { provider: "openai", model: "gpt-5", request: [{ role: "user", content: "secret prompt" }] }.freeze

  def setup
    Rubik::Log.reset_warn_once!
  end

  def teardown
    Rubik::Log.reset_warn_once!
  end

  def capture_warnings(&)
    captured = []
    Rubik::Log.stub(:warn, ->(channel, message) { captured << [channel, message] }, &)
    captured
  end

  def test_empty_complete_response_logs_expected_fields_without_payload
    warnings = capture_warnings do
      Rubik::LLM::Response.new(
        text: "   ",
        usage: { input_tokens: 12, output_tokens: 0 },
        raw: { "model" => "gpt-5", "choices" => [{ "finish_reason" => "stop" }] },
        empty_response_context: CONTEXT
      )
    end

    assert_equal 1, warnings.size
    channel, message = warnings.first
    assert_equal :llm, channel
    assert_includes message, "provider=openai"
    assert_includes message, "model=gpt-5"
    assert_includes message, "stop_reason=stop"
    assert_includes message, "usage=input=12,output=0"
    assert_includes message, "chunks=n/a"
    assert_match(/request=[0-9a-f]{12}/, message)
    refute_includes message, "secret prompt"
  end

  def test_non_empty_response_emits_nothing
    warnings = capture_warnings do
      Rubik::LLM::Response.new(text: "hello", empty_response_context: CONTEXT)
    end

    assert_empty warnings
  end

  def test_tool_call_only_response_emits_nothing
    warnings = capture_warnings do
      Rubik::LLM::Response.new(
        text: "",
        tool_calls: [{ "id" => "call_1", "tool" => "ls", "args" => {} }],
        empty_response_context: CONTEXT
      )
    end

    assert_empty warnings
  end

  def test_reasoning_only_response_emits_nothing
    warnings = capture_warnings do
      Rubik::LLM::Response.new(
        text: "",
        thought: "internal reasoning",
        reasoning_blocks: [{ "type" => "thinking", "thinking" => "internal" }],
        empty_response_context: CONTEXT
      )
    end

    assert_empty warnings
  end

  def test_zero_chunk_stream_logs_chunk_count
    warnings = capture_warnings do
      Rubik::LLM::ChunkAssembler.build([], empty_response_context: CONTEXT)
    end

    assert_equal 1, warnings.size
    assert_includes warnings.first.last, "chunks=0"
    assert_includes warnings.first.last, "stop_reason=unknown"
  end

  def test_contentless_stream_chunks_log_stop_reason_and_chunk_count
    chunks = [
      Rubik::LLM::Chunk.new(done: false, usage: { input_tokens: 5, output_tokens: 0 }),
      Rubik::LLM::Chunk.new(done: true, raw: { "choices" => [{ "finish_reason" => "content_filter" }] })
    ]
    warnings = capture_warnings do
      Rubik::LLM::ChunkAssembler.build(chunks, empty_response_context: CONTEXT)
    end

    assert_equal 1, warnings.size
    assert_includes warnings.first.last, "chunks=2"
    assert_includes warnings.first.last, "stop_reason=content_filter"
    assert_includes warnings.first.last, "usage=input=5,output=0"
  end

  def test_stream_with_text_emits_nothing
    warnings = capture_warnings do
      Rubik::LLM::ChunkAssembler.build(
        [Rubik::LLM::Chunk.new(text_delta: "hi"), Rubik::LLM::Chunk.new(done: true)],
        empty_response_context: CONTEXT
      )
    end

    assert_empty warnings
  end

  def test_stream_manager_passes_provider_identity
    provider = Struct.new(:name, :model).new("anthropic", "claude-sonnet-4")
    budget = Object.new
    def budget.estimate_tokens_from_history = 100
    deps = Struct.new(:provider, :history, :budget_manager).new(provider, [{ role: "user", content: "hello" }], budget)
    manager = Rubik::Orchestrator::StreamManager.new(deps)

    warnings = capture_warnings do
      manager.build_response_from_chunks([])
    end

    assert_equal 1, warnings.size
    assert_includes warnings.first.last, "provider=anthropic"
    assert_includes warnings.first.last, "model=claude-sonnet-4"
  end

  def test_warn_once_suppresses_repeated_empty_responses_for_same_provider_model
    warnings = capture_warnings do
      2.times { Rubik::LLM::Response.new(text: "", empty_response_context: CONTEXT) }
    end

    assert_equal 1, warnings.size
  end

  def test_request_digest_is_content_blind
    first = Rubik::LLM::EmptyResponseLog.request_digest([{ role: "user", content: "aaaa" }])
    second = Rubik::LLM::EmptyResponseLog.request_digest([{ role: "user", content: "bbbb" }])

    assert_equal first, second
  end

  def test_invalid_encoding_stop_reason_does_not_raise
    bad_reason = "\xFF".dup.force_encoding("UTF-8")
    warnings = capture_warnings do
      Rubik::LLM::Response.new(
        text: "",
        raw: { "stop_reason" => bad_reason, "choices" => [{ "finish_reason" => bad_reason }] },
        empty_response_context: CONTEXT
      )
      Rubik::LLM::Response.new(
        text: "",
        raw: { "choices" => [{ "finish_reason" => bad_reason }] },
        empty_response_context: CONTEXT.merge(model: "other-model")
      )
    end

    assert_equal 2, warnings.size
    assert_includes warnings.first.last, "stop_reason=unknown"
  end

  def test_warn_once_failure_does_not_raise
    response = Rubik::Log.stub(:warn_once, ->(*) { raise "logger down" }) do
      Rubik::LLM::Response.new(text: "", empty_response_context: CONTEXT)
    end

    assert_equal "", response.text
  end

  def test_provider_normalization_converges_batch_and_stream_keys
    warnings = capture_warnings do
      Rubik::LLM::Response.new(text: "", empty_response_context: CONTEXT.merge(provider: "OpenAI"))
      Rubik::LLM::Response.new(text: "", empty_response_context: CONTEXT.merge(provider: " openai\u00A0 "))
    end

    assert_equal 1, warnings.size
    assert_includes warnings.first.last, "provider=openai"
  end

  def test_nil_provider_and_model_log_unknown
    warnings = capture_warnings do
      Rubik::LLM::Response.new(text: "", empty_response_context: CONTEXT.merge(provider: nil, model: nil))
    end

    assert_equal 1, warnings.size
    assert_includes warnings.first.last, "provider=unknown"
    assert_includes warnings.first.last, "model=unknown"
  end

  def test_blank_provider_logs_unknown
    warnings = capture_warnings do
      Rubik::LLM::Response.new(text: "", empty_response_context: CONTEXT.merge(provider: " \u00A0 "))
    end

    assert_equal 1, warnings.size
    assert_includes warnings.first.last, "provider=unknown"
  end

  def test_whitespace_only_thought_logs
    warnings = capture_warnings do
      Rubik::LLM::Response.new(text: "", thought: "   ", empty_response_context: CONTEXT)
    end

    assert_equal 1, warnings.size
  end

  def test_thought_only_response_emits_nothing
    warnings = capture_warnings do
      Rubik::LLM::Response.new(text: "", thought: "internal reasoning", empty_response_context: CONTEXT)
    end

    assert_empty warnings
  end
end
