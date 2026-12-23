# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "rubik/llm/openai_responses"
require "rubik/llm/registry"

# Issue #887: OpenAI Responses adapter — stateless input, typed output
# items, reasoning replay via #888, in-band errors.
class TestLLMResponsesProvider < Minitest::Test
  def setup
    @tmp_dirs = []
  end

  def teardown
    @tmp_dirs.each { |dir| remove_temp_dir(dir) }
  end

  def make_tmpdir
    Dir.mktmpdir.tap { |dir| @tmp_dirs << dir }
  end

  def build_provider(**)
    Rubik::LLM::OpenAIResponsesProvider.new(
      name: "responses", endpoint: "https://api.openai.com/v1/responses",
      model: "gpt-5", api_key: "test-key", **
    )
  end

  def test_complete_maps_text_tool_calls_and_reasoning_items
    stub = lambda do |_url, **_kwargs|
      {
        "id" => "resp_1", "status" => "completed",
        "output" => [
          { "type" => "reasoning", "id" => "rs_1", "summary" => [{ "type" => "summary_text", "text" => "thinking" }],
            "encrypted_content" => "enc123" },
          { "type" => "function_call", "id" => "fc_1", "call_id" => "call_1", "name" => "read_file",
            "arguments" => '{"path":"a.rb"}' },
          { "type" => "message", "role" => "assistant",
            "content" => [{ "type" => "output_text", "text" => "done" }] }
        ],
        "usage" => { "input_tokens" => 10, "output_tokens" => 5 }
      }
    end

    res = nil
    Rubik::LLM::HTTPClient.stub(:post_json, stub) do
      res = build_provider.complete([{ role: "user", content: "hi" }])
    end

    assert_equal "done", res.text
    assert_equal [{ "id" => "call_1", "tool" => "read_file", "args" => { "path" => "a.rb" } }], res.tool_calls
    assert_equal "thinking", res.thought
    assert_equal 1, res.reasoning_blocks.size
    assert_equal "enc123", res.reasoning_blocks.first["encrypted_content"]
    assert_equal({ input_tokens: 10, output_tokens: 5 }, res.usage)
  end

  def test_complete_in_band_error_raises_client_error
    stub = ->(_url, **_kw) { { "error" => { "message" => "bad model" } } }
    error = assert_raises(Rubik::LLM::ClientError) do
      Rubik::LLM::HTTPClient.stub(:post_json, stub) do
        build_provider.complete([{ role: "user", content: "hi" }])
      end
    end
    assert_includes error.message, "bad model"
  end

  def test_payload_is_stateless_and_replays_reasoning_items
    provider = build_provider
    history = [
      { role: "system", content: "be brief" },
      { role: "assistant", content: nil,
        tool_calls: [{ "id" => "call_1", "tool" => "read_file", "args" => { "path" => "a.rb" } }],
        reasoning_blocks: [{ "type" => "reasoning", "id" => "rs_1", "encrypted_content" => "enc123" }] },
      { role: "tool", content: "contents", tool_call_id: "call_1" }
    ]
    payload = provider.send(:build_payload, "gpt-5", history, {}, capabilities: provider.capabilities)

    assert_equal false, payload[:store]
    assert_equal ["reasoning.encrypted_content"], payload[:include]
    assert_equal "be brief", payload[:instructions]
    assert_equal "reasoning", payload[:input][0]["type"], "reasoning item replays first"
    assert_equal "function_call", payload[:input][1]["type"]
    assert_equal "function_call_output", payload[:input][2]["type"]
  end

  def test_stream_events_assemble_text_and_tool_calls
    formatter = Rubik::LLM::ResponsesFormatter.new
    events = [
      { type: "response.output_item.added",
        data: '{"output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_9","name":"calc","arguments":""}}' },
      { type: "response.function_call_arguments.delta",
        data: '{"output_index":0,"item_id":"fc_1","delta":"{\"x\":"}' },
      { type: "response.function_call_arguments.delta",
        data: '{"output_index":0,"item_id":"fc_1","delta":"1}"}' },
      { type: "response.output_text.delta", data: '{"delta":"hello"}' },
      { type: "response.completed", data: '{"response":{"usage":{"input_tokens":3,"output_tokens":2}}}' }
    ]
    chunks = events.map { |e| formatter.parse_stream_event(e) }.compact
    res = Rubik::LLM::ChunkAssembler.build(chunks)

    assert_equal "hello", res.text
    assert_equal [{ "id" => "call_9", "tool" => "calc", "args" => { "x" => 1 } }], res.tool_calls
  end

  def test_registry_selects_responses_provider_only_by_dialect
    config = Rubik::Config.new(root_dir: make_tmpdir, home_dir: make_tmpdir)
    config.set("providers.resp", {
                 "type" => "openai_compatible", "endpoint" => "https://api.openai.com/v1",
                 "dialect" => "openai_responses", "api_key" => "k",
                 "models" => [{ "name" => "gpt-5" }]
               })
    registry = Rubik::LLM::Registry.new(config)

    assert_instance_of Rubik::LLM::OpenAIResponsesProvider, registry.get("resp")
    routed = registry.get_for({ "provider" => "resp", "name" => "gpt-5" })
    assert_instance_of Rubik::LLM::OpenAIResponsesProvider, routed
    assert_equal "https://api.openai.com/v1/responses", routed.endpoint
    assert routed.capabilities.replay_reasoning
  end

  def test_endpoint_normalization
    assert_equal "https://proxy.example/v1/responses",
                 Rubik::LLM::OpenAIResponsesProvider.normalize_endpoint("https://proxy.example/v1")
    assert_equal "https://proxy.example/v1/responses",
                 Rubik::LLM::OpenAIResponsesProvider.normalize_endpoint("https://proxy.example")
    assert_equal "https://api.openai.com/v1/responses",
                 Rubik::LLM::OpenAIResponsesProvider.normalize_endpoint("https://api.openai.com/v1/responses")
  end

  def test_endpoint_normalization_strips_all_trailing_slashes_before_suffix_check
    assert_equal "https://proxy.example/v1/responses",
                 Rubik::LLM::OpenAIResponsesProvider.normalize_endpoint("https://proxy.example/v1/responses/")
    assert_equal "https://proxy.example/v1/responses",
                 Rubik::LLM::OpenAIResponsesProvider.normalize_endpoint("https://proxy.example/v1/responses///")
    assert_equal "https://proxy.example/v1/responses",
                 Rubik::LLM::OpenAIResponsesProvider.normalize_endpoint("https://proxy.example/v1/")
  end

  def test_endpoint_normalization_honors_capabilities_endpoint_path_for_bare_root
    caps = Rubik::LLM::Capabilities.new(profile_id: "openai_responses", endpoint_path: "/v1/responses")
    assert_equal "https://proxy.example/v1/responses",
                 Rubik::LLM::OpenAIResponsesProvider.normalize_endpoint("https://proxy.example", capabilities: caps)
    assert_equal "https://proxy.example/v1/responses",
                 Rubik::LLM::OpenAIResponsesProvider.normalize_endpoint("https://proxy.example/", capabilities: caps)

    custom = Rubik::LLM::Capabilities.new(profile_id: "openai_responses", endpoint_path: "/custom/responses")
    assert_equal "https://proxy.example/custom/responses",
                 Rubik::LLM::OpenAIResponsesProvider.normalize_endpoint("https://proxy.example", capabilities: custom)
    # Idempotence: an already-normalized custom path never gains a second suffix.
    assert_equal "https://proxy.example/custom/responses",
                 Rubik::LLM::OpenAIResponsesProvider.normalize_endpoint("https://proxy.example/custom/responses", capabilities: custom)
    # An explicit non-bare endpoint path wins over the profile path.
    assert_equal "https://proxy.example/v1/responses",
                 Rubik::LLM::OpenAIResponsesProvider.normalize_endpoint("https://proxy.example/v1", capabilities: custom)

    provider = Rubik::LLM::OpenAIResponsesProvider.new(
      name: "responses", endpoint: "https://proxy.example", model: "gpt-5", api_key: "test-key", capabilities: custom
    )
    assert_equal "https://proxy.example/custom/responses", provider.endpoint
  end

  def test_streamed_reasoning_item_done_is_captured_for_replay
    formatter = Rubik::LLM::ResponsesFormatter.new
    events = [
      { type: "response.reasoning_summary_text.delta", data: '{"output_index":0,"delta":"thinking"}' },
      { type: "response.output_item.done",
        data: '{"output_index":0,"item":{"type":"reasoning","id":"rs_1",' \
              '"summary":[{"type":"summary_text","text":"thinking"}],' \
              '"encrypted_content":"enc123","status":"completed"}}' },
      { type: "response.output_text.delta", data: '{"output_index":1,"delta":"hi"}' },
      { type: "response.completed", data: '{"response":{"usage":{"input_tokens":3,"output_tokens":2}}}' }
    ]
    chunks = events.map { |e| formatter.parse_stream_event(e) }.compact
    res = Rubik::LLM::ChunkAssembler.build(chunks)

    assert_equal "hi", res.text
    assert_equal "thinking", res.thought
    assert_equal 1, res.reasoning_blocks.size
    assert_equal "reasoning", res.reasoning_blocks.first["type"]
    assert_equal "enc123", res.reasoning_blocks.first["encrypted_content"]
  end

  def test_replay_filters_to_reasoning_items_and_whitelists_wire_keys
    provider = build_provider
    history = [
      { role: "assistant", content: nil,
        tool_calls: [{ "id" => "call_1", "tool" => "read_file", "args" => { "path" => "a.rb" } }],
        reasoning_blocks: [
          { "type" => "thinking", "thinking" => "anthropic text", "signature" => "sig" },
          { "type" => "reasoning", "id" => "rs_1", "summary" => [{ "type" => "summary_text", "text" => "t" }],
            "encrypted_content" => "enc123", "status" => "completed" },
          { "type" => "redacted_thinking", "data" => "xyz" }
        ] },
      { role: "tool", content: "contents", tool_call_id: "call_1" }
    ]
    payload = provider.send(:build_payload, "gpt-5", history, {}, capabilities: provider.capabilities)

    assert_equal({ "type" => "reasoning", "id" => "rs_1",
                   "summary" => [{ "type" => "summary_text", "text" => "t" }],
                   "encrypted_content" => "enc123" }, payload[:input][0])
    assert_equal "function_call", payload[:input][1]["type"]
    refute(payload[:input].any? { |item| ["thinking", "redacted_thinking"].include?(item["type"]) })
  end

  def test_stream_done_wholesale_args_after_deltas_do_not_duplicate
    formatter = Rubik::LLM::ResponsesFormatter.new
    events = [
      { type: "response.output_item.added",
        data: '{"output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_9","name":"calc","arguments":""}}' },
      { type: "response.function_call_arguments.delta",
        data: '{"output_index":0,"item_id":"fc_1","delta":"{\"x\":"}' },
      { type: "response.function_call_arguments.delta",
        data: '{"output_index":0,"item_id":"fc_1","delta":"1}"}' },
      { type: "response.output_item.done",
        data: '{"output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_9","name":"calc","arguments":"{\"x\":1}"}}' },
      { type: "response.completed", data: '{"response":{"usage":{"input_tokens":3,"output_tokens":2}}}' }
    ]
    chunks = events.map { |e| formatter.parse_stream_event(e) }.compact
    res = Rubik::LLM::ChunkAssembler.build(chunks)

    assert_equal [{ "id" => "call_9", "tool" => "calc", "args" => { "x" => 1 } }], res.tool_calls
  end

  def test_stream_arguments_delta_before_added_is_recovered_by_done
    formatter = Rubik::LLM::ResponsesFormatter.new
    events = [
      { type: "response.function_call_arguments.delta",
        data: '{"output_index":0,"item_id":"fc_1","delta":"{\"x\":"}' },
      { type: "response.output_item.added",
        data: '{"output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_9","name":"calc","arguments":""}}' },
      { type: "response.function_call_arguments.delta",
        data: '{"output_index":0,"item_id":"fc_1","delta":"1}"}' },
      { type: "response.output_item.done",
        data: '{"output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_9","name":"calc","arguments":"{\"x\":1}"}}' },
      { type: "response.completed", data: '{"response":{"usage":{"input_tokens":3,"output_tokens":2}}}' }
    ]
    chunks = events.map { |e| formatter.parse_stream_event(e) }.compact
    res = Rubik::LLM::ChunkAssembler.build(chunks)

    assert_equal [{ "id" => "call_9", "tool" => "calc", "args" => { "x" => 1 } }], res.tool_calls
  end

  def test_completed_only_stream_recovers_text_tool_calls_and_reasoning
    formatter = Rubik::LLM::ResponsesFormatter.new
    response = {
      "id" => "resp_1", "status" => "completed",
      "output" => [
        { "type" => "reasoning", "id" => "rs_1", "summary" => [{ "type" => "summary_text", "text" => "thinking" }],
          "encrypted_content" => "enc123" },
        { "type" => "function_call", "id" => "fc_1", "call_id" => "call_1", "name" => "read_file",
          "arguments" => '{"path":"a.rb"}' },
        { "type" => "message", "role" => "assistant",
          "content" => [{ "type" => "output_text", "text" => "done" }] }
      ],
      "usage" => { "input_tokens" => 10, "output_tokens" => 5 }
    }
    events = [{ type: "response.completed", data: JSON.generate({ "response" => response }) }]
    chunks = events.map { |e| formatter.parse_stream_event(e) }.compact
    res = Rubik::LLM::ChunkAssembler.build(chunks)

    assert_equal "done", res.text
    assert_equal "thinking", res.thought
    assert_equal [{ "id" => "call_1", "tool" => "read_file", "args" => { "path" => "a.rb" } }], res.tool_calls
    assert_equal "enc123", res.reasoning_blocks.first["encrypted_content"]
  end

  def test_completed_after_text_delta_recovers_tool_without_duplicating_text
    formatter = Rubik::LLM::ResponsesFormatter.new
    events = [
      { type: "response.output_text.delta", data: '{"output_index":1,"delta":"hello"}' },
      { type: "response.completed",
        data: '{"response":{"output":[' \
              '{"type":"function_call","id":"fc_1","call_id":"call_1","name":"calc","arguments":"{\\"x\\":1}"},' \
              '{"type":"message","role":"assistant","content":[{"type":"output_text","text":"hello"}]}' \
              '],"usage":{"input_tokens":3,"output_tokens":2}}}' }
    ]
    chunks = events.map { |e| formatter.parse_stream_event(e) }.compact
    res = Rubik::LLM::ChunkAssembler.build(chunks)

    assert_equal "hello", res.text
    assert_equal [{ "id" => "call_1", "tool" => "calc", "args" => { "x" => 1 } }], res.tool_calls
  end

  def test_stream_event_guards_non_hash_payloads
    formatter = Rubik::LLM::ResponsesFormatter.new
    assert_nil formatter.parse_stream_event({ type: "response.output_text.delta", data: "123" })

    chunk = formatter.parse_stream_event({ type: "response.output_item.added", data: '{"item":[1]}' })
    assert_nil chunk.text_delta
    assert_nil chunk.tool_use_delta

    done_chunk = formatter.parse_stream_event({ type: "response.output_item.done", data: '{"item":"weird"}' })
    assert_nil done_chunk.tool_use_delta
    assert_nil done_chunk.reasoning_block
  end

  def test_parse_response_guards_non_hash_body_and_string_error
    formatter = Rubik::LLM::ResponsesFormatter.new
    assert_raises(Rubik::LLM::ClientError) { formatter.parse_response("oops") }
    assert_raises(Rubik::LLM::ClientError) { formatter.parse_response(nil) }

    error = assert_raises(Rubik::LLM::ClientError) { formatter.parse_response({ "error" => "bad thing" }) }
    assert_includes error.message, "bad thing"
  end

  def test_format_input_skips_non_hash_tool_calls_and_format_tools_skips_non_hash_tools
    formatter = Rubik::LLM::ResponsesFormatter.new
    _instructions, items = formatter.format_input([{ role: "assistant", content: "hi", tool_calls: [nil] }])
    refute(items.any? { |item| item["type"] == "function_call" })

    tools = formatter.format_tools([nil, 123, { "name" => "calc", "description" => "d", "parameters" => { "type" => "object" } }])
    assert_equal(["calc"], tools.map { |t| t["name"] })
  end

  def test_id_less_assistant_and_tool_rows_pair_with_minted_call_id
    formatter = Rubik::LLM::ResponsesFormatter.new
    caps = Rubik::LLM::Capabilities.new(profile_id: "openai_responses", replay_reasoning: true)
    history = [
      { role: "assistant", content: nil, tool_calls: [{ "id" => "", "tool" => "read_file", "args" => { "path" => "a.rb" } }] },
      { role: "tool", content: "contents", tool_call_id: "" }
    ]
    _instructions, items = formatter.format_input(history, capabilities: caps)

    call = items.find { |item| item["type"] == "function_call" }
    output = items.find { |item| item["type"] == "function_call_output" }
    refute_empty call["call_id"]
    assert_equal call["call_id"], output["call_id"]
    assert_equal "call_fmt_0_0", call["call_id"]
  end

  def test_token_param_max_output_tokens_survives_override_normalization
    normalized = Rubik::LLM::Profiles.normalize_overrides({ "token_param" => "max_output_tokens" })
    assert_equal "max_output_tokens", normalized[:token_param]
  end

  def test_batch_malformed_arguments_carry_raw_fragment
    formatter = Rubik::LLM::ResponsesFormatter.new
    parts = formatter.parse_response({
                                       "output" => [
                                         { "type" => "function_call", "id" => "fc_1", "call_id" => "call_1", "name" => "read_file",
                                           "arguments" => '{"path":' }
                                       ]
                                     })

    assert_equal({}, parts[:tool_calls].first["args"])
    assert_equal '{"path":', parts[:tool_calls].first["malformed_args"]
  end

  # Issue #917: an empty call_id must not shadow a real item id, and a
  # fully blank id normalizes to nil like the other batch parsers.
  def test_batch_empty_call_id_falls_back_to_item_id_and_blank_becomes_nil
    formatter = Rubik::LLM::ResponsesFormatter.new
    parts = formatter.parse_response({
                                       "output" => [
                                         { "type" => "function_call", "id" => "fc_1", "call_id" => "", "name" => "read_file",
                                           "arguments" => "{}" },
                                         { "type" => "function_call", "id" => "  ", "name" => "write_file",
                                           "arguments" => "{}" }
                                       ]
                                     })

    assert_equal "fc_1", parts[:tool_calls][0]["id"]
    assert_nil parts[:tool_calls][1]["id"]
  end

  # Issue #917 follow-up: a blank streaming call_id must not shadow the
  # real item id in added/done deltas, the arguments-delta meta lookup,
  # or the completed-output position map — otherwise added+completed
  # assembles the same call twice (nil-id slot + real-id slot).
  def test_stream_blank_call_id_added_and_completed_assemble_one_call
    ["", "  "].each do |blank_call_id|
      formatter = Rubik::LLM::ResponsesFormatter.new
      response = {
        "status" => "completed",
        "output" => [
          { "type" => "message", "role" => "assistant", "content" => [{ "type" => "output_text", "text" => "a" }] },
          { "type" => "message", "role" => "assistant", "content" => [{ "type" => "output_text", "text" => "b" }] },
          { "type" => "function_call", "id" => "fc_1", "call_id" => blank_call_id, "name" => "calc", "arguments" => '{"x":1}' }
        ],
        "usage" => { "input_tokens" => 3, "output_tokens" => 2 }
      }
      events = [
        { type: "response.output_item.added",
          data: JSON.generate({ "output_index" => 2,
                                "item" => { "type" => "function_call", "id" => "fc_1", "call_id" => blank_call_id, "name" => "calc", "arguments" => "" } }) },
        { type: "response.completed", data: JSON.generate({ "response" => response }) }
      ]
      chunks = events.map { |e| formatter.parse_stream_event(e) }.compact

      assert_equal "fc_1", chunks[0].tool_use_delta["id"]
      completed_delta = Array(chunks[1].tool_use_delta).first
      assert_equal "fc_1", completed_delta["id"]
      assert_equal 2, completed_delta["index"]

      res = Rubik::LLM::ChunkAssembler.build(chunks)
      assert_equal [{ "id" => "fc_1", "tool" => "calc", "args" => { "x" => 1 } }], res.tool_calls
    end
  end

  def test_stream_blank_call_id_arguments_delta_and_done_use_item_id
    formatter = Rubik::LLM::ResponsesFormatter.new
    events = [
      { type: "response.output_item.added",
        data: '{"output_index":2,"item":{"type":"function_call","id":"fc_1","call_id":"","name":"calc","arguments":""}}' },
      { type: "response.function_call_arguments.delta",
        data: '{"output_index":2,"item_id":"fc_1","delta":"{\"x\":"}' },
      { type: "response.function_call_arguments.delta",
        data: '{"output_index":2,"item_id":"fc_1","delta":"1}"}' },
      { type: "response.output_item.done",
        data: '{"output_index":2,"item":{"type":"function_call","id":"fc_1","call_id":"","name":"calc","arguments":"{\"x\":1}"}}' },
      { type: "response.completed", data: '{"response":{"usage":{"input_tokens":3,"output_tokens":2}}}' }
    ]
    chunks = events.map { |e| formatter.parse_stream_event(e) }.compact

    delta_ids = chunks.filter_map { |c| c.tool_use_delta&.dig("id") }
    assert_equal ["fc_1", "fc_1", "fc_1", "fc_1"], delta_ids
    res = Rubik::LLM::ChunkAssembler.build(chunks)
    assert_equal [{ "id" => "fc_1", "tool" => "calc", "args" => { "x" => 1 } }], res.tool_calls
  end

  def test_document_block_with_data_emits_input_file_and_without_data_is_skipped
    formatter = Rubik::LLM::ResponsesFormatter.new
    _instructions, items = formatter.format_input([
                                                    { role: "user", content: [{ "type" => "document", "data" => "QUJD", "media_type" => "application/pdf" }] }
                                                  ])
    assert_equal [{ "type" => "input_file", "file_data" => "data:application/pdf;base64,QUJD" }], items.first["content"]

    _instructions, items = formatter.format_input([
                                                    { role: "user", content: [{ "type" => "document", "data" => "data:text/plain;base64,QUJD" }] }
                                                  ])
    assert_equal "data:text/plain;base64,QUJD", items.first["content"].first["file_data"]

    _instructions, items = formatter.format_input([
                                                    { role: "user", content: [{ "type" => "document" }] }
                                                  ])
    assert_empty items.first["content"]
  end

  # Issue #1122: per-index emission tracking ensures a second completed
  # tool call, message, or reasoning summary is recovered instead of dropped.
  def test_completed_recovers_second_tool_call_and_message_per_index
    formatter = Rubik::LLM::ResponsesFormatter.new
    events = [
      { type: "response.output_text.delta", data: JSON.dump("output_index" => 0, "delta" => "first ") },
      { type: "response.output_item.added",
        data: JSON.dump("output_index" => 1,
                        "item" => { "type" => "function_call", "id" => "fc_1", "call_id" => "call_1",
                                    "name" => "read_file", "arguments" => "" }) },
      { type: "response.function_call_arguments.delta",
        data: JSON.dump("output_index" => 1, "item_id" => "fc_1", "delta" => '{"path":"a.rb"}') },
      { type: "response.completed",
        data: JSON.dump(
          "response" => {
            "output" => [
              { "type" => "message", "role" => "assistant",
                "content" => [{ "type" => "output_text", "text" => "first " }] },
              { "type" => "function_call", "id" => "fc_1", "call_id" => "call_1",
                "name" => "read_file", "arguments" => '{"path":"a.rb"}' },
              { "type" => "message", "role" => "assistant",
                "content" => [{ "type" => "output_text", "text" => "second" }] },
              { "type" => "function_call", "id" => "fc_2", "call_id" => "call_2",
                "name" => "write_file", "arguments" => '{"path":"b.rb"}' }
            ],
            "usage" => { "input_tokens" => 5, "output_tokens" => 4 }
          }
        ) }
    ]
    chunks = events.map { |e| formatter.parse_stream_event(e) }.compact
    res = Rubik::LLM::ChunkAssembler.build(chunks)

    assert_equal "first second", res.text
    assert_equal 2, res.tool_calls.size
    assert_equal({ "id" => "call_1", "tool" => "read_file", "args" => { "path" => "a.rb" } }, res.tool_calls[0])
    assert_equal({ "id" => "call_2", "tool" => "write_file", "args" => { "path" => "b.rb" } }, res.tool_calls[1])
  end

  # Issue #1122: data-only SSE gateways send event type "message" and carry
  # the real event kind in JSON parsed["type"].
  def test_data_only_sse_events_dispatch_on_parsed_type
    formatter = Rubik::LLM::ResponsesFormatter.new
    delta = formatter.parse_stream_event(
      type: "message",
      data: JSON.dump("type" => "response.output_text.delta", "output_index" => 0, "delta" => "hi")
    )
    assert_equal "hi", delta.text_delta

    done = formatter.parse_stream_event(
      type: "message",
      data: JSON.dump("type" => "response.completed", "response" => { "usage" => { "input_tokens" => 2, "output_tokens" => 1 } })
    )
    assert done.done?
    assert_equal({ "input_tokens" => 2, "output_tokens" => 1 }, done.usage)
  end

  # Issue #1122: tool-bearing assistant turns preserve image/document blocks.
  def test_format_input_preserves_media_blocks_on_tool_bearing_assistant_turn
    formatter = Rubik::LLM::ResponsesFormatter.new
    _instructions, items = formatter.format_input([
                                                    {
                                                      role: "assistant",
                                                      content: [
                                                        { "type" => "text", "text" => "Look:" },
                                                        { "type" => "image", "url" => "https://example.com/a.png" }
                                                      ],
                                                      tool_calls: [{ "id" => "call_1", "tool" => "calc", "args" => { "x" => 1 } }]
                                                    }
                                                  ])
    assert_equal "assistant", items[0]["role"]
    assert_equal [
      { "type" => "output_text", "text" => "Look:" },
      { "type" => "input_image", "image_url" => "https://example.com/a.png" }
    ], items[0]["content"]
    assert_equal "function_call", items[1]["type"]

    _instructions, items_empty = formatter.format_input([
                                                          {
                                                            role: "assistant",
                                                            content: [{ "type" => "unknown_block" }],
                                                            tool_calls: [{ "id" => "call_1", "tool" => "calc", "args" => {} }]
                                                          }
                                                        ])
    assert_equal 1, items_empty.size
    assert_equal "function_call", items_empty[0]["type"]
  end

  # Issue #1155: tool_choice must be validated to match sibling dialects and
  # omitted when no tools are present.
  def test_build_payload_validates_tool_choice_and_gates_on_tools
    provider = build_provider
    tools = [{ name: "calc", description: "Calculate", parameters: { type: "object", properties: {} } }]

    ["auto", "required", "none"].each do |choice|
      payload = provider.send(:build_payload, "gpt-5", [], { tools: tools, tool_choice: choice }, capabilities: provider.capabilities)
      assert_equal choice, payload[:tool_choice]
    end
    assert_equal "auto", provider.send(:build_payload, "gpt-5", [], { tools: tools, tool_choice: :auto }, capabilities: provider.capabilities)[:tool_choice]
    assert_equal({ "type" => "function", "name" => "calc" },
                 provider.send(:build_payload, "gpt-5", [], { tools: tools, tool_choice: { name: "calc" } }, capabilities: provider.capabilities)[:tool_choice])
    assert_equal({ "type" => "function", "name" => "calc" },
                 provider.send(:build_payload, "gpt-5", [], { tools: tools, tool_choice: { "function" => { "name" => "calc" } } },
                               capabilities: provider.capabilities)[:tool_choice])

    no_tools_payload = provider.send(:build_payload, "gpt-5", [], { tool_choice: "required" }, capabilities: provider.capabilities)
    refute no_tools_payload.key?(:tool_choice), "tool_choice must be omitted when no tools are present"

    [42, [1, 2], {}, { name: "   " }, "bogus", :bogus].each do |bad|
      err = assert_raises(Rubik::LLM::ClientError) do
        provider.send(:build_payload, "gpt-5", [], { tools: tools, tool_choice: bad }, capabilities: provider.capabilities)
      end
      assert_includes err.message, "tool_choice"
    end
  end

  # Issue #1155: invalid tool_choice raises ClientError through FailoverProvider
  # instead of escaping as a raw TypeError.
  def test_invalid_tool_choice_raises_client_error_through_failover_provider
    require "rubik/llm/failover_provider"
    require "rubik/llm/circuit_breaker"

    primary = build_provider
    fallback = build_provider
    decorator = Rubik::LLM::FailoverProvider.new(
      primary: primary, primary_key: "primary",
      fallbacks: [["fallback", fallback]],
      circuit_breaker: Rubik::LLM::CircuitBreaker.new
    )
    tools = [{ name: "calc", description: "Calculate", parameters: { type: "object", properties: {} } }]

    err = assert_raises(Rubik::LLM::ClientError) do
      decorator.complete([{ role: "user", content: "hi" }], tools: tools, tool_choice: 42)
    end
    assert_includes err.message, "tool_choice"
  end
end
