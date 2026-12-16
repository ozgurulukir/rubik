# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "fileutils"

# Issue #1009 findings 2, 3, 5, 6: MCP guard/argv parity, bounded truncation
# warning frontier, Windows launcher packaging, and a warnings-on CI gate.
class TestIssue1009Hardening < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("rubik_issue_1009")
  end

  def teardown
    remove_temp_dir(@tmp)
  end

  # F2: a PATH entry shadowing a dangerous binary name changes argv after the
  # guard ran. Both spellings must be classified before spawn.
  def test_mcp_guard_sees_the_resolved_absolute_binary
    shadow = File.join(@tmp, "mkfs")
    File.write(shadow, "#!/bin/sh\nexit 0\n")
    File.chmod(0o755, shadow)

    seen = []
    guard = Object.new
    guard.define_singleton_method(:verify_command_safety!) do |cmd, **_opts|
      seen << cmd
      true
    end
    transport = Rubik::MCP::Transport::Stdio.new("mkfs", args: ["/dev/sda"], root_dir: @tmp, guard: guard)

    Rubik::Platform.stub(:which, ->(bin) { bin == "mkfs" ? shadow : nil }) do
      # Spawn is intercepted so no child is actually started; the guard calls
      # happen before popen3 and are what this test pins.
      Open3.stub(:popen3, ->(*_args, **_opts) { raise Errno::ENOENT, "stubbed spawn" }) do
        assert_raises(Rubik::MCP::ConnectionError) { transport.open }
      end
    end

    assert_equal 2, seen.size, "guard must classify both the requested and the resolved argv"
    assert_equal "mkfs /dev/sda", seen.first
    assert_equal Shellwords.shelljoin([shadow, "/dev/sda"]), seen.last,
                 "the guard must see the exact absolute binary that would be spawned"
  end

  # F3: the dedup frontier cannot grow without bound.
  def test_truncator_warning_frontier_is_bounded
    frontier = Rubik::Tools::Truncator.send(:unknown_strategies)
    frontier.clear
    cap = Rubik::Tools::Truncator::UNKNOWN_STRATEGY_FRONTIER_MAX
    Rubik::Log.stub(:warn, ->(*_args) {}) do
      cap.times { |i| Rubik::Tools::Truncator.resolve_strategy("bad_#{i}") }
    end

    assert_equal cap, frontier.size

    notices = []
    keys = []
    Rubik::Log.stub(:warn_once, lambda { |key, _sub, msg|
      keys << key
      notices << msg
    }) do
      Rubik::Tools::Truncator.resolve_strategy("bad_after_cap")
      Rubik::Tools::Truncator.resolve_strategy("another_bad_after_cap")
    end

    assert_equal cap, frontier.size, "frontier must never exceed its cap"
    assert_equal 2, notices.size, "each over-cap call routes through warn_once (which dedups the notice)"
    assert_equal [keys.first], keys.uniq, "the same warn_once key must be used for every over-cap value"
    assert_includes notices.first, "frontier is full"
  ensure
    frontier.clear
  end

  # F5: Gem::Specification.load.files must include every Windows launcher.
  def test_gemspec_includes_all_windows_launchers
    root = File.expand_path("../..", __dir__)
    spec = Gem::Specification.load(File.join(root, "rubik.gemspec"))

    ["bin/rubik", "bin/rubik.bat", "bin/rubik.cmd", "bin/rubik.ps1"].each do |launcher|
      assert_includes spec.files, launcher, "gem must ship #{launcher}"
      assert File.exist?(File.join(root, launcher)), "#{launcher} must exist on disk"
    end
  end

  # F6: at least one rake gate must enable Ruby warnings.
  def test_a_rake_gate_enables_ruby_warnings
    rakefile = File.read(File.expand_path("../../Rakefile", __dir__))
    enabled = rakefile.scan(/Rake::TestTask\.new\(:(\w+)\).*?t\.warning\s*=\s*true/m).flatten

    refute_empty enabled, "at least one Rake::TestTask must set t.warning = true"
  end
end
