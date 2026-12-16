# frozen_string_literal: true

require_relative "../test_helper"

# Issue #1007: three residual security gaps — quoted allowlist entries,
# suffix credential names in child environments, and writable sandbox
# mount policy. Table-driven where the matrix is the point.
class TestSecurityIssue1007 < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("rubik_1007")
    @audit = File.join(@tmp, "audit.log")
  end

  def teardown
    remove_temp_dir(@tmp)
  end

  # 1. Quoted multi-word argv: entry grammar must mirror AST/raw argv grammar.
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
           "token-prefix semantics are preserved: a longer invocation still matches"
    refute allowlist.command_allowlisted_raw?("ruby -e \"a c\""),
           "a different quoted argument must not match"
    refute allowlist.command_allowlisted_raw?("ruby -e 'a b' ; rm -rf /"),
           "catastrophic shell chains remain vetoed"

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

  # 2. Credential scrub: suffix variants MYTOKEN/APIKEY, table-driven.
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
    originals = names.to_h { |name| [name, ENV.fetch(name, nil)] }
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
    originals&.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end

  # 3. Mount policy: working tree rw, other allowed roots ro.
  def test_container_drivers_mount_only_working_tree_writable
    root = Dir.mktmpdir("rubik_1007_root")
    external = Dir.mktmpdir("rubik_1007_external")
    mounts = Rubik::Sandbox::Driver::Base.new(
      allowed_dirs: [root, external], chdir: root, writable_dirs: []
    ).send(:allowed_dir_mounts)
    assert_includes mounts, "-v", "container drivers emit -v mount flags"
    assert_includes mounts, "#{root}:#{root}:rw", "working tree must stay writable"
    assert_includes mounts, "#{external}:#{external}:ro", "external root must be read-only"

    [Rubik::Sandbox::Driver::DockerDriver, Rubik::Sandbox::Driver::PodmanDriver].each do |klass|
      driver = klass.new(allowed_dirs: [root, external], chdir: root, writable_dirs: [])
      assert_includes driver.send(:allowed_dir_mounts), "#{external}:#{external}:ro",
                      "#{klass} must use the shared ro mount policy"
    end
  ensure
    remove_temp_dir(root)
    remove_temp_dir(external)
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

  def test_runner_passes_writable_root_and_scratch_dir_to_drivers
    cfg = Rubik::Config.new(root_dir: @tmp, home_dir: File.join(@tmp, "home"))
    runner = Rubik::Sandbox::Runner.new(root_dir: @tmp, config: cfg)
    opts = runner.host_driver.options

    assert_equal @tmp, opts[:chdir]
    assert_includes opts[:writable_dirs], @tmp
    assert_includes opts[:allowed_dirs], @tmp
  end
end
