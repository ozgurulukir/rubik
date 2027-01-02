# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/repl/console_io_errors"
require "rubik/repl/terminal_guard"
require "rubik/repl/input_loop"
require "rubik/repl/confirmations"
require "rubik/repl/paste_support"
require "rubik/repl/command_parser"

# Regression guard for the Windows-only `[REPL Error] Errno::EBADF` leak: a
# stale console handle must be treated as transient (log once, never escape),
# while a genuine bug still surfaces through the generic rescue and the log.
class TestReplConsoleEbadf < Minitest::Test
  # Console double whose writes raise. Used both as a REPL output and as the
  # TerminalGuard output (the guard only needs print/puts/flush).
  class BrokenOutput
    attr_reader :writes

    def initialize(error: Errno::EBADF.new("Bad file descriptor"))
      @error = error
      @writes = []
    end

    def print(*args)
      @writes << [:print, args]
      raise @error
    end

    def puts(*args)
      @writes << [:puts, args]
      raise @error
    end

    def flush
      @writes << [:flush]
      raise @error
    end
  end

  # Minimal Reline stand-in: no screen to redisplay, so the guard exercises
  # only its own write path (the EBADF leak site).
  module SilentReline
    def self.redisplay = nil
    def self.line_editor = nil
  end

  # Mirrors test/unit/test_prompt_grace_dispatch.rb: an InputLoop host with
  # @output plus a @reline module exposing HISTORY.
  class Target
    include Rubik::REPL::InputLoop

    attr_reader :output

    def initialize(output)
      @output = output
      @interactive_prompt_loop = false
      @reline = Module.new
      @reline.const_set(:HISTORY, [])
    end

    def prepare_prompt_line(_heredoc_active) = ["rubik> ", false]
    def paste_clock = 1.0
    def paste_burst_eligible? = false
  end

  def setup
    # The rate limiter is process-global: reset it so each test observes the
    # first occurrence of its own key.
    Rubik::Log.reset_warn_once!
    # Issue #1376: keep persisted crash diagnostics in a per-test temp dir,
    # never the real ~/.rubik.
    @crash_dir = Dir.mktmpdir("rubik_ebadf_crash")
    @crash_path = File.join(@crash_dir, ".rubik", "crash.log")
    path = @crash_path
    Rubik::REPL::ConsoleIoErrors.define_singleton_method(:default_crash_log_path) { path }
  end

  def teardown
    Rubik::Log.reset_warn_once!
    Rubik::REPL::ConsoleIoErrors.singleton_class.remove_method(:default_crash_log_path)
    FileUtils.remove_entry(@crash_dir) if @crash_dir && File.exist?(@crash_dir)
  end

  def test_transient_classification_covers_console_handles_only
    [Errno::EBADF, Errno::EPIPE, Errno::EINVAL, IOError].each do |klass|
      assert Rubik::REPL::ConsoleIoErrors.transient?(klass.new("boom")), "#{klass} must be transient"
    end
    refute Rubik::REPL::ConsoleIoErrors.transient?(EOFError.new("end of file"))
    refute Rubik::REPL::ConsoleIoErrors.transient?(RuntimeError.new("real bug"))
    refute Rubik::REPL::ConsoleIoErrors.transient?(NoMethodError.new("typo"))
  end

  def test_log_once_is_rate_limited_and_returns_nil
    error = Errno::EBADF.new("Bad file descriptor")
    emitted = []
    Rubik::Log.stub(:warn, ->(subsystem, message) { emitted << [subsystem, message] }) do
      3.times { assert_nil Rubik::REPL::ConsoleIoErrors.log_once(:ebadf_test_key, error) }
    end

    assert_equal 1, emitted.size, "a console fault must be logged once, not once per prompt"
    assert_equal :repl, emitted.first.first
    assert_includes emitted.first.last, "Errno::EBADF"
    assert_includes emitted.first.last, "Bad file descriptor"
  end

  def test_describe_includes_header_and_bounded_backtrace
    error = RuntimeError.new("kaboom")
    error.set_backtrace((1..20).map { |i| "frame#{i}.rb:#{i}" })
    text = Rubik::REPL::ConsoleIoErrors.describe(error, frames: 3)
    lines = text.split("\n")

    assert_equal "RuntimeError: kaboom", lines.first
    assert_equal 4, lines.size
    assert_includes text, "frame3.rb:3"
    refute_includes text, "frame4.rb:4"
  end

  def test_describe_omits_trailing_colon_when_message_is_empty
    error = RuntimeError.new("")
    assert_equal "RuntimeError", Rubik::REPL::ConsoleIoErrors.describe(error, frames: 3)
  end

  def test_notice_write_swallows_transient_console_failure
    result = Rubik::REPL::ConsoleIoErrors.notice_write(:ebadf_notice) { raise Errno::EBADF, "Bad file descriptor" }

    assert_nil result
  end

  def test_notice_write_propagates_real_bugs
    assert_raises(RuntimeError) do
      Rubik::REPL::ConsoleIoErrors.notice_write(:ebadf_notice_bug) { raise "real bug" }
    end
  end

  def test_terminal_guard_notice_write_survives_stale_console
    output = BrokenOutput.new
    guard = Rubik::REPL::TerminalGuard.new(output: output, reline: SilentReline)

    assert guard.print_safe_notice("notice one", force: true)
    assert guard.print_safe_notice("notice two", force: true)
    refute_nil output.writes.find { |kind, _| kind == :puts },
               "the guard really attempted a write on the stale console"
  end

  def test_terminal_guard_notice_write_propagates_non_console_errors
    output = BrokenOutput.new(error: RuntimeError.new("real bug"))
    guard = Rubik::REPL::TerminalGuard.new(output: output, reline: SilentReline)

    assert_raises(RuntimeError) { guard.print_safe_notice("hello", force: true) }
  end

  def test_safe_readline_retries_transient_ebadf_then_recovers_prompt
    calls = 0
    restores = 0
    target = Target.new(StringIO.new)
    target.instance_variable_get(:@reline).define_singleton_method(:readline) do |*_args|
      calls += 1
      raise Errno::EBADF, "Bad file descriptor" if calls == 1

      "recovered"
    end

    warns = []
    out, = capture_io do
      Rubik::Log.stub(:warn, ->(subsystem, message) { warns << [subsystem, message] }) do
        Rubik::UI::InterruptHandler.stub(:restore_console_after_interrupt, -> { restores += 1 }) do
          assert_equal "recovered", target.safe_readline("rubik> ")
        end
      end
    end

    assert_equal 2, calls, "one transient failure then a successful read"
    assert_equal 1, restores, "editor reset between the two attempts"
    assert_equal 1, warns.size
    assert_equal :repl, warns.first.first
    assert_includes warns.first.last, "Errno::EBADF"
    assert_empty out, "a recovered prompt must not print an error line"
    assert_equal 6, File.readlines(@crash_path).size, "redacted header plus 5 bounded frames"
    assert_includes File.read(@crash_path), "console read attempt 1/3"
  end

  def test_safe_readline_exhausts_retries_prints_message_and_persists_backtrace
    calls = 0
    restores = 0
    error = Errno::EBADF.new("Bad file descriptor")
    error.set_backtrace((1..8).map { |i| "frame#{i}.rb:#{i}" })
    target = Target.new(BrokenOutput.new)
    target.instance_variable_get(:@reline).define_singleton_method(:readline) do |*_args|
      calls += 1
      raise error
    end

    warns = []
    result = nil
    out, = capture_io do
      Rubik::Log.stub(:warn, ->(subsystem, message) { warns << [subsystem, message] }) do
        Rubik::UI::InterruptHandler.stub(:restore_console_after_interrupt, -> { restores += 1 }) do
          result = target.safe_readline("rubik> ")
        end
      end
    end

    assert_equal Rubik::REPL::ConsoleIoErrors::CONSOLE_FAILED, result
    refute_nil result, "console failure must be distinct from nil/EOF"
    assert_equal 3, calls, "first read plus exactly 2 retries"
    assert_equal 3, restores, "editor reset between attempts and once before printing the give-up line"
    assert_equal 3, warns.size, "each failed attempt logged at warn level"
    warns.each_with_index do |(subsystem, message), index|
      assert_equal :repl, subsystem
      assert_includes message, "console read attempt #{index + 1}/3"
      assert_includes message, "Errno::EBADF: Bad file descriptor"
      assert_includes message, "frame1.rb:1"
    end

    assert_equal 1, out.lines.size, "one visible line on giving up"
    assert_includes out, "Errno::EBADF"
    assert_includes out, @crash_path

    crash = File.read(@crash_path)
    assert_equal 3, crash.scan("console read attempt ").size, "one bounded describe per failed attempt"
    assert_equal 19, crash.lines.size, "3 attempts x (header + 5 frames) plus final failure entry"
    assert_includes crash, "frame5.rb:5"
    refute_includes crash, "frame6.rb:6", "describe must bound the backtrace"
    assert_includes crash, "console read failed after 3 attempts"
  end

  def test_read_and_process_line_returns_console_failed_before_eof_handling
    target = Target.new(BrokenOutput.new)
    stopped = 0
    target.define_singleton_method(:stop) { stopped += 1 }
    target.instance_variable_get(:@reline).define_singleton_method(:readline) do |*_args|
      raise Errno::EBADF, "Bad file descriptor"
    end

    out, = capture_io do
      Rubik::Log.stub(:warn, ->(*_args) {}) do
        result = target.read_and_process_line([], nil, last_line_at: 1.0)
        assert_equal true, result[:stop]
        assert_equal true, result[:console_failed]
        assert_equal 0, stopped, "console failure must not silently go through handle_eof"
      end
    end

    assert_includes out, "Errno::EBADF"
  end

  def test_real_eof_still_stops_silently_without_crash_or_console_failed
    target = Target.new(StringIO.new)
    stopped = 0
    target.define_singleton_method(:stop) { |**_kwargs| stopped += 1 }
    target.define_singleton_method(:print_banner) { nil }
    target.instance_variable_get(:@reline).define_singleton_method(:readline) { |*_args| nil }

    result = nil
    out, = capture_io { result = target.read_and_process_line([], nil, last_line_at: 1.0) }

    assert_equal true, result[:stop]
    refute result[:console_failed], "Ctrl+D EOF must not be marked as a console failure"
    assert_equal 1, stopped
    assert_empty out
    refute File.exist?(@crash_path)

    out, = capture_io { assert_equal true, target.run_interactive }
    assert_empty out
    refute target.console_failed?
  end

  def test_non_transient_readline_error_still_raises_without_retries
    calls = 0
    target = Target.new(StringIO.new)
    target.instance_variable_get(:@reline).define_singleton_method(:readline) do |*_args|
      calls += 1
      raise "real bug"
    end

    assert_raises(RuntimeError) { target.safe_readline("rubik> ") }
    assert_equal 1, calls, "real bugs must not be retried or masked"
    refute File.exist?(@crash_path)
  end

  def test_crash_log_rotates_at_size_cap_and_redacts_secrets
    path = @crash_path
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "x" * 100)

    secret = "sk-ant-#{'a' * 30}"
    Rubik::REPL::ConsoleIoErrors.append_crash(secret, crash_path: path, max_bytes: 50)

    assert File.exist?("#{path}.1"), "oversized crash log rotated to .1"
    assert_equal "x" * 100, File.read("#{path}.1")
    fresh = File.read(path)
    assert_includes fresh, Rubik::Redactor::MASK_STRING
    refute_includes fresh, secret
  end

  def test_shell_exit_status_is_nonzero_only_on_console_failure
    temp_dir = Dir.mktmpdir("rubik_exit_status_test")
    temp_home = Dir.mktmpdir("rubik_exit_status_home")
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)
    reline = Module.new
    reline.const_set(:HISTORY, [])
    reline.define_singleton_method(:readline) { |*_args| raise Errno::EBADF, "Bad file descriptor" }
    shell = Rubik::REPL::Shell.new(config: config, output: StringIO.new, root_dir: temp_dir, reline: reline, terminal_guard: nil)
    shell.define_singleton_method(:print_banner) { nil }

    capture_io do
      Rubik::Log.stub(:warn, ->(*_args) {}) { shell.run }
    end

    assert_equal 1, shell.exit_status
    assert shell.console_failed?
  ensure
    shell&.stop
    FileUtils.remove_entry(temp_dir) if temp_dir && File.exist?(temp_dir)
    FileUtils.remove_entry(temp_home) if temp_home && File.exist?(temp_home)
  end

  def test_prompt_loop_reports_console_failure_on_ebadf_outside_safe_readline
    target = Target.new(StringIO.new)
    target.define_singleton_method(:prepare_prompt_line) { |_h| raise Errno::EBADF, "Bad file descriptor" }
    warned = []
    errors = []
    out, = capture_io do
      Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
        Rubik::Log.stub(:error, ->(subsystem, message) { errors << [subsystem, message] }) do
          result = target.read_and_process_line([], nil, last_line_at: 1.0)
          assert_equal true, result[:stop]
          assert_equal true, result[:console_failed]
          assert_equal [], result[:buffer]
          assert_nil result[:delimiter]
        end
      end
    end

    assert_equal 1, warned.size, "a console fault must be logged once, not once per prompt"
    assert_empty errors, "a transient console failure must never be reported as a REPL error"
    assert_equal 1, out.lines.size, "one visible give-up line"
    assert_includes out, "Errno::EBADF"
    assert_includes out, @crash_path
    crash = File.read(@crash_path)
    assert_includes crash, "console read attempt 1/1"
    assert_includes crash, "console read failed after 1 attempt"
  end

  def test_prompt_loop_does_not_widen_transient_handling_to_real_bugs
    target = Target.new(StringIO.new)
    target.define_singleton_method(:prepare_prompt_line) { |_h| raise "real bug" }
    errors = []
    result = nil
    capture_io do
      result = Rubik::Log.stub(:error, ->(subsystem, message) { errors << [subsystem, message] }) do
        target.read_and_process_line([], nil, last_line_at: 1.0)
      end
    end

    assert_equal false, result[:stop]
    refute result[:console_failed]
    assert_equal 1, errors.size
    assert_includes errors.first.last, "RuntimeError: real bug"
    refute File.exist?(@crash_path)
  end

  def test_shell_exit_status_is_nonzero_on_ebadf_outside_safe_readline
    temp_dir = Dir.mktmpdir("rubik_exit_status_prepare_test")
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: @crash_dir)
    reline = Module.new
    reline.const_set(:HISTORY, [])
    shell = Rubik::REPL::Shell.new(config: config, output: StringIO.new, root_dir: temp_dir, reline: reline, terminal_guard: nil)
    shell.define_singleton_method(:print_banner) { nil }
    shell.define_singleton_method(:prepare_prompt_line) { |_heredoc| raise Errno::EBADF, "Bad file descriptor" }

    capture_io do
      Rubik::Log.stub(:warn, ->(*_args) {}) { shell.run }
    end

    assert_equal 1, shell.exit_status
    assert shell.console_failed?
  ensure
    shell&.stop
    FileUtils.remove_entry(temp_dir) if temp_dir && File.exist?(temp_dir)
  end

  def test_turn_execution_ioerror_is_not_swallowed_as_console_error
    logged = []
    result = Rubik::Log.stub(:error, ->(subsystem, message) { logged << [subsystem, message] }) do
      target = Target.new(BrokenOutput.new)
      target.define_singleton_method(:safe_readline) { |*_args, **_kwargs| "hello" }
      target.define_singleton_method(:execute_input) { |_text| raise IOError, "socket closed" }
      target.read_and_process_line([], nil, last_line_at: 1.0)
    end

    assert_equal false, result[:stop]
    assert_equal 1, logged.size
    assert_equal :repl, logged.first.first
    assert_includes logged.first.last, "IOError: socket closed"
  end

  # Minimal Confirmations host with interactive_input? enabled.
  class ConfirmationTarget
    include Rubik::REPL::Confirmations

    def initialize(output:, reline:)
      @output = output
      @reline = reline
      @ui_theme = nil
      @terminal_guard = nil
      @runtime_manager = nil
    end

    def interactive_input? = true
  end

  # Minimal PasteSupport host WITHOUT safe_readline so the fallback path runs.
  class PasteTarget
    include Rubik::REPL::PasteSupport

    def initialize(output:, reline:)
      @output = output
      @reline = reline
      @terminal_guard = nil
    end
  end

  def test_confirmation_readline_returns_default_on_transient_error
    reline = Object.new
    reline.define_singleton_method(:readline) { |*_args| raise Errno::EBADF, "Bad file descriptor" }
    target = ConfirmationTarget.new(output: BrokenOutput.new, reline: reline)

    warned = []
    answer = Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
      [target.ask_yes_no("Continue?", default: "y"), target.ask_yes_no("Continue?", default: "n")]
    end

    assert_equal ["y", "n"], answer
    assert_equal 1, warned.size, "stale confirmation readline must log once"
    assert_equal :repl, warned.first.first
    assert_includes warned.first.last, "Errno::EBADF"
  end

  def test_confirmation_readline_propagates_non_transient_error
    reline = Object.new
    reline.define_singleton_method(:readline) { |*_args| raise "real bug" }
    target = ConfirmationTarget.new(output: BrokenOutput.new, reline: reline)

    assert_raises(RuntimeError) { target.ask_yes_no("Continue?", default: "n") }
  end

  def test_confirmation_interrupt_echo_survives_stale_console
    reline = Object.new
    reline.define_singleton_method(:readline) { |*_args| raise Interrupt }
    output = BrokenOutput.new(error: Errno::EPIPE.new("Broken pipe"))
    target = ConfirmationTarget.new(output: output, reline: reline)

    warned = []
    answer = Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
      target.ask_yes_no("Continue?", default: "n")
    end

    assert_equal "n", answer
    assert_equal 1, warned.size
    assert_includes warned.first.last, "Errno::EPIPE"
    refute_nil(output.writes.find { |kind, _| kind == :puts })
  end

  def test_paste_banner_and_fallback_readline_survive_transient_console_errors
    output = BrokenOutput.new(error: Errno::EBADF.new("Bad file descriptor"))
    lines = ["first line"]
    reline = Object.new
    reline.define_singleton_method(:readline) do |*_args|
      line = lines.shift
      raise Errno::EBADF, "Bad file descriptor" if line.nil?

      line
    end
    target = PasteTarget.new(output: output, reline: reline)

    warned = []
    text = Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
      target.read_paste_block
    end

    assert_equal "first line", text
    assert_equal 2, warned.size, "banner and fallback readline each log once under their own keys"
    refute_nil(output.writes.find { |kind, _| kind == :puts })
  end

  def test_paste_fallback_readline_propagates_non_transient_error
    output = StringIO.new
    reline = Object.new
    reline.define_singleton_method(:readline) { |*_args| raise "real bug" }
    target = PasteTarget.new(output: output, reline: reline)

    assert_raises(RuntimeError) { target.read_paste_block }
  end

  def test_handle_eof_multiline_cancel_notice_survives_stale_console
    output = BrokenOutput.new(error: Errno::EBADF.new("Bad file descriptor"))
    target = Target.new(output)

    warned = []
    result = Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
      target.handle_eof(["draft"], "EOF")
    end

    assert_equal({ stop: false, buffer: [], delimiter: nil }, result)
    assert_equal 1, warned.size
    assert_includes warned.first.last, "Errno::EBADF"
    refute_nil(output.writes.find { |kind, _| kind == :puts })
  end

  def test_submit_mixed_bang_block_refusal_survives_stale_console
    output = BrokenOutput.new(error: Errno::EPIPE.new("Broken pipe"))
    target = Target.new(output)
    target.define_singleton_method(:execute_input) { |_text| flunk "mixed bang block must not execute" }

    warned = []
    Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
      target.submit_interactive_prompt("!status\njust prose")
    end

    assert_equal 1, warned.size
    assert_includes warned.first.last, "Errno::EPIPE"
    refute_nil(output.writes.find { |kind, _| kind == :puts })
  end

  def test_prompt_loop_logs_real_bugs_once_with_class_and_message
    logged = []
    result = Rubik::Log.stub(:error, ->(subsystem, message) { logged << [subsystem, message] }) do
      target = Target.new(BrokenOutput.new)
      target.define_singleton_method(:safe_readline) { |*_args, **_kwargs| raise "real bug" }
      target.read_and_process_line([], nil, last_line_at: 1.0)
    end

    assert_equal false, result[:stop]
    assert_equal 1, logged.size
    assert_equal :repl, logged.first.first
    assert_includes logged.first.last, "prompt loop error:"
    assert_includes logged.first.last, "RuntimeError: real bug"
  end

  # Diagnostics must never decide control flow: a broken logger, redactor or
  # crash path still yields the same retry/give-up outcome.
  def test_report_failure_survives_raising_log_warn
    calls = 0
    target = Target.new(StringIO.new)
    target.instance_variable_get(:@reline).define_singleton_method(:readline) do |*_args|
      calls += 1
      raise Errno::EBADF, "Bad file descriptor"
    end

    result = nil
    out, = capture_io do
      result = Rubik::Log.stub(:warn, ->(*_args) { raise "logger down" }) { target.safe_readline("rubik> ") }
    end

    assert_equal Rubik::REPL::ConsoleIoErrors::CONSOLE_FAILED, result
    assert_equal 3, calls, "a failing logger must not abort the retry loop"
    assert_includes out, "[Rubik] Console read failed"
    assert_includes File.read(@crash_path), "console read failed after 3 attempts"
  end

  def test_report_failure_survives_raising_redactor
    calls = 0
    target = Target.new(StringIO.new)
    target.instance_variable_get(:@reline).define_singleton_method(:readline) do |*_args|
      calls += 1
      raise Errno::EBADF, "Bad file descriptor"
    end

    result = nil
    out, = capture_io do
      result = Rubik::Redactor.stub(:redact, ->(*_args) { raise "redactor down" }) do
        target.safe_readline("rubik> ")
      end
    end

    assert_equal Rubik::REPL::ConsoleIoErrors::CONSOLE_FAILED, result
    assert_equal 3, calls
    assert_includes out, "[Rubik] Console read failed"
  end

  def test_report_failure_survives_unwritable_crash_path
    FileUtils.mkdir_p(@crash_path) # a directory where the crash file would go
    calls = 0
    target = Target.new(StringIO.new)
    target.instance_variable_get(:@reline).define_singleton_method(:readline) do |*_args|
      calls += 1
      raise Errno::EBADF, "Bad file descriptor"
    end

    result = nil
    out, = capture_io do
      Rubik::Log.stub(:warn, ->(*_args) {}) { result = target.safe_readline("rubik> ") }
    end

    assert_equal Rubik::REPL::ConsoleIoErrors::CONSOLE_FAILED, result
    assert_equal 3, calls
    assert_equal 1, out.lines.size, "one visible give-up line even when the crash path is unusable"
    assert_includes out, "[Rubik] Console read failed"
  end

  def test_safe_readline_continues_when_restore_raises
    calls = 0
    restores = 0
    target = Target.new(StringIO.new)
    target.instance_variable_get(:@reline).define_singleton_method(:readline) do |*_args|
      calls += 1
      raise Errno::EBADF, "Bad file descriptor" if calls == 1

      "recovered"
    end

    result = Rubik::Log.stub(:warn, ->(*_args) {}) do
      Rubik::UI::InterruptHandler.stub(:restore_console_after_interrupt, lambda {
        restores += 1
        raise "restore failed"
      }) { target.safe_readline("rubik> ") }
    end

    assert_equal "recovered", result
    assert_equal 2, calls, "a failed restore must not skip the remaining attempts"
    assert_equal 1, restores
  end

  def test_collect_paste_burst_does_not_submit_partial_lines_on_console_failure
    target = Target.new(StringIO.new)
    target.define_singleton_method(:paste_burst_eligible?) { true }
    target.define_singleton_method(:paste_line_fast?) { |_last, _now| true }
    submitted = []
    target.define_singleton_method(:submit_interactive_prompt) { |text| submitted << text }
    lines = ["first", "second", Rubik::REPL::ConsoleIoErrors::CONSOLE_FAILED]
    target.define_singleton_method(:safe_readline) { |*_args, **_kwargs| lines.shift }

    result = target.collect_paste_burst("start")

    assert_equal true, result[:console_failed]
    assert_equal true, result[:stop]
    assert_empty submitted, "partial pasted lines must not be submitted after a console failure"
  end

  def test_read_paste_block_returns_console_failed_on_sentinel
    target = PasteTarget.new(output: StringIO.new, reline: Object.new)
    target.define_singleton_method(:safe_readline) { |*_args, **_kwargs| Rubik::REPL::ConsoleIoErrors::CONSOLE_FAILED }

    assert_equal Rubik::REPL::ConsoleIoErrors::CONSOLE_FAILED, target.read_paste_block
  end

  def test_run_paste_mode_propagates_console_failed_status
    target = Target.new(StringIO.new)
    target.define_singleton_method(:read_paste_block) { Rubik::REPL::ConsoleIoErrors::CONSOLE_FAILED }

    result = target.run_paste_mode

    assert_equal true, result[:console_failed]
    assert_equal true, result[:stop]
  end

  def test_read_restored_prompt_transient_propagates_within_read_attempt_cap
    restored_calls = 0
    readline_calls = 0
    target = Target.new(StringIO.new)
    target.instance_variable_set(:@prompt_restore, "edited line")
    reline = target.instance_variable_get(:@reline)
    reline.define_singleton_method(:pre_input_hook) { nil }
    reline.define_singleton_method(:pre_input_hook=) { |_hook| nil }
    reline.define_singleton_method(:readmultiline) do |*_args|
      restored_calls += 1
      raise Errno::EBADF, "Bad file descriptor"
    end
    reline.define_singleton_method(:readline) do |*_args|
      readline_calls += 1
      "edited line"
    end

    result = nil
    out, = capture_io do
      Rubik::Log.stub(:warn, ->(*_args) {}) { result = target.safe_readline("rubik> ") }
    end

    assert_equal "edited line", result
    assert_equal 1, restored_calls
    assert_equal 1, readline_calls
    assert_operator restored_calls + readline_calls, :<=, Rubik::REPL::ConsoleIoErrors::MAX_READ_ATTEMPTS
    assert_empty out
    assert_equal 1, File.read(@crash_path).scan("console read attempt ").size
  end

  def test_safe_readline_attempt_two_eof_returns_nil_without_giving_up
    calls = 0
    target = Target.new(StringIO.new)
    target.instance_variable_get(:@reline).define_singleton_method(:readline) do |*_args|
      calls += 1
      raise Errno::EBADF, "Bad file descriptor" if calls == 1

      nil
    end

    result = :unset
    out, = capture_io do
      Rubik::Log.stub(:warn, ->(*_args) {}) { result = target.safe_readline("rubik> ") }
    end

    assert_nil result
    assert_equal 2, calls
    assert_empty out, "an EOF on attempt 2 is not a console failure"
    crash = File.read(@crash_path)
    assert_equal 1, crash.scan("console read attempt ").size
    refute_includes crash, "console read failed"
  end
end
