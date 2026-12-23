# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/llm/client"
require "rubik/llm/openai_compatible"

class TestSSEParserAndStreamResilience < Minitest::Test
  def setup
    @parser = Rubik::LLM::SSEParser.new
  end

  def test_crlf_crlf_separation
    stream = "data: {\"chunk\": 1}\r\n\r\ndata: {\"chunk\": 2}\r\n\r\n"
    events = @parser.feed(stream)
    assert_equal 2, events.size
    assert_equal "{\"chunk\": 1}", events[0][:data]
    assert_equal "{\"chunk\": 2}", events[1][:data]
  end

  def test_lf_lf_separation
    stream = "data: alpha\n\ndata: beta\n\n"
    events = @parser.feed(stream)
    assert_equal 2, events.size
    assert_equal "alpha", events[0][:data]
    assert_equal "beta", events[1][:data]
  end

  def test_mixed_line_endings_separation
    stream = "data: one\r\n\ndata: two\n\r\ndata: three\r\rdata: four\r\n\r\n"
    events = @parser.feed(stream)
    assert_equal 4, events.size
    assert_equal "one", events[0][:data]
    assert_equal "two", events[1][:data]
    assert_equal "three", events[2][:data]
    assert_equal "four", events[3][:data]
  end

  def test_chunk_boundary_split_on_cr
    # Chunk 1 ends right on \r of \r\n\r\n
    c1 = "data: msg1\r\n\r"
    events1 = @parser.feed(c1)
    assert_empty events1 # Should not prematurely split

    # Chunk 2 delivers \n\ndata: msg2\r\n\r\n
    c2 = "\ndata: msg2\r\n\r\n"
    events2 = @parser.feed(c2)
    assert_equal 2, events2.size
    assert_equal "msg1", events2[0][:data]
    assert_equal "msg2", events2[1][:data]
  end

  def test_chunk_boundary_split_mid_double_cr
    c1 = "data: chunkA\r"
    events1 = @parser.feed(c1)
    assert_empty events1

    c2 = "\rdata: chunkB\n\n"
    events2 = @parser.feed(c2)
    assert_equal 2, events2.size
    assert_equal "chunkA", events2[0][:data]
    assert_equal "chunkB", events2[1][:data]
  end

  def test_multi_line_data_fields
    stream = "data: line 1\r\ndata: line 2\r\ndata: line 3\r\n\r\n"
    events = @parser.feed(stream)
    assert_equal 1, events.size
    assert_equal "line 1\nline 2\nline 3", events[0][:data]
  end

  def test_comments_filtered_and_pure_comment_blocks_skipped
    # Comment mixed with data
    stream = ": keepalive ping\r\ndata: real data\r\n\r\n"
    events = @parser.feed(stream)
    assert_equal 1, events.size
    assert_equal "real data", events[0][:data]

    # Block with ONLY comments and blank lines
    ping_stream = ": ping\r\n: second comment\r\n\r\n"
    events_ping = @parser.feed(ping_stream)
    assert_empty events_ping
  end

  def test_empty_blocks_produce_no_events
    events = @parser.feed("\r\n\r\n\n\n\r\r")
    assert_empty events
  end

  def test_flush_with_complete_and_trailing_events
    feed_events = @parser.feed("data: first\r\n\r\ndata: second")
    assert_equal 1, feed_events.size
    assert_equal "first", feed_events[0][:data]

    flush_events = @parser.flush
    assert_equal 1, flush_events.size
    assert_equal "second", flush_events[0][:data]
  end

  def test_flush_on_empty_buffer_returns_empty_array
    events = @parser.flush
    assert_equal [], events
  end

  def test_flush_on_pure_comment_trailing_buffer_returns_empty_array
    @parser.feed(": trailing comment")
    events = @parser.flush
    assert_equal [], events
  end

  def test_multibyte_utf8_split_across_chunks_is_preserved
    e1 = @parser.feed("data: cafe\xC3".b)
    assert_empty e1

    e2 = @parser.feed("\xA9\n\n".b)
    assert_equal 1, e2.size
    assert_equal "cafeé", e2[0][:data]
  end

  # Issue #556: a provider that ignores `stream: true` answers with one plain
  # JSON body and no SSE framing. SSE-mode must emit it as a single full-body
  # event at flush instead of silently dropping it (empty turn, no error).
  def test_plain_json_body_without_sse_fields_emits_full_body_event
    body = '{"message":{"content":"Hello"},"done":true}'
    assert_empty @parser.feed(body)

    events = @parser.flush
    assert_equal 1, events.size
    assert_equal({ type: "message", data: body }, events[0])
  end

  def test_plain_json_body_split_across_chunks_emits_one_full_body_event
    body = '{"message":{"content":"Hello world"},"done":true}'
    assert_empty @parser.feed(body[0, 20])
    assert_empty @parser.feed(body[20..])

    events = @parser.flush
    assert_equal 1, events.size
    assert_equal body, events[0][:data]
  end

  def test_plain_json_body_terminated_by_blank_line_emits_full_body_on_flush
    body = '{"message":{"content":"Hello"},"done":true}'
    assert_empty @parser.feed("#{body}\r\n\r\n")

    events = @parser.flush
    assert_equal 1, events.size
    assert_equal body, events[0][:data]
  end

  def test_valid_sse_stream_does_not_emit_full_body_fallback
    events = @parser.feed("data: {\"chunk\":1}\n\n")
    assert_equal 1, events.size
    assert_empty @parser.flush, "a real SSE stream must not get a spurious fallback event"
  end

  def test_comment_only_body_does_not_emit_full_body_fallback
    @parser.feed(": ping\r\n: pong\r\n\r\n")
    assert_empty @parser.flush
  end

  # Issue #634: comment-only blocks never surface an event, so the fallback
  # buffer used to grow for the lifetime of the stream.
  def test_sustained_keepalives_keep_raw_body_bounded
    keepalive = ": keepalive #{'x' * 100}\n\n"
    1000.times { @parser.feed(keepalive) }

    raw_size = @parser.instance_variable_get(:@raw_body).bytesize
    assert_operator raw_size, :<=, Rubik::LLM::SSEParser::MAX_RAW_BODY_BYTES,
                    "keepalive-only streams must not grow the fallback buffer without bound"
    assert_operator raw_size, :>=, Rubik::LLM::SSEParser::MAX_RAW_BODY_BYTES - keepalive.bytesize,
                    "the tail must be retained, not discarded"
  end

  def test_large_sse_event_after_keepalives_still_parses
    1000.times { @parser.feed(": keepalive #{'x' * 100}\n\n") }
    payload = "y" * (Rubik::LLM::SSEParser::MAX_RAW_BODY_BYTES + 1024)

    events = @parser.feed("data: #{payload}\n\n")

    assert_equal 1, events.size
    assert_equal payload, events[0][:data], "capping the fallback buffer must not affect real events"
  end

  # Issue #1124: missing \n\r and \r\n\r blank-line separators must split events
  # separately instead of merging two events into one unparseable payload.
  def test_lf_cr_and_crlf_cr_separators
    stream = "data: one\n\rdata: two\r\n\rdata: three\n\n"
    events = @parser.feed(stream)

    assert_equal(["one", "two", "three"], events.map { |e| e[:data] })
  end

  def test_chunk_boundary_split_on_lf_cr_and_crlf_cr
    assert_empty @parser.feed("data: msg1\n\r")

    events = @parser.feed("data: msg2\r\n\r")
    assert_equal(["msg1"], events.map { |e| e[:data] })

    events2 = @parser.feed("\ndata: msg3\n\n")
    assert_equal(["msg2", "msg3"], events2.map { |e| e[:data] })
  end

  # Issue #1124: keepalive lines without blank-line separators must not grow
  # @buffer without bound.
  def test_keepalive_without_blank_line_keeps_buffer_bounded
    keepalive = ": ping #{'x' * 100}\n"
    2000.times { @parser.feed(keepalive) }

    buf_size = @parser.instance_variable_get(:@buffer).bytesize
    assert_operator buf_size, :<=, Rubik::LLM::SSEParser::MAX_RAW_BODY_BYTES,
                    "keepalive-only stream without blank lines must keep @buffer bounded"

    events = @parser.feed("data: still works\n\n")
    assert_equal(["still works"], events.map { |e| e[:data] })
  end

  def test_unterminated_keepalive_without_newlines_stays_bounded
    @parser.feed(": #{'z' * (Rubik::LLM::SSEParser::MAX_RAW_BODY_BYTES + 4096)}")

    buf_size = @parser.instance_variable_get(:@buffer).bytesize
    assert_operator buf_size, :<=, Rubik::LLM::SSEParser::MAX_RAW_BODY_BYTES
  end

  def test_unterminated_data_event_caps_at_plain_body_limit
    @parser.feed("data: #{'a' * (Rubik::LLM::SSEParser::MAX_PLAIN_BODY_BYTES + 1024)}")

    buf_size = @parser.instance_variable_get(:@buffer).bytesize
    assert_operator buf_size, :<=, Rubik::LLM::SSEParser::MAX_PLAIN_BODY_BYTES
  end

  # Issue #1124: error-body drain must read the whole socket so keep-alive
  # connections remain reusable while bounding retained bytes in memory.
  def test_stream_error_body_drain_is_bounded_and_reads_full_socket
    chunks_read = 0
    chunk = "E" * 2048
    total_chunks = 100

    fake_response = Object.new
    fake_response.define_singleton_method(:code) { "500" }
    fake_response.define_singleton_method(:key?) { |_k| false }
    fake_response.define_singleton_method(:read_body) do |&blk|
      total_chunks.times do
        chunks_read += 1
        blk.call(chunk)
      end
    end

    fake_http = Object.new
    fake_http.define_singleton_method(:read_timeout=) { |_| nil }
    fake_http.define_singleton_method(:open_timeout=) { |_| nil }
    fake_http.define_singleton_method(:request) { |_req, &blk| blk.call(fake_response) }

    snapshot = snapshot_env("RUBIK_DEBUG")
    ENV["RUBIK_DEBUG"] = "1"
    begin
      err = assert_raises(Rubik::LLM::ClientError) do
        Rubik::LLM::HTTPClient.post_stream_json(
          "https://example.test/v1/chat/completions",
          payload: { model: "test" },
          max_retries: 0,
          http_factory: ->(_uri) { fake_http }
        ) { |_e| nil }
      end

      assert err.transient?
      assert_equal total_chunks, chunks_read, "full socket body must still be drained"
      body_part = err.message.sub(/\AHTTP Request failed with code 500: /, "")
      assert_operator body_part.bytesize, :<=, Rubik::LLM::HTTPClient::MAX_ERROR_BODY_DRAIN_BYTES
    ensure
      restore_env(snapshot)
    end
  end

  # Issue #1107: batch post_json requests should advertise Accept: application/json.
  def test_post_json_sends_accept_application_json_header
    captured_req = nil
    fake_res = build_fake_http_response("200", '{"ok":true}')
    fake_http = Object.new
    fake_http.define_singleton_method(:request) do |req|
      captured_req = req
      fake_res
    end

    result = Rubik::LLM::HTTPClient.post_json(
      "https://example.test/v1/chat/completions",
      payload: { model: "test" },
      http_factory: ->(_uri) { fake_http }
    )

    assert_equal({ "ok" => true }, result)
    assert_equal "application/json", captured_req["Accept"]
  end

  # Issue #1107: without an SSE assembler callback, HTTP 200 SSE is classified
  # as transient so retry/failover layers can recover instead of aborting.
  def test_post_json_without_sse_callback_raises_transient_on_http_200_sse
    sse_body = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\ndata: [DONE]\n\n"
    fake_res = build_fake_http_response("200", sse_body, headers: { "content-type" => "application/json" })
    fake_http = Object.new
    fake_http.define_singleton_method(:request) { |_req| fake_res }

    err = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.post_json(
        "https://opencode.ai/inference/go/openai/v1/chat/completions",
        payload: { stream: false },
        http_factory: ->(_uri) { fake_http }
      )
    end

    assert err.transient?, "HTTP 200 SSE on batch path must be classified as transient"
  end

  # Issue #1107: OpenAICompatibleProvider#complete assembles HTTP 200 SSE
  # responses (text, thought, tool_calls, usage) from gateways like opencode.
  def test_openai_compatible_complete_assembles_http_200_sse_response
    sse_body = "#{[
      'data: {"id":"c1","choices":[{"index":0,"delta":{"role":"assistant","content":"Hello "}}]}',
      'data: {"id":"c1","choices":[{"index":0,"delta":{"content":"world!"}}]}',
      'data: {"id":"c1","choices":[{"index":0,"delta":{"reasoning_content":"step 1"}}]}',
      'data: {"id":"c1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"read_file","arguments":"{\"path\":"}}]}}]}',
      'data: {"id":"c1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"a.rb\"}"}}]}}],"finish_reason":"tool_calls"}',
      'data: {"id":"c1","choices":[],"usage":{"prompt_tokens":12,"completion_tokens":7}}',
      'data: [DONE]'
    ].join("\n\n")}\n\n"

    fake_res = build_fake_http_response("200", sse_body, headers: { "content-type" => "text/event-stream" })
    fake_http = Object.new
    fake_http.define_singleton_method(:request) { |_req| fake_res }

    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      endpoint: "https://opencode.ai/inference/go/openai/v1",
      api_key: "sk-test",
      model: "test-model"
    )

    response = Rubik::LLM::HTTPClient.stub(:with_pooled_connection, ->(_uri, **_kw, &blk) { blk.call(fake_http) }) do
      provider.complete([{ role: "user", content: "hi" }])
    end

    assert_equal "Hello world!", response.text
    assert_equal "step 1", response.thought
    assert_equal 1, response.tool_calls.size
    assert_equal "call_1", response.tool_calls[0]["id"]
    assert_equal "read_file", response.tool_calls[0]["tool"]
    assert_equal({ "path" => "a.rb" }, response.tool_calls[0]["args"])
    assert_equal({ input_tokens: 12, output_tokens: 7 }, response.usage)
  end

  def test_openai_compatible_complete_treats_malformed_sse_as_transient
    fake_res = build_fake_http_response("200", "data: {not json\n\n", headers: { "content-type" => "application/json" })
    fake_http = Object.new
    fake_http.define_singleton_method(:request) { |_req| fake_res }

    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      endpoint: "https://opencode.ai/inference/go/openai/v1",
      api_key: "sk-test",
      model: "test-model"
    )

    err = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.stub(:with_pooled_connection, ->(_uri, **_kw, &blk) { blk.call(fake_http) }) do
        provider.complete([{ role: "user", content: "hi" }])
      end
    end

    assert err.transient?, "malformed SSE body on batch path must be classified as transient"
  end

  private

  def build_fake_http_response(code, body, headers: {})
    normalized = headers.transform_keys(&:downcase)
    res = Object.new
    res.define_singleton_method(:code) { code }
    res.define_singleton_method(:body) { body }
    res.define_singleton_method(:key?) { |k| normalized.key?(k.to_s.downcase) }
    res.define_singleton_method(:[]) { |k| normalized[k.to_s.downcase] }
    res
  end
end
