# frozen_string_literal: true

require_relative "../test_helper"

# Boot-time config robustness: hand-edited files and environment variables
# must degrade to warnings/defaults instead of aborting Config.new, and
# higher-precedence layers must not be overwritten by lower ones.
class TestConfigResilience < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik-config-resilience-root-")
    @home = Dir.mktmpdir("rubik-config-resilience-home-")
  end

  def teardown
    remove_temp_dir(@root)
    remove_temp_dir(@home)
  end

  def test_non_hash_config_file_degrades_to_defaults_with_a_warning
    ["just a string", "123", "[1,2]", "- a"].each do |document|
      write_global_config(document)

      config = Rubik::Config.new(root_dir: @root, home_dir: @home)

      assert(config.warnings.any? { |w| w.include?("Cannot load config because") },
             "expected a load warning for #{document.inspect}")
      assert_equal "ollama", config.fetch("model.provider")
    end
  end

  def test_mistyped_file_values_warn_and_fall_back_to_defaults
    write_global_config(YAML.dump(
                          "agent" => { "max_steps" => "abc" },
                          "ui" => { "verbosity" => nil },
                          "security" => { "command_allowlist" => "ls" },
                          "sandbox" => { "driver" => nil }
                        ))

    config = Rubik::Config.new(root_dir: @root, home_dir: @home)

    assert_equal 40, config.fetch("agent.max_steps")
    assert_equal "normal", config.fetch("ui.verbosity")
    assert_equal [], config.fetch("security.command_allowlist")
    assert_equal "bwrap", config.fetch("sandbox.driver")
    assert(config.warnings.any? { |w| w.include?("agent.max_steps") })
    assert(config.warnings.any? { |w| w.include?("sandbox.driver") })
  end

  def test_non_hash_config_section_warns_and_keeps_its_defaults
    write_global_config(YAML.dump("ui" => 5))

    config = Rubik::Config.new(root_dir: @root, home_dir: @home)

    assert_equal true, config.fetch("ui.banner")
    assert(config.warnings.any? { |w| w.include?("'ui'") && w.include?("Hash") })
  end

  def test_environment_model_name_overrides_a_complete_global_spec
    snapshot = snapshot_env("RUBIK_MODELS_DEFAULT_NAME")
    write_global_config(YAML.dump(
                          "models" => { "default" => { "provider" => "ollama", "name" => "global-name" } },
                          "model" => { "provider" => "ollama", "name" => "global-name" }
                        ))
    ENV["RUBIK_MODELS_DEFAULT_NAME"] = "env-name"

    config = Rubik::Config.new(root_dir: @root, home_dir: @home)

    assert_equal "env-name", config.fetch("models.default.name")
    assert_equal "ollama", config.fetch("models.default.provider")
  ensure
    restore_env(snapshot)
  end

  def test_session_model_spec_survives_an_unrelated_delete
    write_global_config(YAML.dump("models" => { "default" => { "provider" => "ollama", "name" => "global-name" } }))
    config = Rubik::Config.new(root_dir: @root, home_dir: @home)
    config.set_model_spec(:default, provider: "session-provider", name: "session-name")

    config.delete("ui.banner")

    assert_equal "session-provider", config.model_spec(:default)["provider"]
    assert_equal "session-name", config.model_spec(:default)["name"]
  end

  def test_fetch_returns_copies_that_cannot_mutate_config
    config = Rubik::Config.new(root_dir: @root, home_dir: @home)

    ui = config.fetch("ui")
    ui["banner"] = false
    spec = config.model_spec(:default)
    spec["name"] = "tampered"

    assert_equal true, config.fetch("ui.banner")
    refute_equal "tampered", config.model_spec(:default)["name"]
  end

  def test_hash_writes_stringify_symbol_keys
    config = Rubik::Config.new(root_dir: @root, home_dir: @home)

    config.set("llm", { stream: false })

    assert_equal false, config.fetch("llm.stream")
  end

  def test_env_loader_ignores_sections_and_coerces_untyped_leaves
    env = {
      "RUBIK_TEST" => "1",
      "RUBIK_MCP_SERVERS" => "z",
      "RUBIK_SKILLS_PATHS" => "/a,/b",
      "RUBIK_UI_PASTE_JOIN_WINDOW_MS" => "250"
    }

    loaded = Rubik::Config::EnvLoader.load_env(env, Rubik::Config::DEFAULT_CONFIG, [])

    refute loaded.key?("test"), "a section variable must not replace the whole section"
    refute_includes loaded.fetch("mcp", {}), "servers"
    assert_equal ["/a", "/b"], loaded.dig("skills", "paths")
    assert_equal 250, loaded.dig("ui", "paste_join_window_ms")
  end

  private

  def write_global_config(document)
    dir = File.join(@home, ".rubik")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "config.yml"), document)
  end
end
