# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "rubik/llm/profiles"
require "rubik/llm/registry"
require "rubik/llm/openai_compatible"
require "rubik/llm/openai_responses"
require "rubik/llm/responses_formatter"
require "rubik/llm/chunk_assembler"

# Issues #909, #912, #913: profile reload/endpoint seams and the Responses
# adapter's temperature, incomplete-status, dialect-alias, and reasoning
# recovery behavior.
class TestLLMProfilesResponsesHardening < Minitest::Test
  include Rubik::LLM

  # ---------- #912: legacy endpoint + catalog reload ----------

  def test_legacy_endpoint_honors_the_resolved_profile_path
    caps = Capabilities.new(profile_id: "deepseek", endpoint_path: "/custom/chat/completions")

    assert_equal "localhost:8000/custom/chat/completions",
                 OpenAICompatibleProvider.normalize_endpoint("localhost:8000", capabilities: caps)
  end

  def test_legacy_endpoint_does_not_double_a_version_segment
    caps = Capabilities.new(profile_id: "deepseek", endpoint_path: "/v1/chat/completions")

    assert_equal "localhost:8000/v1/chat/completions",
                 OpenAICompatibleProvider.normalize_endpoint("localhost:8000/v1", capabilities: caps)
  end

  def test_legacy_endpoint_ignores_non_chat_profiles
    caps = Capabilities.new(profile_id: "anthropic", endpoint_path: "/v1/messages")

    assert_equal "localhost:8000/v1/chat/completions",
                 OpenAICompatibleProvider.normalize_endpoint("localhost:8000", capabilities: caps)
  end

  def test_legacy_endpoint_mirrors_the_openrouter_api_root
    caps = Capabilities.new(profile_id: "openrouter", endpoint_path: "/api/v1/chat/completions")

    assert_equal "localhost:8000/api/v1/chat/completions",
                 OpenAICompatibleProvider.normalize_endpoint("localhost:8000/api", capabilities: caps)
  end

  def test_legacy_endpoint_does_not_stack_a_profile_on_a_versioned_base
    caps = Capabilities.new(profile_id: "openrouter", endpoint_path: "/api/v1/chat/completions")

    assert_equal "localhost:8000/v1/chat/completions",
                 OpenAICompatibleProvider.normalize_endpoint("localhost:8000/v1", capabilities: caps)
  end

  def test_reload_drops_catalog_entries_for_removed_providers
    config = {
      "providers" => {
        "proxy" => {
          "endpoint" => "https://proxy.example", "dialect" => "generic",
          "models" => [{ "name" => "m1", "context_limit" => 1234 }]
        }
      }
    }
    registry = Registry.new(config)
    refute_empty registry.models_catalog

    registry.load_from_config({ "providers" => {} })

    assert_empty registry.models_catalog
    assert_empty registry.instance_variable_get(:@provider_specs)
  end

  def test_reload_refreshes_the_catalog_for_a_redeclared_provider
    config = lambda do |model|
      { "providers" => { "proxy" => { "endpoint" => "https://proxy.example", "models" => [{ "name" => model }] } } }
    end
    registry = Registry.new(config.call("m1"))
    assert registry.models_catalog.key?("proxy/m1")

    registry.load_from_config(config.call("m2"))

    refute registry.models_catalog.key?("proxy/m1")
    assert registry.models_catalog.key?("proxy/m2")
  end

  # ---------- #913: dialect alias + provider-name edge ----------

  def test_hyphenated_dialect_normalizes_to_the_underscore_profile
    assert Profiles.known?("openai-responses")

    caps = Profiles.resolve(model_name: "gpt-5", dialect: "openai-responses")
    assert_equal "openai_responses", caps.profile_id
    assert_equal "max_output_tokens", caps.token_param
  end

  def test_provider_named_openai_responses_does_not_select_the_profile_without_dialect
    caps = Profiles.resolve(model_name: "gpt-5", provider_name: "openai_responses")
    refute_equal "openai_responses", caps.profile_id

    explicit = Profiles.resolve(model_name: "gpt-5", provider_name: "openai_responses", dialect: "openai_responses")
    assert_equal "openai_responses", explicit.profile_id
  end

  def test_vendor_prefixed_openai_responses_does_not_select_the_profile_without_dialect
    caps = Profiles.resolve(model_name: "openai_responses/gpt-5", provider_name: "x")
    refute_equal "openai_responses", caps.profile_id
    refute_equal "max_output_tokens", caps.token_param

    hyphenated = Profiles.resolve(model_name: "openai-responses/gpt-5", provider_name: "x")
    refute_equal "openai_responses", hyphenated.profile_id

    explicit = Profiles.resolve(model_name: "openai_responses/gpt-5", dialect: "openai_responses")
    assert_equal "openai_responses", explicit.profile_id
  end

  # ---------- #913: temperature ----------

  def test_responses_payload_keeps_temperature_when_supported
    caps = Capabilities.new(profile_id: "openai_responses", supports_temperature: true)
    provider = OpenAIResponsesProvider.new(model: "gpt-5", capabilities: caps)

    payload = provider.send(
      :build_payload, "gpt-5", [{ role: "user", content: "hi" }],
      { temperature: 0.3, max_tokens: 10 }, stream: false, capabilities: caps
    )

    assert_in_delta 0.3, payload[:temperature]
  end

  def test_responses_payload_drops_temperature_when_unsupported
    caps = Capabilities.new(profile_id: "openai_responses", supports_temperature: false)
    provider = OpenAIResponsesProvider.new(model: "gpt-5", capabilities: caps)

    payload = provider.send(
      :build_payload, "gpt-5", [{ role: "user", content: "hi" }],
      { temperature: 0.3, max_tokens: 10 }, stream: false, capabilities: caps
    )

    refute payload.key?(:temperature)
  end

  # ---------- #913: incomplete status ----------

  def test_incomplete_batch_response_logs_a_diagnostic_and_keeps_partial_text
    warnings = []
    formatter = ResponsesFormatter.new
    response = {
      "status" => "incomplete",
      "incomplete_details" => { "reason" => "max_output_tokens" },
      "output" => [{ "type" => "message", "content" => [{ "type" => "output_text", "text" => "partial" }] }]
    }

    parts = nil
    Rubik::Log.stub(:warn, ->(area, message) { warnings << [area, message] }) do
      parts = formatter.parse_response(response)
    end

    assert_equal "partial", parts[:text]
    diagnostic = warnings.any? { |_, message| message.include?("incomplete") && message.include?("max_output_tokens") }
    assert diagnostic
  end

  def test_incomplete_stream_event_recovers_partial_output
    formatter = ResponsesFormatter.new
    response = {
      "status" => "incomplete",
      "incomplete_details" => { "reason" => "max_output_tokens" },
      "output" => [{ "type" => "message", "content" => [{ "type" => "output_text", "text" => "partial" }] }]
    }

    chunk = nil
    warnings = []
    Rubik::Log.stub(:warn, ->(area, message) { warnings << [area, message] }) do
      chunk = formatter.parse_stream_event(type: "response.incomplete", data: JSON.generate("response" => response))
    end

    refute_nil chunk
    assert chunk.done?
    assert_equal "partial", chunk.text_delta
    diagnostic = warnings.any? { |_, message| message.include?("incomplete") && message.include?("max_output_tokens") }
    assert diagnostic
  end

  # ---------- #909: reasoning replay decisions ----------

  def test_replay_cap_is_the_single_gate_and_does_not_mutate_history
    blocks = [{ "type" => "reasoning", "id" => "rs_1", "encrypted_content" => "e" }]
    history = [
      { role: "user", content: "hi" },
      { role: "assistant", content: "calling", tool_calls: [{ "id" => "c1", "tool" => "calc", "args" => {} }],
        reasoning_blocks: blocks },
      { role: "tool", content: "4", tool_call_id: "c1" }
    ]

    _instructions, off = ResponsesFormatter.new.format_input(
      history, capabilities: Capabilities.new(profile_id: "openai_responses", replay_reasoning: false)
    )
    replayed_off = off.any? { |item| item["type"] == "reasoning" }
    refute replayed_off
    assert_equal blocks, history[1][:reasoning_blocks], "a mid-session cap change must not strip stored blocks"

    _instructions, on = ResponsesFormatter.new.format_input(
      history, capabilities: Capabilities.new(profile_id: "openai_responses", replay_reasoning: true)
    )
    replayed_on = on.any? { |item| item["type"] == "reasoning" }
    assert replayed_on
  end

  def test_completed_fallback_recovers_every_reasoning_block_at_its_output_index
    formatter = ResponsesFormatter.new
    response = {
      "status" => "completed",
      "output" => [
        { "type" => "reasoning", "id" => "rs_1", "encrypted_content" => "e1" },
        { "type" => "message", "content" => [{ "type" => "output_text", "text" => "hi" }] },
        { "type" => "reasoning", "id" => "rs_2", "encrypted_content" => "e2" },
        { "type" => "function_call", "call_id" => "c1", "name" => "calc", "arguments" => "{}" }
      ],
      "usage" => { "input_tokens" => 1, "output_tokens" => 2 }
    }

    chunk = formatter.parse_stream_event(type: "response.completed", data: JSON.generate("response" => response))
    result = ChunkAssembler.build([chunk], streamed: true)

    ids = result.reasoning_blocks.map { |block| block["id"] }
    assert_equal ["rs_1", "rs_2"], ids
    assert_equal "hi", result.text
    assert_equal "c1", result.tool_calls.first["id"]
  end

  def test_output_item_done_and_completed_do_not_duplicate_a_reasoning_block
    formatter = ResponsesFormatter.new
    item = { "type" => "reasoning", "id" => "rs_1", "encrypted_content" => "e" }

    first = formatter.parse_stream_event(
      type: "response.output_item.done", data: JSON.generate("output_index" => 0, "item" => item)
    )
    final = formatter.parse_stream_event(
      type: "response.completed",
      data: JSON.generate("response" => { "status" => "completed", "output" => [item] })
    )
    result = ChunkAssembler.build([first, final], streamed: true)

    assert_equal 1, result.reasoning_blocks.size
  end

  def test_sanitize_keeps_responses_reasoning_blocks_across_turns
    row = {
      role: "assistant", content: "calling",
      tool_calls: [{ "id" => "c1", "tool" => "calc", "args" => {} }],
      reasoning_blocks: [{ "type" => "reasoning", "id" => "rs_1", "encrypted_content" => "e" }]
    }

    sanitized = Rubik::Prompt::ConversationRows.sanitize_dialogue_turn(row)

    refute_nil sanitized
    assert_equal "rs_1", sanitized[:reasoning_blocks].first["id"]
  end

  def test_anthropic_replay_ignores_responses_reasoning_items
    caps = Capabilities.new(profile_id: "anthropic", replay_reasoning: true)
    message = { role: "assistant", content: "x", reasoning_blocks: [{ "type" => "reasoning", "id" => "rs_1" }] }
    formatter = Rubik::LLM::AnthropicFormatter.new

    assert_empty formatter.send(:extract_reasoning_blocks, message, caps)
  end
end
