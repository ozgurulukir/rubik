# frozen_string_literal: true

require_relative "../test_helper"

begin
  require "pty"
rescue LoadError
  # Windows: pty is unavailable; the test skips below.
end

# #1372: thin real-Reline propagation pin. Unit doubles cannot observe Reline's
# Interrupt unwinding (raw mode/echo restoration), so a PTY child parks a real
# reader inside Reline's getc loop and fires TerminalGuard#wake! from another
# thread — the same shape as a kworker waking the REPL's main reader thread.
class TestRelineWakePropagation < Minitest::Test
  LIB = File.expand_path("../../lib", __dir__)
  DEADLINE_SECONDS = 30.0

  # Version-agnostic readiness: inner_getc on the stack AND the thread parked
  # in wait_readable or the signal pump (rules out the getc entry window).
  CHILD = <<~RUBY
    $stdout.sync = true
    require "reline"
    require "rubik/repl/terminal_guard"

    def blocked_in_gate?(thread)
      backtrace = thread.backtrace
      return false unless backtrace

      backtrace.any? { |frame| frame.include?("inner_getc") } &&
        backtrace.any? { |frame| frame.include?("wait_readable") || frame.include?("handle_signal") }
    end

    puts "WAKE_VERSION \#{Reline::VERSION}"
    guard = Rubik::REPL::TerminalGuard.new(output: $stdout, reline: Reline)
    line = :not_returned
    reader = Thread.new do
      line = guard.with_reading { Reline.readline("> ", false) }
    rescue Rubik::REPL::WakeSignal
      line = :wake_observed
    end

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15.0
    sleep 0.02 until blocked_in_gate?(reader) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    unless blocked_in_gate?(reader)
      puts "WAKE_READY false"
      exit 2
    end

    puts "WAKE_READY true"
    puts "WAKE_KICK \#{guard.wake! ? true : false}"
    puts "WAKE_COALESCED \#{guard.wake! ? false : true}"
    finished = !reader.join(3).nil?
    puts "WAKE_OBSERVED \#{finished && line == :wake_observed ? true : false}"
    puts "WAKE_LINE \#{line.inspect}"
    exit 0
  RUBY

  # Same real Reline, but a wake racing with typing: the editor buffer survives
  # Reline's Interrupt unwinding and is only dropped by the adapter's console
  # restore, so safe_readline's rescue must capture line_buffer BEFORE calling restore.
  DRAFT_CHILD = <<~RUBY
    $stdout.sync = true
    require "reline"
    require "rubik/repl/terminal_guard"
    require "rubik/repl/reline_adapter"

    def blocked_in_gate?(thread)
      backtrace = thread.backtrace
      return false unless backtrace

      backtrace.any? { |frame| frame.include?("inner_getc") } &&
        backtrace.any? { |frame| frame.include?("wait_readable") || frame.include?("handle_signal") }
    end

    guard = Rubik::REPL::TerminalGuard.new(output: $stdout, reline: Reline)
    adapter = Rubik::REPL::RelineAdapter.new(Reline)
    reader = Thread.new do
      guard.with_reading { Reline.readline("> ", false) }
    rescue Rubik::REPL::WakeSignal
      draft = Reline.line_buffer.to_s
      adapter.reset_after_interrupt
      puts "WAKE_DRAFT \#{draft.inspect} AFTER_RESTORE \#{Reline.line_buffer.to_s.inspect}"
    end

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15.0
    sleep 0.02 until blocked_in_gate?(reader) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    puts "DRAFT_READY true"
    sleep 0.02 until Reline.line_buffer.to_s == "draft" || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    puts "DRAFT_SEEN \#{Reline.line_buffer.to_s.inspect}"
    Thread.new { reader.raise(Rubik::REPL::WakeSignal) }
    puts "WAKE_DONE \#{reader.join(3) ? true : false}"
    exit 0
  RUBY

  def test_wake_signal_unwinds_real_blocked_reline_through_guard
    skip "PTY is not available on this platform (Windows)" if !defined?(PTY) || Gem.win_platform?

    output = run_child
    assert_includes output, "WAKE_READY true", "reader never parked inside Reline's getc loop (check inner_getc frame name: Reline may have renamed it)"
    assert_includes output, "WAKE_KICK true", "wake! refused the idle blank prompt"
    assert_includes output, "WAKE_COALESCED true", "surplus wake did not coalesce"
    assert_includes output, "WAKE_OBSERVED true",
                    "WakeSignal did not unwind the real blocked Reline.readline (Reline #{reline_version(output)})"
    assert_includes output, "WAKE_LINE :wake_observed"
  end

  def test_wake_racing_with_real_typing_keeps_buffer_until_restore
    skip "PTY is not available on this platform (Windows)" if !defined?(PTY) || Gem.win_platform?

    output = +""
    PTY.spawn({ "TERM" => "xterm", "RUBIK_TEST" => "0" }, RbConfig.ruby, "-I", LIB, "-e", DRAFT_CHILD) do |reader, writer, pid|
      collect_until(reader, output, "DRAFT_READY true")
      writer.write("draft")
      collect_until(reader, output, "WAKE_DONE")
      terminate(pid)
    end

    assert_includes output, "DRAFT_SEEN \"draft\"", "typed text never reached Reline's editor buffer"
    assert_includes output, "WAKE_DRAFT \"draft\"", "WakeSignal lost the in-progress draft before the handler ran"
    assert_includes output, "AFTER_RESTORE \"\"", "restore_console_after_interrupt drops the editor buffer"
    assert_includes output, "WAKE_DONE true"
  end

  private

  def collect_until(reader, output, marker)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + DEADLINE_SECONDS
    until output.include?(marker)
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      break if remaining <= 0 || !reader.wait_readable(remaining)

      begin
        output << reader.readpartial(4096)
      rescue EOFError, Errno::EIO
        break
      end
    end
  end

  def run_child
    output = +""
    PTY.spawn({ "TERM" => "xterm" }, RbConfig.ruby, "-I", LIB, "-e", CHILD) do |reader, _writer, pid|
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + DEADLINE_SECONDS
      loop do
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        break if remaining <= 0
        break unless reader.wait_readable(remaining)

        begin
          output << reader.readpartial(4096)
        rescue EOFError, Errno::EIO
          break
        end
        break if output.include?("WAKE_LINE")
      end
      terminate(pid)
    end
    output
  end

  def terminate(pid)
    Process.kill("KILL", pid)
  rescue Errno::ESRCH
    nil
  ensure
    begin
      Process.wait(pid)
    rescue Errno::ECHILD
      nil
    end
  end

  def reline_version(output)
    output[/WAKE_VERSION (\S+)/, 1] || "unknown"
  end
end
