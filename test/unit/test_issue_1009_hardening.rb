# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "fileutils"

# Issue #1009: the MCP spawn guard sees the binary it spawns, the truncation
# warning frontier is bounded, Windows launchers ship in the gem, and a CI
# gate runs with Ruby warnings enabled.
class TestIssue1009Hardening < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("rubik_issue_1009")
  end

  def teardown
    remove_temp_dir(@tmp)
  end

  def recording_guard(seen)
    guard = Object.new
    guard.define_singleton_method(:verify_command_safety!) do |cmd, **_opts|
      seen << cmd
      true
    end
    guard
  end

  # The spawn is intercepted: only the guard calls matter here.
  def open_with_stubbed_spawn(transport)
    Open3.stub(:popen3, ->(*_args, **_opts) { raise Errno::ENOENT, "stubbed spawn" }) do
      assert_raises(Rubik::MCP::ConnectionError) { transport.open }
    end
  end

  # A resolved binary carrying another name passes the gate under that name:
  # the classifier would misread an absolute path as a system-path argument.
  def test_mcp_guard_classifies_a_differently_named_resolved_binary_by_name
    seen = []
    transport = Rubik::MCP::Transport::Stdio.new("llm", args: ["server.py"], root_dir: @tmp, guard: recording_guard(seen))
    resolved = File.join(@tmp, Rubik::Platform.windows? ? "python3.exe" : "python3")

    Rubik::Platform.stub(:which, ->(bin) { bin == "llm" ? resolved : nil }) do
      open_with_stubbed_spawn(transport)
    end

    assert_equal ["llm server.py", "python3 server.py"], seen
    refute seen.any? { |cmd| cmd.include?(@tmp) }, "the guard never classifies an absolute path"
  end

  def test_mcp_guard_does_not_reclassify_an_unchanged_binary_by_absolute_path
    seen = []
    transport = Rubik::MCP::Transport::Stdio.new("llm", args: ["server.py"], root_dir: @tmp, guard: recording_guard(seen))
    resolved = File.join(@tmp, Rubik::Platform.windows? ? "llm.exe" : "llm")

    Rubik::Platform.stub(:which, ->(bin) { bin == "llm" ? resolved : nil }) do
      open_with_stubbed_spawn(transport)
    end

    assert_equal ["llm server.py"], seen, "an unchanged binary name needs no second classification"
  end

  # Resolving the command through PATH must not turn an allowed server into
  # a blocked one.
  def test_allowed_mcp_command_still_spawns_after_path_resolution
    assert Rubik::Platform.which("git"), "git must resolve through PATH for this test"
    transport = Rubik::MCP::Transport::Stdio.new("git", args: ["status"], root_dir: @tmp, guard: Rubik::Security::Guard.new)

    error = open_with_stubbed_spawn(transport)

    assert_includes error.message, "Failed to spawn MCP process", error.message
    refute_includes error.message, "Security blocked"
  end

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

  def test_truncator_frontier_stays_bounded_under_concurrent_calls
    frontier = Rubik::Tools::Truncator.send(:unknown_strategies)
    frontier.clear
    cap = Rubik::Tools::Truncator::UNKNOWN_STRATEGY_FRONTIER_MAX
    Rubik::Log.stub(:warn, ->(*_args) {}) do
      Rubik::Log.stub(:warn_once, ->(*_args) {}) do
        threads = Array.new(8) do |thread|
          Thread.new { (cap / 2).times { |i| Rubik::Tools::Truncator.resolve_strategy("race_#{thread}_#{i}") } }
        end
        threads.each(&:join)
      end
    end

    assert_operator frontier.size, :<=, cap, "concurrent callers must not push the frontier past its cap"
  ensure
    frontier.clear
  end

  def test_gemspec_includes_all_windows_launchers
    root = File.expand_path("../..", __dir__)
    spec = Gem::Specification.load(File.join(root, "rubik.gemspec"))

    ["bin/rubik", "bin/rubik.bat", "bin/rubik.cmd", "bin/rubik.ps1"].each do |launcher|
      assert_includes spec.files, launcher, "gem must ship #{launcher}"
      assert File.exist?(File.join(root, launcher)), "#{launcher} must exist on disk"
    end
  end

  def test_a_ci_gate_runs_a_rake_task_with_ruby_warnings
    rakefile = File.read(File.expand_path("../../Rakefile", __dir__))
    tasks = rakefile.scan(/^(\s*)Rake::TestTask\.new\(:(\w+)\) do \|t\|\n(.*?)^\1end/m)
    warning_tasks = tasks.select { |_indent, _name, body| body.match?(/^\s*t\.warning\s*=\s*true/) }.map { |_i, name, _b| name }

    refute_empty warning_tasks, "at least one Rake::TestTask must set t.warning = true"

    workflow = File.read(File.expand_path("../../.github/workflows/ci.yml", __dir__))
    assert(workflow.match?(/rake test:(?:#{warning_tasks.join('|')})(?=\s|$)/),
           "a CI job must invoke a warnings-enabled rake gate (one of #{warning_tasks.join(', ')})")
  end
end
