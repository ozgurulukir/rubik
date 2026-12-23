# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

# Plan 91 — Multi-line paste desteği birim testleri.
class TestPasteSupport < Minitest::Test
  def setup
    # root_dir/home_dir gerekli: RUBIK_TEST=1 async warm-up'ı kapatır; rootsuz
    # shell senkron olarak tüm rubik repo'sunu indeksler (~6s/test -> suite
    # timeout görünümü). Konvansiyon: izole tmpdir (bkz. test_repl'den farklı,
    # test_cancelled_turn_recording ile aynı kalıp).
    @temp_dir = Dir.mktmpdir("rubik_paste_test")
    @temp_home = Dir.mktmpdir("rubik_paste_home")
    @config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    @output = StringIO.new
    @shell = Rubik::REPL::Shell.new(config: @config, output: @output, root_dir: @temp_dir)
  end

  def teardown
    @shell&.stop
    FileUtils.remove_entry(@temp_dir) if @temp_dir && File.exist?(@temp_dir)
    FileUtils.remove_entry(@temp_home) if @temp_home && File.exist?(@temp_home)
  end

  def executed_shell(lines, clock)
    executed = []
    @shell.define_singleton_method(:execute_input) { |text| executed << text }
    @shell.define_singleton_method(:paste_clock) { clock.shift || (clock << 999.0).first }
    # Test harness output is StringIO -> interactive_input? false; the burst
    # collector is deliberately gated to real consoles, so opt in explicitly.
    @shell.define_singleton_method(:paste_burst_eligible?) { true }
    Reline.stub(:readline, ->(_prompt, _add_hist) { lines.shift }) do
      @shell.run_interactive
    end
    executed
  end

  def test_paste_burst_joins_into_single_turn
    # Lines arriving 10ms apart (within the 120ms join window) join into ONE turn.
    # The leading empty Enter models the prompt keypress right before the paste:
    # it stamps last_line_at so the FIRST pasted line can also join the burst
    # (a held first line would freeze manual input on a blocking readline).
    clock = [0.0, 0.010, 0.020, 0.030, 0.040]
    lines = ["", "def foo", "  1 + 1", "end", "\x04", "exit"]
    executed = executed_shell(lines, clock)
    turns = executed.reject { |t| t.strip.empty? }
    assert_equal 1, turns.size, "paste burst must submit as one turn, got: #{executed.inspect}"
    assert_equal "def foo\n  1 + 1\nend", turns.first
  end

  def test_slow_manual_lines_do_not_join
    # 500ms apart: far beyond the 120ms join window -> each line its own turn.
    clock = [0.0, 0.5, 1.0, 1.5]
    lines = ["first prompt", "second prompt", "exit"]
    executed = executed_shell(lines, clock)
    assert_equal "first prompt", executed[0]
    assert_equal "second prompt", executed[1]
  end

  def test_explicit_paste_mode_collects_until_dot
    executed = []
    @shell.define_singleton_method(:execute_input) { |text| executed << text }
    @shell.instance_variable_set(:@paste_requested, true)
    paste_lines = ["line A", "line B", ".", "exit"]
    Reline.stub(:readline, ->(_prompt, _add_hist) { paste_lines.shift }) do
      @shell.run_interactive
    end

    assert_includes executed, "line A\nline B", "!paste block must arrive as one joined turn"
  end

  def test_explicit_paste_mode_never_consults_timing
    # Plan 91 guarantee: `!paste` is the deterministic fallback — collection
    # must be purely delimiter-driven. Stubbing paste_clock to RAISE proves
    # the mode never consults the timing heuristic: a slow clipboard/SSH
    # stream can never split the block, no matter how long the gaps are.
    executed = []
    @shell.define_singleton_method(:execute_input) { |text| executed << text }
    @shell.define_singleton_method(:paste_clock) { raise "paste mode must not consult timing" }
    @shell.instance_variable_set(:@paste_requested, true)
    # Blank line inside the block and (simulated) arbitrarily slow delivery.
    paste_lines = ["def foo", "", "  1 + 1", ".", "exit"]
    Reline.stub(:readline, ->(_prompt, _add_hist) { paste_lines.shift }) do
      @shell.run_interactive
    end

    assert_equal ["def foo\n\n  1 + 1"], executed,
                 "paste block must be one timing-independent turn, got: #{executed.inspect}"
  end

  def test_explicit_paste_mode_preserves_empty_and_trailing_lines
    # Block must not be trimmed or split: leading, inner, and trailing empty
    # lines inside the paste block survive verbatim into the submitted turn.
    executed = []
    @shell.define_singleton_method(:execute_input) { |text| executed << text }
    @shell.instance_variable_set(:@paste_requested, true)
    paste_lines = ["", "a = 1", "", "", "b = 2", "", ".", "exit"]
    Reline.stub(:readline, ->(_prompt, _add_hist) { paste_lines.shift }) do
      @shell.run_interactive
    end

    assert_equal "\na = 1\n\n\nb = 2\n", executed.first,
                 "empty lines inside a paste block must be preserved verbatim"
  end

  def test_paste_burst_replays_the_line_that_ends_the_burst
    # #684: the collector consumes the first non-burst line at the "paste…"
    # prompt. It must be executed as the user's next command, not discarded.
    clock = [0.0, 0.010, 0.020, 0.030, 0.200]
    lines = ["", "a1", "a2", "b1", "exit"]
    executed = executed_shell(lines, clock)
    assert_equal ["", "a1\na2", "b1"], executed,
                 "the typed line ending a burst must be executed: #{executed.inspect}"
  end

  def test_pasted_heredoc_opener_enters_heredoc_mode_instead_of_a_burst
    # #684: bracketed paste reports in_pasting? for every line; a pasted
    # opener must still be stripped by heredoc mode, never joined into a burst.
    executed = []
    @shell.define_singleton_method(:execute_input) { |text| executed << text }
    @shell.define_singleton_method(:paste_clock) { 0.0 }
    @shell.define_singleton_method(:paste_pending?) { true }
    @shell.define_singleton_method(:paste_burst_eligible?) { true }
    lines = ["", "<< EOF", "hello", "EOF", "\x04"]
    Reline.stub(:readline, ->(_prompt, _add_hist) { lines.shift }) do
      @shell.run_interactive
    end
    assert_equal ["", "hello"], executed,
                 "a pasted heredoc must be stripped, not sent raw: #{executed.inspect}"
  end

  def test_pasted_bang_heredoc_opener_is_exempt_from_burst
    executed = []
    @shell.define_singleton_method(:execute_input) { |text| executed << text }
    @shell.define_singleton_method(:paste_clock) { 0.0 }
    @shell.define_singleton_method(:paste_pending?) { true }
    @shell.define_singleton_method(:paste_burst_eligible?) { true }
    lines = ["", "!plan << EOF", "body", "EOF", "\x04"]
    Reline.stub(:readline, ->(_prompt, _add_hist) { lines.shift }) do
      @shell.run_interactive
    end
    assert_equal ["", "!plan\nbody"], executed
  end

  # Issue #755 harness: the probe command captures real handler dispatch
  # (execute_input is NOT stubbed here — the block-splitting happens before
  # it), so a pasted bang block's handler invocations can be counted.
  def executed_with_probe(lines, clock: nil, pending: false)
    probe_calls = []
    @shell.register_command("probe", description: "test probe") do |args, _ctx|
      probe_calls << args
      "probe ran"
    end
    if clock || pending
      @shell.define_singleton_method(:paste_clock) { clock&.shift || 999.0 }
      @shell.define_singleton_method(:paste_pending?) { pending }
      @shell.define_singleton_method(:paste_burst_eligible?) { true }
    end
    Reline.stub(:readline, ->(_prompt, _add_hist) { lines.shift }) do
      @shell.run_interactive
    end
    [probe_calls, @output.string]
  end

  def test_paste_burst_of_bang_commands_dispatches_each_line
    # Issue #755: a pasted block joined with newlines used to parse as ONE
    # command (the parser inspects only the first character), so the second
    # line became an argument of the first ("!probe one / !probe two" ran a
    # single probe with args ["one", "!probe", "two"]).
    clock = [0.0, 0.010, 0.020, 0.030, 0.040]
    lines = ["", "!probe one", "!probe two", "\x04", "exit"]
    probe_calls, = executed_with_probe(lines, clock: clock)

    assert_equal [["one"], ["two"]], probe_calls,
                 "each bang line of a pasted burst must dispatch individually: #{probe_calls.inspect}"
  end

  def test_bracketed_paste_of_bang_commands_dispatches_each_line
    # Issue #755, Reline bracketed paste path: real Reline returns the whole
    # paste as one string containing newlines — no burst collector involved.
    lines = ["", "!probe alpha\n!probe beta", "exit"]
    probe_calls, = executed_with_probe(lines)

    assert_equal [["alpha"], ["beta"]], probe_calls,
                 "a bracketed-paste bang block must dispatch one command per line: #{probe_calls.inspect}"
  end

  def test_explicit_paste_of_bang_commands_dispatches_each_line
    # Issue #755, `!paste` path: the same no-join rule applies to the
    # explicit paste mode's joined block.
    lines = ["!probe x", "!probe y", ".", "exit"]
    @shell.instance_variable_set(:@paste_requested, true)
    probe_calls, = executed_with_probe(lines)

    assert_equal [["x"], ["y"]], probe_calls,
                 "!paste blocks must not swallow later bang lines as arguments: #{probe_calls.inspect}"
  end

  def test_bracketed_prompt_paste_still_yields_a_single_turn
    # Issue #755 guard: the single-turn design is pinned for PROMPTS — a
    # prompt-first paste must remain one turn, split or not.
    executed = []
    @shell.define_singleton_method(:execute_input) { |text| executed << text }
    lines = ["", "def foo\n  1 + 1\nend", "exit"]
    Reline.stub(:readline, ->(_prompt, _add_hist) { lines.shift }) do
      @shell.run_interactive
    end

    assert_equal ["def foo\n  1 + 1\nend"], executed.reject { |t| t.strip.empty? },
                 "prompt-first pastes keep the single-turn contract: #{executed.inspect}"
  end

  def test_bang_block_mixing_prose_is_refused_not_joined
    # Issue #755 minimum guarantee: a block whose FIRST line is a bang
    # command but which also carries non-command lines must never be joined
    # into one command (the prose would become arguments) nor fired as
    # accidental prompt turns — it is refused with an honest message and the
    # loop keeps running ("exit" below still works).
    clock = [0.0, 0.010, 0.020, 0.030, 0.040]
    lines = ["", "!probe one", "just prose", "\x04", "exit"]
    probe_calls, output = executed_with_probe(lines, clock: clock)

    assert_empty probe_calls, "a mixed bang/prose block must not dispatch: #{probe_calls.inspect}"
    assert_includes output, "Refusing", "the refusal must be reported to the user"
  end

  def test_heredoc_fed_command_body_stays_one_command
    # Issue #755 guard: a heredoc submission (`!probe << EOF`) hands its body
    # to the command as ONE argument text by design (#684) — the paste-block
    # split must not touch it.
    lines = ["", "!probe << EOF", "body", "EOF", "\x04"]
    probe_calls, = executed_with_probe(lines, pending: true)

    assert_equal [["body"]], probe_calls,
                 "heredoc bodies stay one submission: #{probe_calls.inspect}"
  end

  def test_paste_join_window_config
    assert_equal 120, @shell.paste_join_window_ms
  end

  def test_paste_pending_is_false_in_non_interactive_context
    # StringIO output -> interactive_input? false -> paste_pending? false
    # (Windows gate's in_pasting? may be a false positive on non-TTY stdin).
    assert_equal false, @shell.paste_pending?
  end

  def test_paste_line_fast_boundary
    @shell.define_singleton_method(:paste_clock) { 0.0 }
    assert @shell.paste_line_fast?(1.0, 1.1), "110ms gap is within a 120ms window"
    refute @shell.paste_line_fast?(1.0, 1.2), "200ms gap exceeds a 120ms window"
    refute @shell.paste_line_fast?(nil, 1.1), "nil last timestamp never counts as fast"
  end

  def test_interrupt_and_error_preserve_last_line_at
    Reline.stub(:readline, ->(_prompt, _add_hist) { raise Interrupt }) do
      res = @shell.read_and_process_line([], nil, last_line_at: 42.5)
      assert_equal 42.5, res[:last_line_at], "Interrupt must preserve last_line_at"
    end

    Reline.stub(:readline, ->(_prompt, _add_hist) { raise StandardError, "boom" }) do
      res = @shell.read_and_process_line([], nil, last_line_at: 99.25)
      assert_equal 99.25, res[:last_line_at], "StandardError must preserve last_line_at"
    end
  end

  def test_fast_burst_after_interrupt_or_error_joins_into_one_turn
    # Issue #1159 acceptance: rescuing Interrupt/StandardError must preserve
    # last_line_at so a rapid paste burst right after the error still joins.
    [Interrupt, StandardError].each do |error|
      executed = []
      @shell.define_singleton_method(:execute_input) { |text| executed << text }
      clock = [0.0, 0.005, 0.010, 0.020, 0.030, 0.040, 999.0]
      lines = ["", "def foo", "  1 + 1", "end", "\x04", "exit"]
      @shell.define_singleton_method(:paste_clock) { clock.shift || 999.0 }
      @shell.define_singleton_method(:paste_burst_eligible?) { true }
      calls = 0
      Reline.stub(:readline, lambda { |_prompt, _add_hist|
        calls += 1
        raise error, "boom" if calls == 2

        lines.shift
      }) do
        @shell.run_interactive
      end

      turns = executed.reject { |t| t.strip.empty? }
      assert_equal ["def foo\n  1 + 1\nend"], turns,
                   "#{error} must not break the following burst: #{executed.inspect}"
    end
  end

  def test_run_interactive_keeps_last_line_at_when_result_omits_key
    seen = []
    calls = 0
    @shell.define_singleton_method(:read_and_process_line) do |_buf, _delim, last_line_at:|
      seen << last_line_at
      calls += 1
      case calls
      when 1 then { stop: false, buffer: [], delimiter: nil, last_line_at: 10.0 }
      when 2 then { stop: false, buffer: [], delimiter: nil } # omitted key (e.g., run_paste_mode / handle_eof)
      else { stop: true, buffer: [], delimiter: nil }
      end
    end

    @shell.run_interactive
    assert_equal [nil, 10.0, 10.0], seen
  end
end
