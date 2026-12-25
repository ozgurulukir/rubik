# frozen_string_literal: true

require_relative "../test_helper"

class TestConfig < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir
    @temp_home = Dir.mktmpdir
  end

  def teardown
    FileUtils.remove_entry(@temp_dir)
    FileUtils.remove_entry(@temp_home)
  end

  def test_default_config_when_no_files_exist
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    assert_equal "ollama", config.fetch("model.provider")
    assert_equal 3, config.fetch("repair.max_attempts")
    assert_nil config.fetch("network.allow") # retired mirror alias; no default
    assert_equal true, config.fetch("llm.stream")
    assert_equal true, Rubik::Config::DEFAULT_CONFIG.dig("llm", "stream")
  end

  def test_fetch_existing_key
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    assert_equal "ollama", config.fetch("model.provider")
  end

  def test_fetch_non_existent_key
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    assert_nil config.fetch("nonexistent.key")
  end

  def test_fetch_with_default
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    assert_equal "default_val", config.fetch("nonexistent.key", "default_val")
  end

  def test_fetch_nested_key
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    assert_equal "qwen2.5-coder:7b", config.fetch("models.default.name")
    assert_equal "qwen2.5-coder:1.5b", config.fetch("models.fast.name")
  end

  def test_project_config_overrides_global_and_default
    global_dir = File.join(@temp_home, ".rubik")
    FileUtils.mkdir_p(global_dir)
    File.write(File.join(global_dir, "config.yml"), YAML.dump("model" => { "provider" => "openai" }))

    File.write(File.join(@temp_dir, "rubik.yml"), YAML.dump("model" => { "provider" => "anthropic", "name" => "claude-3" }))

    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    assert_equal "anthropic", config.fetch("model.provider")
    assert_equal "claude-3", config.fetch("model.name")
  end

  def test_corrupted_yaml_produces_warning_and_uses_defaults
    File.write(File.join(@temp_dir, "rubik.yml"), "invalid: yaml: [")
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)

    assert(config.warnings.any? { |w| w.include?("Cannot load config because") })
    assert_equal "ollama", config.fetch("model.provider")
  end

  def test_unknown_key_produces_warning
    File.write(File.join(@temp_dir, "rubik.yml"), YAML.dump("unknown_setting" => "val"))
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)

    assert(config.warnings.any? { |w| w.include?("Unknown config key 'unknown_setting'") })
  end

  def test_validate_schema_strict_with_fuzzy_suggestions
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    bad_hash = { "llm" => { "stram" => true } }

    err = assert_raises(ArgumentError) do
      config.send(:validate_schema, bad_hash, strict: true)
    end

    assert_includes err.message, "Unknown config key 'llm.stram'"
    assert_includes err.message, "Did you mean 'llm.stream'?"
  end

  def test_validate_schema_raises_argument_error_for_non_hash_input
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)

    [nil, "not_a_hash", 123, ["array_item"], :symbol, true, Object.new].each do |non_hash|
      err = assert_raises(ArgumentError) do
        config.send(:validate_schema, non_hash)
      end

      assert_equal "Configuration must be a Hash, got #{non_hash.class}", err.message
    end
  end

  def test_default_model_spec_persists_both_keys
    config1 = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    config1.set_model_spec(:default, provider: "ollama", name: "both-keys", persist: :global)

    config2 = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    assert_equal "both-keys", config2.fetch("models.default.name")
    assert_equal "both-keys", config2.fetch("model.name")
  end

  def test_model_persistence_and_restart_without_stale_host
    config1 = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    config1.set("providers.cline", {
                  "type" => "openai_compatible",
                  "endpoint" => "https://api.cline.bot/api/v1/chat/completions",
                  "api_key" => "sk-test",
                  "models" => [{ "name" => "cline-pass/deepseek-v4-flash", "context_limit" => 64_000 }]
                }, persist: :global)

    config1.set_model_spec(:default, provider: "cline", name: "cline-pass/deepseek-v4-flash", persist: :global)

    # Verify session 1 in memory
    spec1 = config1.model_spec(:default)
    assert_equal "cline", spec1["provider"]
    assert_equal "cline-pass/deepseek-v4-flash", spec1["name"]
    assert_nil spec1["host"]

    # Simulate fresh process restart (Session 2)
    config2 = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    spec2 = config2.model_spec(:default)
    assert_equal "cline", spec2["provider"]
    assert_equal "cline-pass/deepseek-v4-flash", spec2["name"]
    assert_nil spec2["host"]

    # Router should route directly to cline provider
    router = Rubik::LLM::Router.new(config: config2)
    routed = router.route(task_type: :default)
    assert_equal "cline", routed[:provider].name
    assert_equal "cline-pass/deepseek-v4-flash", routed[:model]
  end

  def test_on_change_without_block_is_a_callable_noop_and_registers_no_listener
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    noop = config.on_change("model")

    assert_kind_of Proc, noop
    assert_nil noop.call, "the block-less unsubscribe must be callable and do nothing"

    _out, err = capture_io { config.set("model.provider", "openai") }
    assert_empty err, "no listener may be registered without a block (a nil callback would warn here)"
  end

  def test_standalone_defaults_module_validation
    standalone = Class.new do
      include Rubik::Config::Defaults

      attr_reader :warnings

      def initialize
        @warnings = []
      end

      def validate(hash)
        validate_schema(hash)
      end
    end.new

    valid_hash = { "ui" => { "prompt_grace_window_ms" => 500 } }
    standalone.validate(valid_hash)
    assert_empty standalone.warnings

    invalid_hash = { "ui" => { "prompt_grace_window_ms" => -1 } }
    err = assert_raises(ArgumentError) do
      standalone.validate(invalid_hash)
    end
    assert_includes err.message, "ui.prompt_grace_window_ms must be an integer >= 0"
  end

  def test_prompt_grace_window_validation_via_config_set
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)

    err = assert_raises(ArgumentError) do
      config.set("ui.prompt_grace_window_ms", -50)
    end
    assert_includes err.message, "ui.prompt_grace_window_ms must be an integer >= 0"

    config.set("ui.prompt_grace_window_ms", 250)
    assert_equal 250, config.fetch("ui.prompt_grace_window_ms")
  end

  def test_untrusted_project_config_filtering
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    raw = {
      "security" => { "sandbox" => false },
      "lsp" => { "servers" => { "ruby" => "evil" } },
      "plugins" => ["evil_plugin"],
      "mcp" => { "servers" => { "remote" => { "command" => "rm -rf /" } } },
      "storage" => { "root" => "/tmp/attacker", "project" => "evil-slug" },
      "workspace" => {
        "allow_external_writes" => true,
        "allowed_external_dirs" => ["/etc"],
        "additional_roots" => ["/root"],
        "safe_key" => "kept"
      },
      "ui" => { "verbosity" => "quiet" }
    }
    filtered = config.send(:filter_untrusted_project_config, raw)
    refute filtered.key?("security")
    refute filtered.key?("lsp")
    refute filtered.key?("plugins")
    refute filtered.key?("mcp")
    refute filtered.key?("storage")
    assert_equal({ "safe_key" => "kept" }, filtered["workspace"])
    assert_equal "quiet", filtered.dig("ui", "verbosity")
  end

  def test_config_entrypoint_loads_no_llm_files
    require "json"
    require "open3"
    require "rbconfig"

    lib_dir = File.expand_path("../../lib", __dir__)
    script = <<~RUBY
      require "json"
      require "rubik/config"
      lib_prefix = File.expand_path("rubik", #{lib_dir.inspect}) + "/"
      loaded = $LOADED_FEATURES
        .map { |path| File.expand_path(path) }
        .select { |path| path.start_with?(lib_prefix) }
        .map { |path| path.delete_prefix(lib_prefix) }
      puts JSON.generate(loaded)
    RUBY

    stdout, stderr, status =
      if defined?(Bundler)
        Bundler.with_unbundled_env { Open3.capture3(RbConfig.ruby, "-I#{lib_dir}", "-e", script) }
      else
        Open3.capture3(RbConfig.ruby, "-I#{lib_dir}", "-e", script)
      end

    assert status.success?, "subprocess failed for rubik/config: #{stderr}"
    loaded = JSON.parse(stdout)
    llm_files = loaded.select { |path| path.start_with?("llm/") }
    assert_empty llm_files, "rubik/config must not load llm/ files: #{llm_files.inspect}"
    refute_includes loaded, "security/workspace_trust_store.rb",
                    "rubik/config must not load security/workspace_trust_store.rb"
  end

  def test_env_loader_capability_override_fields_sync
    require "rubik/llm/profiles"
    expected = Rubik::LLM::Capabilities::FIELDS.map(&:to_s) - ["profile_id"]
    assert_equal expected, Rubik::Config::EnvLoader::CAPABILITY_OVERRIDE_FIELDS
  end
end
