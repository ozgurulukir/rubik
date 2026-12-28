# frozen_string_literal: true

require_relative "../test_helper"
require "minitest/mock"

# Issue #672: fail closed on an unavailable requested sandbox, keep the
# upstream gate as the single approval/audit decision point, align the shell
# vocabulary, and stop the spurious docker force-remove on successful runs.
class TestSandboxSecurity672 < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik_sandbox_security_672")
    @home = Dir.mktmpdir("rubik_sandbox_security_672_home")
  end

  def teardown
    FileUtils.remove_entry(@root) if @root && Dir.exist?(@root)
    FileUtils.remove_entry(@home) if @home && Dir.exist?(@home)
  end

  def test_runner_fails_closed_when_requested_sandbox_has_no_driver
    cfg = Rubik::Config.new(root_dir: @root, home_dir: @home)
    cfg.set("sandbox.enabled", true)
    cfg.set("sandbox.driver", "auto")

    Rubik::Sandbox::Driver.stub(:best_available, nil) do
      _out, err = capture_io do
        runner = Rubik::Sandbox::Runner.new(root_dir: @root, config: cfg)
        error = assert_raises(Rubik::Security::BlockedWriteError) { runner.run("echo hi") }
        assert_match(/sandbox requested but unavailable/i, error.message)
        assert_includes runner.isolation_disclosure, "sandbox requested but unavailable"
        assert_includes runner.isolation_level, "unavailable"
      end
      assert_includes err, "sandbox requested but unavailable"
    end
  end

  def test_upstream_gate_is_the_single_decision_point
    audit_file = File.join(@root, "audit.log")
    real_guard = Rubik::Security::Guard.new(audit_log_path: audit_file)
    calls = []
    guard = Object.new
    guard.define_singleton_method(:verify_command_safety!) do |cmd, **kw|
      calls << [cmd, kw]
      real_guard.verify_command_safety!(cmd, **kw)
    end

    ast = Struct.new(:classification, :commands, :parse_warnings).new(:unknown, [], [])
    shell = Object.new
    shell.define_singleton_method(:interactive_input?) { true }
    real_guard.shell = shell
    prompts = 0
    approval = lambda do |_sh, _q, **_kw|
      prompts += 1
      "y"
    end

    result = nil
    Rubik::Security::Classifier.stub(:classify, ast) do
      Rubik::UI::Approvals.stub(:keypress_yes_no, approval) do
        runner = Rubik::Sandbox::Runner.new(root_dir: @root, guard: guard)
        tool = Rubik::Tools::RunCommandTool.new(guard: guard, runner: runner, root_dir: @root)
        result = tool.execute(command: "echo single_gate")
      end
    end

    assert_equal :ok, result.status, "the approved command must actually execute (#1264)"

    # #742 re-classifies a cmd/pwsh-routed command with the resolved shell
    # grammar even after the upstream gate, so Windows (cmd) legitimately sees
    # a second classification call and one audit line per call. Approval stays
    # single: the command was already approved upstream.
    expected_gates = Rubik::Platform.windows? ? 2 : 1
    assert_equal expected_gates, calls.size,
                 "one upstream decision plus the shell-specific re-classification (#742)"
    assert_equal 1, prompts, "the operator must be prompted once for one execution"
    assert_equal expected_gates, File.readlines(audit_file).size,
                 "each gate call records its classification; approval is single"
  end

  def test_direct_driver_callers_still_reverify_command_safety
    guard = Object.new
    def guard.verify_command_safety!(cmd, shell: nil, chdir: nil) # rubocop:disable Lint/UnusedMethodArgument
      raise Rubik::Security::BlockedWriteError, "blocked by injected guard: #{cmd}"
    end
    driver = Rubik::Sandbox::Driver::ProcessDriver.new(guard: guard)

    error = assert_raises(Rubik::Security::BlockedWriteError) do
      driver.run("echo hi", chdir: @root)
    end
    assert_match(/blocked by injected guard/, error.message)
  end

  def test_verified_commands_still_get_the_cmd_exe_specific_guard
    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    resolved = { shell: "cmd", argv: ["cmd", "/c", "start calc"] }

    Rubik::Platform.stub(:windows?, true) do
      assert_raises(Rubik::Security::BlockedWriteError) do
        driver.send(:spawn_args_for, resolved, "start calc", verified: true)
      end
      assert_equal ["echo hi"], driver.send(:spawn_args_for, resolved, "echo hi", verified: true)
    end
  end

  def test_shell_schema_alignment_rejects_powershell_and_accepts_resolver_values
    schema = Rubik::Config::Schema
    assert schema.validate_value!("sandbox.shell", "pwsh")
    assert schema.validate_value!("sandbox.shell", "cmd")
    refute schema.validate_value!("sandbox.shell", "powershell"),
           "the schema must not accept a preference the resolver normalizes away"
  end

  def test_verb_noun_fingerprint_ignores_non_command_arguments
    resolver = Rubik::Sandbox::ShellResolver
    assert_equal "bash", resolver.gate('git commit -m "Fix Foo-Bar"', :linux)
    # A cmdlet that is an actual pipeline command still routes to pwsh.
    assert_equal "pwsh", resolver.gate('git branch -r | Select-String "fix"', :windows)
    assert_equal "pwsh", resolver.gate("Get-Content log.txt | Sort-Object", :windows)
  end

  def test_powershell_preference_spawns_the_binary_actually_found
    found = "C:/Program Files/PowerShell/7/pwsh.exe"
    Rubik::Platform.stub(:which, ->(bin) { bin == "powershell" ? found : nil }) do
      resolved = Rubik::Sandbox::ShellResolver.resolve("Get-Date", platform: :windows, preference: "pwsh")
      assert_equal found, resolved[:argv][0], "spawn must use the discovered binary"
      assert_equal "pwsh", resolved[:shell]
    end
  end

  def test_docker_cleanup_runs_only_when_the_container_may_survive
    driver = Rubik::Sandbox::Driver::DockerDriver.new
    rm_calls = []
    success = { ok: true, exit_code: 0, stdout: "ok", stderr: "", timed_out: false }

    Rubik::Platform.stub(:popen_capture, success) do
      driver.stub(:system, lambda { |*args, **_kw|
        rm_calls << args
        true
      }) do
        res = driver.run("echo hi", chdir: @root)
        assert res[:ok]
      end
    end

    assert_empty rm_calls, "a --rm container that completed normally needs no force-remove"
  end

  # Issue #742: cmd.exe does not treat single quotes as quoting. A POSIX
  # single-quoted span holding a cmd metacharacter is ONE argument to the
  # bash classifier but a chain to cmd.exe.
  def test_cmd_routed_single_quote_metacharacters_are_rejected
    driver = Rubik::Sandbox::Driver::ProcessDriver.new

    Rubik::Platform.stub(:windows?, true) do
      ["&", "|", "<", ">", "^", "%"].each do |meta|
        cmd = "dir 'x #{meta} whoami /priv'"
        error = assert_raises(Rubik::Security::BlockedWriteError, cmd) do
          driver.send(:verify_cmd_specific_safe!, cmd)
        end
        assert_equal :cmd_construct, error.kind
        assert_equal "cmd_single_quote_metachar", error.rule_name
      end

      # Plain cmd quoting without a metacharacter, and double-quoted
      # metacharacters (which cmd.exe honours as grouping), stay allowed.
      assert_nil driver.send(:verify_cmd_specific_safe!, "dir 'some filter'")
      assert_nil driver.send(:verify_cmd_specific_safe!, 'dir "x & y"')
    end
  end

  def test_verified_cmd_commands_are_re_gated_with_cmd_shell
    calls = []
    guard = Object.new
    guard.define_singleton_method(:verify_command_safety!) do |cmd, shell: nil, **_|
      calls << [cmd, shell]
      raise Rubik::Security::BlockedWriteError, "gate reached"
    end
    driver = Rubik::Sandbox::Driver::ProcessDriver.new(guard: guard)
    resolved = { argv: ["cmd", "/c", "dir 'x & whoami /priv'"], shell: "cmd", note: nil }

    Rubik::Sandbox::ShellResolver.stub(:resolve, resolved) do
      Rubik::Platform.stub(:windows?, true) do
        assert_raises(Rubik::Security::BlockedWriteError) do
          driver.run("dir 'x & whoami /priv'", chdir: @root, verified: true)
        end
      end
    end

    assert_equal [["dir 'x & whoami /priv'", "cmd"]], calls,
                 "a verified cmd-routed command must be re-gated with cmd grammar"
  end

  # End-to-end version of the exploit shape: an operator allowlists the cmd
  # builtin `dir`, and the verified spawn path must still reject the command
  # before cmd.exe gets a chance to honour `&`.
  def test_allowlisted_cmd_builtin_with_single_quoted_metachar_is_blocked_before_spawn
    cmd = "dir 'x & whoami /priv'"
    resolved = Rubik::Sandbox::ShellResolver.resolve(cmd, platform: :windows)
    assert_equal "cmd", resolved[:shell], "the dir builtin must route to cmd"

    guard = Rubik::Security::Guard.new(command_allowlist: ["dir"], audit_log_path: nil)
    driver = Rubik::Sandbox::Driver::ProcessDriver.new(guard: guard)

    Rubik::Platform.stub(:windows?, true) do
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        driver.run(cmd, chdir: @root, verified: true)
      end
      assert_equal "cmd_single_quote_metachar", error.rule_name
    end
  end

  # Issue #1264: the Windows cmd/pwsh re-gate passes the dialect string as
  # `shell:`, which shadowed the wired guard shell — an interactively
  # approved unknown command was spuriously denied :approval_unavailable
  # at the re-gate (or, for cmd-only unknowns, never prompted at all).

  def dialect_ast(classification, warnings = [])
    Struct.new(:classification, :commands, :parse_warnings).new(classification, [], warnings)
  end

  def with_dialect_classification(asts_by_shell, &)
    classifier = lambda do |_expr, shell: nil, **_kw|
      asts_by_shell[shell] || asts_by_shell[:default]
    end
    Rubik::Security::Classifier.stub(:classify, classifier, &)
  end

  def interactive_guard_with_prompt_counter
    guard = Rubik::Security::Guard.new(audit_log_path: nil)
    shell = Object.new
    shell.define_singleton_method(:interactive_input?) { true }
    guard.shell = shell
    prompts = 0
    approval = lambda do |_sh, _q, **_kw|
      prompts += 1
      "y"
    end
    [guard, -> { prompts }, approval]
  end

  def popen_success(calls)
    lambda do |*_args, **_kw|
      calls << true
      { ok: true, exit_code: 0, stdout: "ok", stderr: "", timed_out: false, duration: 0.0 }
    end
  end

  def test_operator_approved_unknown_command_runs_through_cmd_regate_without_second_prompt
    guard, prompts, approval = interactive_guard_with_prompt_counter
    resolved = { shell: "cmd", argv: ["cmd", "/c", "echo single_gate"], note: nil }
    popen_calls = []

    result = nil
    with_dialect_classification({ default: dialect_ast(:unknown), "cmd" => dialect_ast(:unknown) }) do
      Rubik::UI::Approvals.stub(:keypress_yes_no, approval) do
        Rubik::Sandbox::ShellResolver.stub(:resolve, resolved) do
          Rubik::Platform.stub(:popen_capture, popen_success(popen_calls)) do
            runner = Rubik::Sandbox::Runner.new(root_dir: @root, guard: guard)
            tool = Rubik::Tools::RunCommandTool.new(guard: guard, runner: runner, root_dir: @root)
            result = tool.execute(command: "echo single_gate")
          end
        end
      end
    end

    assert_equal :ok, result.status, "upstream-approved command must survive the cmd re-gate"
    assert_equal 1, prompts.call, "the operator is prompted once per execution, not once per gate"
    assert_equal 1, popen_calls.size
  end

  def test_operator_approved_unknown_command_runs_through_pwsh_regate_without_second_prompt
    guard, prompts, approval = interactive_guard_with_prompt_counter
    resolved = { shell: "pwsh", argv: ["pwsh", "-c", "echo single_gate"], note: nil }
    popen_calls = []

    result = nil
    with_dialect_classification({ default: dialect_ast(:unknown), "pwsh" => dialect_ast(:unknown) }) do
      Rubik::UI::Approvals.stub(:keypress_yes_no, approval) do
        Rubik::Sandbox::ShellResolver.stub(:resolve, resolved) do
          Rubik::Platform.stub(:popen_capture, popen_success(popen_calls)) do
            runner = Rubik::Sandbox::Runner.new(root_dir: @root, guard: guard)
            tool = Rubik::Tools::RunCommandTool.new(guard: guard, runner: runner, root_dir: @root)
            result = tool.execute(command: "echo single_gate")
          end
        end
      end
    end

    assert_equal :ok, result.status, "upstream-approved command must survive the pwsh re-gate"
    assert_equal 1, prompts.call
    assert_equal 1, popen_calls.size
  end

  def test_verified_command_that_is_dangerous_under_cmd_dialect_is_blocked_before_spawn
    guard, prompts, approval = interactive_guard_with_prompt_counter
    resolved = { shell: "cmd", argv: ["cmd", "/c", "echo single_gate"], note: nil }
    popen_calls = []
    driver = Rubik::Sandbox::Driver::ProcessDriver.new(guard: guard)

    with_dialect_classification({ default: dialect_ast(:unknown), "cmd" => dialect_ast(:dangerous) }) do
      Rubik::UI::Approvals.stub(:keypress_yes_no, approval) do
        assert guard.verify_command_safety!("echo single_gate"), "upstream approval prompts once"
        Rubik::Sandbox::ShellResolver.stub(:resolve, resolved) do
          Rubik::Platform.stub(:popen_capture, popen_success(popen_calls)) do
            error = assert_raises(Rubik::Security::BlockedWriteError) do
              driver.run("echo single_gate", chdir: @root, verified: true)
            end
            assert_equal :dangerous_command, error.kind,
                         "cmd-dialect dangerous verdict must stay fail-closed, not approval_unavailable"
          end
        end
      end
    end

    assert_equal 1, prompts.call
    assert_empty popen_calls
  end

  def test_verified_command_with_cmd_parse_warnings_is_blocked_before_spawn
    guard, prompts, approval = interactive_guard_with_prompt_counter
    resolved = { shell: "cmd", argv: ["cmd", "/c", "echo single_gate"], note: nil }
    popen_calls = []
    driver = Rubik::Sandbox::Driver::ProcessDriver.new(guard: guard)

    with_dialect_classification({ default: dialect_ast(:unknown), "cmd" => dialect_ast(:unknown, ["unbalanced"]) }) do
      Rubik::UI::Approvals.stub(:keypress_yes_no, approval) do
        assert guard.verify_command_safety!("echo single_gate")
        Rubik::Sandbox::ShellResolver.stub(:resolve, resolved) do
          Rubik::Platform.stub(:popen_capture, popen_success(popen_calls)) do
            error = assert_raises(Rubik::Security::BlockedWriteError) do
              driver.run("echo single_gate", chdir: @root, verified: true)
            end
            assert_equal :parse_ambiguous, error.kind,
                         "cmd-dialect parse warnings must stay fail-closed even after upstream approval"
          end
        end
      end
    end

    assert_equal 1, prompts.call
    assert_empty popen_calls
  end

  def test_command_unknown_only_under_cmd_dialect_prompts_at_regate
    guard, prompts, approval = interactive_guard_with_prompt_counter
    resolved = { shell: "cmd", argv: ["cmd", "/c", "echo single_gate"], note: nil }
    popen_calls = []

    result = nil
    with_dialect_classification({ default: dialect_ast(:readonly), "cmd" => dialect_ast(:unknown) }) do
      Rubik::UI::Approvals.stub(:keypress_yes_no, approval) do
        Rubik::Sandbox::ShellResolver.stub(:resolve, resolved) do
          Rubik::Platform.stub(:popen_capture, popen_success(popen_calls)) do
            runner = Rubik::Sandbox::Runner.new(root_dir: @root, guard: guard)
            tool = Rubik::Tools::RunCommandTool.new(guard: guard, runner: runner, root_dir: @root)
            result = tool.execute(command: "echo single_gate")
          end
        end
      end
    end

    assert_equal :ok, result.status, "a cmd-only unknown prompts at the re-gate through the wired shell"
    assert_equal 1, prompts.call
  end

  def test_unapproved_unknown_command_fails_closed_at_pwsh_regate_without_interactive_shell
    guard = Rubik::Security::Guard.new(audit_log_path: nil)
    resolved = { shell: "pwsh", argv: ["pwsh", "-c", "echo single_gate"], note: nil }
    popen_calls = []
    driver = Rubik::Sandbox::Driver::ProcessDriver.new(guard: guard)
    prompts = 0
    approval = lambda do |_sh, _q, **_kw|
      prompts += 1
      "y"
    end

    with_dialect_classification({ default: dialect_ast(:unknown), "pwsh" => dialect_ast(:unknown) }) do
      Rubik::UI::Approvals.stub(:keypress_yes_no, approval) do
        Rubik::Sandbox::ShellResolver.stub(:resolve, resolved) do
          Rubik::Platform.stub(:popen_capture, popen_success(popen_calls)) do
            error = assert_raises(Rubik::Security::BlockedWriteError) do
              driver.run("echo single_gate", chdir: @root, verified: false)
            end
            assert_equal :approval_unavailable, error.kind
          end
        end
      end
    end

    assert_equal 0, prompts, "no interactive shell means nobody is prompted"
    assert_empty popen_calls
  end
end
