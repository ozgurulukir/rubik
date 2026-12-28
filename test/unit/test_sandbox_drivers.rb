# frozen_string_literal: true

require_relative "../test_helper"

class TestSandboxDrivers < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir
  end

  def teardown
    remove_temp_dir(@temp_dir)
  end

  def test_process_driver_execution
    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    assert driver.available?
    assert_equal "process", driver.name

    res = driver.run("echo 'hello from sandbox'", chdir: @temp_dir)
    assert res[:ok]
    assert_equal 0, res[:exit_code]
    assert_includes res[:stdout], "hello from sandbox"
    assert_equal "process", res[:driver]
  end

  def test_process_driver_gates_posix_spawn_even_when_called_directly
    skip "POSIX argv spawn path" if Gem.win_platform?

    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    assert_raises(Rubik::Security::BlockedWriteError) do
      driver.run("rm -rf /", chdir: @temp_dir)
    end
  end

  def test_process_driver_non_verified_chdir_symlink_to_git_is_blocked
    skip "symlinks unavailable on this platform" if Gem.win_platform?

    Dir.mktmpdir("rubik_process_chdir_symlink") do |workspace|
      FileUtils.mkdir_p(File.join(workspace, ".git"))
      File.binwrite(File.join(workspace, ".git", "config"), "[core]\n")
      sub = File.join(workspace, "sub")
      FileUtils.mkdir_p(sub)
      File.symlink("../.git/config", File.join(sub, "evil"))

      guard = Rubik::Security::Guard.new(audit_log_path: nil, root_dir: workspace)
      driver = Rubik::Sandbox::Driver::ProcessDriver.new(guard: guard)
      err = assert_raises(Rubik::Security::BlockedWriteError) do
        driver.run("echo hacked > evil", chdir: sub, verified: false)
      end

      assert_equal :critical_path_write, err.kind
      assert_includes err.message, "symlink-resolved"
    end
  end

  def test_process_driver_timeout
    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    res = driver.run("sleep 2", timeout: 0.1, chdir: @temp_dir)
    refute res[:ok]
    assert_equal 124, res[:exit_code]
    assert_equal true, res[:timed_out], "the explicit flag rides the driver result (#597-3)"
    assert_includes res[:stderr], "timed out"
  end

  # Issue #597-3 follow-up: a child that exits 124 on its own (e.g. it ran
  # under timeout(1)) must keep timed_out=false — the flag is plumbed, never
  # re-derived from the exit code. The guard is injected permissively: on
  # Windows every spawn routes through the cmd branch, whose fail-closed
  # classifier cannot classify this shell-only construct (it would block the
  # spawn before run) — the assertion under test is the flag plumb, not
  # command classification.
  def test_process_driver_flag_false_for_legitimate_timeout_exit
    pass_through_guard = Object.new
    def pass_through_guard.verify_command_safety!(_cmd, shell: nil, **_opts) = true # rubocop:disable Lint/UnusedMethodArgument -- permissive test double
    driver = Rubik::Sandbox::Driver::ProcessDriver.new(guard: pass_through_guard)
    res = driver.run("exit 124", chdir: @temp_dir)
    refute res[:ok]
    assert_equal 124, res[:exit_code]
    refute res[:timed_out]
  end

  def test_process_driver_strips_credential_environment
    markers = {
      "RUBIK_ENVTEST_KEY" => "secret-key-value",
      "RUBIK_ENVTEST_TOKEN" => "secret-token-value",
      "RUBIK_ENVTEST_SECRET" => "secret-secret-value",
      "RUBIK_ENVTEST_PASSWORD" => "secret-password-value",
      "RUBIK_ENVTEST_ACCESS_KEY_ID" => "secret-aki-value",
      "RUBIK_ENVTEST_SAFE" => "keep-me"
    }
    originals = markers.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    markers.each { |key, value| ENV[key] = value }

    env = capture_process_args("echo ok").first

    assert_kind_of Hash, env
    ["RUBIK_ENVTEST_KEY", "RUBIK_ENVTEST_TOKEN", "RUBIK_ENVTEST_SECRET", "RUBIK_ENVTEST_PASSWORD",
     "RUBIK_ENVTEST_ACCESS_KEY_ID"].each do |key|
      assert env.key?(key), "expected #{key} to be explicitly unset in the child env"
      assert_nil env[key], "expected #{key} to be unset in the child env"
    end
    refute env.key?("RUBIK_ENVTEST_SAFE"), "benign variables must remain inheritable"
  ensure
    originals&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def test_process_driver_child_cannot_read_parent_credential
    key = "RUBIK_ENVTEST_LEAK_TOKEN"
    original = ENV.fetch(key, nil)
    ENV[key] = "leaked-secret-value"

    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    res = driver.run("printf '%s' \"$#{key}\"", chdir: @temp_dir)
    assert res[:ok]
    refute_includes res[:stdout], "leaked-secret-value", "child must not inherit credential env vars"
  ensure
    original.nil? ? ENV.delete(key) : ENV[key] = original
  end

  def test_process_driver_preserves_benign_environment
    key = "RUBIK_ENVTEST_BENIGN"
    original = ENV.fetch(key, nil)
    ENV[key] = "benign-value"

    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    res = driver.run("printf '%s' \"$#{key}\"", chdir: @temp_dir)
    assert res[:ok]
    assert_includes res[:stdout], "benign-value", "benign env vars must remain inheritable"
  ensure
    original.nil? ? ENV.delete(key) : ENV[key] = original
  end

  def test_docker_driver_argument_construction
    driver = Rubik::Sandbox::Driver::DockerDriver.new(image: "custom-sandbox:v1")
    assert_equal "docker", driver.name

    # Mock Open3.popen3 to inspect arguments without actually running docker daemon
    captured_args = nil
    Open3.stub :popen3, lambda { |*args, &block|
      captured_args = args
      mock_thr = Struct.new(:value).new(Struct.new(:exitstatus).new(0))
      mock_io = StringIO.new("docker ok")
      mock_err = StringIO.new("")
      block.call(StringIO.new, mock_io, mock_err, mock_thr)
    } do
      res = driver.run("ls -la", chdir: @temp_dir, allow_network: false, memory_limit_mb: 256, cpus: "0.5")
      assert res[:ok]
      assert_equal "docker", res[:driver]
    end

    assert_includes captured_args, "docker"
    assert_includes captured_args, "run"
    assert_includes captured_args, "--rm"
    assert_includes captured_args, "--network"
    assert_includes captured_args, "none"
    assert_includes captured_args, "--memory"
    assert_includes captured_args, "256m"
    assert_includes captured_args, "--cpus"
    assert_includes captured_args, "0.5"
    assert_includes captured_args, "custom-sandbox:v1"
  end

  def test_podman_driver_argument_construction
    driver = Rubik::Sandbox::Driver::PodmanDriver.new(image: "podman-sandbox:v1")
    assert_equal "podman", driver.name

    captured_args = nil
    Open3.stub :popen3, lambda { |*args, &block|
      captured_args = args
      mock_thr = Struct.new(:value).new(Struct.new(:exitstatus).new(0))
      mock_io = StringIO.new("podman ok")
      mock_err = StringIO.new("")
      block.call(StringIO.new, mock_io, mock_err, mock_thr)
    } do
      res = driver.run("cargo test", chdir: @temp_dir, allow_network: true)
      assert res[:ok]
      assert_equal "podman", res[:driver]
    end

    assert_includes captured_args, "podman"
    assert_includes captured_args, "podman-sandbox:v1"
    refute_includes captured_args, "--network"
  end

  # Output-hygiene parity: every container driver must redact credential-
  # shaped output and recompute `output` from the redacted parts, the same
  # way ProcessDriver always has. A command that prints a credential inside
  # a sandbox must not reach model-visible output unmasked.
  def test_container_drivers_redact_credential_output
    secret = "sk-1234567890abcdef12345678"
    fake_res = {
      ok: true, exit_code: 0, timed_out: false,
      stdout: "key=#{secret}\n",
      stderr: "using #{secret}\n",
      output: "key=#{secret}\nusing #{secret}\n",
      duration: 0.01
    }

    [
      Rubik::Sandbox::Driver::DockerDriver,
      Rubik::Sandbox::Driver::PodmanDriver,
      Rubik::Sandbox::Driver::BubblewrapDriver
    ].each do |klass|
      driver = klass.new
      driver.stub :system, true do
        Rubik::Platform.stub :popen_capture, fake_res do
          res = driver.run("echo ok", chdir: @temp_dir)
          refute_includes res[:stdout], secret, "#{klass} leaked stdout credential"
          refute_includes res[:stderr], secret, "#{klass} leaked stderr credential"
          refute_includes res[:output], secret, "#{klass} leaked the combined output credential"
        end
      end
    end
  end

  def test_podman_driver_timeout_cleans_up_container
    driver = Rubik::Sandbox::Driver::PodmanDriver.new
    captured_rm = nil
    timed_out_res = {
      ok: false, exit_code: 124, timed_out: true,
      stdout: "", stderr: "timed out", output: "timed out", duration: 1.0
    }

    Rubik::Platform.stub :popen_capture, timed_out_res do
      driver.stub :system, lambda { |*args|
        captured_rm = args
        true
      } do
        res = driver.run("sleep 30", timeout: 0.1, chdir: @temp_dir)
        assert res[:timed_out]
      end
    end

    assert_equal "podman", captured_rm[0]
    assert_equal "rm", captured_rm[1]
    assert_equal "-f", captured_rm[2]
    refute_nil captured_rm[3], "the force-remove targets the named container"
  end

  def test_podman_driver_names_its_container
    driver = Rubik::Sandbox::Driver::PodmanDriver.new(image: "podman-sandbox:v1")
    captured_args = nil
    Open3.stub :popen3, lambda { |*args, &block|
      captured_args = args
      mock_thr = Struct.new(:value).new(Struct.new(:exitstatus).new(0))
      block.call(StringIO.new, StringIO.new("podman ok"), StringIO.new(""), mock_thr)
    } do
      driver.stub :system, true do
        driver.run("echo hi", chdir: @temp_dir)
      end
    end
    assert_includes captured_args, "--name"
  end

  def test_bwrap_driver_registration
    bwrap_driver = Rubik::Sandbox::Driver.resolve("bwrap")
    assert_instance_of Rubik::Sandbox::Driver::BubblewrapDriver, bwrap_driver
    assert_equal "bwrap", bwrap_driver.name

    bubblewrap_alias = Rubik::Sandbox::Driver.resolve("bubblewrap")
    assert_instance_of Rubik::Sandbox::Driver::BubblewrapDriver, bubblewrap_alias
  end

  def test_driver_resolver_and_best_available_fallback
    # Process is no longer a sandbox driver; resolves to nil
    assert_nil Rubik::Sandbox::Driver.resolve("process")
    assert_nil Rubik::Sandbox::Driver.resolve("none")
    assert_nil Rubik::Sandbox::Driver.resolve(nil)

    docker_driver = Rubik::Sandbox::Driver.resolve("docker")
    assert_instance_of Rubik::Sandbox::Driver::DockerDriver, docker_driver

    # Auto fallback
    best = Rubik::Sandbox::Driver.best_available("auto")
    assert best.nil? || best.is_a?(Rubik::Sandbox::Driver::Base)
  end

  def test_dynamic_driver_registration_and_unregistration
    mock_firejail_class = Class.new(Rubik::Sandbox::Driver::Base) do
      def name
        "firejail"
      end

      def available?
        true
      end
    end

    Rubik::Sandbox::Driver.register("firejail", mock_firejail_class)
    assert Rubik::Sandbox::Driver.registered_drivers.key?("firejail")
    resolved = Rubik::Sandbox::Driver.resolve("firejail")
    assert_equal "firejail", resolved.name

    Rubik::Sandbox::Driver.unregister("firejail")
    refute Rubik::Sandbox::Driver.registered_drivers.key?("firejail")
    assert_nil Rubik::Sandbox::Driver.resolve("firejail")
  end

  def test_dynamic_driver_revertible_inverse_with_context
    mock_driver_class = Class.new(Rubik::Sandbox::Driver::Base) do
      def name
        "ephemeral"
      end

      def available?
        true
      end
    end

    ctx = Rubik::Runtime::Context.new
    Rubik::Sandbox::Driver.register("ephemeral", mock_driver_class, ctx: ctx)
    assert Rubik::Sandbox::Driver.registered_drivers.key?("ephemeral")

    ctx.dispose
    refute Rubik::Sandbox::Driver.registered_drivers.key?("ephemeral")
    assert_nil Rubik::Sandbox::Driver.resolve("ephemeral")
  end

  def test_ctx_registration_over_builtin_restores_builtin_on_dispose
    mock_driver_class = Class.new(Rubik::Sandbox::Driver::Base) do
      def name
        "docker"
      end

      def available?
        true
      end
    end

    ctx = Rubik::Runtime::Context.new
    Rubik::Sandbox::Driver.register("docker", mock_driver_class, ctx: ctx)
    assert_equal mock_driver_class, Rubik::Sandbox::Driver.registered_drivers["docker"]

    ctx.dispose

    assert_equal Rubik::Sandbox::Driver::DockerDriver, Rubik::Sandbox::Driver.registered_drivers["docker"],
                 "disposing an overlay must restore the built-in underneath, not evict it"
    assert_instance_of Rubik::Sandbox::Driver::DockerDriver, Rubik::Sandbox::Driver.resolve("docker")
  ensure
    # Restore the built-in even if an assertion above aborted mid-flight.
    Rubik::Sandbox::Driver.register("docker", Rubik::Sandbox::Driver::DockerDriver) unless
      Rubik::Sandbox::Driver.registered_drivers["docker"] == Rubik::Sandbox::Driver::DockerDriver
  end

  def test_dispose_does_not_clobber_later_registration_of_same_key
    klass_a = Class.new(Rubik::Sandbox::Driver::Base) do
      def name
        "overlay-a"
      end

      def available?
        true
      end
    end
    klass_b = Class.new(Rubik::Sandbox::Driver::Base) do
      def name
        "overlay-b"
      end

      def available?
        true
      end
    end

    ctx_a = Rubik::Runtime::Context.new
    Rubik::Sandbox::Driver.register("overlay-key", klass_a, ctx: ctx_a)
    Rubik::Sandbox::Driver.register("overlay-key", klass_b) # newer registration, no ctx

    ctx_a.dispose

    assert_equal klass_b, Rubik::Sandbox::Driver.registered_drivers["overlay-key"],
                 "an older context's dispose must not clobber a newer registration"
  ensure
    Rubik::Sandbox::Driver.unregister("overlay-key")
  end

  def test_runner_with_config_and_isolation_level
    config = Rubik::Config.new(root_dir: @temp_dir)
    runner = Rubik::Sandbox::Runner.new(root_dir: @temp_dir, config: config)

    assert_equal "direct (safe host)", runner.isolation_level

    res = runner.run("echo 'runner test'")
    assert res[:ok]
    assert_includes res[:output], "runner test"
    assert_includes res[:isolation], "direct"

    mock_driver_class = Class.new(Rubik::Sandbox::Driver::Base) do
      def name
        "mockbox"
      end

      def available?
        true
      end
    end
    Rubik::Sandbox::Driver.register("mockbox", mock_driver_class)

    config.set("sandbox.enabled", true)
    config.set("sandbox.driver", "mockbox")
    assert_equal "sandbox (mockbox)", runner.isolation_level
  ensure
    Rubik::Sandbox::Driver.unregister("mockbox")
  end

  # --- Plan 55: platform-gated shell selection ---

  def test_process_driver_routes_posix_syntax_to_bash
    skip "bash not available" unless Rubik::Platform.which("bash")

    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    res = driver.run("echo inner=$(echo value)", chdir: @temp_dir)
    assert res[:ok]
    assert_equal "bash", res[:shell]
    assert_includes res[:stdout], "inner=value"
  end

  def test_process_driver_process_substitution_transcript_scenario
    skip "bash not available" unless Rubik::Platform.which("bash")

    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    res = driver.run("echo \"=== x ===\" && grep \"sort\" <(echo sort-line) ", chdir: @temp_dir)
    assert res[:ok]
    assert_equal "bash", res[:shell]
    assert_includes res[:stdout], "=== x ==="
    assert_includes res[:stdout], "sort-line"
  end

  def test_process_driver_devnull_redirect_is_silent_under_bash
    skip "bash not available" unless Rubik::Platform.which("bash")

    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    res = driver.run("grep nomatch *.rb 2>/dev/null || echo SILENT_OK", chdir: @temp_dir)
    assert res[:ok]
    assert_includes res[:stdout], "SILENT_OK"
  end

  def test_process_driver_pwsh_routing_gates_with_pwsh_shell
    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    resolved = { argv: ["echo", "pwsh"], shell: "pwsh", note: nil }
    calls = []

    gate = lambda do |cmd, shell: nil, **_|
      calls << [cmd, shell]
      true
    end

    Rubik::Sandbox::ShellResolver.stub(:resolve, resolved) do
      driver.stub(:verify_command_safety!, gate) do
        res = driver.run("Get-Date -Format yyyy", chdir: @temp_dir)
        assert res[:ok]
        assert_equal "pwsh", res[:shell]
      end
    end
    assert_equal [["Get-Date -Format yyyy", "pwsh"]], calls,
                 "pwsh routing must be gated with pwsh grammar, not POSIX"
  end

  def test_verified_pwsh_commands_are_re_gated_with_pwsh_shell
    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    resolved = { argv: ["echo", "pwsh"], shell: "pwsh", note: nil }
    calls = []

    gate = lambda do |cmd, shell: nil, **_|
      calls << [cmd, shell]
      true
    end

    Rubik::Sandbox::ShellResolver.stub(:resolve, resolved) do
      driver.stub(:verify_command_safety!, gate) do
        res = driver.run("ls env:", chdir: @temp_dir, verified: true)
        assert res[:ok]
      end
    end
    assert_equal [["ls env:", "pwsh"]], calls,
                 "a verified command is still re-gated with the resolved pwsh shell"
  end

  def test_process_driver_pwsh_fingerprint_routing
    skip "pwsh not available" unless Rubik::Platform.which("pwsh")

    # The command database is POSIX-oriented, so `Get-Date` is unknown to the
    # classifier and the fail-closed gate blocks it. This test is about
    # resolver/routing, not classification (covered by the gating tests), so
    # inject a permissive guard and exercise the real pwsh spawn.
    pass_through_guard = Object.new
    def pass_through_guard.verify_command_safety!(_cmd, shell: nil, **_opts) = true # rubocop:disable Lint/UnusedMethodArgument -- permissive test double

    driver = Rubik::Sandbox::Driver::ProcessDriver.new(guard: pass_through_guard)
    res = driver.run("Get-Date -Format yyyy", chdir: @temp_dir, timeout: 60)
    assert res[:ok], "expected pwsh execution to succeed, got: #{res.inspect}"
    assert_equal "pwsh", res[:shell]
    assert_includes res[:stdout], "20"
  end

  def test_process_driver_plain_command_uses_platform_default
    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    res = driver.run("echo plain", chdir: @temp_dir)
    assert res[:ok]
    expected = if Rubik::Platform.windows?
                 "cmd"
               else
                 Rubik::Platform.which("bash") ? "bash" : "sh"
               end
    assert_equal expected, res[:shell]
  end

  def test_process_driver_posix_single_quotes_reach_bash_untouched
    skip "bash not available" unless Rubik::Platform.which("bash")

    driver = Rubik::Sandbox::Driver::ProcessDriver.new
    res = driver.run("echo 'quoted value'", chdir: @temp_dir)
    assert_equal "bash", res[:shell]
    # cmd would pass the quotes through literally: "'quoted value'".
    assert_includes res[:stdout], "quoted value"
    refute_includes res[:stdout], "'"
  end

  def test_process_driver_explicit_shell_preference
    skip "bash not available" unless Rubik::Platform.which("bash")

    driver = Rubik::Sandbox::Driver::ProcessDriver.new(shell: "bash")
    res = driver.run("echo via=bash", chdir: @temp_dir)
    assert_equal "bash", res[:shell]
    assert_includes res[:stdout], "via=bash"

    # powershell (5.1) is outside the closed set -> auto behavior
    invalid = Rubik::Sandbox::Driver::ProcessDriver.new(shell: "powershell")
    res2 = invalid.run("echo plain", chdir: @temp_dir)
    assert_nil res2[:note]
    assert_equal "cmd", res2[:shell] if Rubik::Platform.windows?
  end

  def test_process_driver_prepends_fallback_note_when_shell_missing
    Rubik::Platform.stub :which, proc {} do
      # bash_path also derives bash from the installed git.exe's root — stub
      # it so the missing-shell note fires even where git exists (CI runners).
      Rubik::Sandbox::ShellResolver.stub :bash_path, nil do
        driver = Rubik::Sandbox::Driver::ProcessDriver.new(shell: "bash")
        res = driver.run("echo still-runs", chdir: @temp_dir)
        assert res[:ok]
        assert_includes res[:stderr], "not found"
        assert_includes res[:stdout], "still-runs"
        assert_includes res[:output], "not found", "output is recomputed from the composed stderr"
      end
    end
  end

  def test_docker_and_podman_reject_bind_mount_paths_containing_colon
    skip "colons in directory names are invalid on Windows" if Gem.win_platform?

    colon_dir = File.join(@temp_dir, "bad:dir")
    FileUtils.mkdir_p(colon_dir)

    [Rubik::Sandbox::Driver::DockerDriver, Rubik::Sandbox::Driver::PodmanDriver].each do |klass|
      driver = klass.new(allowed_dirs: [colon_dir])
      err = assert_raises(Rubik::Error, "#{klass} must fail closed on ':' in workspace path") do
        driver.run("echo hi", chdir: colon_dir, verified: true)
      end
      assert_includes err.message, ":"

      err2 = assert_raises(Rubik::Error, "#{klass} must fail closed on ':' in allowed_dirs") do
        driver.run("echo hi", chdir: @temp_dir, verified: true)
      end
      assert_includes err2.message, ":"
    end
  end

  private

  def capture_process_args(cmd)
    captured = nil
    Open3.stub :popen3, lambda { |*args, &block|
      captured = args
      mock_thr = Struct.new(:value, :pid).new(Struct.new(:exitstatus).new(0), 1234)
      block.call(StringIO.new, StringIO.new(""), StringIO.new(""), mock_thr)
    } do
      Rubik::Sandbox::Driver::ProcessDriver.new.run(cmd, chdir: @temp_dir)
    end
    captured
  end
end
