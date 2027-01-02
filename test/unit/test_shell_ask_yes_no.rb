# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

class TestShellAskYesNo < Minitest::Test
  FakeTTYInput = Object.new
  def FakeTTYInput.tty?
    true
  end

  # Non-StringIO output without test_capture? -> counts as interactive
  QuietOutput = Object.new
  def QuietOutput.puts(*); end
  def QuietOutput.print(*); end

  def build_shell(reline:, input: FakeTTYInput, output: QuietOutput, terminal_guard: nil)
    cfg_dir = Dir.mktmpdir("rubik_yn")
    home = Dir.mktmpdir("rubik_yn_home")
    shell = Rubik::REPL::Shell.new(
      config: Rubik::Config.new(root_dir: cfg_dir, home_dir: home),
      output: output, input: input, reline: reline, root_dir: cfg_dir,
      terminal_guard: terminal_guard
    )
    [shell, cfg_dir, home]
  end

  def teardown
    @shell&.stop
    FileUtils.remove_entry(@d1) if @d1 && File.exist?(@d1)
    FileUtils.remove_entry(@d2) if @d2 && File.exist?(@d2)
  end

  def with_env(key, value)
    old = ENV.fetch(key, nil)
    value ? ENV[key] = value : ENV.delete(key)
    yield
  ensure
    old ? ENV[key] = old : ENV.delete(key)
  end

  def test_non_interactive_short_circuits_to_default_without_reading
    reads = []
    fake_reline = Object.new
    fake_reline.define_singleton_method(:readline) do |*a|
      reads << a
      "z"
    end
    @shell, @d1, @d2 = build_shell(reline: fake_reline, input: $stdin, output: StringIO.new)
    # RUBIK_TEST=1 is set by test_helper and StringIO output -> non-interactive
    assert_equal "n", @shell.ask_yes_no("Devam?", default: "n")
    assert_equal "y", @shell.ask_yes_no("Plan?", default: "y")
    assert_empty reads, "must not read input in non-interactive mode"
  end

  def test_interactive_reads_via_reline_and_normalizes_answer
    prompts = []
    fake_reline = Object.new
    fake_reline.define_singleton_method(:readline) do |p, _hist|
      prompts << p
      "  Yes\n"
    end
    @shell, @d1, @d2 = build_shell(reline: fake_reline)
    with_env("RUBIK_TEST", nil) do
      assert_equal "yes", @shell.ask_yes_no("Devam edilsin mi?", default: "n")
      assert_equal "Devam edilsin mi? [y/N]: ", prompts.last
    end
  end

  def test_interrupt_during_prompt_returns_default_and_does_not_raise
    fake_reline = Object.new
    fake_reline.define_singleton_method(:readline) { |_p, _h| raise Interrupt }
    @shell, @d1, @d2 = build_shell(reline: fake_reline, output: QuietOutput)
    with_env("RUBIK_TEST", nil) do
      assert_equal "n", @shell.ask_yes_no("X?", default: "n")
    end
  end

  def test_eof_returns_default
    fake_reline = Object.new
    fake_reline.define_singleton_method(:readline) { |_p, _h| nil }
    @shell, @d1, @d2 = build_shell(reline: fake_reline)
    with_env("RUBIK_TEST", nil) do
      assert_equal "y", @shell.ask_yes_no("Plan?", default: "y")
    end
  end

  def test_bare_enter_selects_default_answer
    # The [Y/n] hint promises Enter = default; an empty line must not
    # fall through as "" (which call sites treat as "no").
    fake_reline = Object.new
    fake_reline.define_singleton_method(:readline) { |_p, _h| "\n" }
    @shell, @d1, @d2 = build_shell(reline: fake_reline)
    with_env("RUBIK_TEST", nil) do
      assert_equal "y", @shell.ask_yes_no("Plan?", default: "y")
      assert_equal "n", @shell.ask_yes_no("Devam?", default: "n")
    end
  end

  def test_plain_terminal_fallback_reads_under_the_guard
    # #684: NO_COLOR (or any non-color theme) takes the classic Reline line
    # prompt. It must still enter with_reading so async notices clear and
    # redisplay the line instead of landing before the cursor.
    reads = []
    guard = Object.new
    guard.define_singleton_method(:with_reading) do |&block|
      reads << :with_reading
      block.call
    end
    fake_reline = Object.new
    fake_reline.define_singleton_method(:readline) { |_p, _h| "y" }
    @shell, @d1, @d2 = build_shell(reline: fake_reline, output: QuietOutput, terminal_guard: guard)
    @shell.instance_variable_set(:@ui_theme, Object.new.tap { |t| t.define_singleton_method(:color?) { false } })
    with_env("RUBIK_TEST", nil) do
      assert_equal "y", @shell.ask_yes_no("Apply?", default: "n")
    end
    assert_equal [:with_reading], reads, "fallback readline must run inside the terminal guard"
  end

  # Issue #754 (2): the plain-terminal confirmation read sat inside
  # with_reading with an empty buffer — exactly the state wake! would treat
  # as idle, except with_collecting defers the signal. A wake-worthy event
  # arriving while the y/n question was on screen must not auto-answer the
  # spurious default (the !plan approval, !plugin delete and the boot wizard
  # ask all default to "n": a spurious DECLINE, never an approval). The
  # notice must stay queued for the next regular prompt.
  def test_wake_during_confirmation_waits_for_the_next_regular_prompt
    on_read = nil
    fake_reline = Object.new
    fake_reline.define_singleton_method(:line_buffer) { "" }
    fake_reline.define_singleton_method(:readline) do |_p, _h|
      on_read&.call # the kworker stand-in: the event lands while blocked
      ""
    end
    guard = Rubik::REPL::TerminalGuard.new(output: StringIO.new, reline: fake_reline)
    @shell, @d1, @d2 = build_shell(reline: fake_reline, output: QuietOutput, terminal_guard: guard)
    @shell.instance_variable_set(:@running, true)
    @shell.instance_variable_set(:@replaying, false)
    on_read = -> { @shell.handle_subagent_event(:subagent_completed, { id: "sub-9", role: "Tester", state: :completed }) }

    with_env("RUBIK_TEST", nil) do
      assert_equal "n", @shell.ask_yes_no("Apply the plan?", default: "n")
    end

    assert @shell.pending_wake_notices?, "the wake must wait for the next regular prompt"
  end

  # A late WakeSignal (raised just before @collecting began) must never be
  # consumed as a confirmation default: re-ask the same prompt and use the
  # user's answer, with no exception propagating to the prompt loop.
  def test_late_wake_signal_is_not_consumed_as_confirmation_default
    prompts = []
    fake_reline = Object.new
    fake_reline.define_singleton_method(:readline) do |p, _h|
      prompts << p
      raise Rubik::REPL::WakeSignal if prompts.size == 1

      "y"
    end
    @shell, @d1, @d2 = build_shell(reline: fake_reline, output: QuietOutput)

    with_env("RUBIK_TEST", nil) do
      assert_equal "y", @shell.ask_yes_no("Apply the plan?", default: "n")
    end
    assert_equal 2, prompts.size, "the late wake must re-ask the same prompt, not auto-select the default"
    assert_equal prompts[0], prompts[1]
  end

  def test_late_wake_signal_re_asks_the_color_keypress_prompt
    presses = 0
    fake_prompt = Object.new
    fake_prompt.define_singleton_method(:keypress) do |_question|
      presses += 1
      raise Rubik::REPL::WakeSignal if presses == 1

      "y"
    end
    @shell, @d1, @d2 = build_shell(reline: Object.new, output: QuietOutput)
    @shell.instance_variable_set(:@ui_theme, Object.new.tap do |t|
      t.define_singleton_method(:color?) { true }
      t.define_singleton_method(:paint) { |text, _style| text }
    end)

    with_env("RUBIK_TEST", nil) do
      result = Rubik::UI::Capability.stub(:interactive?, true) do
        Rubik::UI::Approvals.stub(:build_prompt, fake_prompt) do
          @shell.ask_yes_no("Apply the plan?", default: "n")
        end
      end
      assert_equal "y", result
    end
    assert_equal 2, presses, "the keypress path must also re-ask on a late WakeSignal"
  end

  # The collecting contract, pinned on the guard surface: the confirmation
  # read must mark the guard collecting (wrapping the reading state), the
  # same shield paste collection and the restored-prompt read use. Guards
  # without with_collecting keep working (plain with_reading).
  def test_confirmation_read_is_marked_collecting_for_the_wake
    calls = []
    guard = Object.new
    guard.define_singleton_method(:with_reading) do |&b|
      calls << :reading
      b.call
    end
    guard.define_singleton_method(:with_collecting) do |&b|
      calls << :collecting
      b.call
    end
    fake_reline = Object.new
    fake_reline.define_singleton_method(:readline) { |_p, _h| "y" }
    @shell, @d1, @d2 = build_shell(reline: fake_reline, output: QuietOutput, terminal_guard: guard)
    @shell.instance_variable_set(:@ui_theme, Object.new.tap { |t| t.define_singleton_method(:color?) { false } })
    with_env("RUBIK_TEST", nil) do
      assert_equal "y", @shell.ask_yes_no("Apply?", default: "n")
    end
    assert_equal [:collecting, :reading], calls,
                 "the confirmation must be collecting INSIDE reading so a wake waits for the regular prompt"
  end

  def test_tee_io_wrapping_real_output_is_still_interactive
    # Production !plan runs with @output = TeeIO($stdout, captured StringIO);
    # the StringIO capture target must NOT make us short-circuit to the
    # default (that auto-approved plans without ever asking the user).
    reads = []
    fake_reline = Object.new
    fake_reline.define_singleton_method(:readline) do |*a|
      reads << a
      "y"
    end
    File.open(File::NULL, "w") do |real_target|
      tee = Rubik::REPL::TeeIO.new(real_target, StringIO.new)
      @shell, @d1, @d2 = build_shell(reline: fake_reline, output: tee)
      with_env("RUBIK_TEST", nil) do
        assert_equal "y", @shell.ask_yes_no("[Rubik::Plan] Should the plan be applied?", default: "n")
        assert_equal 1, reads.size, "must READ via Reline when tee wraps real output"
      end
    end
  end

  def test_tee_io_with_only_stringio_targets_is_non_interactive
    reads = []
    fake_reline = Object.new
    fake_reline.define_singleton_method(:readline) do |*a|
      reads << a
      "y"
    end
    tee = Rubik::REPL::TeeIO.new(StringIO.new, StringIO.new)
    @shell, @d1, @d2 = build_shell(reline: fake_reline, output: tee)
    assert_equal "y", @shell.ask_yes_no("Plan?", default: "y")
    assert_equal "n", @shell.ask_yes_no("Devam?", default: "n")
    assert_empty reads, "test-harness tee (all StringIO) must not read input"
  end
end
