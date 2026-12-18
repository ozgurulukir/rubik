# frozen_string_literal: true

require_relative "../test_helper"

class TestInterruptHandler < Minitest::Test
  # White-box coupling is deliberate: the module under test repairs Reline's
  # private buffer ivars after an interrupt, and Reline is a third-party gem
  # we cannot add test doors to. The production code reaches those ivars via
  # instance_variable_get/set, so the tests mirror that internal layout.

  # Stage-and-restore shim for Reline::IOGate's internal buffers (see the
  # white-box note above): stages the given broken buffer state and returns
  # the saved prior state for the caller's ensure block. UNSET omits the
  # ivar entirely; passing nil stages an explicit nil (a distinct case the
  # production is_a?(Array) guard must tolerate).
  UNSET = Object.new.freeze

  def stage_iogate_buffers(io, output_buf: UNSET, input_buf: UNSET, hsg: UNSET)
    saved = {
      output_buf: io.instance_variable_defined?(:@output_buf) ? io.instance_variable_get(:@output_buf) : nil,
      input_buf: io.instance_variable_defined?(:@input_buf) ? io.instance_variable_get(:@input_buf) : nil,
      hsg: io.instance_variable_defined?(:@hsg) ? io.instance_variable_get(:@hsg) : nil
    }
    io.instance_variable_set(:@output_buf, output_buf) unless output_buf.equal?(UNSET)
    io.instance_variable_set(:@input_buf, input_buf) unless input_buf.equal?(UNSET)
    io.instance_variable_set(:@hsg, hsg) unless hsg.equal?(UNSET)
    saved
  end

  def restore_iogate_buffers(io, saved, include_hsg: false)
    io.instance_variable_set(:@output_buf, saved[:output_buf]) if saved[:output_buf]
    io.instance_variable_set(:@input_buf, saved[:input_buf]) if saved[:input_buf]
    io.instance_variable_set(:@hsg, saved[:hsg]) if include_hsg && saved[:hsg]
  end

  # --- Handler Lifecycle Tests ---

  def test_install_and_restore_signal_trap
    original_handler = Signal.trap("INT", "DEFAULT")
    begin
      installed_handler = Rubik::REPL::InterruptHandler.install
      current_handler = Signal.trap("INT", "DEFAULT")

      Rubik::REPL::InterruptHandler.restore(installed_handler)

      assert_kind_of Proc, current_handler
      assert_raises(Interrupt) { current_handler.call }
    ensure
      Signal.trap("INT", original_handler)
    end
  end

  def test_with_handler_runs_block_and_restores
    restored_called = false
    original_handler = Signal.trap("INT", "DEFAULT")

    Rubik::REPL::InterruptHandler.stub(:restore_console_after_interrupt, -> { restored_called = true }) do
      Rubik::REPL::InterruptHandler.with_handler do
        # Inside block
      end
    end

    assert restored_called, "with_handler must invoke restore_console_after_interrupt in ensure"
  ensure
    Signal.trap("INT", original_handler)
  end

  # --- Line Editor Reset Arity Chain & Fallbacks ---

  def test_restore_console_line_editor_reset_with_encoding_kwarg
    calls = []
    fake_le = Object.new
    fake_le.define_singleton_method(:reset) do |prompt = "", encoding: Encoding.default_external|
      calls << { prompt: prompt, encoding: encoding }
    end

    Reline.stub(:line_editor, fake_le) do
      Rubik::REPL::InterruptHandler.restore_console_after_interrupt
    end

    assert_equal 1, calls.size
    assert_equal "", calls.first[:prompt]
    refute_nil calls.first[:encoding]
  end

  def test_restore_console_line_editor_fallback_to_positional_string
    calls = []
    fake_le = Object.new
    fake_le.define_singleton_method(:reset) do |*args, **kwargs|
      raise ArgumentError, "unknown keyword: :encoding" if kwargs.any?

      calls << args
    end

    Reline.stub(:line_editor, fake_le) do
      Rubik::REPL::InterruptHandler.restore_console_after_interrupt
    end

    assert_equal 1, calls.size
    assert_equal [""], calls.first
  end

  def test_restore_console_line_editor_fallback_to_no_args
    calls = []
    fake_le = Object.new
    fake_le.define_singleton_method(:reset) do |*args, **kwargs|
      raise ArgumentError, "wrong number of arguments" if kwargs.any? || args.any?

      calls << :reset_called
    end

    Reline.stub(:line_editor, fake_le) do
      Rubik::REPL::InterruptHandler.restore_console_after_interrupt
    end

    assert_equal [:reset_called], calls
  end

  def test_restore_console_line_editor_fallback_to_reset_line
    calls = []
    fake_le = Object.new
    fake_le.define_singleton_method(:reset_line) do
      calls << :reset_line_called
    end

    Reline.stub(:line_editor, fake_le) do
      Rubik::REPL::InterruptHandler.restore_console_after_interrupt
    end

    assert_equal [:reset_line_called], calls
  end

  def test_restore_console_handles_line_editor_exception_gracefully
    fake_le = Object.new
    fake_le.define_singleton_method(:reset) do |*_args, **_kwargs|
      raise StandardError, "line editor reset crash"
    end

    Reline.stub(:line_editor, fake_le) do
      Rubik::REPL::InterruptHandler.restore_console_after_interrupt
    end
  end

  # --- IOGate Buffer Purging ---

  def test_restore_console_clears_iogate_buffers_and_hsg
    return unless defined?(Reline::IOGate) && Reline::IOGate

    io = Reline::IOGate
    # Justified white-box pokes (kept): staging and asserting Reline's private
    # buffer ivars — see the file-header note.
    saved = stage_iogate_buffers(io, output_buf: ["\e[2J", "a", "b"], input_buf: [3, 4, 13], hsg: 55_296)

    begin
      Rubik::REPL::InterruptHandler.restore_console_after_interrupt

      assert_empty io.instance_variable_get(:@output_buf), "output buffer must be cleared"
      assert_empty io.instance_variable_get(:@input_buf), "input buffer must be cleared"
      assert_nil io.instance_variable_get(:@hsg), "hsg state must be set to nil"
    ensure
      restore_iogate_buffers(io, saved, include_hsg: true)
    end
  end

  def test_restore_console_iogate_non_array_buffers
    return unless defined?(Reline::IOGate) && Reline::IOGate

    io = Reline::IOGate
    # Justified white-box pokes (kept): see the file-header note.
    saved = stage_iogate_buffers(io, output_buf: "not an array", input_buf: nil)

    begin
      Rubik::REPL::InterruptHandler.restore_console_after_interrupt
    ensure
      restore_iogate_buffers(io, saved)
    end
  end

  # --- Top-Level Edge Cases ---

  def test_restore_console_when_line_editor_nil
    Reline.stub(:line_editor, nil) do
      Rubik::REPL::InterruptHandler.restore_console_after_interrupt
    end
  end

  def test_restore_console_swallows_top_level_standard_error
    Reline.stub(:respond_to?, ->(_method) { raise StandardError, "Catastrophic reline error" }) do
      Rubik::REPL::InterruptHandler.restore_console_after_interrupt
    end
  end
end
