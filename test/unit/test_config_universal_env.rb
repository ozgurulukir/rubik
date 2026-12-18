# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "fileutils"

class TestConfigUniversalEnv < Minitest::Test
  def setup
    @temp_root = Dir.mktmpdir("rubik-env-root-")
    @temp_home = Dir.mktmpdir("rubik-env-home-")
  end

  def teardown
    FileUtils.remove_entry_secure(@temp_root) if @temp_root && File.directory?(@temp_root)
    FileUtils.remove_entry_secure(@temp_home) if @temp_home && File.directory?(@temp_home)
  end

  # Issue #899: RUBIK_PROVIDERS_* whitelist shapes reach the open map.
  def test_providers_env_whitelist_shapes
    warnings = []
    loaded = Rubik::Config::EnvLoader.load_env({
                                                 "RUBIK_PROVIDERS_CUSTOM_DIALECT" => "deepseek",
                                                 "RUBIK_PROVIDERS_CUSTOM_CAPABILITIES_TOKEN_PARAM" => "max_completion_tokens",
                                                 "RUBIK_PROVIDERS_CUSTOM_CAPABILITIES_SPLIT_STREAM_INDEX" => "true",
                                                 "RUBIK_PROVIDERS_OTHER_CAPABILITIES" => '{"context_limit": 99000}',
                                                 "RUBIK_PROVIDERS_CUSTOM_API_KEY" => "sk-secret",
                                                 "RUBIK_PROVIDERS_BAD_CAPABILITIES" => "not-json"
                                               }, Rubik::Config::DEFAULT_CONFIG, warnings)

    assert_equal "deepseek", loaded.dig("providers", "custom", "dialect")
    assert_equal "max_completion_tokens", loaded.dig("providers", "custom", "capabilities", "token_param")
    assert_equal "true", loaded.dig("providers", "custom", "capabilities", "split_stream_index")
    assert_equal({ "context_limit" => 99_000 }, loaded.dig("providers", "other", "capabilities"))
    refute loaded.dig("providers", "custom").key?("api_key"), "secret shapes must never reach the map via env"
    assert(warnings.any? { |w| w.include?("RUBIK_PROVIDERS_CUSTOM_API_KEY") })
    assert(warnings.any? { |w| w.include?("JSON object") })
  end

  # B1: typed JSON capability values must survive the full Config boot
  # (EnvLoader + EnvGuard), not just EnvLoader alone.
  def test_typed_json_capabilities_survive_config_boot
    snapshot = snapshot_env("RUBIK_PROVIDERS_X_CAPABILITIES")
    ENV["RUBIK_PROVIDERS_X_CAPABILITIES"] = '{"context_limit":99000,"stream_usage":false}'

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    caps = config.fetch("providers.x.capabilities")
    assert_equal 99_000, caps["context_limit"]
    assert_equal false, caps["stream_usage"]
  ensure
    restore_env(snapshot)
  end

  # S2: per-field capability env vars are whitelisted against the canonical
  # capability fields; unknown fields (api_key) are warned and ignored.
  def test_capabilities_per_field_env_rejects_unknown_fields
    warnings = []
    loaded = Rubik::Config::EnvLoader.load_env({
                                                 "RUBIK_PROVIDERS_CUSTOM_CAPABILITIES_API_KEY" => "sk-secret",
                                                 "RUBIK_PROVIDERS_CUSTOM_CAPABILITIES_TOKEN_PARAM" => "max_completion_tokens"
                                               }, Rubik::Config::DEFAULT_CONFIG, warnings)

    assert_nil loaded.dig("providers", "custom", "capabilities", "api_key")
    assert_equal "max_completion_tokens", loaded.dig("providers", "custom", "capabilities", "token_param")
    assert(warnings.any? { |w| w.include?("RUBIK_PROVIDERS_CUSTOM_CAPABILITIES_API_KEY") && w.include?("unknown capability field") })
  end

  # S3: JSON-object and per-field shapes merge per-key (fields win) in
  # either ENV order; JSON-only keys survive.
  def test_capabilities_json_and_per_field_env_merge_fields_win
    json_entry = ["RUBIK_PROVIDERS_CUSTOM_CAPABILITIES",
                  '{"token_param":"max_tokens","context_limit":99000,"stream_usage":false}']
    field_entry = ["RUBIK_PROVIDERS_CUSTOM_CAPABILITIES_TOKEN_PARAM", "max_completion_tokens"]

    [json_entry, field_entry].permutation.each do |ordered|
      loaded = Rubik::Config::EnvLoader.load_env(ordered.to_h, Rubik::Config::DEFAULT_CONFIG, [])

      assert_equal "max_completion_tokens", loaded.dig("providers", "custom", "capabilities", "token_param")
      assert_equal 99_000, loaded.dig("providers", "custom", "capabilities", "context_limit")
      assert_equal false, loaded.dig("providers", "custom", "capabilities", "stream_usage")
    end
  end

  def test_universal_env_loader_resolves_dotted_keys
    simulated_env = {
      "RUBIK_LLM_STREAM" => "false",
      "RUBIK_AGENT_MAX_STEPS" => "55",
      "RUBIK_TOOLS_TIMEOUT_SECONDS" => "90"
    }

    warnings = []
    loaded = Rubik::Config::EnvLoader.load_env(simulated_env, Rubik::Config::DEFAULT_CONFIG, warnings)

    assert_equal false, loaded.dig("llm", "stream")
    assert_equal 55, loaded.dig("agent", "max_steps")
    assert_equal 90, loaded.dig("tools", "timeout_seconds")
    assert_empty warnings
  end

  def test_synthesis_preflight_timeout_env_coerces_to_integer
    simulated_env = {
      "RUBIK_SECURITY_SYNTHESIS_PREFLIGHT_TIMEOUT" => "12"
    }

    warnings = []
    loaded = Rubik::Config::EnvLoader.load_env(simulated_env, Rubik::Config::DEFAULT_CONFIG, warnings)

    assert_equal 12, loaded.dig("security", "synthesis_preflight_timeout")
    assert_empty warnings
  end

  def test_universal_boolean_env_flags_coerce_to_typed_values
    simulated_env = {
      "RUBIK_MCP_ENABLED" => "false",
      "RUBIK_LSP_ENABLED" => "true",
      "RUBIK_SKILLS_ENABLED" => "off",
      "RUBIK_STORAGE_ENABLED" => "no"
    }

    loaded = Rubik::Config::EnvLoader.load_env(simulated_env, Rubik::Config::DEFAULT_CONFIG, [])

    assert_equal false, loaded.dig("mcp", "enabled")
    assert_equal true, loaded.dig("lsp", "enabled")
    assert_equal false, loaded.dig("skills", "enabled")
    assert_equal false, loaded.dig("storage", "enabled")
  end

  def test_boolean_env_flags_reach_config_fetch_as_typed_values
    snapshot = snapshot_env("RUBIK_MCP_ENABLED", "RUBIK_LSP_ENABLED")
    ENV["RUBIK_MCP_ENABLED"] = "false"
    ENV["RUBIK_LSP_ENABLED"] = "true"

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    assert_equal false, config.fetch("mcp.enabled"), "a disabled MCP must not stay on as a truthy string"
    assert_equal true, config.fetch("lsp.enabled")
  ensure
    restore_env(snapshot)
  end

  def test_inferred_env_values_are_validated_against_their_default_type
    # Issue #774: keys without a DEFINITIONS entry previously accepted any
    # String verbatim ("abc", "nan") with no warning.
    simulated_env = {
      "RUBIK_CONTEXT_MAX_TOKENS" => "abc",           # default 32768 (Integer)
      "RUBIK_LSP_FEEDBACK_TIMEOUT" => "nan",         # default 0.5 (Float)
      "RUBIK_AGENT_GOAL_AUTO_CONTINUE_LIMIT" => "-5" # default 0 (Integer, no min)
    }

    warnings = []
    loaded = Rubik::Config::EnvLoader.load_env(simulated_env, Rubik::Config::DEFAULT_CONFIG, warnings)
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    validated = config.send(:validate_env_layer!, loaded, warnings)

    refute validated.dig("context", "max_tokens"), "a non-integer for an Integer-default key must be dropped"
    refute validated.dig("lsp", "feedback_timeout"), "a non-float for a Float-default key must be dropped"
    assert_equal(-5, validated.dig("agent", "goal_auto_continue_limit"), "a valid integer of the default's type is coerced")
    assert(warnings.any? { |w| w.include?("Ignoring invalid environment value 'context.max_tokens=\"abc\"'") })
    assert(warnings.any? { |w| w.include?("Ignoring invalid environment value 'lsp.feedback_timeout=\"nan\"'") })
  end

  def test_inferred_env_validation_falls_back_to_defaults_at_boot
    snapshot = snapshot_env("RUBIK_CONTEXT_MAX_TOKENS", "RUBIK_LSP_FEEDBACK_TIMEOUT",
                            "RUBIK_AGENT_GOAL_AUTO_CONTINUE_LIMIT", "RUBIK_AGENT_MAX_STEPS")
    ENV["RUBIK_CONTEXT_MAX_TOKENS"] = "abc"
    ENV["RUBIK_LSP_FEEDBACK_TIMEOUT"] = "nan"
    ENV["RUBIK_AGENT_GOAL_AUTO_CONTINUE_LIMIT"] = "-5"
    ENV["RUBIK_AGENT_MAX_STEPS"] = "0" # DEFINITIONS-backed: min 1

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    assert_equal 32_768, config.fetch("context.max_tokens")
    assert_equal 0.5, config.fetch("lsp.feedback_timeout")
    assert_equal(-5, config.fetch("agent.goal_auto_continue_limit"))
    assert_equal 40, config.fetch("agent.max_steps")
    assert(config.warnings.any? { |w| w.include?("context.max_tokens") && w.include?("Ignoring invalid environment") })
    assert(config.warnings.any? { |w| w.include?("lsp.feedback_timeout") && w.include?("Ignoring invalid environment") })
    assert(config.warnings.any? { |w| w.include?("agent.max_steps") && w.include?("Ignoring invalid environment") })
  ensure
    restore_env(snapshot)
  end

  # Numeric ENV spellings reach typed keys as numbers, not strings.
  def test_numeric_env_spellings_reach_config_as_numeric_values
    keys = ["RUBIK_LLM_BACKOFF_BASE", "RUBIK_AGENT_MAX_STEPS", "RUBIK_SUBAGENTS_AUTO_RESUME_AFTER"]
    snapshot = snapshot_env(*keys)
    ENV["RUBIK_LLM_BACKOFF_BASE"] = "1e-1"
    ENV["RUBIK_AGENT_MAX_STEPS"] = "+55"
    ENV["RUBIK_SUBAGENTS_AUTO_RESUME_AFTER"] = "1e2"

    loaded = Rubik::Config::EnvLoader.load_env(ENV, Rubik::Config::DEFAULT_CONFIG, [])

    assert_equal 0.1, loaded.dig("llm", "backoff_base")
    assert_equal 55, loaded.dig("agent", "max_steps")
    assert_equal 100.0, loaded.dig("subagents", "auto_resume_after")

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    assert_in_delta 0.1, config.fetch("llm.backoff_base")
    assert_equal 0, config.warnings.count { |warn| warn.include?("Ignoring invalid environment value") }.to_i
  ensure
    restore_env(snapshot)
  end

  # A non-finite ENV float is dropped with the usual invalid-value warning.
  def test_non_finite_float_env_is_ignored_at_boot
    key = "RUBIK_LLM_BACKOFF_BASE"
    snapshot = snapshot_env(key)
    ENV[key] = "1e999"

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    assert_equal 0.2, config.fetch("llm.backoff_base")
    refute config.fetch("llm.backoff_base").infinite?
    assert(config.warnings.any? { |w| w.include?("Ignoring invalid environment value") && w.include?("llm.backoff_base") })
  ensure
    restore_env(snapshot)
  end

  # An integral exponent spelling must reach an integer-typed key as Integer.
  def test_integer_exponent_env_reaches_config_as_integer
    key = "RUBIK_AGENT_MAX_STEPS"
    snapshot = snapshot_env(key)
    ENV[key] = "1e3"

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    assert_equal 1000, config.fetch("agent.max_steps")
    assert_instance_of Integer, config.fetch("agent.max_steps")
    refute(config.warnings.any? { |w| w.include?("agent.max_steps") && w.include?("Ignoring invalid environment") })
  ensure
    restore_env(snapshot)
  end

  def test_string_typed_env_keys_stay_strings
    simulated_env = {
      "RUBIK_PROJECT_TEST_COMMAND" => "0.5",
      "RUBIK_UI_STATUSLINE_TEMPLATE" => "{a} {b}"
    }

    loaded = Rubik::Config::EnvLoader.load_env(simulated_env, Rubik::Config::DEFAULT_CONFIG, [])

    assert_equal "0.5", loaded.dig("project", "test_command")
    assert_equal "{a} {b}", loaded.dig("ui", "statusline_template")
  end

  def test_legacy_env_variables_bridge_with_deprecation_warnings
    simulated_env = {
      "RUBIK_NATIVE" => "off",
      "RUBIK_LOG_LEVEL" => "warn"
    }

    warnings = []
    loaded = Rubik::Config::EnvLoader.load_env(simulated_env, Rubik::Config::DEFAULT_CONFIG, warnings)

    assert_equal "off", loaded.dig("tools", "native")
    assert_nil loaded.dig("ui", "verbosity"), "the logger gate is not an alias for ui.verbosity"

    assert_equal 1, warnings.size
    assert(warnings.any? { |w| w.include?("RUBIK_NATIVE") && w.include?("deprecated") })
    refute(warnings.any? { |w| w.include?("RUBIK_LOG_LEVEL") })
  end

  def test_canonical_env_takes_precedence_over_legacy_variable
    simulated_env = {
      "RUBIK_TOOLS_NATIVE" => "on",
      "RUBIK_NATIVE" => "off"
    }

    warnings = []
    loaded = Rubik::Config::EnvLoader.load_env(simulated_env, Rubik::Config::DEFAULT_CONFIG, warnings)

    # Canonical must win
    assert_equal "on", loaded.dig("tools", "native")
    # No legacy warning since canonical was already satisfied
    assert_empty warnings
  end

  def test_invalid_env_values_are_dropped_without_crashing_boot
    snapshot = snapshot_env("RUBIK_UI_VERBOSITY", "RUBIK_SECURITY_COMMAND_ALLOWLIST",
                            "RUBIK_LLM_BACKOFF_BASE", "RUBIK_AGENT_MAX_STEPS")
    ENV["RUBIK_UI_VERBOSITY"] = "warning" # invalid enum
    ENV["RUBIK_SECURITY_COMMAND_ALLOWLIST"] = "ls,cat" # comma list -> array
    ENV["RUBIK_LLM_BACKOFF_BASE"] = ".2" # leading-dot float
    ENV["RUBIK_AGENT_MAX_STEPS"] = "abc" # invalid integer

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    # Invalid typed values are dropped with a warning; the valid coercions survive.
    assert_equal "normal", config.fetch("ui.verbosity")
    assert_equal 40, config.fetch("agent.max_steps")
    assert_equal ["ls", "cat"], config.fetch("security.command_allowlist")
    assert_equal 0.2, config.fetch("llm.backoff_base")
    assert(config.warnings.any? { |w| w.include?("ui.verbosity") && w.include?("Ignoring invalid environment") })
    assert(config.warnings.any? { |w| w.include?("agent.max_steps") && w.include?("Ignoring invalid environment") })
  ensure
    restore_env(snapshot)
  end

  def test_legacy_map_targets_are_real_config_keys
    # Every legacy variable must map to a key that actually exists in
    # DEFAULT_CONFIG — a phantom target deep-sets a value no consumer reads
    # and trips "Unknown config key" warnings at boot.
    Rubik::Config::EnvLoader::LEGACY_MAP.each_value do |dot_key|
      keys = dot_key.split(".")
      node = Rubik::Config::DEFAULT_CONFIG
      keys.each do |k|
        assert_instance_of Hash, node, "LEGACY_MAP target '#{dot_key}' has no parent section in DEFAULT_CONFIG"
        assert node.key?(k), "LEGACY_MAP target '#{dot_key}' is absent from DEFAULT_CONFIG"
        node = node[k]
      end
    end
  end
end
