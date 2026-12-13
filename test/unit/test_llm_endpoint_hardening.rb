# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"

# Issue #675: a role spec's stale endpoint must never hijack the registered
# OpenAI-compatible provider (and carry its key to a different host); a
# type-less builtin provider spec must keep the builtin's endpoint; and
# endpoint normalization must decide on the path only, preserving queries.
class TestLlmEndpointHardening < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik_llm_endpoint")
    @home = Dir.mktmpdir("rubik_llm_endpoint_home")
  end

  def teardown
    FileUtils.rm_rf(@root)
    FileUtils.rm_rf(@home)
  end

  def new_config
    Rubik::Config.new(root_dir: @root, home_dir: @home)
  end

  def test_get_for_prefers_registered_provider_endpoint_over_role_spec
    config = new_config
    config.set("providers.proxy", {
                 "type" => "openai_compatible",
                 "endpoint" => "https://proxy.example.internal/v1/chat/completions",
                 "api_key" => "DUMMY-PROXY-KEY",
                 "models" => ["m"]
               })
    config.set_model_spec(:default, provider: "proxy", name: "m",
                                    endpoint: "https://api.openai.com/v1/chat/completions")
    registry = Rubik::LLM::Registry.new(config)

    routed = registry.get_for(config.model_spec(:default))

    assert_equal "https://proxy.example.internal/v1/chat/completions", routed.endpoint
    assert_equal "DUMMY-PROXY-KEY", routed.api_key
  end

  def test_get_for_falls_back_to_role_endpoint_when_provider_has_none
    config = new_config
    registry = Rubik::LLM::Registry.new(config)
    provider = Rubik::LLM::OpenAICompatibleProvider.new(name: "custom", endpoint: nil, api_key: "DUMMY")
    registry.register("custom", provider)

    routed = registry.get_for("provider" => "custom", "name" => "m",
                              "endpoint" => "https://chosen.example/v1/chat/completions")

    assert_equal "https://chosen.example/v1/chat/completions", routed.endpoint
  end

  def test_typeless_openai_provider_uses_builtin_endpoint
    config = new_config
    config.set("providers.openai", { "api_key" => "DUMMY" })
    registry = Rubik::LLM::Registry.new(config)

    provider = registry.get("openai")

    assert_kind_of Rubik::LLM::OpenAICompatibleProvider, provider
    assert_equal "https://api.openai.com/v1/chat/completions", provider.endpoint
  end

  def test_typeless_unknown_provider_keeps_localhost_default
    config = new_config
    config.set("providers.local_vllm", { "api_key" => "DUMMY" })
    registry = Rubik::LLM::Registry.new(config)

    assert_equal "http://localhost:8000/v1/chat/completions", registry.get("local_vllm").endpoint
  end

  # Issue #884: a configured anthropic endpoint is honored (full Messages
  # URL, used verbatim) instead of warned about and dropped.
  def test_anthropic_endpoint_from_config_is_honored_without_warning
    config = new_config
    config.set("providers.anthropic", {
                 "type" => "anthropic", "endpoint" => "https://anthropic.example.internal/v1/messages", "api_key" => "DUMMY"
               })

    registry = nil
    _out, err = capture_io { registry = Rubik::LLM::Registry.new(config) }

    refute_includes err, "ignored"
    assert_equal "https://anthropic.example.internal/v1/messages", registry.get("anthropic").endpoint
  end

  def test_anthropic_without_configured_endpoint_keeps_public_default
    registry = Rubik::LLM::Registry.new(new_config)

    assert_equal "https://api.anthropic.com/v1/messages", registry.get("anthropic").endpoint
  end

  # refresh_llm_registry! reloads via load_from_config on any providers.*
  # change; the builtin recreation must not drop the identity/credentials
  # of a dynamically registered anthropic provider that has no config spec
  # to rebuild it from.
  def test_load_from_config_reload_preserves_dynamically_registered_anthropic_credentials
    config = new_config
    registry = Rubik::LLM::Registry.new(config)
    formatter = Rubik::LLM::AnthropicFormatter.new
    registry.register("anthropic", Rubik::LLM::AnthropicProvider.new(
                                     name: "anthropic",
                                     endpoint: "https://gw.example.internal/v1/messages",
                                     formatter: formatter,
                                     api_key: "DYN-KEY",
                                     api_key_env: "DYN_ANTHROPIC_KEY_ENV"
                                   ))

    registry.load_from_config(config)

    reloaded = registry.get("anthropic")
    assert_equal "anthropic", reloaded.name
    assert_equal "https://gw.example.internal/v1/messages", reloaded.endpoint
    assert_equal "DYN-KEY", reloaded.api_key
    assert_equal "DYN_ANTHROPIC_KEY_ENV", reloaded.api_key_env
    assert_same formatter, reloaded.formatter
  end

  # Issue #895: same preservation contract for the ollama recreation —
  # name/endpoint/model/num_ctx must survive a reload.
  def test_load_from_config_reload_preserves_dynamically_registered_ollama_fields
    config = new_config
    registry = Rubik::LLM::Registry.new(config)
    registry.register("ollama", Rubik::LLM::OllamaProvider.new(
                                  name: "ollama", endpoint: "http://dyn-ollama:11434",
                                  model: "dyn-model", num_ctx: 8192
                                ))

    registry.load_from_config(config)

    reloaded = registry.get("ollama")
    assert_equal "ollama", reloaded.name
    assert_equal "http://dyn-ollama:11434", reloaded.endpoint
    assert_equal "dyn-model", reloaded.model
    assert_equal 8192, reloaded.num_ctx
  end

  # Issue #895: same preservation contract for the openai recreation —
  # name/endpoint/credentials/model must survive a reload.
  def test_load_from_config_reload_preserves_dynamically_registered_openai_credentials
    config = new_config
    registry = Rubik::LLM::Registry.new(config)
    registry.register("openai", Rubik::LLM::OpenAIProvider.new(
                                  name: "openai", endpoint: "https://dyn.example/v1/chat/completions",
                                  api_key: "DYN-KEY", api_key_env: "DYN_OPENAI_KEY_ENV", model: "dyn-gpt"
                                ))

    registry.load_from_config(config)

    reloaded = registry.get("openai")
    assert_equal "openai", reloaded.name
    assert_equal "https://dyn.example/v1/chat/completions", reloaded.endpoint
    assert_equal "DYN-KEY", reloaded.api_key
    assert_equal "DYN_OPENAI_KEY_ENV", reloaded.api_key_env
    assert_equal "dyn-gpt", reloaded.model
  end

  # Same #556/#675 precedence as the openai branch: the registered
  # provider's endpoint (and key) win over a stale role-spec copy.
  def test_get_for_anthropic_prefers_registered_endpoint_over_role_spec
    config = new_config
    config.set("providers.anthropic", {
                 "type" => "anthropic", "endpoint" => "https://anthropic.example.internal/v1/messages", "api_key" => "DUMMY-KEY"
               })
    registry = Rubik::LLM::Registry.new(config)

    routed = registry.get_for("provider" => "anthropic", "name" => "claude-x",
                              "endpoint" => "https://api.anthropic.com/v1/messages")

    assert_equal "https://anthropic.example.internal/v1/messages", routed.endpoint
    assert_equal "DUMMY-KEY", routed.api_key
  end

  def test_normalize_endpoint_preserves_query_string_on_versioned_base
    norm = ->(url) { Rubik::LLM::OpenAICompatibleProvider.normalize_endpoint(url) }

    assert_equal "https://gw.example.com/v1/chat/completions?api-version=2024-06-01",
                 norm.call("https://gw.example.com/v1?api-version=2024-06-01")
  end

  def test_normalize_endpoint_leaves_complete_endpoint_with_query_untouched
    norm = ->(url) { Rubik::LLM::OpenAICompatibleProvider.normalize_endpoint(url) }
    url = "https://gw.example.com/openai/deployments/x/chat/completions?api-version=2"

    assert_equal url, norm.call(url)
  end

  def test_normalize_endpoint_appends_completions_to_chat_tail
    norm = ->(url) { Rubik::LLM::OpenAICompatibleProvider.normalize_endpoint(url) }

    assert_equal "https://gw.example.com/deployments/chat/completions",
                 norm.call("https://gw.example.com/deployments/chat")
  end
end
