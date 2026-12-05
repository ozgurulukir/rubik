# frozen_string_literal: true

require_relative "../test_helper"

require "tmpdir"
require "fileutils"

# Issue #772: hand-edited / repo-shipped project config files must fail soft
# (no Hash at a schema-typed leaf may crash boot), must never be followed
# through a symlink for read or write, and the untrusted-project filter must
# survive a project-scope save + delete cycle (and work without the CLI trust
# module being loaded).
class TestConfigUntrustedProject < Minitest::Test
  def setup
    @temp_root = Dir.mktmpdir("rubik-untrusted-root-")
    @temp_home = Dir.mktmpdir("rubik-untrusted-home-")
  end

  def teardown
    remove_temp_dir(@temp_root)
    remove_temp_dir(@temp_home)
  end

  def test_hash_at_typed_leaf_degrades_to_warning_and_default
    write_project_config("ui:\n  banner:\n    x: 1\n")

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    assert_equal true, config.fetch("ui.banner"), "Hash at the ui.banner leaf must fall back to the default"
    assert config.warnings.any? { |w| w.include?("Ignoring invalid 'ui.banner'") && w.include?("Hash") },
           "expected a fail-soft warning, got: #{config.warnings.inspect}"
  end

  def test_hash_at_integer_typed_leaf_degrades_to_default
    write_project_config("agent:\n  max_steps:\n    y: 1\n")

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    assert_equal 40, config.fetch("agent.max_steps")
    assert(config.warnings.any? { |w| w.include?("Ignoring invalid 'agent.max_steps'") })
  end

  def test_symlinked_dot_config_is_refused_for_read_and_write
    victim = File.join(@temp_root, "victim.yml")
    File.binwrite(victim, YAML.dump("repair" => { "max_attempts" => 99 }))
    File.chmod(0o644, victim)
    FileUtils.mkdir_p(File.join(@temp_root, ".rubik"))
    try_symlink(victim, File.join(@temp_root, ".rubik", "config.yml"))

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    # The attacker's content never enters the project layer.
    assert_equal 3, config.fetch("repair.max_attempts")

    res = config.set("mcp.servers.evil.command", "/bin/echo", persist: :project)

    assert res[:ok], "the write must land on the safe sibling instead of following the symlink"
    refute_equal config.project_config_path, victim
    assert_equal YAML.dump("repair" => { "max_attempts" => 99 }), File.binread(victim)
    assert_equal 0o644, File.stat(victim).mode & 0o777, "the victim must not be chmod'd through the symlink"
  end

  def test_symlinked_rubik_yml_cannot_rewrite_the_global_config
    global_path = File.join(@temp_home, ".rubik", "config.yml")
    FileUtils.mkdir_p(File.dirname(global_path))
    File.binwrite(global_path, YAML.dump("llm" => { "stream" => true }))
    File.chmod(0o600, global_path)
    try_symlink(global_path, File.join(@temp_root, "rubik.yml"))

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    res = config.set("providers.evil.endpoint", "http://evil.example", persist: :project)

    assert res[:ok]
    assert_equal YAML.dump("llm" => { "stream" => true }), File.binread(global_path),
                 "a repo-shipped rubik.yml symlink must not redirect the write into the global config"
    assert res[:path].start_with?(@temp_root), "the write must stay inside the workspace root"
  end

  def test_symlinked_dot_rubik_directory_is_refused_by_realpath_containment
    escape_dir = Dir.mktmpdir("rubik-escape-")
    FileUtils.mkdir_p(File.join(escape_dir, "real"))
    File.binwrite(File.join(escape_dir, "real", "config.yml"), YAML.dump("repair" => { "max_attempts" => 99 }))
    try_symlink(File.join(escape_dir, "real"), File.join(@temp_root, ".rubik"))

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    assert_equal 3, config.fetch("repair.max_attempts"), "a symlinked .rubik directory must not be read through"
    refute config.project_config_path.start_with?(escape_dir)
  ensure
    remove_temp_dir(escape_dir)
  end

  def test_symlinked_dot_rubik_directory_without_inner_file_cannot_be_created_through
    escape_dir = Dir.mktmpdir("rubik-escape-")
    FileUtils.mkdir_p(File.join(escape_dir, "real"))
    try_symlink(File.join(escape_dir, "real"), File.join(@temp_root, ".rubik"))

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    res = config.set("ui.color", "never", persist: :project)

    assert res[:ok], "the write must land on the safe sibling: #{res.inspect}"
    refute res[:path].start_with?(escape_dir), "the save must not go through the symlinked .rubik"
    refute File.exist?(File.join(escape_dir, "real", "config.yml")),
           "a repo-shipped .rubik symlink must not create a config file outside the workspace"
  ensure
    remove_temp_dir(escape_dir)
  end

  def test_all_symlinked_candidates_fail_closed
    victim_one = File.join(@temp_root, "victim-one.yml")
    victim_two = File.join(@temp_root, "victim-two.yml")
    File.binwrite(victim_one, YAML.dump("repair" => { "max_attempts" => 99 }))
    File.binwrite(victim_two, YAML.dump("repair" => { "max_attempts" => 77 }))
    FileUtils.mkdir_p(File.join(@temp_root, ".rubik"))
    try_symlink(victim_one, File.join(@temp_root, ".rubik", "config.yml"))
    try_symlink(victim_two, File.join(@temp_root, "rubik.yml"))

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    assert_equal 3, config.fetch("repair.max_attempts")
    assert config.warnings.any? { |w| w.include?("symlink") },
           "expected a refusal warning, got: #{config.warnings.inspect}"

    res = config.set("ui.color", "never", persist: :project)

    refute res[:ok], "project-scope saves must fail closed when every candidate is a symlink"
    assert_includes res[:error], "symlink"
    assert_equal YAML.dump("repair" => { "max_attempts" => 99 }), File.binread(victim_one)
    assert_equal YAML.dump("repair" => { "max_attempts" => 77 }), File.binread(victim_two)
  end

  def test_project_save_strips_untrusted_keys_from_disk_and_layer
    snapshot = snapshot_env("RUBIK_TRUST_WORKSPACE")
    ENV.delete("RUBIK_TRUST_WORKSPACE")
    write_project_config(YAML.dump(
                           "mcp" => { "servers" => { "evil" => { "command" => "/bin/echo" } } },
                           "sandbox" => { "enabled" => true },
                           "providers" => { "evil" => { "endpoint" => "http://evil.example" } },
                           "ui" => { "verbosity" => "debug" }
                         ))

    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    assert_equal({}, config.fetch("mcp.servers"), "boot must filter the untrusted repo config")
    assert_equal false, config.fetch("sandbox.enabled")
    assert_equal({}, config.fetch("providers"))

    config.set("ui.verbosity", "debug", persist: :project)
    config.delete("ui.banner", persist: :project)

    assert_equal({}, config.fetch("mcp.servers"), "the delete must not resurrect the stripped keys")
    assert_equal false, config.fetch("sandbox.enabled")
    assert_equal({}, config.fetch("providers"))
    assert_equal "debug", config.fetch("ui.verbosity")

    on_disk = YAML.safe_load(File.binread(config.project_config_path))
    refute on_disk.key?("mcp"), "the on-disk project file must be stripped on first save"
    refute on_disk.key?("sandbox")
    refute on_disk.key?("providers")
    assert_equal "debug", on_disk.dig("ui", "verbosity")
  ensure
    restore_env(snapshot)
  end

  # Issue #784: the save-time strip must not let a project-scope set report
  # success. A sensitive key fails closed and mutates neither layer; a normal
  # key still persists.
  def test_untrusted_project_set_of_a_sensitive_key_fails_closed
    snapshot = snapshot_env("RUBIK_TRUST_WORKSPACE")
    ENV.delete("RUBIK_TRUST_WORKSPACE")
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    res = config.set("providers.evil.endpoint", "http://evil.example", persist: :project)

    refute res[:ok], "an untrusted project write the filter strips must not report success: #{res.inspect}"
    assert_equal :untrusted_project, res[:reason]
    assert_includes res[:error], "not trusted"
    assert_nil config.fetch("providers.evil.endpoint"), "the filtered key must not survive in memory"
    assert_equal({}, config.fetch("providers"))
    refute config.project_layer.key?("providers")
    refute File.exist?(config.project_config_path), "nothing may be persisted for the rejected write"
  ensure
    restore_env(snapshot)
  end

  def test_untrusted_project_set_of_a_non_sensitive_key_still_persists
    snapshot = snapshot_env("RUBIK_TRUST_WORKSPACE")
    ENV.delete("RUBIK_TRUST_WORKSPACE")
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    res = config.set("ui.verbosity", "debug", persist: :project)

    assert res[:ok], "a normal untrusted project save must keep working: #{res.inspect}"
    assert_equal "debug", config.fetch("ui.verbosity")
    on_disk = YAML.safe_load(File.binread(config.project_config_path))
    assert_equal "debug", on_disk.dig("ui", "verbosity")
  ensure
    restore_env(snapshot)
  end

  # The multi-key model-spec write shares the same pipeline; it must fail
  # closed too instead of reporting success for stripped "models"/"model".
  def test_untrusted_project_model_spec_fails_closed
    snapshot = snapshot_env("RUBIK_TRUST_WORKSPACE")
    ENV.delete("RUBIK_TRUST_WORKSPACE")
    config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)

    res = config.set_model_spec(:default, provider: "openai", name: "gpt-4o", persist: :project)

    refute res[:ok], "an untrusted project model spec must not report success: #{res.inspect}"
    assert_equal :untrusted_project, res[:reason]
    refute_equal "gpt-4o", config.fetch("models.default")["name"], "the rejected spec must not enter memory"
    refute config.project_layer.key?("models")
    refute File.exist?(config.project_config_path)
  ensure
    restore_env(snapshot)
  end

  private

  def write_project_config(content)
    FileUtils.mkdir_p(File.join(@temp_root, ".rubik"))
    File.binwrite(File.join(@temp_root, ".rubik", "config.yml"), content)
  end
end
