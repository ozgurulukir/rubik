# frozen_string_literal: true

require_relative "../test_helper"

# G13 error-path coverage, runner-ups from the 2026-09-29 audit (items 9-10):
# the LLM router fails loud when no provider is eligible, and coeffect-gated
# tools stay hidden from schemas while remaining get-able for graceful
# self-correction errors.
class TestRouterAndRegistryFailureEdges < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_router_edge")
  end

  def teardown
    remove_temp_dir(@temp_dir)
  end

  # Capture context-limit lookups so routed-spec pins can assert which
  # provider/model the limits were queried for.
  def stub_limit_lookups(registry, limit_calls)
    registry.define_singleton_method(:context_limit_for) do |p, m|
      limit_calls << [:context, p, m]
      111
    end
    registry.define_singleton_method(:max_output_tokens_for) do |p, m = nil|
      limit_calls << [:max, p, m]
      222
    end
  end

  def test_stream_chat_without_any_eligible_provider_raises_client_error
    config = Rubik::Config.new(root_dir: @temp_dir)
    registry = Rubik::LLM::Registry.new(config)
    router = Rubik::LLM::Router.new(config: config, registry: registry)

    # Defaults lazily construct an ollama fallback; stub resolution dead to
    # isolate the branch contract: nothing eligible -> typed ClientError.
    registry.stub(:get_for, nil) do
      registry.stub(:get, nil) do
        error = assert_raises(Rubik::LLM::ClientError) do
          router.stream_chat([{ role: "user", content: "hi" }])
        end
        assert_includes error.message, "No provider available for streaming"
      end
    end
  end

  # Issue #924: an unresolvable role provider still substitutes the
  # default spec, but the substitution is logged with both endpoints.
  # The warning goes through warn_once (route also runs on the
  # statusline per prompt read), keyed by role + requested -> substituted.
  def test_route_warns_when_role_provider_unresolvable_and_falls_back_to_default
    config = Rubik::Config.new(root_dir: @temp_dir)
    config.set_model_spec(:advanced, provider: "nope", name: "adv-model")
    config.set_model_spec(:default, provider: "ollama", name: "default-model")
    router = Rubik::LLM::Router.new(config: config)
    limit_calls = []
    stub_limit_lookups(router.registry, limit_calls)

    warnings = []
    routed = nil
    Rubik::Log.stub(:warn_once, ->(key, channel, msg) { warnings << [key, channel, msg] }) do
      routed = router.route(task_type: :advanced)
    end

    assert_equal "default-model", routed[:model]
    assert_equal "ollama", routed[:spec]["provider"]
    assert_equal "default-model", routed[:spec]["name"]
    assert_equal [[:context, "ollama", "default-model"], [:max, "ollama", "default-model"]], limit_calls
    assert_equal 111, routed[:context_limit]
    assert_equal 222, routed[:max_output_tokens]
    assert_equal :advanced, routed[:role]
    warning = warnings.find { |_key, channel, _msg| channel == :llm }
    refute_nil warning, "falling back silently would hide the stale role spec"
    assert_includes warning[0], "advanced:nope/adv-model->ollama/default-model"
    assert_includes warning[2], "advanced"
    assert_includes warning[2], "nope/adv-model"
    assert_includes warning[2], "ollama/default-model"
  end

  def test_route_warns_naming_ollama_failover_when_default_also_unresolvable
    config = Rubik::Config.new(root_dir: @temp_dir)
    config.set_model_spec(:advanced, provider: "nope", name: "adv-model")
    config.set_model_spec(:default, provider: "gone", name: "default-model")
    registry = Rubik::LLM::Registry.new(config)
    router = Rubik::LLM::Router.new(config: config, registry: registry)
    fake_ollama = Object.new
    fake_ollama.define_singleton_method(:model) { "qwen2.5-coder:7b" }
    resolver = ->(spec) { spec["provider"] == "ollama" ? fake_ollama : nil }
    limit_calls = []
    stub_limit_lookups(registry, limit_calls)

    warnings = []
    routed = nil
    registry.stub(:get_for, resolver) do
      Rubik::Log.stub(:warn_once, ->(key, channel, msg) { warnings << [key, channel, msg] }) do
        routed = router.route(task_type: :advanced)
      end
    end

    assert_same fake_ollama, routed[:provider]
    # Issue #927: routed model/spec (and the limit lookups) must describe
    # the ollama failover provider, not the unresolvable default spec.
    assert_equal "qwen2.5-coder:7b", routed[:model]
    assert_equal({ "provider" => "ollama", "name" => "qwen2.5-coder:7b" }, routed[:spec])
    assert_equal [[:context, "ollama", "qwen2.5-coder:7b"], [:max, "ollama", "qwen2.5-coder:7b"]], limit_calls
    assert_equal 111, routed[:context_limit]
    assert_equal 222, routed[:max_output_tokens]
    warning = warnings.find { |_key, channel, _msg| channel == :llm }
    refute_nil warning
    assert_includes warning[0], "advanced:nope/adv-model->ollama (failover)"
    assert_includes warning[2], "nope/adv-model"
    assert_includes warning[2], "ollama (failover)"
  end

  # Issue #934: an ollama failover provider without a usable model name
  # routes with a nameless spec instead of raising or inventing a name.
  # `registry.get` is stubbed alongside `get_for`: the failover seam reads
  # the registered instance through `get`, and the real registry would
  # supply its default ollama model, hiding the nameless branch.
  def route_via_ollama_failover(fake_ollama)
    config = Rubik::Config.new(root_dir: @temp_dir)
    config.set_model_spec(:advanced, provider: "nope", name: "adv-model")
    config.set_model_spec(:default, provider: "gone", name: "default-model")
    registry = Rubik::LLM::Registry.new(config)
    router = Rubik::LLM::Router.new(config: config, registry: registry)
    resolver = ->(spec) { spec["provider"] == "ollama" ? fake_ollama : nil }
    limit_calls = []
    stub_limit_lookups(registry, limit_calls)

    warnings = []
    routed = nil
    registry.stub(:get_for, resolver) do
      registry.stub(:get, fake_ollama) do
        Rubik::Log.stub(:warn_once, ->(key, channel, msg) { warnings << [key, channel, msg] }) do
          routed = router.route(task_type: :advanced)
        end
      end
    end
    [routed, limit_calls, warnings]
  end

  def assert_nameless_ollama_routing(fake_ollama, routed, limit_calls, warnings)
    assert_same fake_ollama, routed[:provider]
    assert_equal({ "provider" => "ollama" }, routed[:spec])
    assert_nil routed[:model]
    assert_equal [[:context, "ollama", nil], [:max, "ollama", nil]], limit_calls
    assert_equal 111, routed[:context_limit]
    assert_equal 222, routed[:max_output_tokens]
    warning = warnings.find { |_key, channel, _msg| channel == :llm }
    refute_nil warning
    assert_includes warning[0], "advanced:nope/adv-model->ollama (failover)"
    assert_includes warning[2], "ollama (failover)"
  end

  def test_route_ollama_failover_without_model_method_routes_without_name
    fake_ollama = Object.new

    routed, limit_calls, warnings = route_via_ollama_failover(fake_ollama)

    assert_nameless_ollama_routing(fake_ollama, routed, limit_calls, warnings)
  end

  def test_route_ollama_failover_with_nil_model_routes_without_name
    fake_ollama = Object.new
    fake_ollama.define_singleton_method(:model) { nil }

    routed, limit_calls, warnings = route_via_ollama_failover(fake_ollama)

    assert_nameless_ollama_routing(fake_ollama, routed, limit_calls, warnings)
  end

  def test_route_ollama_failover_with_empty_model_routes_without_name
    fake_ollama = Object.new
    fake_ollama.define_singleton_method(:model) { "" }

    routed, limit_calls, warnings = route_via_ollama_failover(fake_ollama)

    assert_nameless_ollama_routing(fake_ollama, routed, limit_calls, warnings)
  end

  # Issue #934: a whitespace-only model name is nameless too — it must not
  # leak into the routed spec or the limit lookups.
  def test_route_ollama_failover_with_whitespace_model_routes_without_name
    fake_ollama = Object.new
    fake_ollama.define_singleton_method(:model) { "   " }

    routed, limit_calls, warnings = route_via_ollama_failover(fake_ollama)

    assert_nameless_ollama_routing(fake_ollama, routed, limit_calls, warnings)
  end

  # Issue #939: a padded model name passes the whitespace guard but must
  # be stripped at assignment so limit lookups and downstream consumers
  # see the canonical name, not the padded one.
  def test_route_ollama_failover_with_padded_model_strips_name
    fake_ollama = Object.new
    fake_ollama.define_singleton_method(:model) { " qwen2.5-coder:7b " }

    routed, limit_calls, warnings = route_via_ollama_failover(fake_ollama)

    assert_same fake_ollama, routed[:provider]
    assert_equal "qwen2.5-coder:7b", routed[:model]
    assert_equal({ "provider" => "ollama", "name" => "qwen2.5-coder:7b" }, routed[:spec])
    assert_equal [[:context, "ollama", "qwen2.5-coder:7b"], [:max, "ollama", "qwen2.5-coder:7b"]], limit_calls
    assert_equal 111, routed[:context_limit]
    assert_equal 222, routed[:max_output_tokens]
    warning = warnings.find { |_key, channel, _msg| channel == :llm }
    refute_nil warning
    assert_includes warning[0], "advanced:nope/adv-model->ollama (failover)"
  end

  # Issue #939: when the registered instance yields a nameless spec, the
  # route fill from the resolved provider's model is stripped too.
  # `registry.get` returns a nameless registered instance while
  # `registry.get_for` resolves a distinct padded provider, so
  # `failover_spec_for_key` stays nameless and the fill branch runs.
  def test_route_ollama_failover_fills_padded_model_from_resolved_provider_stripped
    config = Rubik::Config.new(root_dir: @temp_dir)
    config.set_model_spec(:advanced, provider: "nope", name: "adv-model")
    config.set_model_spec(:default, provider: "gone", name: "default-model")
    registry = Rubik::LLM::Registry.new(config)
    router = Rubik::LLM::Router.new(config: config, registry: registry)
    registered = Object.new
    resolved_ollama = Object.new
    resolved_ollama.define_singleton_method(:model) { " padded-model " }
    resolver = ->(spec) { spec["provider"] == "ollama" ? resolved_ollama : nil }
    limit_calls = []
    stub_limit_lookups(registry, limit_calls)

    warnings = []
    routed = nil
    registry.stub(:get_for, resolver) do
      registry.stub(:get, registered) do
        Rubik::Log.stub(:warn_once, ->(key, channel, msg) { warnings << [key, channel, msg] }) do
          routed = router.route(task_type: :advanced)
        end
      end
    end

    assert_same resolved_ollama, routed[:provider]
    assert_equal "padded-model", routed[:model]
    assert_equal({ "provider" => "ollama", "name" => "padded-model" }, routed[:spec])
    assert_equal [[:context, "ollama", "padded-model"], [:max, "ollama", "padded-model"]], limit_calls
    assert_equal 111, routed[:context_limit]
    assert_equal 222, routed[:max_output_tokens]
    warning = warnings.find { |_key, channel, _msg| channel == :llm }
    refute_nil warning
    assert_includes warning[0], "advanced:nope/adv-model->ollama (failover)"
  end

  # Issue #939: stripping a frozen padded model returns a new string,
  # so frozen models route without FrozenError.
  def test_route_ollama_failover_with_frozen_padded_model_strips_name_without_error
    fake_ollama = Object.new
    fake_ollama.define_singleton_method(:model) { " gpt-4 ".dup.freeze }

    routed, limit_calls, _warnings = route_via_ollama_failover(fake_ollama)

    assert_same fake_ollama, routed[:provider]
    assert_equal "gpt-4", routed[:model]
    assert_equal({ "provider" => "ollama", "name" => "gpt-4" }, routed[:spec])
    assert_equal [[:context, "ollama", "gpt-4"], [:max, "ollama", "gpt-4"]], limit_calls
  end

  # Issue #951: the router failover seam trims Unicode-aware, so an
  # NBSP-padded model routes under its canonical name.
  def test_route_ollama_failover_with_nbsp_padded_model_strips_name
    fake_ollama = Object.new
    fake_ollama.define_singleton_method(:model) { "\u00A0qwen2.5-coder:7b\u00A0" }

    routed, limit_calls, _warnings = route_via_ollama_failover(fake_ollama)

    assert_same fake_ollama, routed[:provider]
    assert_equal "qwen2.5-coder:7b", routed[:model]
    assert_equal({ "provider" => "ollama", "name" => "qwen2.5-coder:7b" }, routed[:spec])
    assert_equal [[:context, "ollama", "qwen2.5-coder:7b"], [:max, "ollama", "qwen2.5-coder:7b"]], limit_calls
  end

  # Issue #951: an NBSP-only model is nameless — ASCII strip would have
  # leaked it into the routed spec as a real name.
  def test_route_ollama_failover_with_nbsp_only_model_routes_without_name
    fake_ollama = Object.new
    fake_ollama.define_singleton_method(:model) { "\u00A0" }

    routed, limit_calls, warnings = route_via_ollama_failover(fake_ollama)

    assert_nameless_ollama_routing(fake_ollama, routed, limit_calls, warnings)
  end

  # Issue #951: a padded configured spec name is normalized at the
  # registry boundary, so the routed provider is constructed with the
  # canonical model instead of the padded spelling.
  def test_get_for_unwrapped_with_padded_name_strips_model
    registry = Rubik::LLM::Registry.new

    provider = registry.get_for_unwrapped({ "provider" => "openai", "name" => " gpt-4o " })

    assert_equal "gpt-4o", provider.model
  end

  # Issue #951: normalization never mutates its input — a frozen padded
  # name routes stripped without FrozenError and stays untouched.
  def test_get_for_unwrapped_with_frozen_padded_name_strips_without_mutating_input
    registry = Rubik::LLM::Registry.new
    frozen_name = " gpt-4o ".dup.freeze

    provider = registry.get_for_unwrapped({ "provider" => "openai", "name" => frozen_name })

    assert_equal "gpt-4o", provider.model
    assert_equal " gpt-4o ", frozen_name
    assert frozen_name.frozen?
  end

  # Issue #951: NBSP padding is trimmed too — String#strip alone would
  # have passed it through to the provider verbatim.
  def test_get_for_unwrapped_with_nbsp_padded_name_strips_model
    registry = Rubik::LLM::Registry.new

    provider = registry.get_for_unwrapped({ "provider" => "openai", "name" => "\u00A0gpt-4\u00A0" })

    assert_equal "gpt-4", provider.model
  end

  # Issue #957: padded provider names resolve at the registry boundary
  # (ASCII and NBSP), matching the Config-layer strip for direct calls.
  def test_get_for_unwrapped_with_padded_provider_resolves_provider
    registry = Rubik::LLM::Registry.new

    assert_equal "gpt-4o", registry.get_for_unwrapped({ "provider" => " openai ", "name" => "gpt-4o" }).model
    assert_equal "gpt-4", registry.get_for_unwrapped({ "provider" => "\u00A0openai\u00A0", "name" => "gpt-4" }).model
    assert_equal "gpt-4o", registry.get_for_unwrapped({ "provider" => "OPENAI", "name" => "gpt-4o" }).model
    refute_nil registry.get(" openai ")
    refute_nil registry.get("\u00A0openai\u00A0")
  end

  # Issue #957: direct register_provider_spec callers bypass the
  # load_from_config pre-normalization, so the registration boundary
  # itself must store the canonical key — otherwise get("custom")
  # (which normalizes) can never reach the raw " Custom " entry.
  def test_register_provider_spec_with_padded_name_stores_normalized_key
    registry = Rubik::LLM::Registry.new
    spec = { "type" => "openai_compatible", "endpoint" => "https://custom.example/v1/chat/completions",
             "models" => [{ "name" => "m1" }] }

    registry.register_provider_spec(" Custom ", spec)

    refute_nil registry.get("custom")
    refute_nil registry.get(" Custom ")
    refute_nil registry.get_for_unwrapped({ "provider" => "custom", "name" => "m1" })
    assert_includes registry.list, "custom"
    assert registry.models_catalog.key?("custom/m1")
  end

  def test_register_with_padded_name_stores_normalized_key
    registry = Rubik::LLM::Registry.new
    instance = Object.new

    registry.register(" Custom ", instance)

    assert_same instance, registry.get("custom")
  end

  # Issue #957: NBSP-padded provider segments in llm.fallback entries
  # match their clean provider key (ASCII strip alone would miss them).
  def test_fallback_entries_with_nbsp_padded_provider_matches_clean_key
    config = Rubik::Config.new(root_dir: @temp_dir)
    config.set("llm.fallback", ["\u00A0ollama\u00A0/llama3", " openai /gpt-5"])
    registry = Rubik::LLM::Registry.new(config)

    assert_equal [["ollama", "llama3", "ollama/llama3"], ["openai", "gpt-5", "openai/gpt-5"]],
                 registry.fallback_entries
  end

  # Issue #951: a whitespace-only configured name counts as missing, so
  # the branch default applies instead of a blank model reaching the wire.
  def test_get_for_unwrapped_with_whitespace_only_name_falls_back_to_default_model
    registry = Rubik::LLM::Registry.new

    provider = registry.get_for_unwrapped({ "provider" => "openai", "name" => "   " })

    assert_equal "gpt-4o", provider.model
  end

  # Issue #966: provider constructors normalize through the same SSOT
  # spelling as the Registry, so a directly built padded instance hits
  # its providers.<key>.* config instead of silently falling back.
  def test_padded_provider_construction_normalizes_name
    assert_equal "ollama", Rubik::LLM::OllamaProvider.new(name: " Ollama ").name
    assert_equal "anthropic", Rubik::LLM::AnthropicProvider.new(name: "\u00A0Anthropic\u00A0").name
    assert_equal "custom", Rubik::LLM::OpenAICompatibleProvider.new(name: " Custom ").name
    assert_equal "openai_responses", Rubik::LLM::OpenAIResponsesProvider.new(name: " OpenAI_Responses ").name
  end

  # Issue #966: an invalid-encoding constructor name counts as unnamed
  # ("" / class fallback) instead of raising ArgumentError on downcase.
  def test_invalid_encoding_provider_name_construction_does_not_raise
    invalid = "OpenAI\xFF".dup.force_encoding("UTF-8")

    assert_equal "", Rubik::LLM::OllamaProvider.new(name: invalid).name
    assert_equal "ollama", Rubik::LLM::ProviderKey.derive(Rubik::LLM::OllamaProvider.new(name: invalid))

    # Issue #972: the same pin for the other builtin constructors — the
    # class-derived fallback is the bare class basename minus the
    # Provider suffix, downcased (no underscore splitting).
    assert_equal "", Rubik::LLM::AnthropicProvider.new(name: invalid).name
    assert_equal "anthropic", Rubik::LLM::ProviderKey.derive(Rubik::LLM::AnthropicProvider.new(name: invalid))
    assert_equal "", Rubik::LLM::OpenAICompatibleProvider.new(name: invalid).name
    assert_equal "openaicompatible", Rubik::LLM::ProviderKey.derive(Rubik::LLM::OpenAICompatibleProvider.new(name: invalid))
    assert_equal "", Rubik::LLM::OpenAIResponsesProvider.new(name: invalid).name
    assert_equal "openairesponses", Rubik::LLM::ProviderKey.derive(Rubik::LLM::OpenAIResponsesProvider.new(name: invalid))
  end

  # Issue #974: the registry type switch normalizes through
  # ProviderKey, so a padded (ASCII or NBSP) YAML type hits its branch
  # instead of falling through to the generic default, and an
  # invalid-encoding type falls to the default instead of raising.
  def test_register_provider_spec_with_padded_type_builds_typed_provider
    registry = Rubik::LLM::Registry.new
    registry.register_provider_spec("padollama", { "type" => " Ollama ", "models" => [{ "name" => "m1" }] })
    assert_instance_of Rubik::LLM::OllamaProvider,
                       registry.get_for_unwrapped({ "provider" => "padollama", "name" => "m1" })

    registry.register_provider_spec("nbspollama", { "type" => "\u00A0Ollama\u00A0", "models" => [{ "name" => "m1" }] })
    assert_instance_of Rubik::LLM::OllamaProvider,
                       registry.get_for_unwrapped({ "provider" => "nbspollama", "name" => "m1" })

    invalid_type = "Ollama\xFF".dup.force_encoding("UTF-8")
    registry.register_provider_spec("badtype", { "type" => invalid_type, "models" => [{ "name" => "m1" }] })
    assert_instance_of Rubik::LLM::OpenAICompatibleProvider,
                       registry.get_for_unwrapped({ "provider" => "badtype", "name" => "m1" })
  end

  # Issue #966: the routed spec's provider half is canonicalized alongside
  # the model name — NBSP padding bypasses the Config-layer ASCII strip,
  # so only the Router normalization can clean it before stamp consumers.
  def test_route_with_nbsp_padded_provider_canonicalizes_spec_provider
    config = Rubik::Config.new(root_dir: @temp_dir)
    config.set_model_spec(:default, provider: "\u00A0OpenAI\u00A0", name: "gpt-4o")
    registry = Rubik::LLM::Registry.new(config)
    router = Rubik::LLM::Router.new(config: config, registry: registry)

    routed = router.route(task_type: :default)

    assert_equal "openai", routed[:spec]["provider"]
    assert_equal "gpt-4o", routed[:provider].model
  end

  # Issue #966 review: an already-empty provider counts as nameless too —
  # normalized "" equals the raw "" so the canonicalization guard must
  # also fire on the blank-normalized-with-key-present case, and the drop
  # must dup first so the config-owned input spec keeps its "" entry.
  def test_route_with_empty_provider_drops_provider_key_without_mutating_input_spec
    config = Rubik::Config.new(root_dir: @temp_dir)
    input_spec = { "provider" => "", "name" => "gpt-4o" }
    registry = Rubik::LLM::Registry.new(config)
    router = Rubik::LLM::Router.new(config: config, registry: registry)
    fake_provider = Object.new
    fake_provider.define_singleton_method(:model) { "gpt-4o" }
    resolver = ->(_spec) { fake_provider }
    limit_calls = []
    stub_limit_lookups(registry, limit_calls)

    routed = nil
    config.stub(:model_spec, input_spec) do
      registry.stub(:get_for, resolver) do
        routed = router.route(task_type: :default)
      end
    end

    assert_same fake_provider, routed[:provider]
    assert_equal "gpt-4o", routed[:model]
    refute routed[:spec].key?("provider")
    assert_equal({ "name" => "gpt-4o" }, routed[:spec])
    assert_equal [[:context, nil, "gpt-4o"], [:max, nil, "gpt-4o"]], limit_calls
    assert_equal({ "provider" => "", "name" => "gpt-4o" }, input_spec)
    refute_same input_spec, routed[:spec]
  end

  # Issue #951 review (M1): the mainline route normalized only the
  # provider, not the routed spec — an NBSP-padded configured name
  # reached Loop opts verbatim while provider.model was clean.
  def test_route_with_nbsp_padded_configured_model_routes_to_clean_model
    config = Rubik::Config.new(root_dir: @temp_dir)
    config.set_model_spec(:default, provider: "openai", name: "\u00A0gpt-4\u00A0")
    registry = Rubik::LLM::Registry.new(config)
    router = Rubik::LLM::Router.new(config: config, registry: registry)

    routed = router.route(task_type: :default)

    assert_equal "gpt-4", routed[:model]
    assert_equal "gpt-4", routed[:spec]["name"]
    assert_equal "gpt-4", routed[:provider].model
  end

  # Issue #951 review (M1): a whitespace-only configured name routed
  # as "" (truthy) instead of the provider's default model.
  def test_route_with_whitespace_only_configured_model_routes_to_default_model
    config = Rubik::Config.new(root_dir: @temp_dir)
    config.set_model_spec(:default, provider: "openai", name: "   ")
    registry = Rubik::LLM::Registry.new(config)
    router = Rubik::LLM::Router.new(config: config, registry: registry)

    routed = router.route(task_type: :default)

    assert_equal "gpt-4o", routed[:model]
    assert_equal "gpt-4o", routed[:spec]["name"]
    assert_equal "gpt-4o", routed[:provider].model
  end

  # Issue #951 review (m7): an invalid-encoding fallback entry is
  # warned about and skipped instead of raising on split/strip.
  def test_fallback_entries_skips_invalid_encoding_entry_without_raising
    config = Rubik::Config.new(root_dir: @temp_dir)
    invalid_entry = "openai/\xFF".dup.force_encoding("UTF-8")
    config.set("llm.fallback", ["openai/gpt-5", invalid_entry])
    registry = Rubik::LLM::Registry.new(config)

    warnings = []
    entries = nil
    Rubik::Log.stub(:warn, ->(channel, msg) { warnings << [channel, msg] }) do
      entries = registry.fallback_entries
    end

    assert_equal [["openai", "gpt-5", "openai/gpt-5"]], entries
    assert(warnings.any? { |channel, msg| channel == :llm && msg.include?("invalid encoding") })
  end

  def test_route_warns_no_provider_when_ollama_failover_also_unresolvable
    config = Rubik::Config.new(root_dir: @temp_dir)
    config.set_model_spec(:advanced, provider: "nope", name: "adv-model")
    config.set_model_spec(:default, provider: "gone", name: "default-model")
    registry = Rubik::LLM::Registry.new(config)
    router = Rubik::LLM::Router.new(config: config, registry: registry)
    limit_calls = []
    stub_limit_lookups(registry, limit_calls)

    warnings = []
    routed = nil
    registry.stub(:get_for, nil) do
      registry.stub(:get, nil) do
        Rubik::Log.stub(:warn_once, ->(key, channel, msg) { warnings << [key, channel, msg] }) do
          routed = router.route(task_type: :advanced)
        end
      end
    end

    assert_equal "default-model", routed[:model]
    assert_equal "gone", routed[:spec]["provider"]
    assert_equal "default-model", routed[:spec]["name"]
    assert_equal [[:context, "gone", "default-model"], [:max, "gone", "default-model"]], limit_calls
    assert_equal 111, routed[:context_limit]
    assert_equal 222, routed[:max_output_tokens]
    assert_nil routed[:provider]
    warning = warnings.find { |_key, channel, _msg| channel == :llm }
    refute_nil warning
    assert_includes warning[0], "advanced:nope/adv-model->no provider (ollama failover also unresolved)"
    assert_includes warning[2], "nope/adv-model"
    assert_includes warning[2], "no provider (ollama failover also unresolved)"
  end

  # PR #926 review: a role provider that resolves routes directly — the
  # fallback warning must not fire at all.
  def test_route_does_not_warn_when_role_provider_resolves
    config = Rubik::Config.new(root_dir: @temp_dir)
    config.set_model_spec(:advanced, provider: "ollama", name: "adv-model")
    config.set_model_spec(:default, provider: "ollama", name: "default-model")
    registry = Rubik::LLM::Registry.new(config)
    router = Rubik::LLM::Router.new(config: config, registry: registry)
    fake_provider = Object.new
    resolver = ->(spec) { spec["provider"] == "ollama" && spec["name"] == "adv-model" ? fake_provider : nil }

    warnings = []
    routed = nil
    registry.stub(:get_for, resolver) do
      Rubik::Log.stub(:warn_once, ->(key, channel, msg) { warnings << [key, channel, msg] }) do
        routed = router.route(task_type: :advanced)
      end
    end

    assert_same fake_provider, routed[:provider]
    assert_equal "adv-model", routed[:model]
    assert_empty warnings, "a resolving role provider must not emit a fallback warning"
  end

  class NeedsDatabase < Rubik::Tools::BaseTool
    REQUIRES = [:database].freeze

    def initialize = super(name: "needs_database", description: "gated")

    def to_h = { name: "needs_database", description: "gated" }
    def call(*) = "ran"
  end

  class UnsatisfiedCtx
    def satisfied?(_deps) = false
  end

  def test_coeffect_gated_tool_hidden_from_schemas_but_gettable
    registry = Rubik::Tools::Registry.new(coeffect_ctx: UnsatisfiedCtx.new)
    tool = NeedsDatabase.new
    registry.register(tool)

    refute_includes registry.schemas.map { |s| s[:name] || s["name"] }, "needs_database",
                    "unsatisfied coeffects must hide the tool from the LLM-visible schemas"
    assert_equal tool, registry.get("needs_database"),
                 "the tool stays invocable via get for graceful self-correction errors"
  end

  def test_satisfied_coeffects_reveal_the_tool
    registry = Rubik::Tools::Registry.new(coeffect_ctx: nil)
    registry.register(NeedsDatabase.new)

    # no coeffect context wired -> plain registry advertises everything
    assert_includes registry.schemas.map { |s| s[:name] || s["name"] }, "needs_database"
  end

  def test_re_registering_tool_clears_stale_aliases
    registry = Rubik::Tools::Registry.new
    tool_v1 = Rubik::Tools::BaseTool.new(name: "mytool", description: "v1")
    tool_v2 = Rubik::Tools::BaseTool.new(name: "mytool", description: "v2")

    registry.register(tool_v1, aliases: ["a1"])
    assert_same tool_v1, registry.get("a1")

    registry.register(tool_v2, aliases: ["a2"])
    assert_nil registry.get("a1")
    assert_same tool_v2, registry.get("a2")
  end

  def test_unregistering_shadowing_tool_restores_previous_alias_owner
    registry = Rubik::Tools::Registry.new
    alpha = Rubik::Tools::BaseTool.new(name: "alpha", description: "alpha")
    beta = Rubik::Tools::BaseTool.new(name: "beta", description: "beta")

    registry.register(alpha, aliases: ["shared"])
    registry.register(beta, aliases: ["shared"])
    assert_same beta, registry.get("shared")

    registry.unregister("beta")
    assert_same alpha, registry.get("shared")
  end

  def test_unregister_with_expected_instance_guards_against_name_collision
    registry = Rubik::Tools::Registry.new
    tool_a = Rubik::Tools::BaseTool.new(name: "dup", description: "a")
    tool_b = Rubik::Tools::BaseTool.new(name: "dup", description: "b")

    registry.register(tool_a)
    registry.register(tool_b)

    assert_nil registry.unregister("dup", tool_a)
    assert_same tool_b, registry.get("dup")

    assert_same tool_b, registry.unregister("dup", tool_b)
    assert_nil registry.get("dup")
  end
end
