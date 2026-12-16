# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "rubik/connect"

# Issue #886: provider/model behavior is selected by one capability
# profile resolved per field — model entry capabilities > provider
# capabilities > built-in profile (dialect, else vendor/ prefix, else
# endpoint host, else provider name) > generic. These tests pin every
# precedence level plus the golden payloads the migration must not
# change (and the gpt-5 fix from #883 it must make).
class TestLlmCapabilitiesProfiles < Minitest::Test
  Profiles = Rubik::LLM::Profiles

  def setup
    @root = Dir.mktmpdir("rubik_caps_root")
    @home = Dir.mktmpdir("rubik_caps_home")
  end

  def teardown
    FileUtils.rm_rf(@root)
    FileUtils.rm_rf(@home)
  end

  def new_config
    Rubik::Config.new(root_dir: @root, home_dir: @home)
  end

  # ── resolver precedence ─────────────────────────────────────────────

  def test_generic_is_the_fallback_everywhere
    caps = Profiles.resolve(model_name: "some-model", endpoint: "http://localhost:8000/v1")

    assert_equal "generic", caps.profile_id
    assert_equal "max_tokens", caps.token_param
    assert caps.supports_temperature
    assert_equal :none, caps.reasoning
    assert caps.stream_usage
    refute caps.prompt_caching
    assert_equal :as_user, caps.mid_system_role
    refute caps.split_stream_index
    assert_equal 32_768, caps.context_limit
    assert_equal 8_192, caps.max_output_tokens
    assert caps.tool_native
  end

  def test_dialect_selects_the_profile
    caps = Profiles.resolve(model_name: "whatever", dialect: "deepseek", endpoint: "http://localhost:8000")

    assert_equal "deepseek", caps.profile_id
    assert_equal "/chat/completions", caps.endpoint_path
    assert_equal 64_000, caps.context_limit
    assert_equal 16_384, caps.max_output_tokens
  end

  def test_vendor_prefix_selects_profile_and_strips_for_patterns
    caps = Profiles.resolve(model_name: "openai/o3-mini", endpoint: "http://localhost:8000/v1")

    assert_equal "openai", caps.profile_id
    assert_equal "max_completion_tokens", caps.token_param
    assert_equal :effort, caps.reasoning
    refute caps.supports_temperature
  end

  # Issue #951: one Unicode-aware normalization spelling for model
  # names — nil/blank (including NBSP-only) counts as missing.
  def test_normalize_model_name_trims_unicode_whitespace_and_rejects_blank
    assert_nil Profiles.normalize_model_name(nil)
    assert_nil Profiles.normalize_model_name("")
    assert_nil Profiles.normalize_model_name("   ")
    assert_nil Profiles.normalize_model_name("\u00A0")
    assert_equal "gpt-4o", Profiles.normalize_model_name(" gpt-4o ")
    assert_equal "gpt-4", Profiles.normalize_model_name("\u00A0gpt-4\u00A0")

    frozen = " gpt-4o ".dup.freeze
    assert_equal "gpt-4o", Profiles.normalize_model_name(frozen)
    assert_equal " gpt-4o ", frozen
  end

  # Issue #958: non-scalar config junk counts as missing instead of
  # stringifying into a garbage model name; Symbol/Numeric scalars
  # keep working (the ToolCallId.present guard).
  def test_normalize_model_name_rejects_non_scalar_values
    assert_nil Profiles.normalize_model_name(["gpt-4"])
    assert_nil Profiles.normalize_model_name({ "a" => 1 })
    assert_nil Profiles.normalize_model_name(false)
    assert_nil Profiles.normalize_model_name(true)
    assert_equal "gpt-4", Profiles.normalize_model_name(:" gpt-4 ")
    assert_equal "123", Profiles.normalize_model_name(123)
  end

  # Issue #974: normalize_identifier routes through ProviderKey.normalize
  # (Unicode trim, downcase, invalid-encoding-safe) while preserving the
  # hyphen-to-underscore spelling and nil-when-blank semantics.
  def test_normalize_identifier_trims_unicode_and_rejects_invalid_encoding
    assert_equal "openai_responses", Profiles.normalize_identifier("\u00A0OpenAI-Responses\u00A0")
    assert_equal "openai_responses", Profiles.normalize_identifier(" openai-responses ")
    assert_equal "openai_responses", Profiles.normalize_identifier("openai-responses")
    assert_equal "anthropic", Profiles.normalize_identifier(:Anthropic)
    assert_nil Profiles.normalize_identifier("OpenAI\xFF".dup.force_encoding("UTF-8"))
    assert_nil Profiles.normalize_identifier(nil)
    assert_nil Profiles.normalize_identifier("")
    assert_nil Profiles.normalize_identifier("   ")
    assert_nil Profiles.normalize_identifier("\u00A0")
  end

  # Issue #951: bare_model_name trims the whole name before stripping
  # the vendor prefix, and keeps its historical "" for nil/blank input.
  def test_bare_model_name_trims_padded_and_vendor_prefixed_names
    assert_equal "gpt-5", Profiles.bare_model_name(" openai/gpt-5 ")
    assert_equal "gpt-5", Profiles.bare_model_name("gpt-5")
    assert_equal "gpt-4", Profiles.bare_model_name("\u00A0gpt-4\u00A0")
    assert_equal "", Profiles.bare_model_name(nil)
    assert_equal "", Profiles.bare_model_name("   ")
    assert_equal "openai", Profiles.vendor_prefix(" openai/gpt-5 ")
    assert_equal "openai", Profiles.vendor_prefix("\u00A0openai/gpt-5")
  end

  # Issue #951: padded names hit the anchored model patterns exactly
  # like their clean twins (/\Agpt-5\b/i must not miss " gpt-5 ").
  def test_resolve_applies_model_pattern_to_padded_names
    clean = Profiles.resolve(model_name: "gpt-5", provider_name: "openai")

    assert_equal clean, Profiles.resolve(model_name: " gpt-5 ", provider_name: "openai")
    assert_equal clean, Profiles.resolve(model_name: " openai/gpt-5 ", provider_name: "openai")
    assert_equal :effort, Profiles.resolve(model_name: " gpt-5 ", provider_name: "openai").reasoning
  end

  def test_endpoint_host_selects_the_profile
    caps = Profiles.resolve(model_name: "deepseek-chat", endpoint: "https://api.deepseek.com")

    assert_equal "deepseek", caps.profile_id
    assert_equal "/chat/completions", caps.endpoint_path
  end

  # Issue #925: schemeless endpoints resolve their host profile exactly
  # like the https:// form — port, userinfo, query/fragment, path, and
  # case must not hide the host.
  def test_schemeless_endpoint_host_selects_the_profile
    [
      "api.deepseek.com",
      "api.deepseek.com/v1",
      "api.deepseek.com:443",
      "api.deepseek.com:443/v1",
      "user:pass@api.deepseek.com/v1",
      "user@api.deepseek.com",
      "api.deepseek.com?api-version=2024-06-01",
      "api.deepseek.com#frag",
      "api.deepseek.com/v1?x=1#f",
      "API.DEEPSEEK.COM",
      "Api.DeepSeek.Com/v1",
      "  api.deepseek.com  ",
      "//api.deepseek.com/v1"
    ].each do |endpoint|
      caps = Profiles.resolve(model_name: "deepseek-chat", endpoint: endpoint)
      assert_equal "deepseek", caps.profile_id, "endpoint #{endpoint.inspect} must resolve the deepseek profile"
      assert_equal "/chat/completions", caps.endpoint_path
      assert_equal 64_000, caps.context_limit
      assert_equal 16_384, caps.max_output_tokens
    end
  end

  # Issue #928: a trailing dot is the valid FQDN root form — schemed,
  # schemeless, and port forms must resolve like their dotless twins.
  def test_trailing_dot_fqdn_endpoint_host_selects_the_profile
    [
      "https://api.deepseek.com./v1",
      "https://api.deepseek.com.",
      "api.deepseek.com.",
      "api.deepseek.com.:443/v1",
      "api.deepseek.com./v1",
      "//api.deepseek.com./v1",
      "user@api.deepseek.com./v1"
    ].each do |endpoint|
      caps = Profiles.resolve(model_name: "deepseek-chat", endpoint: endpoint)
      assert_equal "deepseek", caps.profile_id, "endpoint #{endpoint.inspect} must resolve the deepseek profile"
      assert_equal "/chat/completions", caps.endpoint_path
      assert_equal 64_000, caps.context_limit
    end

    assert_equal "api.deepseek.com.", Profiles.host_for("https://api.deepseek.com./v1")
    assert_equal "api.deepseek.com.", Profiles.host_for("api.deepseek.com.:443/v1")
    assert_equal "/chat/completions", Profiles.host_endpoint_path("api.deepseek.com.", "")
    # Lookups strip exactly one trailing dot; extraction strips none.
    assert_equal "api.deepseek.com..", Profiles.host_for("api.deepseek.com..")
    assert_nil Profiles.host_endpoint_path("api.deepseek.com..", "")
    assert_equal "generic", Profiles.resolve(model_name: "deepseek-chat", endpoint: "api.deepseek.com..").profile_id
    assert_equal "generic", Profiles.resolve(model_name: "deepseek-chat", endpoint: "https://api.deepseek.com../v1").profile_id
  end

  def test_schemeless_host_keeps_precedence_and_generic_fallbacks
    # Dialect and vendor prefix still beat the host.
    assert_equal "groq", Profiles.resolve(model_name: "x", dialect: "groq", endpoint: "api.deepseek.com").profile_id
    assert_equal "groq", Profiles.resolve(model_name: "groq/model", endpoint: "api.deepseek.com").profile_id
    # Host beats provider name, matching the https:// form.
    assert_equal "deepseek", Profiles.resolve(model_name: "x", endpoint: "api.deepseek.com", provider_name: "groq").profile_id
    # Provider name still applies behind an unknown schemeless host.
    assert_equal "deepseek", Profiles.resolve(model_name: "x", endpoint: "proxy.internal/v1", provider_name: "deepseek").profile_id

    ["localhost:11434", "localhost:8000/v1", "ollama", "[::1]:11434", "http://[::1]:11434/v1", "", nil].each do |endpoint|
      caps = Profiles.resolve(model_name: "some-model", endpoint: endpoint)
      assert_equal "generic", caps.profile_id, "endpoint #{endpoint.inspect} must stay generic"
    end
  end

  def test_host_for_extracts_bracketed_ipv6_with_userinfo
    assert_equal "[::1]", Profiles.host_for("[::1]:11434")
    assert_equal "[::1]", Profiles.host_for("user:pass@[::1]:11434/v1")
    assert_equal "[2001:db8::1]", Profiles.host_for("user@[2001:db8::1]:443/x")
    assert_equal "[::1]", Profiles.host_for("http://[::1]:11434/v1")
  end

  # PR #926 review: schemed endpoints with an empty host and trailing-@
  # authorities have no host — they must not resolve a profile by host.
  def test_host_for_returns_nil_for_empty_schemed_and_trailing_at_hosts
    assert_nil Profiles.host_for("https:///v1")
    assert_nil Profiles.host_for("https://:443/v1")
    assert_nil Profiles.host_for("user@")
    assert_nil Profiles.host_for("api.deepseek.com@")
    assert_equal "generic", Profiles.resolve(model_name: "deepseek-chat", endpoint: "api.deepseek.com@").profile_id,
                 "a trailing @ must not smuggle the deepseek host past the parser"
  end

  def test_provider_name_selects_the_profile_behind_a_proxy_host
    caps = Profiles.resolve(model_name: "x", endpoint: "https://proxy.internal/v1", provider_name: "deepseek")

    assert_equal "deepseek", caps.profile_id
    assert_equal 64_000, caps.context_limit
  end

  def test_provider_override_beats_the_built_in_profile
    caps = Profiles.resolve(
      model_name: "gpt-5", dialect: "openai",
      provider_overrides: { "token_param" => "max_tokens", "supports_temperature" => true }
    )

    assert_equal "max_tokens", caps.token_param
    assert caps.supports_temperature
    # Untouched profile fields still come from the gpt-5 pattern.
    assert_equal :effort, caps.reasoning
  end

  def test_model_override_beats_provider_override
    caps = Profiles.resolve(
      model_name: "gpt-5", dialect: "openai",
      provider_overrides: { "token_param" => "max_tokens", "context_limit" => 555_000 },
      model_overrides: { "token_param" => "max_completion_tokens" }
    )

    assert_equal "max_completion_tokens", caps.token_param
    assert_equal 555_000, caps.context_limit
  end

  def test_unknown_dialect_falls_back_to_generic
    caps = Profiles.resolve(model_name: "x", dialect: "no-such-dialect", endpoint: "http://localhost:8000")

    assert_equal "generic", caps.profile_id
  end

  def test_invalid_override_values_are_dropped_not_fatal
    caps = Profiles.resolve(
      model_name: "gpt-5", dialect: "openai",
      provider_overrides: { "reasoning" => "bogus", "token_param" => "max_bytes", "stream_usage" => "maybe" }
    )

    assert_equal :effort, caps.reasoning
    assert_equal "max_completion_tokens", caps.token_param
    assert caps.stream_usage
  end

  def test_capabilities_value_object_is_immutable_and_comparable
    caps = Profiles.resolve(model_name: "gpt-4o", dialect: "openai")

    assert caps.frozen?
    assert_equal caps, caps.with({})
    assert_equal caps.with("stream_usage" => false).stream_usage, false
    refute_equal caps, caps.with(stream_usage: false)
  end

  def test_capabilities_value_object_rejects_bogus_wire_values
    caps = Rubik::LLM::Capabilities.new(token_param: "bogus", supports_temperature: "false")

    assert_equal "max_tokens", caps.token_param
    refute caps.supports_temperature
    refute caps.with(supports_temperature: "false").supports_temperature
  end

  def test_provider_tool_native_false_formats_tool_results_as_user_rows
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "custom", endpoint: "http://localhost:8000/v1", model: "m", tool_native: false
    )
    messages = [
      { role: "assistant", content: "hi",
        tool_calls: [{ id: "c1", type: "function", function: { name: "f", arguments: "{}" } }] },
      { role: "tool", tool_call_id: "c1", content: "result" }
    ]

    formatted = provider.send(:format_messages, messages)

    refute provider.capabilities.tool_native
    assert_equal "user", formatted.last["role"]
    assert_includes formatted.last["content"], "[Tool result:"
  end

  # ── golden payloads (#883 acceptance) ───────────────────────────────

  def payload_for(provider, model, opts)
    provider.send(:build_payload, model, [], opts)
  end

  def test_gpt5_family_sends_max_completion_tokens_without_temperature
    provider = Rubik::LLM::OpenAIProvider.new(model: "gpt-4o")

    ["gpt-5", "gpt-5-mini"].each do |model|
      payload = payload_for(provider, model, { max_tokens: 100, temperature: 0.2 })

      assert_equal 100, payload[:max_completion_tokens], model
      refute payload.key?(:max_tokens), model
      refute payload.key?(:temperature), model
    end
  end

  # A limit re-keyed to the target's token_param reaches the wire (#1008).
  def test_max_output_tokens_target_sends_rekeyed_limit_on_the_wire
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "responses", endpoint: "https://api.openai.com/v1/responses", model: "gpt-5",
      dialect: "openai_responses", api_key: "sk-test"
    )
    captured = nil
    stub = lambda do |_url, **kwargs|
      captured = kwargs[:payload]
      { "choices" => [{ "message" => { "content" => "ok" } }], "usage" => {} }
    end

    Rubik::LLM::HTTPClient.stub :post_json, stub do
      provider.complete([{ role: "user", content: "hi" }], { max_output_tokens: 100 })
    end

    assert_equal 100, captured[:max_output_tokens]
    refute captured.key?(:max_completion_tokens)
    refute captured.key?(:max_tokens)
  end

  def test_gpt5_reasoning_effort_passes_through
    provider = Rubik::LLM::OpenAIProvider.new(model: "gpt-5")
    payload = payload_for(provider, "gpt-5", { max_tokens: 100, reasoning_effort: "high" })

    assert_equal "high", payload[:reasoning_effort]
    assert_equal 100, payload[:max_completion_tokens]
  end

  def test_gpt4o_payload_is_unchanged
    provider = Rubik::LLM::OpenAIProvider.new(model: "gpt-4o")
    payload = payload_for(provider, "gpt-4o", { max_tokens: 100, temperature: 0.2 })

    assert_equal 100, payload[:max_tokens]
    assert_equal 0.2, payload[:temperature]
    refute payload.key?(:max_completion_tokens)
  end

  def test_o3_mini_and_vendor_prefixed_o3_mini_are_reasoning_models
    openai = Rubik::LLM::OpenAIProvider.new(model: "gpt-4o")
    payload = payload_for(openai, "o3-mini", { max_tokens: 100, temperature: 0.2 })
    assert_equal 100, payload[:max_completion_tokens]
    refute payload.key?(:temperature)

    generic = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "custom", endpoint: "http://localhost:8000/v1/chat/completions", model: "openai/o3-mini"
    )
    prefixed = payload_for(generic, "openai/o3-mini", { max_tokens: 100, temperature: 0.2 })
    assert_equal 100, prefixed[:max_completion_tokens]
    refute prefixed.key?(:temperature)
  end

  def test_explicit_capability_override_beats_the_gpt5_profile_in_the_payload
    # Per-field precedence: each field the gpt-5 pattern sets must be
    # overridden explicitly to come back.
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "custom", endpoint: "https://api.openai.com/v1/chat/completions", model: "gpt-5",
      capability_overrides: { "token_param" => "max_tokens", "reasoning" => "none", "supports_temperature" => true }
    )
    payload = payload_for(provider, "gpt-5", { max_tokens: 100, temperature: 0.2 })

    assert_equal 100, payload[:max_tokens]
    assert_equal 0.2, payload[:temperature]
    refute payload.key?(:max_completion_tokens)
  end

  def test_stream_usage_follows_the_profile_unless_the_call_overrides_it
    default_provider = Rubik::LLM::OpenAIProvider.new(model: "gpt-4o")
    on = default_provider.send(:build_payload, "gpt-4o", [], {}, stream: true)
    assert_equal({ include_usage: true }, on[:stream_options])

    off_provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "custom", endpoint: "http://localhost:8000/v1", model: "m",
      capability_overrides: { "stream_usage" => false }
    )
    off = off_provider.send(:build_payload, "m", [], {}, stream: true)
    refute off.key?(:stream_options)

    forced = off_provider.send(:build_payload, "m", [], { include_usage: true }, stream: true)
    assert_equal({ include_usage: true }, forced[:stream_options])
  end

  # ── anthropic thinking + prompt caching via profiles ────────────────

  def test_anthropic_reasoning_override_enables_thinking_on_a_legacy_model
    provider = Rubik::LLM::AnthropicProvider.new(
      model: "claude-3-5-sonnet-20241022",
      capability_overrides: { "reasoning" => "adaptive" }
    )
    payload = provider.send(:build_payload, "claude-3-5-sonnet-20241022", [], "", {})

    assert_equal({ type: "adaptive" }, payload[:thinking])
    assert_equal({ effort: "high" }, payload[:output_config])
  end

  def test_anthropic_prompt_caching_override_turns_breakpoints_off
    provider = Rubik::LLM::AnthropicProvider.new(
      model: "claude-sonnet-5-5",
      capability_overrides: { "prompt_caching" => false }
    )
    payload = provider.send(:build_payload, "claude-sonnet-5-5",
                            [{ role: "user", content: "hi" }], "sys", {})

    refute_includes JSON.generate(payload), "cache_control"
    assert_equal "sys", payload[:system]
  end

  # ── formatter mid-system role ───────────────────────────────────────

  def test_mid_system_role_inline_keeps_the_system_role
    messages = [
      { role: "user", content: "first" },
      { role: "system", content: "note" }
    ]
    inline = Profiles.resolve(model_name: "x", dialect: "anthropic")
    formatted = Rubik::LLM::OpenAIFormatter.new.format_messages(messages, capabilities: inline)

    assert_equal({ "role" => "system", "content" => "note" }, formatted.last)
  end

  def test_mid_system_role_default_rewrites_to_a_user_row
    messages = [
      { role: "user", content: "first" },
      { role: "system", content: "note" }
    ]
    formatted = Rubik::LLM::OpenAIFormatter.new.format_messages(messages)

    assert_equal "user", formatted.last["role"]
    assert_includes formatted.last["content"], "[System Notification]"
  end

  # ── stream-index split via profiles (#880 composite keys) ───────────

  def test_composite_lmdeploy_provider_keys_split_via_the_profile
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "lmdeploy-internlm", endpoint: "http://localhost:8000/v1", model: "internlm2"
    )

    assert provider.reuses_stream_index_for_new_call?,
           "composite lmdeploy-internlm keys select the lmdeploy profile"
  end

  def test_split_stream_index_config_override_opts_any_provider_in
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "custom", endpoint: "http://localhost:8000/v1", model: "m",
      capability_overrides: { "split_stream_index" => true }
    )

    assert provider.reuses_stream_index_for_new_call?
  end

  # Issue #880 (remaining scope): a registry alias must not lose the
  # profile-derived split flag the instance's own name selected, end-to-end
  # through get_for. A bare `vllm` key with no lmdeploy/internlm segment
  # merges by default — the documented opt-in is capabilities.split_stream_index.
  def test_registry_alias_preserves_profile_split_stream_index
    config = new_config
    registry = Rubik::LLM::Registry.new(config)
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "lmdeploy-internlm", endpoint: "http://localhost:8000/v1", model: "internlm2"
    )
    registry.register("myalias", provider)

    routed = registry.get_for({ "provider" => "myalias", "name" => "internlm2" })
    assert routed.reuses_stream_index_for_new_call?,
           "alias rebuild must forward the instance's split_stream_index"

    plain = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "vllm", endpoint: "http://localhost:8000/v1", model: "internlm2"
    )
    refute plain.reuses_stream_index_for_new_call?,
           "plain vllm without a segment merges unless explicitly opted in"
  end

  def test_generic_provider_merges_rotated_stream_ids
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "custom", endpoint: "http://localhost:8000/v1", model: "m"
    )

    refute provider.reuses_stream_index_for_new_call?
  end

  # ── endpoint_path consumption (#901) ────────────────────────────────

  def test_dialect_selected_profile_endpoint_path_drives_bare_root_on_unknown_host
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "proxy", endpoint: "https://proxy.example", model: "deepseek-chat", dialect: "deepseek"
    )

    assert_equal "/chat/completions", provider.capabilities.endpoint_path
    assert_equal "https://proxy.example/chat/completions", provider.endpoint
  end

  def test_explicit_endpoint_path_override_wins_at_bare_root
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "proxy", endpoint: "https://proxy.example", model: "m",
      capability_overrides: { "endpoint_path" => "/custom/chat" }
    )

    assert_equal "https://proxy.example/custom/chat", provider.endpoint
  end

  def test_versioned_path_keeps_generic_suffix_despite_profile_path
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "proxy", endpoint: "https://proxy.example/v1", model: "deepseek-chat", dialect: "deepseek"
    )

    assert_equal "https://proxy.example/v1/chat/completions", provider.endpoint
  end

  # B2: re-normalizing an already-normalized custom profile path (init,
  # then complete/stream_chat) must be idempotent.
  def test_custom_endpoint_path_survives_renormalization
    ["/custom/chat", "/custom/messages"].each do |custom_path|
      caps = Profiles.resolve(model_name: "m", provider_overrides: { "endpoint_path" => custom_path })
      once = Rubik::LLM::OpenAICompatibleProvider.normalize_endpoint("https://proxy.example", capabilities: caps)
      twice = Rubik::LLM::OpenAICompatibleProvider.normalize_endpoint(once, capabilities: caps)

      assert_equal "https://proxy.example#{custom_path}", once
      assert_equal once, twice, custom_path
    end
  end

  def test_complete_posts_to_custom_endpoint_path_without_appending_suffix
    ["/custom/chat", "/custom/messages"].each do |custom_path|
      urls = []
      stub = lambda do |url, **_kwargs|
        urls << url
        { "choices" => [{ "message" => { "content" => "ok" } }], "usage" => {} }
      end
      provider = Rubik::LLM::OpenAICompatibleProvider.new(
        name: "proxy", endpoint: "https://proxy.example", model: "m", api_key: "sk-test",
        capability_overrides: { "endpoint_path" => custom_path }
      )

      Rubik::LLM::HTTPClient.stub :post_json, stub do
        provider.complete([{ role: "user", content: "hi" }])
      end

      assert_equal ["https://proxy.example#{custom_path}"], urls, custom_path
    end
  end

  # B3: endpoint_path overrides without a leading "/" (including absolute
  # URLs) are dropped with the profile/default behavior intact.
  def test_endpoint_path_without_leading_slash_is_dropped
    assert_nil Rubik::LLM::Capabilities.new(endpoint_path: "").endpoint_path

    ["chat/completions", "https://evil.example/x"].each do |bad_path|
      caps = Profiles.resolve(model_name: "m", provider_overrides: { "endpoint_path" => bad_path })
      assert_nil caps.endpoint_path, bad_path

      provider = Rubik::LLM::OpenAICompatibleProvider.new(
        name: "proxy", endpoint: "https://proxy.example", model: "m",
        capability_overrides: { "endpoint_path" => bad_path }
      )
      assert_equal "https://proxy.example/v1/chat/completions", provider.endpoint, bad_path
    end

    direct = Rubik::LLM::Capabilities.new(endpoint_path: "chat/completions")
    assert_equal "https://proxy.example/v1/chat/completions",
                 Rubik::LLM::OpenAICompatibleProvider.normalize_endpoint("https://proxy.example", capabilities: direct)
  end

  # S1: anthropic/ollama profile paths belong to other wire formats and
  # must not drive an OpenAI-compatible provider's endpoint.
  def test_anthropic_profile_path_is_not_consumed_by_openai_compatible_provider
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "proxy", endpoint: "https://proxy.example", model: "anthropic/claude-sonnet-5-5"
    )

    assert_equal "anthropic", provider.capabilities.profile_id
    assert_equal "https://proxy.example/v1/chat/completions", provider.endpoint

    on_anthropic_host = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "proxy", endpoint: "https://api.anthropic.com", model: "anthropic/claude-sonnet-5-5"
    )
    assert_equal "https://api.anthropic.com/v1/chat/completions", on_anthropic_host.endpoint
  end

  def test_ollama_dialect_path_is_not_consumed_by_openai_compatible_provider
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "proxy", endpoint: "https://proxy.example", model: "llama3", dialect: "ollama"
    )

    assert_equal "ollama", provider.capabilities.profile_id
    assert_equal "https://proxy.example/v1/chat/completions", provider.endpoint
  end

  # S4: the /api exception for dialect-selected openrouter/cline profiles
  # on unknown hosts.
  def test_openrouter_and_cline_dialect_paths_drive_api_base_on_unknown_host
    ["openrouter", "cline"].each do |dialect|
      provider = Rubik::LLM::OpenAICompatibleProvider.new(
        name: "proxy", endpoint: "https://proxy.example/api", model: "m", dialect: dialect
      )

      assert_equal "https://proxy.example/api/v1/chat/completions", provider.endpoint, dialect
    end
  end

  def test_catalog_map_is_duplicated_and_frozen_on_the_provider
    map = { "model-b" => { "token_param" => "max_completion_tokens" } }
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "custom", endpoint: "http://localhost:8000/v1", model: "model-a",
      catalog_capability_overrides: map
    )
    map["model-a"] = { "token_param" => "mutated" }

    assert provider.catalog_capability_overrides.frozen?
    refute provider.catalog_capability_overrides.key?("model-a")
  end

  # ── registry integration ────────────────────────────────────────────

  # Issue #900: a direct call with a different opts[:model] honors that
  # model's catalog capabilities via the injected map.
  def test_direct_call_with_different_model_honors_its_catalog_capabilities
    config = new_config
    config.set("providers.custom", {
                 "type" => "openai_compatible", "endpoint" => "http://localhost:8000/v1",
                 "dialect" => "openai",
                 "models" => [
                   { "name" => "model-a", "capabilities" => { "token_param" => "max_tokens" } },
                   { "name" => "model-b", "capabilities" => { "token_param" => "max_completion_tokens", "supports_temperature" => false } }
                 ]
               })
    registry = Rubik::LLM::Registry.new(config)
    provider = registry.get("custom")
    # Configured model is model-a (first entry); direct call targets model-b.
    assert_equal "max_tokens", provider.capabilities.token_param

    caps_b = provider.capabilities_for("model-b")
    assert_equal "max_completion_tokens", caps_b.token_param, "model-b catalog entry must win on direct calls"
    refute caps_b.supports_temperature

    caps_a = provider.capabilities_for("model-a")
    assert_equal "max_tokens", caps_a.token_param
  end

  # S4: a routed/recreated provider keeps the injected catalog map, so
  # direct calls with another (even vendor-prefixed) model still resolve
  # that model's catalog capabilities.
  def test_routed_provider_keeps_catalog_map_for_direct_calls
    config = new_config
    config.set("providers.custom", {
                 "type" => "openai_compatible", "endpoint" => "http://localhost:8000/v1",
                 "dialect" => "openai",
                 "models" => [
                   { "name" => "model-a", "capabilities" => { "token_param" => "max_tokens" } },
                   { "name" => "model-b", "capabilities" => { "token_param" => "max_completion_tokens", "supports_temperature" => false } }
                 ]
               })
    registry = Rubik::LLM::Registry.new(config)

    routed = registry.get_for("provider" => "custom", "name" => "model-b")
    assert_equal "max_completion_tokens", routed.capabilities.token_param
    assert_equal "max_tokens", routed.capabilities_for("model-a").token_param

    prefixed = routed.capabilities_for("custom/model-b")
    assert_equal "max_completion_tokens", prefixed.token_param, "vendor-prefixed names fall back to the bare catalog key"
    refute prefixed.supports_temperature
  end

  def test_registry_capabilities_follow_the_full_precedence_chain
    config = new_config
    config.set("providers.custom", {
                 "type" => "openai_compatible", "endpoint" => "http://localhost:8000/v1",
                 "dialect" => "openai",
                 "capabilities" => { "token_param" => "max_tokens", "context_limit" => 555_000 },
                 "models" => [{ "name" => "gpt-5", "capabilities" => { "token_param" => "max_completion_tokens" } }]
               })
    registry = Rubik::LLM::Registry.new(config)

    model_level = registry.capabilities_for("custom", "gpt-5")
    assert_equal "openai", model_level.profile_id
    assert_equal "max_completion_tokens", model_level.token_param # model entry beats provider
    assert_equal 555_000, model_level.context_limit # provider beats profile

    provider_level = registry.capabilities_for("custom", "gpt-4o")
    assert_equal "max_tokens", provider_level.token_param
    assert_equal 555_000, registry.context_limit_for("custom", "gpt-5")

    routed = registry.get_for("provider" => "custom", "name" => "gpt-5")
    assert_equal "max_completion_tokens", routed.capabilities.token_param
  end

  def test_registry_limits_come_from_profiles_without_a_spec
    registry = Rubik::LLM::Registry.new

    assert_equal 64_000, registry.context_limit_for("deepseek", "deepseek-chat")
    assert_equal 200_000, registry.context_limit_for("anthropic", "claude-sonnet-5-5")
    assert_equal 16_384, registry.max_output_tokens_for("openai", "gpt-4o")
  end

  # Issue #951: padded lookups hit the clean catalog entry (and padded
  # catalog entries register under their clean name), so limits and
  # capabilities resolve identically for both spellings.
  def test_registry_catalog_lookups_hit_with_padded_model_names
    config = new_config
    config.set("providers.custom", {
                 "type" => "openai_compatible", "endpoint" => "http://localhost:8000/v1",
                 "default_model" => " gpt-4o ",
                 "models" => [
                   { "name" => "gpt-4o", "context_limit" => 999_999, "max_output_tokens" => 7777 },
                   { "name" => " padded-model ", "context_limit" => 12_345 },
                   " bare-padded ",
                   { "name" => "   " }
                 ]
               })
    registry = Rubik::LLM::Registry.new(config)

    assert_equal "gpt-4o", registry.get("custom").model
    assert_equal 999_999, registry.context_limit_for("custom", "gpt-4o")
    assert_equal 999_999, registry.context_limit_for("custom", " gpt-4o ")
    assert_equal 7777, registry.max_output_tokens_for("custom", "gpt-4o")
    assert_equal 7777, registry.max_output_tokens_for("custom", " gpt-4o ")
    assert_equal registry.capabilities_for("custom", "gpt-4o"), registry.capabilities_for("custom", " gpt-4o ")
    assert_equal 999_999, registry.capabilities_for("custom", " gpt-4o ").context_limit

    assert_equal 12_345, registry.context_limit_for("custom", "padded-model")
    catalog_names = registry.catalog["custom"][:models].map { |m| m[:name] }
    assert_includes catalog_names, "padded-model"
    assert_includes catalog_names, "bare-padded"
    refute_includes catalog_names, "   "
  end

  def test_dynamically_registered_deepseek_provider_keeps_its_profile_limit_in_the_registry
    registry = Rubik::LLM::Registry.new
    provider = Rubik::LLM::OpenAICompatibleProvider.new(
      name: "deepseek", endpoint: "https://api.deepseek.com", model: "deepseek-chat"
    )
    registry.register("deepseek", provider)

    assert_equal 64_000, provider.capabilities.context_limit
    assert_equal 64_000, registry.context_limit_for("deepseek", "deepseek-chat")
    assert_equal 64_000, registry.capabilities_for("deepseek", "deepseek-chat").context_limit
  end

  def test_anthropic_default_model_keeps_adaptive_thinking_when_routed_without_a_model_name
    registry = Rubik::LLM::Registry.new
    routed = registry.get_for("provider" => "anthropic")

    assert_equal "claude-sonnet-5-5", routed.model
    assert_equal :adaptive, routed.capabilities.reasoning

    config_registry = Rubik::LLM::Registry.new
    config_registry.load_from_config("providers" => { "anthropic" => { "type" => "anthropic" } })
    assert_equal :adaptive, config_registry.get("anthropic").capabilities.reasoning
  end

  def test_catalog_endpoint_strips_embedded_userinfo
    registry = Rubik::LLM::Registry.new
    registry.register("x", Rubik::LLM::OpenAICompatibleProvider.new(
                             name: "x", endpoint: "https://user:pass@host.example/v1/chat/completions", model: "m"
                           ))

    refute_includes registry.catalog["x"][:endpoint], "user:pass"
    assert_includes registry.catalog["x"][:endpoint], "host.example"
  end

  # ── connect sync ────────────────────────────────────────────────────

  def test_every_pinned_connect_row_resolves_to_a_profile
    pinned = Rubik::Connect::ModelsDev::PINNED

    assert_equal(["openai", "anthropic", "openrouter", "deepseek", "groq", "mistral", "xai", "gemini", "opencode", "ollama"],
                 pinned.map { |row| row[:id] })
    pinned.each do |row|
      assert Profiles.known?(row[:dialect]), "PINNED #{row[:id]} dialect #{row[:dialect].inspect} has no profile"
      assert_equal row[:id], row[:dialect]
    end
    assert_equal pinned.map { |r| r[:id] }.sort,
                 Profiles::PROFILES.select { |_id, p| p[:connect] }.keys.sort
  end

  def test_dialect_for_catalog_id_maps_catalog_keys_to_profiles
    assert_equal "gemini", Profiles.dialect_for_catalog_id("google")
    assert_equal "openai", Profiles.dialect_for_catalog_id("openai")
    assert_nil Profiles.dialect_for_catalog_id("some-unknown-vendor")
    assert_nil Profiles.dialect_for_catalog_id(nil)
  end

  # ── config schema wildcard ──────────────────────────────────────────

  def test_providers_wildcard_schema_types_dialect_and_capabilities
    schema = Rubik::Config::Schema

    assert schema.validate_value!("providers.custom.dialect", "openai", strict: true)
    assert schema.validate_value!("providers.custom.capabilities", { "stream_usage" => false }, strict: true)
    assert_raises(ArgumentError) { schema.validate_value!("providers.custom.dialect", 42, strict: true) }
    assert_raises(ArgumentError) { schema.validate_value!("providers.custom.capabilities", "nope", strict: true) }
    # No leaf spec: typed capability values are typed at consumption
    # (Profiles.normalize_overrides), never deleted at boot (B1).
    assert_nil schema.spec_for("providers.custom.capabilities.context_limit")
    # Exact keys still win over the wildcard.
    assert_equal({ type: :boolean }, schema.spec_for("llm.stream"))
  end
end
