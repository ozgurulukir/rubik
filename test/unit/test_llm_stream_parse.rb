# frozen_string_literal: true

require_relative "../test_helper"

# Tests for `Formatter#parse_stream_event` introduced in PR-C.
# Each provider's SSE/NDJSON format is normalized into a `Chunk`.
class TestLLMStreamParse < Minitest::Test
  # ---------- BaseFormatter default ----------

  def test_base_formatter_parse_returns_nil
    chunk = Rubik::LLM::BaseFormatter.parse_stream_event(type: "message", data: "anything")
    assert_nil chunk
  end

  # ---------- OpenAIFormatter ----------

  def test_openai_text_delta
    data = JSON.dump({
                       "id" => "chatcmpl-1",
                       "choices" => [{ "delta" => { "content" => "Hello" } }]
                     })
    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: data)
    assert_kind_of Rubik::LLM::Chunk, chunk
    assert chunk.text_delta?
    assert_equal "Hello", chunk.text_delta
    refute chunk.done?
  end

  def test_openai_multiple_text_deltas_accumulate_via_caller
    data1 = JSON.dump("choices" => [{ "delta" => { "content" => "Hi" } }])
    data2 = JSON.dump("choices" => [{ "delta" => { "content" => " there" } }])
    c1 = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: data1)
    c2 = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: data2)
    assert_equal "Hi", c1.text_delta
    assert_equal " there", c2.text_delta
  end

  def test_openai_done_marker
    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: "[DONE]")
    assert_kind_of Rubik::LLM::Chunk, chunk
    assert chunk.done?
  end

  def test_openai_finish_reason_marks_done
    data = JSON.dump("choices" => [{ "delta" => {}, "finish_reason" => "stop" }])
    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: data)
    assert chunk.done?
  end

  # Issue #968: scalar choices/choice/delta and non-Hash payloads degrade
  # instead of crashing on .empty?/Hash#[] before the assembler guards.
  def test_openai_scalar_shapes_do_not_crash
    assert_nil Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: "[1,2]")

    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: JSON.dump("choices" => 42))
    assert_nil chunk

    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: JSON.dump("choices" => [42]))
    assert_kind_of Rubik::LLM::Chunk, chunk
    refute chunk.text_delta?
    assert_nil chunk.tool_use_delta

    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(
      type: "message", data: JSON.dump("choices" => [{ "delta" => 42 }])
    )
    assert_kind_of Rubik::LLM::Chunk, chunk
    refute chunk.text_delta?
    assert_nil chunk.tool_use_delta
  end

  def test_openai_usage_includes_prompt_completion_tokens
    data = JSON.dump(
      "choices" => [{ "delta" => {}, "finish_reason" => "stop" }],
      "usage" => { "prompt_tokens" => 10, "completion_tokens" => 5, "total_tokens" => 15 }
    )
    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: data)
    assert chunk.done?
    assert_equal 10, chunk.usage[:input_tokens]
    assert_equal 5, chunk.usage[:output_tokens]
  end

  def test_openai_tool_call_delta
    data = JSON.dump("choices" => [{
                       "delta" => {
                         "tool_calls" => [{
                           "index" => 0,
                           "id" => "call_1",
                           "function" => { "name" => "get_weather", "arguments" => "{\"city\":" }
                         }]
                       }
                     }])
    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: data)
    assert chunk.tool_use_delta?
    assert_equal "call_1", chunk.tool_use_delta.first["id"]
    assert_equal "get_weather", chunk.tool_use_delta.first["name"]
    assert_equal "{\"city\":", chunk.tool_use_delta.first["arguments_delta"]
  end

  # Issue #923: blank streaming ids normalize to nil at the formatter
  # edge, matching the batch ToolCallId.present contract.
  def test_openai_tool_call_delta_blank_id_normalizes_to_nil
    ["", "   "].each do |blank|
      data = JSON.dump("choices" => [{
                         "delta" => {
                           "tool_calls" => [{
                             "index" => 0,
                             "id" => blank,
                             "function" => { "name" => "get_weather", "arguments" => "{}" }
                           }]
                         }
                       }])
      chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: data)
      assert_nil chunk.tool_use_delta.first["id"], "blank id #{blank.inspect} must normalize to nil"
    end
  end

  def test_openai_scalar_tool_calls_degrades_to_no_deltas
    data = JSON.dump("choices" => [{ "delta" => { "tool_calls" => 42 } }])
    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: data)
    assert_nil chunk.tool_use_delta
  end

  def test_openai_junk_tool_call_entries_skip_and_valid_keeps_wire_index
    data = JSON.dump("choices" => [{
                       "delta" => {
                         "tool_calls" => [42, nil,
                                          { "index" => 2, "id" => "call_1",
                                            "function" => { "name" => "calc", "arguments" => "{}" } }]
                       }
                     }])
    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: data)
    assert_equal 1, chunk.tool_use_delta.size
    assert_equal 2, chunk.tool_use_delta.first["index"]
    assert_equal "call_1", chunk.tool_use_delta.first["id"]
    assert_equal "calc", chunk.tool_use_delta.first["name"]
    assert_equal "{}", chunk.tool_use_delta.first["arguments_delta"]
  end

  def test_openai_non_hash_function_degrades_to_blank_name
    data = JSON.dump("choices" => [{
                       "delta" => {
                         "tool_calls" => [{ "index" => 0, "id" => "call_1", "function" => 42 }]
                       }
                     }])
    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: data)
    assert_equal 0, chunk.tool_use_delta.first["index"]
    assert_nil chunk.tool_use_delta.first["name"]
    assert_equal "", chunk.tool_use_delta.first["arguments_delta"]
  end

  # Issue #1123: array delta content projects to plain text instead of Ruby inspect.
  def test_openai_array_delta_content_projects_to_plain_text
    data = JSON.dump("choices" => [{
                       "delta" => {
                         "content" => [
                           { "type" => "text", "text" => "Hello" },
                           { "type" => "text", "text" => "world" }
                         ]
                       }
                     }])
    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: data)
    assert_equal "Hello\nworld", chunk.text_delta
  end

  # Issue #1123: indexless tool calls enumerate sequentially so they do not collide on slot 0.
  def test_openai_indexless_tool_calls_do_not_collide
    data = JSON.dump("choices" => [{
                       "delta" => {
                         "tool_calls" => [
                           { "id" => "call_a", "function" => { "name" => "read_a", "arguments" => '{"a":1}' } },
                           { "id" => "call_b", "function" => { "name" => "read_b", "arguments" => '{"b":2}' } }
                         ]
                       }
                     }])
    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: data)
    assert_equal([0, 1], chunk.tool_use_delta.map { |d| d["index"] })

    res = Rubik::LLM::ChunkAssembler.build([chunk])
    assert_equal 2, res.tool_calls.size
    assert_equal({ "id" => "call_a", "tool" => "read_a", "args" => { "a" => 1 } }, res.tool_calls[0])
    assert_equal({ "id" => "call_b", "tool" => "read_b", "args" => { "b" => 2 } }, res.tool_calls[1])
  end

  def test_openai_malformed_json_returns_nil
    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: "{not json")
    assert_nil chunk
  end

  def test_openai_empty_choices_returns_nil
    data = JSON.dump("choices" => [])
    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: data)
    assert_nil chunk
  end

  def test_openai_empty_data_returns_nil
    chunk = Rubik::LLM::OpenAIFormatter.parse_stream_event(type: "message", data: "")
    assert_nil chunk
  end

  # ---------- AnthropicFormatter ----------

  def test_anthropic_text_delta
    data = JSON.dump("delta" => { "type" => "text_delta", "text" => "Hello" })
    chunk = Rubik::LLM::AnthropicFormatter.parse_stream_event(
      type: "content_block_delta", data: data
    )
    assert chunk.text_delta?
    assert_equal "Hello", chunk.text_delta
  end

  def test_anthropic_tool_use_delta
    data = JSON.dump(
      "index" => 0,
      "delta" => { "type" => "input_json_delta", "partial_json" => "{\"city\":" }
    )
    chunk = Rubik::LLM::AnthropicFormatter.parse_stream_event(
      type: "content_block_delta", data: data
    )
    assert chunk.tool_use_delta?
    assert_equal 0, chunk.tool_use_delta["index"]
    assert_equal "{\"city\":", chunk.tool_use_delta["arguments_delta"]
  end

  def test_anthropic_message_delta_carries_usage
    data = JSON.dump("usage" => { "input_tokens" => 12, "output_tokens" => 7 })
    chunk = Rubik::LLM::AnthropicFormatter.parse_stream_event(
      type: "message_delta", data: data
    )
    assert_equal 12, chunk.usage["input_tokens"]
    assert_equal 7, chunk.usage["output_tokens"]
  end

  def test_anthropic_message_stop_marks_done
    data = JSON.dump("stop_reason" => "end_turn")
    chunk = Rubik::LLM::AnthropicFormatter.parse_stream_event(
      type: "message_stop", data: data
    )
    assert chunk.done?
  end

  def test_anthropic_ping_event_returns_nil
    chunk = Rubik::LLM::AnthropicFormatter.parse_stream_event(
      type: "ping", data: "{}"
    )
    assert_nil chunk
  end

  def test_anthropic_error_event_raises_client_error
    data = JSON.dump("error" => { "message" => "rate limit exceeded" })
    assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::AnthropicFormatter.parse_stream_event(type: "error", data: data)
    end
  end

  def test_anthropic_malformed_json_returns_nil
    chunk = Rubik::LLM::AnthropicFormatter.parse_stream_event(
      type: "content_block_delta", data: "{not json"
    )
    assert_nil chunk
  end

  # Issue #968: scalar content_block/delta/message and non-Hash payloads
  # skip or degrade instead of crashing on Hash#[]/dig.
  def test_anthropic_scalar_shapes_do_not_crash
    chunk = Rubik::LLM::AnthropicFormatter.parse_stream_event(
      type: "content_block_start", data: JSON.dump("content_block" => 42)
    )
    assert_kind_of Rubik::LLM::Chunk, chunk
    assert_nil chunk.reasoning_delta

    chunk = Rubik::LLM::AnthropicFormatter.parse_stream_event(
      type: "content_block_delta", data: JSON.dump("delta" => 42)
    )
    assert_kind_of Rubik::LLM::Chunk, chunk
    refute chunk.text_delta?

    chunk = Rubik::LLM::AnthropicFormatter.parse_stream_event(
      type: "message_start", data: JSON.dump("message" => 42)
    )
    assert_kind_of Rubik::LLM::Chunk, chunk
    assert_nil chunk.usage

    chunk = Rubik::LLM::AnthropicFormatter.parse_stream_event(
      type: "message_delta", data: JSON.dump("delta" => 42)
    )
    assert_kind_of Rubik::LLM::Chunk, chunk
    assert_nil chunk.usage

    assert_nil Rubik::LLM::AnthropicFormatter.parse_stream_event(type: "message_stop", data: "[1,2]")
  end

  def test_anthropic_scalar_error_payload_raises_generic_client_error
    error = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::AnthropicFormatter.parse_stream_event(type: "error", data: "[1]")
    end
    assert_includes error.message, "Anthropic streaming error"

    error = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::AnthropicFormatter.parse_stream_event(type: "error", data: JSON.dump("error" => "boom"))
    end
    assert_includes error.message, "boom"
  end

  # Issue #1122: data-only SSE gateways send event type "message" and carry
  # the real Anthropic event kind in JSON parsed["type"].
  def test_anthropic_data_only_sse_events_dispatch_on_parsed_type
    text_chunk = Rubik::LLM::AnthropicFormatter.parse_stream_event(
      type: "message",
      data: JSON.dump("type" => "content_block_delta", "index" => 0,
                      "delta" => { "type" => "text_delta", "text" => "hello" })
    )
    assert_equal "hello", text_chunk.text_delta

    assert_nil Rubik::LLM::AnthropicFormatter.parse_stream_event(
      type: "message", data: JSON.dump("type" => "ping")
    )

    err = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::AnthropicFormatter.parse_stream_event(
        type: "message", data: JSON.dump("type" => "error", "error" => { "message" => "overloaded" })
      )
    end
    assert_includes err.message, "overloaded"
  end

  # ---------- OllamaFormatter (NDJSON) ----------

  def test_ollama_text_delta
    data = JSON.dump("model" => "llama3", "response" => "Hello", "done" => false)
    chunk = Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: data)
    assert chunk.text_delta?
    assert_equal "Hello", chunk.text_delta
    refute chunk.done?
  end

  def test_ollama_done_line_marks_done_with_usage
    data = JSON.dump(
      "model" => "llama3",
      "response" => "",
      "done" => true,
      "prompt_eval_count" => 20,
      "eval_count" => 8
    )
    chunk = Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: data)
    assert chunk.done?
    assert_equal 20, chunk.usage[:input_tokens]
    assert_equal 8, chunk.usage[:output_tokens]
  end

  # Issue #923: blank Ollama streaming ids normalize to nil.
  def test_ollama_tool_call_delta_blank_id_normalizes_to_nil
    ["", "   "].each do |blank|
      data = JSON.dump(
        "message" => { "tool_calls" => [{ "id" => blank, "function" => { "name" => "f", "arguments" => {} } }] },
        "done" => false
      )
      chunk = Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: data)
      assert_nil chunk.tool_use_delta.first["id"], "blank id #{blank.inspect} must normalize to nil"
    end
  end

  def test_ollama_scalar_tool_calls_degrades_to_no_deltas
    data = JSON.dump("message" => { "tool_calls" => 42 }, "done" => false)
    chunk = Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: data)
    assert_nil chunk.tool_use_delta
  end

  def test_ollama_junk_tool_call_entries_skip_and_valid_keeps_wire_index
    data = JSON.dump(
      "message" => { "tool_calls" => [42, { "function" => { "name" => "calc", "arguments" => { "x" => 1 } } }] },
      "done" => false
    )
    chunk = Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: data)
    assert_equal 1, chunk.tool_use_delta.size
    assert_equal 1, chunk.tool_use_delta.first["index"]
    assert_equal "calc", chunk.tool_use_delta.first["name"]
    assert_equal({ "x" => 1 }, chunk.tool_use_delta.first["args"])
  end

  def test_ollama_non_hash_function_degrades_to_blank_name
    data = JSON.dump(
      "message" => { "tool_calls" => [{ "id" => "c1", "function" => 42 }] },
      "done" => false
    )
    chunk = Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: data)
    assert_equal 0, chunk.tool_use_delta.first["index"]
    assert_equal "c1", chunk.tool_use_delta.first["id"]
    assert_nil chunk.tool_use_delta.first["name"]
    refute chunk.tool_use_delta.first.key?("args")
  end

  def test_ollama_empty_response_field_no_text_delta
    data = JSON.dump("model" => "llama3", "response" => "", "done" => false)
    chunk = Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: data)
    refute chunk.text_delta?
    refute chunk.done?
  end

  def test_ollama_malformed_json_returns_nil
    chunk = Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: "not json")
    assert_nil chunk
  end

  def test_ollama_empty_data_returns_nil
    chunk = Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: "")
    assert_nil chunk
  end

  # Issue #968: non-Hash payloads skip instead of crashing on
  # parsed["error"]; a scalar message already degrades to no text.
  def test_ollama_non_hash_payload_returns_nil
    assert_nil Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: "[1,2]")
    assert_nil Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: "42")

    chunk = Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: JSON.dump("message" => 42, "done" => false))
    refute chunk.text_delta?
  end

  # Issue #556: Ollama reports failures inside an HTTP 200 body. They must
  # surface as ClientError instead of degrading into a bare, textless chunk.
  def test_ollama_error_string_field_raises_client_error
    data = JSON.dump("error" => "model 'foo' not found")
    error = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: data)
    end
    assert_includes error.message, "model 'foo' not found"
  end

  def test_ollama_error_object_field_raises_client_error
    data = JSON.dump("error" => { "type" => "not_found", "message" => "no such model" })
    error = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::OllamaFormatter.parse_stream_event(type: "message", data: data)
    end
    assert_includes error.message, "no such model"
  end
end
