# frozen_string_literal: true

require_relative "../test_helper"

class TestConfigPersistence < Minitest::Test
  def setup
    @temp_root = Dir.mktmpdir("rubik_project")
    @temp_home = Dir.mktmpdir("rubik_home")
  end

  def teardown
    FileUtils.remove_entry(@temp_root)
    FileUtils.remove_entry(@temp_home)
  end

  def test_config_store_created_owner_only_on_first_save
    skip "Windows does not model POSIX file modes" if Rubik::Platform.windows?

    global_file = File.join(@temp_home, ".rubik", "config.yml")
    refute File.exist?(global_file)

    Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
                 .set_model_spec(:default, provider: "openai", name: "gpt-4o", persist: :global)

    assert File.exist?(global_file)
    assert_equal 0o600, File.stat(global_file).mode & 0o777
  end

  def test_ensure_owner_only_warns_when_chmod_fails_without_aborting
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    target = File.join(@temp_home, ".rubik", "config.yml")
    warnings = []

    File.stub(:chmod, ->(*_args) { raise Errno::EPERM, "Operation not permitted" }) do
      Rubik::Log.stub(:warn, ->(subsystem, msg) { warnings << [subsystem, msg] }) do
        cfg.send(:ensure_owner_only!, target)
      end
    end

    assert_equal 1, warnings.size
    assert_equal :config, warnings.first[0]
    assert_includes warnings.first[1], "0600 chmod failed on #{target}"
    assert_includes warnings.first[1], "Errno::EPERM"
  end

  def test_global_config_persistence_and_retention
    # 1. First session: Set global default model
    cfg1 = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    cfg1.set_model_spec(:default, provider: "openai", name: "gpt-4o", persist: :global)

    # Verify file was written
    global_file = File.join(@temp_home, ".rubik", "config.yml")
    assert File.exist?(global_file)

    # 2. Second session / Next run: Load config freshly
    cfg2 = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    spec = cfg2.model_spec(:default)
    assert_equal "openai", spec["provider"]
    assert_equal "gpt-4o", spec["name"]
  end

  def test_project_config_overrides_global_config
    # 1. Set global default
    cfg_global = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    cfg_global.set_model_spec(:default, provider: "ollama", name: "llama3", persist: :global)

    # 2. Set project-specific override
    cfg_project = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    cfg_project.set_model_spec(:default, provider: "anthropic", name: "claude-3-7-sonnet", persist: :project)

    project_file = File.join(@temp_root, ".rubik", "config.yml")
    assert File.exist?(project_file)

    # 3. Next session in the same project gets project override
    cfg_loaded = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    assert_equal "anthropic", cfg_loaded.model_spec(:default)["provider"]
    assert_equal "claude-3-7-sonnet", cfg_loaded.model_spec(:default)["name"]

    # 4. Another project in a different directory gets the global config
    other_root = Dir.mktmpdir("rubik_other")
    cfg_other = Rubik::Config.new(root_dir: other_root, home_dir: @temp_home)
    assert_equal "ollama", cfg_other.model_spec(:default)["provider"]
    assert_equal "llama3", cfg_other.model_spec(:default)["name"]
    FileUtils.remove_entry(other_root)
  end

  def test_shell_model_command_auto_persists
    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    shell = Rubik::REPL::Shell.new(config: cfg, output: out)

    # 1. Execute !model command without flags -> Session only
    shell.execute_input("!model openai/gpt-4o-mini")
    assert_includes out.string, "Switched default model to openai/gpt-4o-mini"
    assert_includes out.string, "[Session only]"

    # Reloading config from disk should not have persisted session-only change
    cfg_ephemeral = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    refute_equal "gpt-4o-mini", cfg_ephemeral.model_spec(:default)["name"]

    # 2. Execute !model command with -g flag -> Global persistence
    out.reopen
    shell.execute_input("!model openai/gpt-4o-mini -g")
    assert_includes out.string, "Switched default model to openai/gpt-4o-mini"
    assert_includes out.string, "[System level (~/.rubik/config.yml)]"

    # Verify persistent storage on disk
    cfg_reloaded = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    assert_equal "openai", cfg_reloaded.model_spec(:default)["provider"]
    assert_equal "gpt-4o-mini", cfg_reloaded.model_spec(:default)["name"]
  end

  def test_set_reports_the_persist_outcome_for_every_scope
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    # Session-only: no disk write attempted, plain success
    assert_equal({ ok: true }, cfg.set("repair.max_attempts", 5, persist: :session))
    assert_equal({ ok: true }, cfg.set("repair.max_attempts", 5))

    # Disk write: success carries the path and scope
    global = cfg.set("repair.max_attempts", 7, persist: :global)
    assert global[:ok]
    assert_equal :global, global[:scope]
    assert_equal File.join(@temp_home, ".rubik", "config.yml"), global[:path]

    spec_res = cfg.set_model_spec(:fast, provider: "ollama", name: "llama3", persist: :global)
    assert spec_res[:ok]
    assert_equal :global, spec_res[:scope]
  end

  def test_set_reports_a_failed_disk_write_instead_of_losing_it
    # A root_dir that is a regular file makes every project write fail
    blocker = File.join(@temp_root, "blocker")
    File.write(blocker, "not a directory")
    cfg = Rubik::Config.new(root_dir: blocker, home_dir: @temp_home)

    res = cfg.set("repair.max_attempts", 5, persist: :project)

    refute res[:ok]
    assert_equal :persist_failed, res[:reason]
    assert res[:error]
    # The in-memory change is still applied — only the disk write failed.
    assert_equal 5, cfg.fetch("repair.max_attempts")
  end

  def test_delete_of_a_path_through_a_non_hash_fails_without_writing
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    cfg.set("tools.list", [1, 2])

    res = cfg.delete("tools.list.0", persist: :global)

    refute res[:ok]
    assert res[:error]
    assert_equal [1, 2], cfg.fetch("tools.list")
  end

  def test_delete_removes_nested_keys_and_survives_reload
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    cfg.set("mcp.servers.echo", { "command" => "echo" }, persist: :global)

    res = cfg.delete("mcp.servers.echo", persist: :global)

    assert res[:ok]
    assert_nil cfg.fetch("mcp.servers.echo")

    reloaded = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    assert_nil reloaded.fetch("mcp.servers.echo")
  end

  def test_delete_of_absent_key_is_a_successful_noop
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    assert_equal({ ok: true }, cfg.delete("never.set.key"))
    assert cfg.delete("never.set.key", persist: :project)[:ok]
  end

  def test_shell_reports_persist_failure_instead_of_false_success
    # rubik.yml as a DIRECTORY: project_config_path prefers it when it exists,
    # and the config write fails while sessions/.rubik stay functional.
    FileUtils.mkdir_p(File.join(@temp_root, "rubik.yml"))
    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    shell = Rubik::REPL::Shell.new(config: cfg, output: out)

    shell.execute_input("!config set repair.max_attempts 5 --project")

    assert_includes out.string, "Error: could not save to Project level"
    assert_includes out.string, "(change kept for this session only)"
    refute_includes out.string, "updated to"
    # The in-memory change still applies — only the disk write failed.
    assert_equal 5, shell.config.fetch("repair.max_attempts")
  end

  def test_provider_add_reports_persist_failure_and_keeps_the_session_provider
    FileUtils.mkdir_p(File.join(@temp_root, "rubik.yml"))
    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    shell = Rubik::REPL::Shell.new(config: cfg, output: out)

    shell.execute_input("!provider add acme openai_compatible https://api.acme.dev/v1 --project")

    assert_includes out.string, "Error: could not save to Project level"
    refute_includes out.string, "Successfully added provider"

    # The provider is live for this session even though the write failed.
    out.reopen
    shell.execute_input("!provider list")
    assert_includes out.string, "ACME"
  end

  def test_sandbox_on_reports_persist_failure_of_the_paired_driver_write
    FileUtils.mkdir_p(File.join(@temp_root, "rubik.yml"))
    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    shell = Rubik::REPL::Shell.new(config: cfg, output: out)

    shell.execute_input("!sandbox bwrap --project")

    assert_includes out.string, "Error: could not save to Project level"
    refute_includes out.string, "Driver set to"
  end

  # Issue #951: a padded stored spec reads back canonical — routing
  # never sees the padded spelling — while the stored value itself is
  # left untouched (model_spec returns a dup).
  def test_model_spec_returns_stripped_provider_and_name_for_padded_stored_spec
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    cfg.set("models.default", { "provider" => " openai ", "name" => " gpt-4o ", "endpoint" => "https://example/v1" })

    spec = cfg.model_spec(:default)

    assert_equal "openai", spec["provider"]
    assert_equal "gpt-4o", spec["name"]
    assert_equal "https://example/v1", spec["endpoint"]
    assert_equal " gpt-4o ", cfg.fetch("models.default")["name"]
  end

  # Issue #951: set_model_spec persists canonical specs, so padded
  # values never reach disk (or the next load) verbatim.
  def test_set_model_spec_strips_provider_and_name_on_write
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    cfg.set_model_spec(:default, provider: " openai ", name: " gpt-4o ")

    assert_equal({ "provider" => "openai", "name" => "gpt-4o" }, cfg.fetch("models.default"))
    assert_equal({ "provider" => "openai", "name" => "gpt-4o" }, cfg.fetch("model"))
    assert_equal "gpt-4o", cfg.model_spec(:default)["name"]
  end

  # Issue #951: the scoped child returns the same canonical dup; its
  # fetch hands out the live overrides node, so stripping must not
  # mutate the child's stored spec.
  def test_scoped_model_spec_returns_stripped_spec_without_mutating_overrides
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    scoped = cfg.extend("models.advanced" => { "provider" => " anthropic ", "name" => " claude-3 " })

    spec = scoped.model_spec(:advanced)

    assert_equal "anthropic", spec["provider"]
    assert_equal "claude-3", spec["name"]
    assert_equal " claude-3 ", scoped.fetch("models.advanced")["name"]
  end

  # Issue #951 review (m1): an invalid-encoding name counts as missing
  # ("") instead of raising ArgumentError from String#strip, so routing
  # falls through to the provider default instead of detonating.
  def test_model_spec_with_invalid_encoding_name_counts_as_missing_without_raising
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    invalid = "\xFF".dup.force_encoding("UTF-8")
    cfg.set("models.default", { "provider" => "openai", "name" => invalid })

    spec = cfg.model_spec(:default)

    assert_equal "openai", spec["provider"]
    assert_equal "", spec["name"]
  end

  def test_set_model_spec_with_invalid_encoding_name_persists_blank_without_raising
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    invalid = "\xFF".dup.force_encoding("UTF-8")

    cfg.set_model_spec(:default, provider: "openai", name: invalid)

    assert_equal "", cfg.fetch("models.default")["name"]
  end

  def test_shell_config_set_and_paths
    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    shell = Rubik::REPL::Shell.new(config: cfg, output: out)

    # 1. Session-only set: !config set repair.max_attempts 5
    shell.execute_input("!config set repair.max_attempts 5")
    assert_includes out.string, "Config 'repair.max_attempts' updated to '5' [Session only]"
    assert_equal 5, shell.config.fetch("repair.max_attempts")

    # 2. Explicit global set: !config set repair.max_attempts 5 -g
    out.reopen
    shell.execute_input("!config set repair.max_attempts 5 -g")
    assert_includes out.string, "Config 'repair.max_attempts' updated to '5' [System level (~/.rubik/config.yml)]"

    cfg_reloaded = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    assert_equal 5, cfg_reloaded.fetch("repair.max_attempts")

    # Verbless usage produces smart guidance: !config lsp.enabled true
    out.reopen
    shell.execute_input("!config lsp.enabled true")
    assert_includes out.string, "[Rubik::Config] Invalid usage."
    assert_includes out.string, "!config set lsp.enabled true"
    assert_includes out.string, "!config get lsp.enabled"

    # Verbless single key usage produces smart guidance: !config lsp.enabled
    out.reopen
    shell.execute_input("!config lsp.enabled")
    assert_includes out.string, "[Rubik::Config] Invalid usage."
    assert_includes out.string, "!config get lsp.enabled"

    # Explicit set: !config set lsp.enabled true
    out.reopen
    shell.execute_input("!config set lsp.enabled true")
    assert_includes out.string, "Config 'lsp.enabled' updated to 'true'"
    assert_equal true, shell.config.fetch("lsp.enabled")

    # Explicit get: !config get lsp.enabled
    out.reopen
    shell.execute_input("!config get lsp.enabled")
    assert_includes out.string, "lsp.enabled = true"

    # Paths: !config path
    out.reopen
    shell.execute_input("!config path")
    assert_includes out.string, "Global Config"
    assert_includes out.string, "Project Config"

    # List: !config list
    out.reopen
    shell.execute_input("!config list lsp")
    assert_includes out.string, "lsp.enabled"
  end
end
