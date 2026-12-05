# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/repl/shell"

# Issue #756: a Ctrl+C landing while the exit path's ensure runs Shell#stop
# must not skip the remaining teardown steps (runtime disposal, subagent
# shutdown, LSP/MCP stop, ambient-handle reset). The signal is deferred like
# Context#drain_inverses; a bare stop call re-raises it after teardown, and
# stop running under an in-flight exception never replaces that exception.
class TestShellStop < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_shell_stop")
    @previous_shell = Rubik.current_shell
    @previous_runtime_manager = Rubik.runtime_manager
  end

  def teardown
    Rubik.current_shell = @previous_shell
    Rubik.runtime_manager = @previous_runtime_manager
    FileUtils.remove_entry(@temp_dir) if File.directory?(@temp_dir)
  end

  def build_shell
    shell = Rubik::REPL::Shell.new(
      config: Rubik::Config.new(root_dir: @temp_dir),
      output: StringIO.new,
      root_dir: @temp_dir
    )
    shell.instance_variable_set(:@running, true)
    shell
  end

  def test_interrupt_during_stop_still_completes_remaining_teardown_steps
    shell = build_shell
    steps = []
    shell.runtime_manager.define_singleton_method(:dispose!) do
      steps << :runtime_disposal
      raise Interrupt, "second ctrl-c"
    end
    shell.lsp_manager.define_singleton_method(:stop_all) { steps << :lsp }
    shell.mcp_manager.define_singleton_method(:stop_all) { steps << :mcp }

    error = assert_raises(Interrupt) { shell.stop }
    assert_equal "second ctrl-c", error.message

    assert_equal [:runtime_disposal, :lsp, :mcp], steps,
                 "a deferred Interrupt must not skip the teardown steps after it"
    refute shell.running?, "the ambient running flag must reset despite the Interrupt"
    refute_equal shell, Rubik.current_shell, "the ambient shell handle must reset despite the Interrupt"
    refute_equal shell.runtime_manager, Rubik.runtime_manager,
                 "the ambient runtime handle must reset despite the Interrupt"
  end

  def test_interrupt_during_stop_does_not_replace_an_in_flight_exception
    shell = build_shell
    steps = []
    shell.runtime_manager.define_singleton_method(:dispose!) do
      steps << :runtime_disposal
      raise Interrupt, "second ctrl-c"
    end
    shell.lsp_manager.define_singleton_method(:stop_all) { steps << :lsp }

    in_flight = nil
    begin
      begin
        raise "original failure"
      ensure
        shell.stop(unwinding: true)
      end
    rescue RuntimeError => e
      in_flight = e
    end

    assert_equal "original failure", in_flight.message,
                 "stop under an in-flight exception must not replace it with the deferred Interrupt"
    assert_equal [:runtime_disposal, :lsp], steps,
                 "teardown must still complete when the deferred signal is suppressed by the in-flight exception"
    refute shell.running?
  end

  def test_standard_error_from_a_step_neither_skips_remaining_steps_nor_replaces_in_flight_exception
    shell = build_shell
    steps = []
    shell.runtime_manager.define_singleton_method(:dispose!) do
      steps << :runtime_disposal
      raise ArgumentError, "cleanup bug"
    end
    shell.lsp_manager.define_singleton_method(:stop_all) { steps << :lsp }

    in_flight = nil
    begin
      begin
        raise "original failure"
      ensure
        shell.stop(unwinding: true)
      end
    rescue RuntimeError => e
      in_flight = e
    end

    assert_equal "original failure", in_flight.message
    assert_equal [:runtime_disposal, :lsp], steps
    refute shell.running?
  end

  # Issue #785: `$!` is non-nil for the whole dynamic extent of a rescue, so
  # answering "in flight?" with it swallowed a deferred signal whenever stop
  # was called from a rescue body that would then return normally.
  def test_deferred_signal_is_raised_when_stop_runs_from_a_rescue_body
    shell = build_shell
    steps = []
    shell.runtime_manager.define_singleton_method(:dispose!) do
      steps << :runtime_disposal
      raise Interrupt, "second ctrl-c"
    end
    shell.lsp_manager.define_singleton_method(:stop_all) { steps << :lsp }

    begin
      raise "handled elsewhere"
    rescue RuntimeError
      error = assert_raises(Interrupt) { shell.stop }
      assert_equal "second ctrl-c", error.message,
                   "a handled rescue must not suppress the deferred signal"
    end

    assert_equal [:runtime_disposal, :lsp], steps,
                 "the deferred signal must be raised only after every teardown step ran"
    refute shell.running?
  end
end
