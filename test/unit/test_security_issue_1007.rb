# frozen_string_literal: true

require_relative "../test_helper"

# Security invariants pinned for the allowlist, credential scrubbing and sandbox mounts (issue #1007).
class TestSecurityIssue1007 < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("rubik_1007")
    @audit = File.join(@tmp, "audit.log")
  end

  def teardown
    remove_temp_dir(@tmp)
  end

  def test_quoted_multi_word_allowlist_entries_match_ast_and_raw_argv
    ['ruby -e "a b"', "ruby -e 'a b'"].each do |entry|
      allowlist = Rubik::Security::Allowlist.new([entry])
      assert_equal [["ruby", "-e", "a b"]], allowlist.command_allowlist

      ast = Rubik::Security::Classifier.classify("ruby -e 'a b'")
      assert allowlist.command_allowlisted?(ast), "#{entry} must allowlist the quoted AST argv"
      assert allowlist.command_allowlisted_raw?(entry), "#{entry} must allowlist its own raw argv"
    end
  end

  def test_quoted_allowlist_keeps_token_prefix_and_fail_closed_semantics
    allowlist = Rubik::Security::Allowlist.new(['ruby -e "a b"'])
    assert allowlist.command_allowlisted_raw?("ruby -e 'a b' extra"),
           "token-prefix semantics are preserved"
    refute allowlist.command_allowlisted_raw?('ruby -e "a c"'),
           "a different quoted argument must not match"
    refute allowlist.command_allowlisted_raw?("ruby -e 'a b' ; rm -rf /"),
           "shell chains remain vetoed"

    malformed = Rubik::Security::Allowlist.new(['ruby -e "unclosed'])
    assert_equal [], malformed.command_allowlist, "invalid quoting fails closed"
  end

  def test_repl_allow_cmd_accepts_quoted_multi_word_prefix
    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    shell = Rubik::REPL::Shell.new(config: cfg, output: out, root_dir: @tmp)
    shell.execute_input(%(!allow-cmd add "ruby -e 'a b'" --force))

    assert_includes cfg.fetch("security.command_allowlist"), "ruby -e 'a b'"
  end

  def test_malformed_allowlist_entry_is_diagnosed_by_entry_and_reason
    entry = 'ruby -e "unclosed'
    captured = []
    stubber = ->(key, subsystem, message) { captured << [key, subsystem, message] }

    Rubik::Log.stub :warn_once, stubber do
      allowlist = Rubik::Security::Allowlist.new([entry])
      allowlist.set_allowed_commands([entry])
    end

    assert_equal 2, captured.length
    assert_equal captured[0][0], captured[1][0], "reloads reuse the same warning key"
    assert_equal :security, captured[0][1]
    assert_includes captured[0][2], "ruby -e", "warning names the offending entry"
    assert_match(/quote/i, captured[0][2], "warning names the parser reason")
  end

  def test_repl_allow_cmd_rejects_malformed_quoting_at_add_time
    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    approval = Rubik::REPL::Commands::CommandPrefixApproval.new(config: cfg, out: out, guard: nil)

    approval.add(['ruby -e "unclosed'], :session)

    refute_includes cfg.fetch("security.command_allowlist", []), 'ruby -e "unclosed'
    assert_match(/quote/i, out.string, "operator gets an actionable rejection")
  end

  # The parsed command keeps raw escape text without its quote context: the
  # benign double-quoted spelling and its single-quoted twin, where the `;`
  # is live on the remote host, arrive with an identical argv. Neither can be
  # verified, so no entry rescues them; the same prefix still matches once
  # the escape is gone.
  def test_backslash_argument_is_never_allowlisted_on_the_ast_path
    benign = 'ssh host "echo \\"a; rm -rf x\\""'
    twin = %(ssh host 'echo \\"a; rm -rf x\\"')
    refute_equal benign, twin

    ["ssh host", "ruby -e"].each do |entry|
      allowlist = Rubik::Security::Allowlist.new([entry])
      [benign, twin, 'ruby -e "puts \\"hi\\""', %(ruby -e 'puts \\"hi\\"')].each do |command|
        refute allowlist.command_allowlisted?(Rubik::Security::Classifier.classify(command)),
               "#{command.inspect} must not be rescued by #{entry.inspect}"
      end
    end

    plain = Rubik::Security::Allowlist.new(["ssh host"])
    assert plain.command_allowlisted?(Rubik::Security::Classifier.classify('ssh host "echo a"')),
           "the same prefix still matches a command without escapes"
  end

  def test_entry_with_backslash_argument_is_diagnosed_as_unusable
    entry = %(ruby -e 'say \\"hi\\"')
    assert_match(/backslash.*forward slashes/, Rubik::Security::Allowlist.malformed_entry_reason(entry))

    out = StringIO.new
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    approval = Rubik::REPL::Commands::CommandPrefixApproval.new(config: cfg, out: out, guard: nil)
    approval.add([entry], :session)

    refute_includes cfg.fetch("security.command_allowlist", []), entry
    assert_match(/backslash/, out.string, "operator gets an actionable rejection")
  end

  def test_backslash_in_the_command_path_is_still_a_usable_entry
    entry = '"C:\\Tools\\rubik.exe" --version'

    assert_equal [["C:\\Tools\\rubik.exe", "--version"]], Rubik::Security::Allowlist.new([entry]).command_allowlist
    assert_nil Rubik::Security::Allowlist.malformed_entry_reason(entry)
  end

  def test_forward_slash_path_argument_is_a_usable_entry
    entry = "node C:/scripts/build.js"

    assert_equal [["node", "C:/scripts/build.js"]], Rubik::Security::Allowlist.new([entry]).command_allowlist
  end

  def test_credential_env_pattern_covers_suffix_variants
    {
      "MYTOKEN" => true, "APIKEY" => true, "GITHUB_TOKEN" => true,
      "OPENAI_APIKEY" => true, "MY_API_KEY" => true, "TOKENIZER_MODEL" => false,
      "MONKEY" => false, "KEYBOARD_LAYOUT" => false, "PATH" => false,
      "MYSECRETVALUE" => false
    }.each do |key, expected|
      assert_equal expected, Rubik::Platform::CREDENTIAL_ENV_PATTERN.match?(key), "pattern for #{key}"
    end
  end

  def test_suffix_credential_vars_are_unset_in_child_process_env
    names = ["MYTOKEN", "APIKEY", "RUBIK_1007_SAFE"]
    snapshot = snapshot_env(*names)
    names.each { |name| ENV[name] = "value-#{name}" }

    env = Rubik::Platform.credential_free_env
    assert_nil env["MYTOKEN"], "suffix credential must be explicitly unset"
    assert_nil env["APIKEY"], "suffix credential must be explicitly unset"
    refute env.key?("RUBIK_1007_SAFE"), "benign vars stay inheritable"

    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    res = driver.run(%(printf '%s|%s' "$MYTOKEN" "$APIKEY"), chdir: @tmp)
    assert res[:ok]
    assert_equal "|", res[:stdout].strip, "child must not inherit suffix credentials"
  ensure
    restore_env(snapshot)
  end

  def test_container_drivers_mount_only_working_tree_writable
    root = Dir.mktmpdir("rubik_1007_root")
    external = Dir.mktmpdir("rubik_1007_external")
    mounts = Rubik::Sandbox::Driver::Base.new(
      allowed_dirs: [root, external], chdir: root, writable_dirs: [root]
    ).send(:allowed_dir_mounts)
    assert_includes mounts, "-v", "container drivers emit -v mount flags"
    assert_includes mounts, "#{root}:#{root}:rw", "working tree must stay writable"
    assert_includes mounts, "#{external}:#{external}:ro", "external root must be read-only"

    ro_mounts = Rubik::Sandbox::Driver::Base.new(
      allowed_dirs: [root, external], chdir: external, writable_dirs: [root]
    ).send(:allowed_dir_mounts)
    assert_includes ro_mounts, "#{external}:#{external}:ro", "chdir alone must not escalate an external ro root to rw"

    [Rubik::Sandbox::Driver::DockerDriver, Rubik::Sandbox::Driver::PodmanDriver].each do |klass|
      driver = klass.new(allowed_dirs: [root, external], chdir: root, writable_dirs: [root])
      assert_includes driver.send(:allowed_dir_mounts), "#{external}:#{external}:ro",
                      "#{klass} must use the shared ro mount policy"
    end
  ensure
    remove_temp_dir(root)
    remove_temp_dir(external)
  end

  def test_nested_working_tree_dir_is_writable_on_all_drivers
    root = Dir.mktmpdir("rubik_1007_nested")
    nested = File.join(root, "sub", "deep")
    FileUtils.mkdir_p(nested)
    external = Dir.mktmpdir("rubik_1007_nested_external")

    [Rubik::Sandbox::Driver::Base, Rubik::Sandbox::Driver::DockerDriver,
     Rubik::Sandbox::Driver::PodmanDriver].each do |klass|
      driver = klass.new(allowed_dirs: [root, nested, external], chdir: root, writable_dirs: [root])
      mounts = driver.send(:allowed_dir_mounts)
      assert_includes mounts, "#{nested}:#{nested}:rw", "#{klass} mounts a nested tree rw"
      assert_includes mounts, "#{external}:#{external}:ro", "#{klass} keeps external roots ro"
    end

    bwrap = Rubik::Sandbox::Driver::BubblewrapDriver.new(allowed_dirs: [nested, external], writable_dirs: [root])
    args = nil
    capture = lambda do |*argv, **_opts|
      args ||= argv
      { ok: true, exit_code: 0, stdout: "", stderr: "", duration: 0 }
    end
    Rubik::Platform.stub :popen_capture, capture do
      bwrap.run("echo hi", chdir: root)
    end
    assert_includes args, "--bind"
    bind_idx = args.each_index.find { |i| args[i] == "--bind" && args[i + 1] == nested }
    refute_nil bind_idx, "bwrap must bind a nested writable dir rw"
    assert_equal nested, args[bind_idx + 2]
    ro_idx = args.each_index.find { |i| args[i] == "--ro-bind" && args[i + 1] == external }
    refute_nil ro_idx, "bwrap must keep external roots ro"
  ensure
    remove_temp_dir(root)
    remove_temp_dir(external)
  end

  def test_writable_mount_decision_is_case_insensitive_on_windows
    base = Rubik::Sandbox::Driver::Base.new
    Rubik::Platform.stub :windows?, true do
      assert base.send(:writable_mount?, "C:/Work/Sub", ["c:/work"])
      assert base.send(:writable_mount?, "C:\\Work\\Sub", ["C:/WORK"])
      refute base.send(:writable_mount?, "C:/Other", ["C:/work"])
    end
  end

  def test_bubblewrap_mounts_allowed_roots_read_only_except_workspace
    root = Dir.mktmpdir("rubik_1007_bwrap_root")
    external = Dir.mktmpdir("rubik_1007_bwrap_external")
    driver = Rubik::Sandbox::Driver::BubblewrapDriver.new(allowed_dirs: [external])
    args = nil
    stubbed = lambda do |*argv, **_opts|
      args ||= argv
      { ok: true, exit_code: 0, stdout: "", stderr: "", duration: 0 }
    end
    Rubik::Platform.stub :popen_capture, stubbed do
      driver.run("echo hi", chdir: root)
    end

    ro_index = args.each_index.select { |i| args[i] == "--ro-bind" }.find { |i| args[i + 1] == external }
    refute_nil ro_index, "external allowed dir must be bound read-only"
    assert_equal external, args[ro_index + 2]
    refute_includes args, "#{external}:#{external}:rw"
  ensure
    remove_temp_dir(root)
    remove_temp_dir(external)
  end

  def test_runner_tracks_explicit_rw_grants_in_writable_dirs
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    runner = Rubik::Sandbox::Runner.new(root_dir: @tmp, config: cfg)
    plain = File.join(@tmp, "plain")
    granted = File.join(@tmp, "granted")
    FileUtils.mkdir_p(plain)
    FileUtils.mkdir_p(granted)

    runner.add_allowed_dir(plain)
    runner.add_allowed_dir(granted, rw: true)
    refute_includes runner.writable_allowed_paths, plain
    assert_includes runner.writable_allowed_paths, granted

    runner.reconfigure!
    refute_includes runner.host_driver.options[:writable_dirs], plain
    assert_includes runner.host_driver.options[:writable_dirs], granted

    runner.remove_allowed_dir(granted)
    refute_includes runner.writable_allowed_paths, granted
  end

  def test_read_only_grant_downgrades_an_earlier_write_grant
    runner = Rubik::Sandbox::Runner.new(root_dir: @tmp)
    granted = File.join(@tmp, "granted")

    runner.add_allowed_dir(granted, rw: true)
    runner.add_allowed_dir(granted)
    assert_includes runner.writable_allowed_paths, granted, "a grant without a flag keeps the current mode"

    runner.add_allowed_dir(granted, rw: false)
    refute_includes runner.writable_allowed_paths, granted
  end

  def test_revoking_a_config_write_grant_rebuilds_the_drivers
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    runner = Rubik::Sandbox::Runner.new(root_dir: @tmp, config: cfg)
    granted = File.join(@tmp, "granted")

    cfg.set("workspace.rw_allowed_dirs", [granted])
    assert_includes runner.host_driver.options[:writable_dirs], granted

    cfg.set("workspace.rw_allowed_dirs", [])
    refute_includes runner.host_driver.options[:writable_dirs], granted
  end

  def test_revoked_dir_stays_revoked_while_config_still_lists_it
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    runner = Rubik::Sandbox::Runner.new(root_dir: @tmp, config: cfg)
    listed = File.join(@tmp, "listed")
    cfg.set("workspace.allowed_external_dirs", [listed])

    runner.add_allowed_dir(listed, rw: true)
    runner.remove_allowed_dir(listed)

    refute_includes runner.allowed_paths, listed
    refute_includes runner.host_driver.options[:allowed_dirs], listed
    refute_includes runner.host_driver.options[:writable_dirs], listed
  end

  def test_temp_dir_boundary_seeds_runner_writable_dir_and_revokes_it
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    runner = Rubik::Sandbox::Runner.new(root_dir: @tmp, config: cfg)
    buffer = Rubik::Buffer::Manager.new(root_dir: @tmp)
    dirs = Rubik::Workspace::TempDirBoundary.paths
    refute_empty dirs

    Rubik::Workspace::TempDirBoundary.attach(config: cfg, buffer: buffer, runner: runner, force: true)
    dirs.each do |dir|
      assert_includes runner.allowed_paths, dir
      assert_includes runner.writable_allowed_paths, dir
      assert_includes runner.host_driver.options[:writable_dirs], dir
    end

    Rubik::Workspace::TempDirBoundary.sync!(enabled: false, config: cfg, buffer: buffer, runner: runner)
    dirs.each { |dir| refute_includes runner.writable_allowed_paths, dir }
  end

  def test_runner_passes_writable_root_and_scratch_dir_to_drivers
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    runner = Rubik::Sandbox::Runner.new(root_dir: @tmp, config: cfg)
    scratch = File.join(@tmp, "scratch")
    FileUtils.mkdir_p(scratch)
    runner.register_scratch_dir(scratch)
    opts = runner.host_driver.options

    assert_equal @tmp, opts[:chdir]
    assert_includes opts[:writable_dirs], @tmp
    assert_includes opts[:allowed_dirs], @tmp
    assert_includes opts[:allowed_dirs], scratch
    assert_includes opts[:writable_dirs], scratch
  end

  def test_external_writes_setting_warns_toward_rw_allowed_dirs
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    cfg.set("sandbox.enabled", true)
    cfg.set("workspace.allow_external_writes", true)
    captured = []
    stubber = ->(key, subsystem, message) { captured << [key, subsystem, message] }

    Rubik::Log.stub :warn_once, stubber do
      Rubik::Sandbox::Runner.new(root_dir: @tmp, config: cfg)
    end

    warning = captured.find { |_key, subsystem, _message| subsystem == :security }
    refute_nil warning
    assert_includes warning[2], "workspace.rw_allowed_dirs"
  end

  def test_isolation_note_states_other_allowed_roots_are_read_only
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    driver = Object.new
    def driver.name = "bwrap"
    runner = Rubik::Sandbox::Runner.new(root_dir: @tmp, config: cfg, driver: driver)

    assert_includes runner.isolation_disclosure, "Other allowed roots are mounted read-only"
  end
end
