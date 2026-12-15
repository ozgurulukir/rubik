# frozen_string_literal: true

require_relative "../test_helper"

# Default OS temp-dir read-write boundary (`workspace.allow_temp_dir`, default true):
# seeds Dir.tmpdir (plus /tmp on macOS when distinct) into Buffer::Manager (rw)
# and Sandbox::Runner while keeping all other security gates active.
class TestTempDirBoundary < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik_tmp_boundary_root")
    @scratch_subdir = Dir.mktmpdir("rubik_tmp_boundary_work")
  end

  def teardown
    remove_temp_dir(@root)
    remove_temp_dir(@scratch_subdir)
  end

  def test_default_is_true_and_schema_enforces_boolean
    assert_equal true, Rubik::Config::Defaults::DEFAULT_CONFIG.dig("workspace", "allow_temp_dir")
    assert Rubik::Config::Schema.validate_value!("workspace.allow_temp_dir", true, strict: true)
    assert Rubik::Config::Schema.validate_value!("workspace.allow_temp_dir", false, strict: true)
    refute Rubik::Config::Schema.validate_value!("workspace.allow_temp_dir", "yes")
    refute Rubik::Config::Schema.validate_value!("workspace.allow_temp_dir", 1)
    assert_raises(ArgumentError) { Rubik::Config::Schema.validate_value!("workspace.allow_temp_dir", "yes", strict: true) }
  end

  def test_allow_temp_dir_is_operator_only_and_stripped_from_untrusted_project_config
    assert Rubik::Config::DeepOps.operator_only_config_key?("workspace.allow_temp_dir"),
           "an agent must not toggle workspace.allow_temp_dir"

    project_cfg = { "workspace" => { "allow_temp_dir" => true, "auto_index_additional" => false } }
    cfg = Rubik::Config.new(root_dir: @root)
    filtered = cfg.send(:filter_untrusted_project_config, project_cfg)
    refute filtered["workspace"].key?("allow_temp_dir"),
           "operator-only workspace.allow_temp_dir must be stripped from untrusted project config"
  end

  def test_env_loader_coerces_rubik_workspace_allow_temp_dir
    snapshot = snapshot_env("RUBIK_WORKSPACE_ALLOW_TEMP_DIR")
    ENV["RUBIK_WORKSPACE_ALLOW_TEMP_DIR"] = "false"
    cfg = Rubik::Config.new(root_dir: @root)
    assert_equal false, cfg.fetch("workspace.allow_temp_dir")
  ensure
    restore_env(snapshot)
  end

  def test_enabled_respects_rubik_test_isolation_and_opt_ins
    cfg = config_with(true)
    refute Rubik::Workspace::TempDirBoundary.enabled?(cfg),
           "must stay off under RUBIK_TEST=1 unless forced"
    assert Rubik::Workspace::TempDirBoundary.enabled?(cfg, force: true)

    snapshot = snapshot_env("RUBIK_TEST", "RUBIK_ALLOW_TEMP_DIR_FORCE")
    ENV["RUBIK_ALLOW_TEMP_DIR_FORCE"] = "1"
    assert Rubik::Workspace::TempDirBoundary.enabled?(cfg)
    refute Rubik::Workspace::TempDirBoundary.enabled?(config_with(false))

    ENV.delete("RUBIK_ALLOW_TEMP_DIR_FORCE")
    ENV.delete("RUBIK_TEST")
    assert Rubik::Workspace::TempDirBoundary.enabled?(cfg)
    refute Rubik::Workspace::TempDirBoundary.enabled?(config_with(false))
  ensure
    restore_env(snapshot)
  end

  def test_invalid_boolean_value_fails_closed
    refute Rubik::Workspace::TempDirBoundary.enabled?(config_with("maybe"), force: true)
    refute Rubik::Workspace::TempDirBoundary.enabled?(config_with(42), force: true)
  end

  def test_paths_refuses_tampered_dangerous_system_root
    guard = Rubik::Security::Guard.new
    home = Rubik::Platform.home_dir
    Rubik::Platform.stub(:tmp_dir, home) do
      dirs = Rubik::Workspace::TempDirBoundary.paths(guard: guard)
      refute dirs.any? { |d| Rubik::Platform.path_equal?(d, home) },
             "tampered TMPDIR pointing to HOME must never be seeded"
    end

    Rubik::Platform.stub(:tmp_dir, "/tmp/bad\0dir") do
      dirs = Rubik::Workspace::TempDirBoundary.paths(guard: guard)
      refute dirs.any? { |d| d.include?("bad") },
             "malformed TMPDIR containing NUL bytes must fail closed"
    end
  end

  def test_attach_seeds_os_temp_dir_read_write_on_both_guardrails_and_derived_subagent
    bm = Rubik::Buffer::Manager.new(root_dir: @root)
    runner = Rubik::Sandbox::Runner.new(root_dir: @root)
    manager = Rubik::Runtime::Manager.new
    guard = Rubik::Security::Guard.new

    seeded = Rubik::Workspace::TempDirBoundary.attach(
      config: config_with(true), buffer: bm, runner: runner,
      guard: guard, context: manager.context, force: true
    )

    expected_tmp = File.expand_path(Rubik::Platform.tmp_dir)
    assert_includes seeded, expected_tmp
    assert_includes bm.allowed_external_dirs, expected_tmp
    assert bm.rw_allowed_dirs.include?(expected_tmp), "OS temp dir must be granted read-write"
    assert_includes runner.allowed_paths, expected_tmp
    assert runner.verify_chdir_safety!(@scratch_subdir)

    # Edit tools can write and read files inside OS temp dir without a manual grant.
    target = File.join(@scratch_subdir, "agent_note.txt")
    write_tool = Rubik::Tools::WriteFileTool.new(bm)
    result = write_tool.execute("path" => target, "content" => "hello temp\n")
    assert_includes result.to_s, "Successfully"
    assert_equal "hello temp\n", bm.read(target)
    bm.apply!
    assert_equal "hello temp\n", File.read(target)

    # Derived subagent buffer manager inherits the read-write grant.
    child_bm = bm.derive
    assert_includes child_bm.allowed_external_dirs, expected_tmp
    assert child_bm.rw_allowed_dirs.include?(expected_tmp)
  end

  def test_other_security_measures_remain_active_inside_os_temp_dir
    bm = Rubik::Buffer::Manager.new(root_dir: @root)
    runner = Rubik::Sandbox::Runner.new(root_dir: @root)
    guard = Rubik::Security::Guard.new

    Rubik::Workspace::TempDirBoundary.attach(
      config: config_with(true), buffer: bm, runner: runner,
      guard: guard, context: nil, force: true
    )

    [".env", ".git/config", "id_rsa", "secrets.yml", ".rubik/config.yml"].each do |rel|
      critical = File.join(@scratch_subdir, rel)
      assert_raises(Rubik::Buffer::InvalidPathError, "critical path #{rel} inside temp dir must remain blocked") do
        bm.sanitize_path(critical, for_write: true)
      end
    end

    # Symlink inside temp dir pointing outside the temp dir must stay blocked.
    return if Rubik::Platform.windows?

    escape_link = File.join(@scratch_subdir, "escape_etc")
    File.symlink("/etc", escape_link)
    assert_raises(Rubik::Buffer::InvalidPathError, "symlink escaping temp dir must remain blocked") do
      bm.sanitize_path(File.join(escape_link, "hosts"), for_write: true)
    end
  end

  def test_context_dispose_revokes_grants_without_deleting_os_temp_dir
    bm = Rubik::Buffer::Manager.new(root_dir: @root)
    runner = Rubik::Sandbox::Runner.new(root_dir: @root)
    manager = Rubik::Runtime::Manager.new
    expected_tmp = File.expand_path(Rubik::Platform.tmp_dir)

    Rubik::Workspace::TempDirBoundary.attach(
      config: config_with(true), buffer: bm, runner: runner,
      guard: Rubik::Security::Guard.new, context: manager.context, force: true
    )
    assert_includes bm.allowed_external_dirs, expected_tmp
    assert_includes runner.allowed_paths, expected_tmp

    manager.context.dispose

    refute_includes bm.allowed_external_dirs, expected_tmp
    refute bm.rw_allowed_dirs.include?(expected_tmp)
    refute_includes runner.allowed_paths, expected_tmp
    assert File.directory?(expected_tmp), "disposing the session must NEVER delete the OS temp directory"
  end

  def test_live_config_toggle_grants_and_revokes_without_restart
    cfg = Rubik::Config.new(root_dir: @root)
    cfg.set("workspace.allow_temp_dir", false, persist: false)
    out = StringIO.new
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @root)
    expected_tmp = File.expand_path(Rubik::Platform.tmp_dir)

    refute_includes shell.buffer_manager.allowed_external_dirs, expected_tmp
    cfg.set("workspace.allow_temp_dir", true, persist: false)
    assert_includes shell.buffer_manager.allowed_external_dirs, expected_tmp
    assert shell.buffer_manager.rw_allowed_dirs.include?(expected_tmp)
    assert_includes shell.sandbox_runner.allowed_paths, expected_tmp

    # Live toggle to false revokes it immediately.
    cfg.set("workspace.allow_temp_dir", false, persist: false)
    refute_includes shell.buffer_manager.allowed_external_dirs, expected_tmp
    refute shell.buffer_manager.rw_allowed_dirs.include?(expected_tmp)
    refute_includes shell.sandbox_runner.allowed_paths, expected_tmp
  ensure
    shell.runtime_manager&.context&.dispose if shell
  end

  def test_live_disable_preserves_explicit_allowed_external_dir_entry
    expected_tmp = File.expand_path(Rubik::Platform.tmp_dir)
    cfg = Rubik::Config.new(root_dir: @root)
    cfg.set("workspace.allowed_external_dirs", [expected_tmp], persist: false)
    bm = Rubik::Buffer::Manager.new(root_dir: @root, allowed_external_dirs: [expected_tmp], config: cfg)
    runner = Rubik::Sandbox::Runner.new(root_dir: @root, allowed_external_dirs: [expected_tmp], config: cfg)

    Rubik::Workspace::TempDirBoundary.sync!(enabled: false, config: cfg, buffer: bm, runner: runner)

    assert_includes bm.allowed_external_dirs, expected_tmp,
                    "disabling allow_temp_dir must not revoke an explicitly configured allowed_external_dirs entry"
    assert_includes runner.allowed_paths, expected_tmp
  end

  def test_composition_wires_temp_dir_boundary_when_enabled
    snapshot = snapshot_env("RUBIK_ALLOW_TEMP_DIR_FORCE")
    ENV["RUBIK_ALLOW_TEMP_DIR_FORCE"] = "1"
    cfg = Rubik::Config.new(root_dir: @root)
    parts = Rubik::REPL::Composition.build(config: cfg, root_dir: @root)
    expected_tmp = File.expand_path(Rubik::Platform.tmp_dir)

    assert_includes parts.buffer_manager.allowed_external_dirs, expected_tmp
    assert parts.buffer_manager.rw_allowed_dirs.include?(expected_tmp)
    assert_includes parts.sandbox_runner.allowed_paths, expected_tmp

    parts.runtime_manager.context.dispose
    refute_includes parts.buffer_manager.allowed_external_dirs, expected_tmp
    assert File.directory?(expected_tmp)
  ensure
    restore_env(snapshot)
  end

  private

  def config_with(value)
    { "workspace" => { "allow_temp_dir" => value } }
  end
end
