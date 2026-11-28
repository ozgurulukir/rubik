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
    payload = provider.send(
      :build_payload, "claude-sonnet-4-6", [{ role: "user", content: "hi" }], "",
      { tools: [{ name: "calc", description: "d", parameters: {} }] }, stream: true
    )

    assert payload[:tools]
    assert_nil payload[:thinking], "tool loops must not enable thinking: replayed assistant rows lack thinking blocks"
    assert_nil payload[:output_config]
  end

  def test_anthropic_disables_explicit_thinking_hash_when_tools_are_present
    provider = Rubik::LLM::AnthropicProvider.new(model: "claude-sonnet-4-6")
    payload = provider.send(
      :build_payload, "claude-sonnet-4-6", [{ role: "user", content: "hi" }], "",
      { thinking: { type: "adaptive" }, tools: [{ name: "calc", description: "d", parameters: {} }] }, stream: true
    )
    assert_nil payload[:thinking]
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
