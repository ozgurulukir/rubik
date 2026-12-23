# frozen_string_literal: true

require_relative "../test_helper"

# Session scratch root (issue #805): ONE operator-granted directory that both
# path guardrails derive from. Covers the resolver semantics (nil / "" /
# explicit path), the 0700 creation, the dual registration (Buffer::Manager
# rw grant + Sandbox::Runner allowed_paths), the run isolation note, and the
# Ω inverse (context dispose removes the grants and deletes the directory).
class TestSessionScratchRoot < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik_scratch_test_root")
    @scratch = File.join(@root, "scratch")
  end

  def teardown
    remove_temp_dir(@root)
    FileUtils.rm_rf(@scratch)
  end

  def test_empty_string_disables_scratch_and_creates_nothing
    cfg = config_with("")

    assert_nil Rubik::Workspace::ScratchRoot.prepare(config: cfg, root_dir: @root)
    refute File.exist?(@scratch), "disabled scratch must not be created"
  end

  def test_explicit_path_is_created_mode_0700_and_returned
    cfg = config_with(@scratch)

    assert_equal @scratch, Rubik::Workspace::ScratchRoot.prepare(config: cfg, root_dir: @root)
    assert File.directory?(@scratch)
    # POSIX mode enforcement is unavailable on Windows (FileUtils.mkdir_p's
    # mode: is ignored there, so the stat reads 0755) — the 0700 contract is
    # a POSIX-only assertion, like the trust-store atomicity suite's skip.
    return if Rubik::Platform.windows?

    assert_equal 0o700, File.stat(@scratch).mode & 0o777,
                 "scratch dir must be private to the owner"
  end

  def test_nil_default_derives_unique_dir_when_not_under_rubik_test
    snapshot = snapshot_env("RUBIK_TEST")
    ENV.delete("RUBIK_TEST")
    first = nil
    second = nil
    begin
      first = Rubik::Workspace::ScratchRoot.prepare(config: config_with(nil), root_dir: @root)
      second = Rubik::Workspace::ScratchRoot.prepare(config: config_with(nil), root_dir: @root)
    ensure
      restore_env(snapshot)
    end

    assert File.directory?(first), "derived scratch dir must be created"
    assert File.directory?(second)
    refute_equal first, second, "each session must get its own scratch dir"
    # POSIX-only assertion (Windows ignores mkdir_p mode:, see above).
    assert_equal 0o700, File.stat(first).mode & 0o777 unless Rubik::Platform.windows?
    assert File.basename(first).start_with?("rubik-scratch-")
  ensure
    FileUtils.rm_rf(first)
    FileUtils.rm_rf(second)
  end

  def test_nil_default_is_disabled_under_rubik_test
    cfg = config_with(nil)

    assert_nil Rubik::Workspace::ScratchRoot.prepare(config: cfg, root_dir: @root),
               "derived scratch must stay off under RUBIK_TEST=1 (explicit values still apply)"
  end

  def test_prepare_rejects_non_string_values_fail_closed
    cfg = config_with(42)

    assert_nil Rubik::Workspace::ScratchRoot.prepare(config: cfg, root_dir: @root)
    refute File.exist?(@scratch)
  end

  def test_prepare_rejects_dangerous_home_root_and_ancestor_dirs
    assert_nil Rubik::Workspace::ScratchRoot.prepare(config: config_with("/"), root_dir: @root)
    assert_nil Rubik::Workspace::ScratchRoot.prepare(config: config_with(Rubik::Platform.home_dir), root_dir: @root)
    assert_nil Rubik::Workspace::ScratchRoot.prepare(config: config_with(@root), root_dir: @root)
    assert_nil Rubik::Workspace::ScratchRoot.prepare(config: config_with(File.dirname(@root)), root_dir: @root)
  end

  def test_context_dispose_does_not_delete_preexisting_scratch_dir
    FileUtils.mkdir_p(@scratch, mode: 0o700)
    sentinel = File.join(@scratch, "keep.txt")
    File.write(sentinel, "preserve me")
    scratch = Rubik::Workspace::ScratchRoot.prepare(config: config_with(@scratch), root_dir: @root)
    bm = Rubik::Buffer::Manager.new(root_dir: @root)
    runner = Rubik::Sandbox::Runner.new(root_dir: @root)
    manager = Rubik::Runtime::Manager.new
    Rubik::Workspace::ScratchRoot.attach(path: scratch, buffer: bm, runner: runner, context: manager.context)

    manager.context.dispose

    assert File.directory?(@scratch), "pre-existing scratch dir must not be deleted on dispose"
    assert File.exist?(sentinel), "pre-existing files must be preserved"
    refute_includes bm.allowed_external_dirs, scratch
    refute_includes runner.allowed_paths, scratch
  end

  def test_relative_explicit_path_resolves_against_root
    cfg = config_with("rel_scratch")

    path = Rubik::Workspace::ScratchRoot.prepare(config: cfg, root_dir: @root)
    assert_equal File.expand_path("rel_scratch", @root), path
    assert File.directory?(path)
  ensure
    FileUtils.rm_rf(File.join(@root, "rel_scratch"))
  end

  # ── attach: dual registration + Ω inverse ──────────────────────────────

  def test_attach_registers_dir_on_both_guardrails
    scratch = Rubik::Workspace::ScratchRoot.prepare(config: config_with(@scratch), root_dir: @root)
    bm = Rubik::Buffer::Manager.new(root_dir: @root)
    runner = Rubik::Sandbox::Runner.new(root_dir: @root)
    manager = Rubik::Runtime::Manager.new

    Rubik::Workspace::ScratchRoot.attach(path: scratch, buffer: bm, runner: runner, context: manager.context)

    assert_includes bm.allowed_external_dirs, scratch
    assert bm.rw_allowed_dirs.include?(scratch), "scratch must be granted read-write on the buffer manager"
    assert_includes runner.allowed_paths, scratch
    assert_equal scratch, runner.scratch_dir
  end

  def test_attached_scratch_accepts_buffer_write_but_ungranted_paths_stay_blocked
    scratch = Rubik::Workspace::ScratchRoot.prepare(config: config_with(@scratch), root_dir: @root)
    bm = Rubik::Buffer::Manager.new(root_dir: @root)
    runner = Rubik::Sandbox::Runner.new(root_dir: @root)
    manager = Rubik::Runtime::Manager.new
    Rubik::Workspace::ScratchRoot.attach(path: scratch, buffer: bm, runner: runner, context: manager.context)

    sanitized = bm.sanitize_path(File.join(scratch, "note.txt"), for_write: true)
    assert_equal File.join(scratch, "note.txt"), File.expand_path(sanitized, @root),
                 "the scratch grant must make write_file accept scratch paths (issue #805)"
    assert_raises Rubik::Buffer::InvalidPathError do
      bm.sanitize_path("/definitely_outside_rubik.txt", for_write: true)
    end
  end

  def test_isolation_note_names_the_sanctioned_scratch_area
    scratch = Rubik::Workspace::ScratchRoot.prepare(config: config_with(@scratch), root_dir: @root)
    runner = Rubik::Sandbox::Runner.new(root_dir: @root)
    manager = Rubik::Runtime::Manager.new
    Rubik::Workspace::ScratchRoot.attach(path: scratch, buffer: nil, runner: runner, context: manager.context)

    assert_includes runner.isolation_disclosure, "Sanctioned scratch area"
    assert_includes runner.isolation_disclosure, scratch
  end

  def test_isolation_note_stays_silent_without_a_registered_scratch_dir
    runner = Rubik::Sandbox::Runner.new(root_dir: @root)

    refute_includes runner.isolation_disclosure, "Sanctioned scratch area"
  end

  def test_context_dispose_runs_the_inverse_removing_grants_and_directory
    scratch = Rubik::Workspace::ScratchRoot.prepare(config: config_with(@scratch), root_dir: @root)
    bm = Rubik::Buffer::Manager.new(root_dir: @root)
    runner = Rubik::Sandbox::Runner.new(root_dir: @root)
    manager = Rubik::Runtime::Manager.new
    Rubik::Workspace::ScratchRoot.attach(path: scratch, buffer: bm, runner: runner, context: manager.context)

    manager.context.dispose

    refute File.exist?(scratch), "the Ω inverse must delete the scratch dir (no per-session leaks)"
    refute_includes bm.allowed_external_dirs, scratch
    refute_includes runner.allowed_paths, scratch
    assert_nil runner.scratch_dir
  end

  def test_attach_without_context_skips_registration_but_reports_path
    scratch = Rubik::Workspace::ScratchRoot.prepare(config: config_with(@scratch), root_dir: @root)
    bm = Rubik::Buffer::Manager.new(root_dir: @root)

    assert_equal scratch, Rubik::Workspace::ScratchRoot.attach(path: scratch, buffer: bm, runner: nil, context: nil)
    assert_includes bm.allowed_external_dirs, scratch
  end

  def test_attach_noops_for_disabled_scratch
    bm = Rubik::Buffer::Manager.new(root_dir: @root)
    runner = Rubik::Sandbox::Runner.new(root_dir: @root)

    assert_nil Rubik::Workspace::ScratchRoot.attach(path: nil, buffer: bm, runner: runner, context: nil)
    assert_empty bm.allowed_external_dirs
    assert_empty(runner.allowed_paths - [@root])
  end

  # ── composition root seam ──────────────────────────────────────────────

  def test_composition_boot_grants_scratch_and_shutdown_disposes_it
    cfg = Rubik::Config.new(root_dir: @root)
    cfg.set("workspace.scratch_dir", @scratch, persist: false)

    parts = Rubik::REPL::Composition.build(config: cfg, root_dir: @root)
    scratch = parts.scratch_root

    assert_equal @scratch, scratch
    assert_includes parts.buffer_manager.allowed_external_dirs, scratch
    assert_includes parts.sandbox_runner.allowed_paths, scratch
    assert_includes parts.sandbox_runner.isolation_disclosure, scratch

    parts.runtime_manager.context.dispose

    refute File.exist?(scratch), "session shutdown must remove the scratch dir (Ω inverse)"
    refute_includes parts.sandbox_runner.allowed_paths, scratch
  end

  # ── config surface: schema + operator-only veto ────────────────────────

  def test_schema_accepts_nil_and_string_but_rejects_hash_and_array
    assert Rubik::Config::Schema.validate_value!("workspace.scratch_dir", nil)
    assert Rubik::Config::Schema.validate_value!("workspace.scratch_dir", "/tmp/scratch")
    refute Rubik::Config::Schema.validate_value!("workspace.scratch_dir", { "path" => "/tmp" })
    refute Rubik::Config::Schema.validate_value!("workspace.scratch_dir", ["/tmp"])
  end

  def test_scratch_dir_is_operator_only
    assert Rubik::Config::DeepOps.operator_only_config_key?("workspace.scratch_dir"),
           "an agent must not widen its own sandbox via workspace.scratch_dir"
    assert Rubik::Config::DeepOps.operator_only_config_ancestor?("workspace"),
           "bare workspace root must stay refused for agents"
  end

  def test_untrusted_project_config_strips_scratch_dir
    project_cfg = { "workspace" => { "scratch_dir" => "/attacker/controlled" } }
    cfg = Rubik::Config.new(root_dir: @root)
    filtered = cfg.send(:filter_untrusted_project_config, project_cfg)

    assert_nil filtered.dig("workspace", "scratch_dir"),
               "operator-only scratch_dir must be stripped from untrusted project config"
  end

  private

  def config_with(value)
    { "workspace" => { "scratch_dir" => value } }
  end
end
