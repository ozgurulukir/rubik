# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "rubik/llm/openai_responses"
require "rubik/llm/registry"

# Issue #887: OpenAI Responses adapter — stateless input, typed output
# items, reasoning replay via #888, in-band errors.
class TestLLMResponsesProvider < Minitest::Test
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
    config = Rubik::Config.new(root_dir: Dir.mktmpdir, home_dir: Dir.mktmpdir)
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
end
