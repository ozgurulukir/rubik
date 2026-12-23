# frozen_string_literal: true

require_relative "../test_helper"

class TestBubblewrapDriver < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_bwrap_test")
  end

  def teardown
    FileUtils.remove_entry(@temp_dir)
  end

  def test_bubblewrap_driver_attributes_and_availability
    driver = Rubik::Sandbox::Driver::BubblewrapDriver.new
    assert_equal "bwrap", driver.name

    expected_avail = Rubik::Platform.linux? && !Rubik::Platform.which("bwrap").nil?
    assert_equal expected_avail, driver.available?
  end

  def test_bubblewrap_driver_argument_construction_isolated
    driver = Rubik::Sandbox::Driver::BubblewrapDriver.new(allowed_dirs: [@temp_dir], writable_dirs: [@temp_dir])

    captured_args = capture_bwrap_args(driver, "echo 'hello bwrap'", chdir: @temp_dir, allow_network: false)

    assert_includes captured_args, "bwrap"
    assert_includes captured_args, "--dev"
    assert_includes captured_args, "/dev"
    assert_includes captured_args, "--proc"
    assert_includes captured_args, "/proc"
    assert_includes captured_args, "--tmpfs"
    assert_includes captured_args, "--bind"
    assert_includes captured_args, File.expand_path(@temp_dir)
    assert_includes captured_args, "--chdir"
    assert_includes captured_args, "--unshare-net"
    assert_includes captured_args, "--unshare-pid"
    assert_includes captured_args, "--die-with-parent"
    assert_includes captured_args, "--new-session"
    assert_includes captured_args, "--unshare-ipc"
    assert_includes captured_args, "--unshare-uts"
    assert_includes captured_args, "echo 'hello bwrap'"

    # The whole host root must never be bind-mounted; only the explicit
    # minimal system tree is exposed read-only.
    ro_sources = bind_sources(captured_args, "--ro-bind")
    refute_includes ro_sources, "/", "the whole host root must not be bind-mounted"
    ["/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc"].each do |path|
      assert_includes ro_sources, path if File.directory?(path)
    end

    # tmpfs gets noexec,nosuid where the installed bwrap supports it, otherwise
    # a plain /tmp. Either way it is a tmpfs, never a host path.
    tmpfs_index = captured_args.index("--tmpfs")
    refute_nil tmpfs_index
    assert_includes ["/tmp", "/tmp:rw,noexec,nosuid"], captured_args[tmpfs_index + 1]
  end

  def test_bubblewrap_driver_allows_network_when_requested
    driver = Rubik::Sandbox::Driver::BubblewrapDriver.new

    captured_args = capture_bwrap_args(driver, "curl https://example.com", chdir: @temp_dir, allow_network: true)

    refute_includes captured_args, "--unshare-net"
  end

  def test_bubblewrap_tmpfs_uses_hardened_options_when_supported
    Rubik::Sandbox::Driver::BubblewrapDriver.stub :tmpfs_supports_options?, true do
      driver = Rubik::Sandbox::Driver::BubblewrapDriver.new
      captured_args = capture_bwrap_args(driver, "echo ok", chdir: @temp_dir)
      index = captured_args.index("--tmpfs")
      assert_equal "/tmp:rw,noexec,nosuid", captured_args[index + 1]
    end
  end

  def test_bubblewrap_tmpfs_falls_back_when_options_unsupported
    Rubik::Sandbox::Driver::BubblewrapDriver.stub :tmpfs_supports_options?, false do
      driver = Rubik::Sandbox::Driver::BubblewrapDriver.new
      captured_args = capture_bwrap_args(driver, "echo ok", chdir: @temp_dir)
      index = captured_args.index("--tmpfs")
      assert_equal "/tmp", captured_args[index + 1]
    end
  end

  # Issue #742: bwrap used to inherit the full host environment (its
  # popen_capture call took no env hash). It now receives the shared
  # credential-free env AND clears the environment inside the sandbox,
  # re-adding only PATH and HOME.
  def test_bubblewrap_clears_env_and_strips_credentials
    key = "RUBIK_BWRAP_ENVTEST_TOKEN"
    original = ENV.fetch(key, nil)
    ENV[key] = "leaked-secret-value"

    driver = Rubik::Sandbox::Driver::BubblewrapDriver.new
    captured = capture_bwrap_args(driver, "echo ok", chdir: @temp_dir)

    env = captured.first
    assert_kind_of Hash, env, "the sanitized env must be the first popen_capture argument"
    assert env.key?(key), "credential-shaped vars must be explicitly unset for bwrap itself"
    assert_nil env[key]

    assert_includes captured, "--clearenv"
    setenv_pairs = captured.each_index.filter_map do |i|
      [captured[i + 1], captured[i + 2]] if captured[i] == "--setenv"
    end
    path_pair = setenv_pairs.find { |(name, _value)| name == "PATH" }
    refute_nil path_pair, "--clearenv must be followed by an explicit PATH re-add"
    assert_includes path_pair[1], "/usr/bin"
    assert_includes setenv_pairs, ["HOME", File.expand_path(@temp_dir)]
  ensure
    # `key` is assigned after the availability skip in the child test, so on
    # a skip both locals are nil — guard before touching ENV.
    if key
      original.nil? ? ENV.delete(key) : ENV[key] = original
    end
  end

  def test_bubblewrap_child_cannot_read_host_credentials
    driver = Rubik::Sandbox::Driver::BubblewrapDriver.new
    skip "bwrap unavailable" unless driver.available?

    probe = driver.run("true", chdir: @temp_dir)
    skip "bwrap cannot run in this environment: #{probe[:stderr]}" unless probe[:ok]

    key = "RUBIK_BWRAP_ENVTEST_LEAK_TOKEN"
    original = ENV.fetch(key, nil)
    ENV[key] = "leaked-secret-value"

    res = driver.run("printf '%s' \"$#{key}\"", chdir: @temp_dir)
    assert res[:ok], "bwrap run failed: #{res[:stderr]}"
    assert_equal "", res[:stdout], "the cleared sandbox environment must not contain host credentials"

    home = driver.run("printf '%s' \"$HOME\"", chdir: @temp_dir)
    assert home[:ok], "bwrap run failed: #{home[:stderr]}"
    assert_equal File.expand_path(@temp_dir), home[:stdout], "HOME must be re-added as the workspace"
  ensure
    # `key` is assigned after the availability skip in the child test, so on
    # a skip both locals are nil — guard before touching ENV.
    if key
      original.nil? ? ENV.delete(key) : ENV[key] = original
    end
  end

  def test_bubblewrap_declines_unenforceable_resource_limits
    refute Rubik::Sandbox::Driver::BubblewrapDriver.new.supports_resource_limits?,
           "bwrap cannot enforce memory/CPU ceilings and must not silently ignore them"
    assert Rubik::Sandbox::Driver::DockerDriver.new.supports_resource_limits?
    assert Rubik::Sandbox::Driver::PodmanDriver.new.supports_resource_limits?
  end

  def test_bubblewrap_mounts_ro_grant_read_only_even_when_used_as_chdir
    ro_dir = Dir.mktmpdir("rubik_bwrap_ro")
    driver = Rubik::Sandbox::Driver::BubblewrapDriver.new(
      allowed_dirs: [@temp_dir, ro_dir],
      chdir: @temp_dir,
      writable_dirs: [@temp_dir]
    )

    ro_args = capture_bwrap_args(driver, "touch pwned.txt", chdir: ro_dir)
    ro_sources = bind_sources(ro_args, "--ro-bind")
    rw_sources = bind_sources(ro_args, "--bind")
    assert_includes ro_sources, File.expand_path(ro_dir), "ro grant used as chdir must be mounted with --ro-bind"
    refute_includes rw_sources, File.expand_path(ro_dir), "ro grant used as chdir must never be mounted with --bind"

    rw_args = capture_bwrap_args(driver, "echo ok", chdir: @temp_dir)
    assert_includes bind_sources(rw_args, "--bind"), File.expand_path(@temp_dir), "writable workspace must stay --bind"
  ensure
    remove_temp_dir(ro_dir) if ro_dir
  end

  def test_bubblewrap_does_not_expose_host_home_directory
    driver = Rubik::Sandbox::Driver::BubblewrapDriver.new
    skip "bwrap unavailable" unless driver.available?

    probe = driver.run("true", chdir: @temp_dir)
    skip "bwrap cannot run in this environment: #{probe[:stderr]}" unless probe[:ok]

    res = driver.run("if [ -d /home ] || [ -d /root ]; then echo LEAK; else echo HIDDEN; fi", chdir: @temp_dir)
    assert res[:ok], "bwrap run failed: #{res[:stderr]}"
    assert_includes res[:stdout], "HIDDEN"
  end

  private

  def capture_bwrap_args(driver, cmd, chdir:, allow_network: false)
    captured = nil
    Open3.stub :popen3, lambda { |*args, &block|
      captured = args
      mock_thr = Struct.new(:value, :pid).new(Struct.new(:exitstatus).new(0), 1234)
      block.call(StringIO.new, StringIO.new("bwrap ok"), StringIO.new(""), mock_thr)
    } do
      res = driver.run(cmd, chdir: chdir, allow_network: allow_network)
      assert res[:ok]
      assert_equal "bwrap", res[:driver]
    end
    captured
  end

  def bind_sources(args, kind)
    args.each_with_index.filter_map { |arg, i| args[i + 1] if arg == kind }
  end
end
