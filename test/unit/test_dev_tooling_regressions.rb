# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../dev/profile_unit_tests"
require "open3"

# Regression for #639 bullet 2: the profiler writes 4 CSV columns
# (wall,status,path,summary) but its final report split on 3, gluing the
# summary onto the path column. Verify the report prints the path alone.
#
# Also covers #1172: the profiler's killer-thread wakeup must never signal a
# recycled PID, and its ensure block must join the killer and close pipes.
class TestDevToolingRegressions < Minitest::Test
  FAKE_PID = 424_242
  FAKE_STATUS = Struct.new(:exitstatus)

  # Controlled stand-in for the killer thread's stop Queue: no real sleeps,
  # and it records the thread that parked on pop so tests can assert the join.
  class ControlledStopQueue
    attr_reader :killer_thread, :pushes

    def initialize(wakeup: nil)
      @wakeup = wakeup
      @pushes = Queue.new
    end

    def pop(**)
      @killer_thread = Thread.current
      return @wakeup.call if @wakeup

      @pushes.pop
    end

    def push(value)
      @pushes.push(value)
    end
  end

  def test_profiler_report_separates_path_from_summary
    Dir.mktmpdir("rubik_profiler_report") do |dir|
      FileUtils.mkdir_p(File.join(dir, "test/unit"))
      File.write(File.join(dir, "test/unit/test_fake.rb"), "# fake\n")
      FileUtils.mkdir_p(File.join(dir, "_report"))
      summary = "1 runs; 2 assertions; 0 failures; 0 errors; 0 skips"
      File.write(File.join(dir, "_report/unit_profile.csv"),
                 "9.50,OK,test/unit/test_fake.rb,#{summary}\n")

      script = File.expand_path("../../dev/profile_unit_tests.rb", __dir__)
      stdout, stderr, status = Open3.capture3({}, RbConfig.ruby, script, chdir: dir)

      assert_predicate status, :success?, "profiler failed: #{stderr}"

      assert_includes stdout, "test/unit/test_fake.rb"
      refute_includes stdout, summary, "summary must not be glued to the path column"
      assert_includes stdout, "TOTAL serial wall: 9.5s across 1 files"
    end
  end

  def test_shared_wait_until_accepts_keyword_timeout_form
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = wait_until(timeout: 0.2, step: 0.01) { true }

    assert result
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.0
  end

  def test_profiler_late_killer_wakeup_never_signals_recycled_pid
    events = []
    kills = []
    wait_done = Queue.new
    stop_q = ControlledStopQueue.new(wakeup: lambda do
      wait_done.pop(timeout: 2)
      nil
    end)
    fakes = profiler_fakes(events: events, kills: kills, stop_q: stop_q,
                           read_fn: ->(_rd) { "1 runs, 1 assertions, 0 failures, 0 errors, 0 skips\n" })
    fakes[:wait_fn] = lambda do |target|
      events << [:wait, target]
      wait_done.push(:reaped)
      FAKE_STATUS.new(0)
    end

    code, output, timed_out = ProfileUnitTests.run_file("test/unit/test_fake.rb", 45, **fakes)

    assert_equal 0, code
    assert_includes output, "1 runs"
    refute timed_out
    assert_equal [[:wait, FAKE_PID]], events
    assert_empty kills
    refute_predicate stop_q.killer_thread, :alive?
  end

  def test_profiler_killer_signals_only_intended_pid_while_alive
    events = []
    kills = []
    killed = Queue.new
    read_gate = Queue.new
    stop_q = ControlledStopQueue.new(wakeup: -> {})
    fakes = profiler_fakes(events: events, kills: kills, stop_q: stop_q,
                           read_fn: lambda do |_rd|
                             read_gate.pop
                             "timed out\n"
                           end)
    fakes[:kill_fn] = lambda do |signal, target|
      events << [:kill, target]
      kills << [signal, target]
      killed.push(:killed)
    end

    result = nil
    runner = Thread.new { result = ProfileUnitTests.run_file("test/unit/test_fake.rb", 0, **fakes) }
    begin
      assert_equal :killed, killed.pop(timeout: 2), "killer must signal the live child"
    ensure
      read_gate.push(:finished)
      runner.join(2)
    end

    assert_equal [0, "timed out\n", false], result
    assert_equal [["KILL", FAKE_PID]], kills
    assert_equal [[:kill, FAKE_PID], [:wait, FAKE_PID]], events
    refute_predicate stop_q.killer_thread, :alive?
  end

  def test_profiler_closes_pipes_and_joins_killer_when_read_raises
    events = []
    kills = []
    stop_q = ControlledStopQueue.new
    pipes = {}
    fakes = profiler_fakes(events: events, kills: kills, stop_q: stop_q,
                           read_fn: lambda { |rd|
                             pipes[:rd] = rd
                             raise IOError, "read failed"
                           })
    fakes[:spawn_fn] = lambda do |_cmd, redir|
      pipes[:wr] = redir[[:out, :err]]
      FAKE_PID
    end

    code, output, timed_out = ProfileUnitTests.run_file("test/unit/test_fake.rb", 45, **fakes)

    assert_equal(-1, code)
    assert_equal "PROBE_ERROR: IOError: read failed", output
    refute timed_out
    assert_predicate pipes[:rd], :closed?
    assert_predicate pipes[:wr], :closed?
    assert_equal [[:kill, FAKE_PID], [:wait, FAKE_PID]], events
    refute_predicate stop_q.killer_thread, :alive?
  end

  def test_profiler_handles_process_errors_cleanly
    [Errno::ESRCH, Errno::EPERM].each do |kill_error|
      read_gate = Queue.new
      attempted = Queue.new
      stop_q = ControlledStopQueue.new(wakeup: -> {})
      fakes = profiler_fakes(events: [], kills: [], stop_q: stop_q,
                             read_fn: lambda do |_rd|
                               read_gate.pop
                               "done\n"
                             end)
      fakes[:kill_fn] = lambda do |_signal, _target|
        attempted.push(:attempted)
        raise kill_error, "cannot signal"
      end

      result = nil
      runner = Thread.new { result = ProfileUnitTests.run_file("test/unit/test_fake.rb", 0, **fakes) }
      begin
        assert_equal :attempted, attempted.pop(timeout: 2)
      ensure
        read_gate.push(:finished)
        runner.join(2)
      end

      assert_equal [0, "done\n", false], result
      refute_predicate stop_q.killer_thread, :alive?
    end

    stop_q = ControlledStopQueue.new
    fakes = profiler_fakes(events: [], kills: [], stop_q: stop_q,
                           read_fn: ->(_rd) { raise IOError, "read failed" })
    fakes[:kill_fn] = ->(_signal, _target) { raise Errno::ESRCH, "gone" }
    fakes[:wait_fn] = ->(_target) { raise Errno::ECHILD, "already reaped" }

    code, output, timed_out = ProfileUnitTests.run_file("test/unit/test_fake.rb", 45, **fakes)

    assert_equal(-1, code)
    assert_equal "PROBE_ERROR: IOError: read failed", output
    refute timed_out
    refute_predicate stop_q.killer_thread, :alive?
  end

  private

  def profiler_fakes(events:, kills:, stop_q:, read_fn:)
    {
      spawn_fn: ->(_cmd, _redir) { FAKE_PID },
      kill_fn: lambda do |signal, target|
        events << [:kill, target]
        kills << [signal, target]
      end,
      wait_fn: lambda do |target|
        events << [:wait, target]
        FAKE_STATUS.new(0)
      end,
      read_fn: read_fn,
      stop_queue_fn: -> { stop_q }
    }
  end
end
