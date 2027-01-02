# frozen_string_literal: true

require_relative "../test_helper"

class TestInterruptHandler < Minitest::Test
  # Private line-editor / console-gate resets are owned by REPL::RelineAdapter;
  # this module only installs/restores the SIGINT trap and delegates console
  # restoration to the adapter wired by the composition root.

  def test_install_and_restore_signal_trap
    original_handler = Signal.trap("INT", "DEFAULT")
    begin
      installed_handler = Rubik::UI::InterruptHandler.install
      current_handler = Signal.trap("INT", "DEFAULT")

      Rubik::UI::InterruptHandler.restore(installed_handler)

      assert_kind_of Proc, current_handler
      assert_raises(Interrupt) { current_handler.call }
    ensure
      Signal.trap("INT", original_handler)
    end
  end

  def test_with_handler_runs_block_and_restores
    restored_called = false
    original_handler = Signal.trap("INT", "DEFAULT")

    Rubik::UI::InterruptHandler.stub(:restore_console_after_interrupt, -> { restored_called = true }) do
      Rubik::UI::InterruptHandler.with_handler do
        # Inside block
      end
    end

    assert restored_called, "with_handler must invoke restore_console_after_interrupt in ensure"
  ensure
    Signal.trap("INT", original_handler)
  end

  def test_restore_console_after_interrupt_delegates_to_configured_adapter
    previous = Rubik::UI::InterruptHandler.console_adapter
    resets = 0
    adapter = Object.new
    adapter.define_singleton_method(:reset_after_interrupt) { resets += 1 }
    Rubik::UI::InterruptHandler.console_adapter = adapter
    begin
      Rubik::UI::InterruptHandler.restore_console_after_interrupt
      assert_equal 1, resets
    ensure
      Rubik::UI::InterruptHandler.console_adapter = previous
    end
  end

  # Unregistered fallback (headless/embedder processes); composition roots
  # (bin/rubik connect via RelineAdapter.register_if_unset, REPL::Shell) wire an
  # adapter before any prompt runs so real console restore is never a no-op.
  def test_restore_console_after_interrupt_without_adapter_is_a_noop
    previous = Rubik::UI::InterruptHandler.console_adapter
    Rubik::UI::InterruptHandler.console_adapter = nil
    assert_nil Rubik::UI::InterruptHandler.restore_console_after_interrupt
  ensure
    Rubik::UI::InterruptHandler.console_adapter = previous
  end
end
