# frozen_string_literal: true

require_relative "../test_helper"
require "socket"
require "json"
require "rubik/llm/client"
require "rubik/llm/formatter"
require "rubik/llm/anthropic"
# Issue #674: parser/formatter edge cases in LLM streaming.
class TestLLMStreamingEdgeCases < Minitest::Test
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

  # ── Finding 1: large plain (non-SSE) bodies ────────────────────────────

  def test_large_plain_json_body_is_kept_whole_for_the_fallback
    pad = "x" * (200 * 1024)
    body = %({"message":{"content":"#{pad}"},"tail_marker":"END_OF_BODY"})

    parser = Rubik::LLM::SSEParser.new
    assert_empty parser.feed(body)
    events = parser.flush

    assert_equal 1, events.size
    assert_equal body.bytesize, events[0][:data].bytesize
    assert_equal "END_OF_BODY", JSON.parse(events[0][:data])["tail_marker"]
  end

  def test_large_plain_json_body_survives_post_stream_json
    pad = "y" * (200 * 1024)
    body = %({"message":{"content":"#{pad}"},"tail_marker":"END_OF_BODY"})
    formatter = Rubik::LLM::OllamaFormatter.new

    chunks, = stream_with([FakeStreamResponse.new("200", body)], formatter: formatter)

    texts = chunks.map(&:text_delta).compact
    assert_equal 1, texts.size
    assert_equal pad, texts[0], "the whole non-SSE body must reach the formatter"
  end

  def test_keepalive_only_streams_keep_the_small_raw_body_cap
    parser = Rubik::LLM::SSEParser.new
    1000.times { parser.feed(": keepalive #{'z' * 100}\n\n") }

    raw_size = parser.instance_variable_get(:@raw_body).bytesize
    assert_operator raw_size, :<=, Rubik::LLM::SSEParser::MAX_RAW_BODY_BYTES
  end

  # ── Finding 2: provider errors inside an HTTP 200 stream ──────────────

  def test_anthropic_in_stream_error_surfaces_as_client_error
    body = %(event: error\ndata: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}\n\n)
    formatter = Rubik::LLM::AnthropicFormatter.new

    error = assert_raises(Rubik::LLM::ClientError) do
      stream_with([FakeStreamResponse.new("200", body)], formatter: formatter)
    end

    assert_equal "Overloaded", error.message
    refute_kind_of Rubik::LLM::StreamCallbackError, error
  end

  def test_ollama_in_stream_error_surfaces_as_client_error
    body = %({"error":"model not found"}\n)
    formatter = Rubik::LLM::OllamaFormatter.new

    error = assert_raises(Rubik::LLM::ClientError) do
      stream_with(
        [FakeStreamResponse.new("200", body)], formatter: formatter,
                                               terminator: Rubik::LLM::SSEParser::NDJSON_TERMINATOR
      )
    end

    assert_equal "model not found", error.message
    refute_kind_of Rubik::LLM::StreamCallbackError, error
  end

  def test_openai_in_stream_error_object_raises_client_error
    formatter = Rubik::LLM::OpenAIFormatter.new
    error = assert_raises(Rubik::LLM::ClientError) do
      formatter.parse_stream_event(
        type: "message", data: %({"error":{"message":"quota exceeded","type":"insufficient_quota"}})
      )
    end
    assert_equal "quota exceeded", error.message
  end

  def test_openai_in_stream_error_object_is_not_silently_dropped
    body = "data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}\n\ndata: {\"error\":{\"message\":\"quota exceeded\"}}\n\n"
    formatter = Rubik::LLM::OpenAIFormatter.new

    error = assert_raises(Rubik::LLM::ClientError) do
      stream_with([FakeStreamResponse.new("200", body)], formatter: formatter)
    end
    assert_equal "quota exceeded", error.message
  end

  def test_non_client_callback_error_still_becomes_stream_callback_error
    http = ScriptedHttp.new([FakeStreamResponse.new("200", "data: hello\n\n")])
    error = assert_raises(Rubik::LLM::StreamCallbackError) do
      Rubik::LLM::HTTPClient.post_stream_json(
        "http://127.0.0.1:1/v1/chat", http_factory: ->(_uri) { http }
      ) { |_event| raise "consumer blew up" }
    end
    assert_includes error.message, "consumer blew up"
  end

  # ── Finding 3: thinking blocks in Anthropic tool loops ────────────────

  def test_anthropic_disables_thinking_when_tools_are_present
    provider = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6")
    history = [
      { role: "user", content: "hi" },
      { role: "assistant", content: nil, tool_calls: [{ "id" => "t1", "tool" => "calc", "args" => {} }] },
      { role: "tool", content: "4", tool_call_id: "t1" }
    ]
    payload = provider.send(
      :build_payload, "claude-sonnet-4-6", history, "",
      { tools: [{ name: "calc", description: "d", parameters: {} }] }, stream: true
    )

    assert payload[:tools]
    assert_nil payload[:thinking], "tool loops must not enable thinking: replayed assistant rows lack thinking blocks"
    assert_nil payload[:output_config]
  end

  def test_anthropic_disables_explicit_thinking_hash_when_tools_are_present
    provider = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6")
    history = [
      { role: "assistant", content: nil, tool_calls: [{ "id" => "t1", "tool" => "calc", "args" => {} }] }
    ]
    payload = provider.send(
      :build_payload, "claude-sonnet-4-6", history, "",
      { thinking: { type: "adaptive" }, tools: [{ name: "calc", description: "d", parameters: {} }] }, stream: true
    )
    assert_nil payload[:thinking]
  end

  # Issue #888: when every tool-bearing assistant row carries verbatim
  # reasoning blocks, thinking stays enabled on tool-bearing requests and
  # the blocks (signature included) replay ahead of text/tool_use.
  def test_anthropic_replays_reasoning_blocks_and_keeps_thinking_with_tools
    provider = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6")
    blocks = [{ "type" => "thinking", "thinking" => "hmm", "signature" => "sig123" },
              { "type" => "redacted_thinking", "data" => "opaque" }]
    history = [
      { role: "user", content: "hi" },
      { role: "assistant", content: "checking", tool_calls: [{ "id" => "t1", "tool" => "calc", "args" => { "x" => 1 } }],
        reasoning_blocks: blocks },
      { role: "tool", content: "4", tool_call_id: "t1" }
    ]
    payload = provider.send(
      :build_payload, "claude-sonnet-4-6", history, "",
      { tools: [{ name: "calc", description: "d", parameters: {} }] }, stream: true
    )

    assert_equal({ type: "adaptive" }, payload[:thinking], "replayable history keeps thinking enabled in tool loops")
    assistant = payload[:messages].find { |m| m["role"] == "assistant" }
    assert_equal blocks, assistant["content"][0, 2], "reasoning blocks replay verbatim (signature round-trip)"
    assert_equal "tool_use", assistant["content"][3]["type"]
  end

  def test_anthropic_first_tool_request_without_prior_tool_rows_keeps_thinking
    provider = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6")
    payload = provider.send(
      :build_payload, "claude-sonnet-4-6", [{ role: "user", content: "hi" }], "",
      { tools: [{ name: "calc", description: "d", parameters: {} }] }, stream: true
    )

    assert_equal({ type: "adaptive" }, payload[:thinking])
  end

  # Issue #888 capture: streaming thinking/signature/redacted fragments
  # assemble into verbatim reasoning_blocks on the Response.
  def test_streamed_thinking_blocks_assemble_with_signature
    formatter = Rubik::LLM::AnthropicFormatter.new
    events = [
      { type: "content_block_start", data: '{"index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}' },
      { type: "content_block_delta", data: '{"index":0,"delta":{"type":"thinking_delta","thinking":"deep "}}' },
      { type: "content_block_delta", data: '{"index":0,"delta":{"type":"thinking_delta","thinking":"thought"}}' },
      { type: "content_block_delta", data: '{"index":0,"delta":{"type":"signature_delta","signature":"sigABC"}}' },
      { type: "content_block_start", data: '{"index":1,"content_block":{"type":"redacted_thinking","data":"opaque1"}}' }
    ]
    chunks = events.map { |e| formatter.parse_stream_event(e) }.compact
    res = Rubik::LLM::ChunkAssembler.build(chunks)

    assert_equal "deep thought", res.thought
    assert_equal [
      { "type" => "thinking", "thinking" => "deep thought", "signature" => "sigABC" },
      { "type" => "redacted_thinking", "data" => "opaque1" }
    ], res.reasoning_blocks
  end

  def anthropic_tool_payload(history, provider: nil, **opts)
    provider ||= Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6")
    provider.send(
      :build_payload, "claude-sonnet-4-6", history, "",
      { tools: [{ name: "calc", description: "d", parameters: {} }] }.merge(opts), stream: true
    )
  end

  def valid_reasoning_blocks
    [{ "type" => "thinking", "thinking" => "hmm", "signature" => "sig123" },
     { "type" => "redacted_thinking", "data" => "opaque" }]
  end

  # Issue #888: a mixed history (one tool row replayable, one not) disables
  # the thinking parameter, but the formatter still emits the valid blocks
  # the replayable row carries.
  def test_mixed_history_with_one_unreplayable_tool_row_disables_thinking
    history = [
      { role: "user", content: "hi" },
      { role: "assistant", content: "checking", tool_calls: [{ "id" => "t1", "tool" => "calc", "args" => {} }],
        reasoning_blocks: valid_reasoning_blocks },
      { role: "tool", content: "4", tool_call_id: "t1" },
      { role: "assistant", content: nil, tool_calls: [{ "id" => "t2", "tool" => "calc", "args" => {} }] },
      { role: "tool", content: "5", tool_call_id: "t2" }
    ]
    payload = anthropic_tool_payload(history)

    assert_nil payload[:thinking], "a tool row without valid blocks must disable the thinking parameter"
    assert_nil payload[:output_config]
    first_assistant = payload[:messages].find { |m| m["role"] == "assistant" }
    assert_equal "thinking", first_assistant["content"][0]["type"],
                 "valid blocks still replay per row even when the thinking parameter is off"
  end

  # Issue #888: text-only assistant rows carry no replay obligation, so a
  # block-less text row next to a replayable tool row keeps thinking on.
  def test_text_only_assistant_row_without_blocks_keeps_thinking_with_tools
    history = [
      { role: "assistant", content: "hello" },
      { role: "assistant", content: "checking", tool_calls: [{ "id" => "t1", "tool" => "calc", "args" => {} }],
        reasoning_blocks: valid_reasoning_blocks },
      { role: "tool", content: "4", tool_call_id: "t1" }
    ]
    payload = anthropic_tool_payload(history)

    assert_equal({ type: "adaptive" }, payload[:thinking],
                 "text-only rows without blocks must not disable thinking")
  end

  # Issue #888: a profile/override turning replay_reasoning off disables
  # thinking on tool requests and emits no reasoning blocks at all.
  def test_replay_reasoning_disabled_profile_drops_thinking_and_blocks
    provider = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6",
                                                 capability_overrides: { "replay_reasoning" => false })
    history = [
      { role: "assistant", content: "checking", tool_calls: [{ "id" => "t1", "tool" => "calc", "args" => {} }],
        reasoning_blocks: valid_reasoning_blocks },
      { role: "tool", content: "4", tool_call_id: "t1" }
    ]
    payload = anthropic_tool_payload(history, provider: provider)

    assert_nil payload[:thinking], "replay_reasoning: false must disable thinking on tool requests"
    assistant = payload[:messages].find { |m| m["role"] == "assistant" }
    types = assistant["content"].map { |b| b["type"] }
    refute_includes types, "thinking"
    refute_includes types, "redacted_thinking"
  end

  # Issue #888: tampered reasoning_blocks shapes are treated as carrying
  # no valid blocks — the gate disables thinking and the formatter emits
  # nothing, so a malformed row cannot loop on provider 400s.
  def test_tampered_reasoning_block_shapes_disable_thinking_and_emit_nothing
    shapes = [
      ["junk"],
      [{ "type" => "thinking", "thinking" => "t" }],
      [{ "type" => "thinking", "thinking" => "t", "signature" => "" }],
      [{ "type" => "tool_use", "id" => "x", "name" => "calc", "input" => {} }],
      [{ "type" => "redacted_thinking" }],
      [{ "type" => "redacted_thinking", "data" => "" }],
      "junk",
      { "type" => "thinking", "thinking" => "t", "signature" => "s" },
      nil
    ]
    shapes.each do |shape|
      history = [
        { role: "assistant", content: "checking", tool_calls: [{ "id" => "t1", "tool" => "calc", "args" => {} }],
          reasoning_blocks: shape },
        { role: "tool", content: "4", tool_call_id: "t1" }
      ]
      payload = anthropic_tool_payload(history)

      assert_nil payload[:thinking], "shape #{shape.inspect} must disable thinking"
      assistant = payload[:messages].find { |m| m["role"] == "assistant" }
      types = assistant["content"].map { |b| b["type"] }
      refute_includes types, "thinking", "shape #{shape.inspect} must emit no thinking block"
      refute_includes types, "redacted_thinking", "shape #{shape.inspect} must emit no redacted_thinking block"
    end
  end

  # Issue #888: the canonical validity rule itself — thinking needs a
  # non-empty signature, redacted_thinking needs non-empty data, both
  # key dialects count, everything else is dropped.
  def test_valid_reasoning_blocks_rule
    valid = [
      { "type" => "thinking", "thinking" => "t", "signature" => "s" },
      { type: "thinking", thinking: "t", signature: "s" },
      { "type" => "redacted_thinking", "data" => "d" },
      { type: :redacted_thinking, data: "d" }
    ]
    assert_equal valid, Rubik::LLM::BaseFormatter.valid_reasoning_blocks(valid)
    assert_equal [valid[0]], Rubik::LLM::BaseFormatter.valid_reasoning_blocks([valid[0], "junk", { "type" => "thinking" }])
    assert_empty Rubik::LLM::BaseFormatter.valid_reasoning_blocks("junk")
    assert_empty Rubik::LLM::BaseFormatter.valid_reasoning_blocks(nil)
    refute Rubik::LLM::BaseFormatter.valid_reasoning_block?({ "type" => "thinking", "signature" => "" })
    refute Rubik::LLM::BaseFormatter.valid_reasoning_block?({ "type" => "other", "signature" => "s", "data" => "d" })
  end

  # Issue #888 capture (batch path): a non-streamed Anthropic response's
  # thinking/redacted_thinking blocks land on Response#reasoning_blocks
  # verbatim, signature included.
  def test_anthropic_batch_response_captures_reasoning_blocks_verbatim
    blocks = [{ "type" => "thinking", "thinking" => "hmm", "signature" => "sig123" },
              { "type" => "redacted_thinking", "data" => "opaque" }]
    response = {
      "content" => [*blocks, { "type" => "text", "text" => "done" },
                    { "type" => "tool_use", "id" => "t1", "name" => "calc", "input" => { "x" => 1 } }],
      "usage" => { "input_tokens" => 3, "output_tokens" => 2 }
    }
    provider = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6", api_key: "sk-ant-test")
    res = nil
    Rubik::LLM::HTTPClient.stub :post_json, response do
      res = provider.complete([{ role: "user", content: "hi" }])
    end

    assert_equal blocks, res.reasoning_blocks
    assert_equal "hmm", res.thought
    assert_equal "done", res.text
  end

  # Issue #888 assembly order: streamed reasoning blocks sort by numeric
  # content-block index (10 after 2), for integer and numeric-string keys.
  def test_streamed_reasoning_blocks_sort_by_numeric_index
    assembler = Rubik::LLM::Chunk::Assembler.new
    [10, 2, 1].each do |idx|
      assembler.push(Rubik::LLM::Chunk.new(
                       reasoning_block: { "index" => idx, "block" => { "type" => "redacted_thinking", "data" => "d#{idx}" } }
                     ))
    end
    datas = assembler.finish.reasoning_blocks.map { |b| b["data"] }
    assert_equal ["d1", "d2", "d10"], datas

    string_assembler = Rubik::LLM::Chunk::Assembler.new
    ["10", "2"].each do |idx|
      string_assembler.push(Rubik::LLM::Chunk.new(
                              reasoning_block: { "index" => idx, "block" => { "type" => "redacted_thinking", "data" => "d#{idx}" } }
                            ))
    end
    string_datas = string_assembler.finish.reasoning_blocks.map { |b| b["data"] }
    assert_equal ["d2", "d10"], string_datas
  end

  # Issue #888: the generic OpenAI-compatible dialect never sends reasoning
  # input even when a history row carries reasoning_blocks.
  def test_openai_formatter_never_emits_reasoning_input
    formatter = Rubik::LLM::OpenAIFormatter.new
    messages = formatter.format_messages([
                                           { role: "assistant", content: "hi", tool_calls: [{ "id" => "t1", "tool" => "calc", "args" => {} }],
                                             reasoning_blocks: [{ "type" => "thinking", "thinking" => "secret", "signature" => "s" }] }
                                         ])

    refute messages.to_s.include?("secret")
    refute messages.to_s.include?("reasoning")
  end

  def test_anthropic_keeps_thinking_without_tools
    provider = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6")
    payload = provider.send(
      :build_payload, "claude-sonnet-4-6", [{ role: "user", content: "hi" }], "", {}, stream: true
    )
    assert_equal({ type: "adaptive" }, payload[:thinking])
  end

  # ── Finding 4: single-newline data: framing ───────────────────────────

  def test_single_newline_data_lines_yield_separate_events
    body = "data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}]}\ndata: {\"choices\":[{\"delta\":{\"content\":\" there\"}}]}\ndata: [DONE]\n"
    formatter = Rubik::LLM::OpenAIFormatter.new

    chunks, = stream_with([FakeStreamResponse.new("200", body)], formatter: formatter)

    assert_equal "Hi there", chunks.map(&:text_delta).compact.join
    assert chunks.any?(&:done?), "the [DONE] marker must survive single-newline framing"
  end

  def test_multiline_data_fields_still_join_into_one_event
    parser = Rubik::LLM::SSEParser.new
    events = parser.feed("data: line 1\r\ndata: line 2\r\ndata: line 3\r\n\r\n")
    assert_equal 1, events.size
    assert_equal "line 1\nline 2\nline 3", events[0][:data]
  end
end
