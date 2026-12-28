# frozen_string_literal: true

require_relative "../test_helper"
require "open3"

class TestSandboxDockerHardening < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir
  end

  def teardown
    remove_temp_dir(@temp_dir)
  end

  def test_docker_security_arguments_and_unique_name
    driver = Rubik::Sandbox::Driver::DockerDriver.new(image: "rubik-sandbox:latest")
    captured_args = nil

    mock_thr = Struct.new(:value, :pid).new(Struct.new(:exitstatus, :signaled?).new(0, false), 12_345)
    mock_io = StringIO.new("test output")
    mock_err = StringIO.new("")

    Open3.stub :popen3, lambda { |*args, &block|
      captured_args = args
      block.call(StringIO.new, mock_io, mock_err, mock_thr)
    } do
      res = driver.run("echo hi", chdir: @temp_dir)
      assert res[:ok]
    end

    assert_includes captured_args, "--read-only"
    assert_includes captured_args, "--cap-drop"
    cap_drop_idx = captured_args.index("--cap-drop")
    assert_equal "ALL", captured_args[cap_drop_idx + 1]

    assert_includes captured_args, "--security-opt"
    sec_opt_idx = captured_args.index("--security-opt")
    assert_equal "no-new-privileges", captured_args[sec_opt_idx + 1]

    assert_includes captured_args, "--tmpfs"
    tmpfs_idx = captured_args.index("--tmpfs")
    assert_equal "/tmp:rw,noexec,nosuid", captured_args[tmpfs_idx + 1]

    assert_includes captured_args, "--name"
    name_idx = captured_args.index("--name")
    container_name = captured_args[name_idx + 1]
    assert_match(/\Arubik-box-[0-9a-f]{12}\z/, container_name)
  end

  def test_docker_driver_timeout_cleanup
    driver = Rubik::Sandbox::Driver::DockerDriver.new
    killed_pid = nil
    docker_rm_args = nil
    docker_rm_kwargs = nil

    mock_thr = Struct.new(:value, :pid).new(Struct.new(:exitstatus, :signaled?).new(0, false), 99_999)

    # kill_tree now takes an optional identity: kwarg for the PID-reuse guard.
    Rubik::Platform.stub :kill_tree, lambda { |pid, **_kwargs|
      killed_pid = pid
    } do
      driver.stub :system, lambda { |*args, **kwargs|
        if args.first == "docker" && args[1] == "rm"
          docker_rm_args = args
          docker_rm_kwargs = kwargs
        end
        true
      } do
        Open3.stub :popen3, lambda { |*_args, &block|
          block.call(StringIO.new, StringIO.new, StringIO.new, mock_thr)
          raise Timeout::Error, "execution timed out"
        } do
          res = driver.run("sleep 10", timeout: 0.1, chdir: @temp_dir)
          refute res[:ok]
          assert_equal 124, res[:exit_code]
          assert_includes res[:stderr], "timed out"
        end
      end
    end

    assert_equal 99_999, killed_pid
    refute_nil docker_rm_args
    assert_equal ["docker", "rm", "-f"], docker_rm_args[0..2]
    assert_match(/\Arubik-box-[0-9a-f]{12}\z/, docker_rm_args[3])
    assert_equal File::NULL, docker_rm_kwargs[:out]
    assert_equal File::NULL, docker_rm_kwargs[:err]
  end

  def test_docker_driver_available_uses_array_system_invocation
    driver = Rubik::Sandbox::Driver::DockerDriver.new
    system_args = nil
    system_kwargs = nil

    Rubik::Platform.stub :which, "/usr/bin/docker" do
      driver.stub :system, lambda { |*args, **kwargs|
        system_args = args
        system_kwargs = kwargs
        true
      } do
        assert driver.available?
      end
    end

    assert_equal ["docker", "ps"], system_args
    assert_equal File::NULL, system_kwargs[:out]
    assert_equal File::NULL, system_kwargs[:err]
  end

  def test_docker_driver_rm_prevents_command_injection
    driver = Rubik::Sandbox::Driver::DockerDriver.new
    docker_rm_args = nil
    timed_out = { ok: false, exit_code: 124, stdout: "", stderr: "timed out", timed_out: true }

    # Force-remove only runs when the container may still be alive; a
    # completed --rm run must not trigger it. Simulate a timeout here.
    SecureRandom.stub :hex, "123456; echo injected" do
      driver.stub :system, lambda { |*args, **_kwargs|
        docker_rm_args = args if args.first == "docker" && args[1] == "rm"
        true
      } do
        Rubik::Platform.stub :popen_capture, timed_out do
          driver.run("echo test", chdir: @temp_dir)
        end
      end
    end

    refute_nil docker_rm_args
    # Array form passes the metacharacter string as a single literal argument
    assert_equal "rubik-box-123456; echo injected", docker_rm_args[3]
  end

  def test_podman_security_arguments_match_docker_hardening
    driver = Rubik::Sandbox::Driver::PodmanDriver.new(image: "rubik-sandbox:latest")
    captured_args = nil

    mock_thr = Struct.new(:value, :pid).new(Struct.new(:exitstatus, :signaled?).new(0, false), 12_345)
    mock_io = StringIO.new("test output")
    mock_err = StringIO.new("")

    Open3.stub :popen3, lambda { |*args, &block|
      captured_args = args
      block.call(StringIO.new, mock_io, mock_err, mock_thr)
    } do
      res = driver.run("echo hi", chdir: @temp_dir)
      assert res[:ok]
    end

    assert_includes captured_args, "--read-only"
    assert_includes captured_args, "--cap-drop"
    cap_drop_idx = captured_args.index("--cap-drop")
    assert_equal "ALL", captured_args[cap_drop_idx + 1]

    assert_includes captured_args, "--security-opt"
    sec_opt_idx = captured_args.index("--security-opt")
    assert_equal "no-new-privileges", captured_args[sec_opt_idx + 1]

    assert_includes captured_args, "--tmpfs"
    tmpfs_idx = captured_args.index("--tmpfs")
    assert_equal "/tmp:rw,noexec,nosuid", captured_args[tmpfs_idx + 1]
  end

  # Issue #591: container drivers mount options[:allowed_dirs]; #1007 tightens
  # the mode to read-only for allowed roots other than the working tree.
  def run_capturing_args(driver, cmd)
    captured_args = nil
    mock_thr = Struct.new(:value, :pid).new(Struct.new(:exitstatus, :signaled?).new(0, false), 777)
    Open3.stub :popen3, lambda { |*args, &block|
      captured_args = args
      block.call(StringIO.new, StringIO.new("ok"), StringIO.new, mock_thr)
    } do
      driver.run(cmd, chdir: @temp_dir)
    end
    captured_args
  end

  def test_docker_mounts_allowed_dirs_read_write_in_legacy_mode
    allowed = Dir.mktmpdir
    driver = Rubik::Sandbox::Driver::DockerDriver.new(allowed_dirs: [allowed])

    captured_args = run_capturing_args(driver, "echo hi")
    mount_idx = captured_args.index("-v")
    refute_nil mount_idx
    assert_includes captured_args, "#{allowed}:#{allowed}:rw"
  ensure
    FileUtils.remove_entry(allowed) if allowed && File.directory?(allowed)
  end

  def test_podman_mounts_allowed_dirs_read_write_in_legacy_mode
    allowed = Dir.mktmpdir
    driver = Rubik::Sandbox::Driver::PodmanDriver.new(allowed_dirs: [allowed])

    captured_args = run_capturing_args(driver, "echo hi")
    mount_idx = captured_args.index("-v")
    refute_nil mount_idx
    assert_includes captured_args, "#{allowed}:#{allowed}:rw"
  ensure
    FileUtils.remove_entry(allowed) if allowed && File.directory?(allowed)
  end

  def test_docker_and_podman_mount_ro_grant_read_only_when_used_as_chdir
    ro_dir = Dir.mktmpdir("rubik_ro_chdir")
    [Rubik::Sandbox::Driver::DockerDriver, Rubik::Sandbox::Driver::PodmanDriver].each do |klass|
      driver = klass.new(allowed_dirs: [@temp_dir, ro_dir], chdir: @temp_dir, writable_dirs: [@temp_dir])

      ro_args = capture_run_args(driver, "touch pwned.txt", chdir: ro_dir)
      assert_includes ro_args, "#{File.expand_path(ro_dir)}:/workspace:ro", "#{klass} must mount ro chdir read-only"
      assert_includes ro_args, "#{File.expand_path(ro_dir)}:#{File.expand_path(ro_dir)}:ro"

      rw_args = capture_run_args(driver, "echo ok", chdir: @temp_dir)
      assert_includes rw_args, "#{File.expand_path(@temp_dir)}:/workspace:rw", "#{klass} must mount writable workspace rw"
    end
  ensure
    remove_temp_dir(ro_dir) if ro_dir
  end

  def test_explicit_empty_writable_dirs_disables_legacy_rw_mounts
    ro_dir = Dir.mktmpdir("rubik_ro_grant")
    expanded = File.expand_path(ro_dir)
    [Rubik::Sandbox::Driver::DockerDriver, Rubik::Sandbox::Driver::PodmanDriver].each do |klass|
      driver = klass.new(allowed_dirs: [ro_dir], writable_dirs: [])

      args = capture_run_args(driver, "touch pwned.txt", chdir: ro_dir)
      assert_includes args, "#{expanded}:/workspace:ro", "#{klass} must mount the workspace read-only"
      assert_includes args, "#{expanded}:#{expanded}:ro", "#{klass} must mount the allowed dir read-only"
      refute_includes args, "#{expanded}:#{expanded}:rw",
                      "#{klass} must not emit a contradictory rw double mount"
    end
  ensure
    remove_temp_dir(ro_dir) if ro_dir
  end

  def test_explicit_writable_dirs_without_chdir_option_mounts_only_granted_root_rw
    rw_dir = Dir.mktmpdir("rubik_rw_grant")
    ro_dir = Dir.mktmpdir("rubik_ro_grant")
    rw = File.expand_path(rw_dir)
    ro = File.expand_path(ro_dir)
    [Rubik::Sandbox::Driver::DockerDriver, Rubik::Sandbox::Driver::PodmanDriver].each do |klass|
      driver = klass.new(allowed_dirs: [rw_dir, ro_dir], writable_dirs: [rw_dir])

      args = capture_run_args(driver, "echo ok", chdir: ro_dir)
      assert_includes args, "#{rw}:#{rw}:rw", "#{klass} must keep the explicitly granted root writable"
      assert_includes args, "#{ro}:#{ro}:ro", "#{klass} must keep ungranted roots read-only"
    end
  ensure
    remove_temp_dir(rw_dir) if rw_dir
    remove_temp_dir(ro_dir) if ro_dir
  end

  def capture_run_args(driver, cmd, chdir:)
    captured_args = nil
    mock_thr = Struct.new(:value, :pid).new(Struct.new(:exitstatus, :signaled?).new(0, false), 777)
    Open3.stub :popen3, lambda { |*args, &block|
      captured_args = args
      block.call(StringIO.new, StringIO.new("ok"), StringIO.new, mock_thr)
    } do
      driver.run(cmd, chdir: chdir)
    end
    captured_args
  end

  def test_container_drivers_reverify_command_safety_internally
    driver = Rubik::Sandbox::Driver::DockerDriver.new

    # Injected guard rejects the command before any spawn happens.
    guard = Object.new
    def guard.verify_command_safety!(cmd, shell: nil, chdir: nil) # rubocop:disable Lint/UnusedMethodArgument -- guard arayüzü kwarg'i
      raise Rubik::Security::BlockedWriteError, "blocked by injected guard: #{cmd}"
    end
    driver.stub :guard, guard do
      error = assert_raises(Rubik::Security::BlockedWriteError) do
        driver.run("echo hi", chdir: @temp_dir)
      end
      assert_match(/blocked by injected guard/, error.message)
    end
  end
end
