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

  # Issue #919: the legacy branch mirrors the parseable host rule and
  # decides on the bare base, reattaching any query/fragment.
  def test_legacy_endpoint_mirrors_parseable_host_and_query_rules
    assert_equal "api.deepseek.com/chat/completions",
                 OpenAICompatibleProvider.normalize_endpoint("api.deepseek.com")
    assert_equal "api.cline.bot/api/v1/chat/completions",
                 OpenAICompatibleProvider.normalize_endpoint("api.cline.bot/api")
    assert_equal "gw.example.com/v1/chat/completions?api-version=2024-06-01",
                 OpenAICompatibleProvider.normalize_endpoint("gw.example.com/v1?api-version=2024-06-01")
    assert_equal "localhost:8000/v1/chat/completions?x=1",
                 OpenAICompatibleProvider.normalize_endpoint("localhost:8000/v1/chat/completions?x=1")
  end

  # Issue #925: a direct no-caps schemeless construction resolves the
  # host profile's capabilities, not generic ones.
  def test_schemeless_direct_provider_resolves_host_profile_capabilities
    provider = OpenAICompatibleProvider.new(endpoint: "api.deepseek.com", model: "deepseek-chat")

    assert_equal "deepseek", provider.capabilities.profile_id
    assert_equal 64_000, provider.capabilities.context_limit
    assert_equal "api.deepseek.com/chat/completions", provider.endpoint
    assert_equal "deepseek", provider.capabilities_for("other-model").profile_id
  end

  def test_legacy_endpoint_chat_tail_and_plain_api_root
    assert_equal "localhost:8000/deployments/chat/completions",
                 OpenAICompatibleProvider.normalize_endpoint("localhost:8000/deployments/chat")
    assert_equal "localhost:8000/api/chat/completions",
                 OpenAICompatibleProvider.normalize_endpoint("localhost:8000/api")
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

  # Issue #919: a provider removed from config is evicted, not just
  # dropped from the catalog — list/catalog/get/get_for must not route
  # to its stale endpoint/key any more.
  def test_reload_evicts_removed_provider_from_registry
    config = {
      "providers" => {
        "proxy" => {
          "endpoint" => "https://proxy.example", "dialect" => "generic",
          "models" => [{ "name" => "m1", "context_limit" => 1234 }]
        }
      }
    }
    registry = Registry.new(config)
    assert_includes registry.list, "proxy"

    registry.load_from_config({ "providers" => {} })

    refute_includes registry.list, "proxy"
    refute registry.catalog.key?("proxy")
    assert_nil registry.get("proxy")
    assert_nil registry.get_for({ "provider" => "proxy", "name" => "m1" })
  end

  def test_reload_with_nil_config_clears_catalog_and_evicts_providers
    config = { "providers" => { "proxy" => { "endpoint" => "https://proxy.example", "models" => [{ "name" => "m1" }] } } }
    registry = Registry.new(config)

    registry.load_from_config(nil)

    assert_empty registry.models_catalog
    assert_nil registry.get("proxy")
  end

  # Issue #919: a dynamically registered provider (Registry#register,
  # plugins/tests) is not config-owned, so an unrelated reload must not
  # evict it — including when it was registered after a config
  # declaration of the same key left that key in the previous specs.
  def test_reload_preserves_dynamically_registered_provider
    registry = Registry.new
    dynamic = OpenAICompatibleProvider.new(
      name: "plugin", endpoint: "https://plugin.example/v1/chat/completions", model: "m-plugin"
    )
    registry.register("plugin", dynamic)

    registry.load_from_config({ "providers" => {} })

    assert_same dynamic, registry.get("plugin")
    assert_includes registry.list, "plugin"
    assert_equal dynamic.endpoint, registry.get_for({ "provider" => "plugin", "name" => "m-plugin" }).endpoint

    declared = {
      "providers" => {
        "plugin" => { "endpoint" => "https://declared.example/v1/chat/completions", "models" => [{ "name" => "m-plugin" }] }
      }
    }
    registry.load_from_config(declared)
    registry.register("plugin", dynamic)

    registry.load_from_config({ "providers" => {} })

    assert_same dynamic, registry.get("plugin")
    assert_includes registry.list, "plugin"
  end

  # Issue #919: once config declares the key it owns it — a later reload
  # without the declaration evicts the provider even though it was
  # originally registered dynamically.
  def test_reload_evicts_provider_after_config_takes_ownership
    registry = Registry.new
    dynamic = OpenAICompatibleProvider.new(
      name: "plugin", endpoint: "https://plugin.example/v1/chat/completions", model: "m-plugin"
    )
    registry.register("plugin", dynamic)

    declared = {
      "providers" => {
        "plugin" => { "endpoint" => "https://declared.example/v1/chat/completions", "models" => [{ "name" => "m-plugin" }] }
      }
    }
    registry.load_from_config(declared)

    refute_same dynamic, registry.get("plugin")
    assert_includes registry.list, "plugin"

    registry.load_from_config({ "providers" => {} })

    assert_nil registry.get("plugin")
    refute_includes registry.list, "plugin"
    assert_nil registry.get_for({ "provider" => "plugin", "name" => "m-plugin" })
  end

  def test_reload_restores_default_instance_for_removed_builtin_override
    config = {
      "providers" => {
        "openai" => { "type" => "openai_compatible", "endpoint" => "https://custom.example/v1/chat/completions",
                      "api_key" => "K", "models" => [{ "name" => "m1" }] }
      }
    }
    registry = Registry.new(config)
    assert_instance_of OpenAICompatibleProvider, registry.get("openai")

    registry.load_from_config({ "providers" => {} })

    restored = registry.get("openai")
    assert_instance_of OpenAIProvider, restored
    assert_equal "https://api.openai.com/v1/chat/completions", restored.endpoint
    assert_nil restored.api_key
  end

  def test_reload_applies_redeclared_catalog_override_values
    config = lambda do |limit|
      { "providers" => { "proxy" => { "endpoint" => "https://proxy.example", "models" => [{ "name" => "m1", "context_limit" => limit }] } } }
    end
    registry = Registry.new(config.call(1234))
    assert_equal 1234, registry.context_limit_for("proxy", "m1")

    registry.load_from_config(config.call(9999))

    assert_equal 9999, registry.context_limit_for("proxy", "m1")
    routed = registry.get_for({ "provider" => "proxy", "name" => "m1" })
    assert_equal 9999, routed.catalog_capability_overrides["m1"]["context_limit"]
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

  # Issue #919: temperature gating through resolved profile caps, not
  # hand-built ones — gpt-5's pattern drops it, gpt-4o keeps it.
  def test_responses_payload_temperature_follows_resolved_model_caps
    gpt5_caps = Profiles.resolve(model_name: "gpt-5", dialect: "openai_responses")
    refute gpt5_caps.supports_temperature
    provider5 = OpenAIResponsesProvider.new(model: "gpt-5", capabilities: gpt5_caps)
    payload5 = provider5.send(
      :build_payload, "gpt-5", [{ role: "user", content: "hi" }],
      { temperature: 0.3, max_tokens: 10 }, stream: false, capabilities: gpt5_caps
    )
    refute payload5.key?(:temperature)

    gpt4_caps = Profiles.resolve(model_name: "gpt-4o", dialect: "openai_responses")
    assert gpt4_caps.supports_temperature
    provider4 = OpenAIResponsesProvider.new(model: "gpt-4o", capabilities: gpt4_caps)
    payload4 = provider4.send(
      :build_payload, "gpt-4o", [{ role: "user", content: "hi" }],
      { temperature: 0.3, max_tokens: 10 }, stream: false, capabilities: gpt4_caps
    )
    assert_in_delta 0.3, payload4[:temperature]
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

  # Issue #919: completed-fallback suppression is per output index — a
  # reasoning item that never streamed its done chunk is still recovered.
  def test_completed_fallback_recovers_reasoning_items_that_never_streamed
    formatter = ResponsesFormatter.new
    rs1 = { "type" => "reasoning", "id" => "rs_1", "encrypted_content" => "e1" }
    rs2 = { "type" => "reasoning", "id" => "rs_2", "encrypted_content" => "e2" }
    first = formatter.parse_stream_event(
      type: "response.output_item.done", data: JSON.generate("output_index" => 0, "item" => rs1)
    )
    final = formatter.parse_stream_event(
      type: "response.completed",
      data: JSON.generate("response" => { "status" => "completed",
                                          "output" => [rs1, { "type" => "message", "content" => [{ "type" => "output_text", "text" => "hi" }] }, rs2] })
    )
    result = ChunkAssembler.build([first, final], streamed: true)

    assert_equal(["rs_1", "rs_2"], result.reasoning_blocks.map { |block| block["id"] })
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

  # Issue #919: the other direction — Responses replay narrows to its
  # own reasoning items and drops Anthropic thinking blocks.
  def test_responses_replay_ignores_anthropic_thinking_blocks
    history = [
      { role: "assistant", content: "calling", tool_calls: [{ "id" => "c1", "tool" => "calc", "args" => {} }],
        reasoning_blocks: [{ "type" => "thinking", "thinking" => "t", "signature" => "s" },
                           { "type" => "redacted_thinking", "data" => "d" }] }
    ]
    original = Marshal.load(Marshal.dump(history))

    _instructions, items = ResponsesFormatter.new.format_input(
      history, capabilities: Capabilities.new(profile_id: "openai_responses", replay_reasoning: true)
    )

    refute(items.any? { |item| item["type"] == "reasoning" })
    assert_equal original, history, "replay narrowing must not mutate stored history"
  end

  # Issue #919: Anthropic cap-off strips thinking without mutating the
  # stored row (the Responses direction is pinned by
  # test_replay_cap_is_the_single_gate_and_does_not_mutate_history).
  def test_anthropic_replay_cap_off_does_not_mutate_history
    history = [
      { role: "assistant", content: "calling", tool_calls: [{ "id" => "c1", "tool" => "calc", "args" => {} }],
        reasoning_blocks: [{ "type" => "thinking", "thinking" => "t", "signature" => "s" }] }
    ]
    original = Marshal.load(Marshal.dump(history))

    messages = Rubik::LLM::AnthropicFormatter.new.format_messages(
      history, capabilities: Capabilities.new(profile_id: "anthropic", replay_reasoning: false)
    )

    refute messages.to_s.include?("thinking")
    assert_equal original, history
  end
end
