# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "tmpdir"

# Plan 109 Faz B / issue #1372: an idle subagent/task event queues a wake and
# raises WakeSignal (< Interrupt) into the thread blocked in readline. Reline
# unwinds it as Ctrl+C does (restoring raw mode/echo), safe_readline returns a
# wake sentinel, and the loop runs one autonomous agent-0 notice-evaluation
# turn with a marker-prefixed synthetic prompt. Enter-on-empty is an ordinary
# empty line again.
class TestSubagentReactiveWakeup < Minitest::Test
  # Reline double: line_buffer (emptiness probe), parkable readline (blocks
  # until released or interrupted by WakeSignal), and an ensure that models
  # Reline's Interrupt unwinding restoring terminal modes.
  class WakeReline
    attr_accessor :line_buffer, :parking
    attr_reader :entered, :restores, :signal_count

    def initialize(parking: false)
      @line_buffer = ""
      @parking = parking
      @entered = Queue.new
      @release = Queue.new
      @restores = 0
      @signal_count = 0
    end

    def park
      @entered << true
      @release.pop
    rescue Rubik::REPL::WakeSignal
      @signal_count += 1
      raise
    ensure
      @restores += 1
    end

    def release(value = "")
      @release << value
    end

    # safe_readline calls readline(prompt, add_history) positionally.
    def readline(_prompt, *_)
      return park if @parking

      ""
    end
  end

  class FakeLLM
    attr_reader :turns

    def initialize
      @turns = 0
    end

    def complete(_history, _opts = {})
      @turns += 1
      Rubik::LLM::Response.new(text: "Turn completed successfully.")
    end

    def stream_chat(_history, _opts = {}, &block)
      @turns += 1
      block&.call(Rubik::LLM::Chunk.new(text_delta: "Turn completed successfully."))
      block&.call(Rubik::LLM::Chunk.new(usage: { input_tokens: 10, output_tokens: 3 }, done: true))
      Rubik::LLM::Response.new(text: "Turn completed successfully.")
    end
  end

  # --- PendingNoticeQueue (queue-only mold) --------------------------------

  def test_pending_queue_fifo_drain_validation_and_clear
    q = Rubik::REPL::PendingNoticeQueue.new
    refute q.any?
    assert_equal [], q.drain_all

    n1 = { kind: :completed, id: "sub-1", role: "R", state: "completed" }
    n2 = { kind: :message, id: "sub-2", role: "S", state: "message" }
    q.enqueue(n1)
    q.enqueue(n2)
    assert q.any?
    assert_equal [n1, n2], q.drain_all
    assert_equal [], q.drain_all, "empty-after-drain by construction"

    error = assert_raises(ArgumentError) { q.enqueue("legacy string") }
    assert_includes error.message, "pending wake notice must be a Hash with :kind"

    q.enqueue(n1)
    q.clear!
    refute q.any?, "clear! empties for the staleness rule"
  end

  # --- TerminalGuard wake primitives ---------------------------------------

  def test_idle_and_empty_requires_reading_and_blank_buffer
    reline = WakeReline.new
    guard = Rubik::REPL::TerminalGuard.new(output: StringIO.new, reline: reline)

    refute guard.idle_and_empty?, "not reading -> not idle"
    guard.with_reading do
      assert guard.idle_and_empty?
      reline.line_buffer = "partial"
      refute guard.idle_and_empty?, "user mid-line -> not idle"
    end
  end

  def test_wake_raises_wake_signal_into_idle_reader
    reline = WakeReline.new
    guard = Rubik::REPL::TerminalGuard.new(output: StringIO.new, reline: reline)

    refute guard.wake!, "no reader -> deferred"
    with_reader_thread(guard, reline) do |reader, signals|
      assert guard.wake!, "idle blank prompt accepts the wake"
      signal = pop_signal(signals)
      assert_kind_of Rubik::REPL::WakeSignal, signal
      assert_operator Rubik::REPL::WakeSignal, :<, Interrupt, "Ctrl+C unwinding must restore terminal modes"
      assert reader.join(3), "reader did not finish"
    end
    assert_equal 1, reline.restores, "Reline unwound and restored raw mode/echo"
    refute guard.reading?
  end

  def test_wake_refuses_self_signal_from_reader_thread
    reline = WakeReline.new
    guard = Rubik::REPL::TerminalGuard.new(output: StringIO.new, reline: reline)

    guard.with_reading { refute guard.wake!, "reader must never signal itself" }
  end

  def test_wake_deferred_when_user_typing
    reline = WakeReline.new
    guard = Rubik::REPL::TerminalGuard.new(output: StringIO.new, reline: reline)

    with_reader_thread(guard, reline, line_buffer: "half-typed") do |_reader, signals|
      refute guard.wake!, "user typing is never disturbed"
      reline.line_buffer = ""
      assert guard.wake!, "the next event still retries the wake"
      assert_kind_of Rubik::REPL::WakeSignal, pop_signal(signals)
    end
  end

  def test_wake_refused_while_collecting_paste
    reline = WakeReline.new
    guard = Rubik::REPL::TerminalGuard.new(output: StringIO.new, reline: reline)

    with_reader_thread(guard, reline, collecting: true) do |_reader, signals|
      refute guard.wake!, "a wake must never land inside paste/confirmation collection"
      assert_empty signals
    end
    # Outside collection the same state wakes normally.
    with_reader_thread(guard, reline) do |_reader, signals|
      assert guard.wake!
      assert_kind_of Rubik::REPL::WakeSignal, pop_signal(signals)
    end
  end

  def test_wake_primitives_inert_on_doubles_without_reline_api
    Rubik::Log.reset_warn_once!
    begin
      reline = Class.new do
        def readline(_prompt, _history = nil)
          "mock input"
        end
      end.new
      guard = Rubik::REPL::TerminalGuard.new(output: StringIO.new, reline: reline)

      warned = []
      Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
        refute guard.idle_and_empty?
        guard.with_reading do
          refute guard.idle_and_empty?
          refute guard.wake!
          refute guard.wake!
        end
      end

      assert_equal 1, warned.size, "unexpected refusal must log once, not per wake attempt"
      assert_equal :repl, warned.first.first
      assert_includes warned.first.last, "lacks line_buffer"
    ensure
      Rubik::Log.reset_warn_once!
    end
  end

  def test_wake_absorbs_dead_reader_and_transient_faults_and_logs_once
    Rubik::Log.reset_warn_once!
    begin
      reline = WakeReline.new
      guard = Rubik::REPL::TerminalGuard.new(output: StringIO.new, reline: reline)

      with_reader_thread(guard, reline) do |_reader, signals|
        # Thread#raise raises ThreadError when the target dies between the
        # alive? check and the raise; #1389 requires the caller to survive.
        guard.instance_variable_get(:@reader_thread).define_singleton_method(:raise) do |*_args|
          ::Kernel.raise Errno::EBADF, "Bad file descriptor"
        end
        warned = []
        result = Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
          [guard.wake!, guard.wake!]
        end

        assert_equal [false, false], result, "wake! is total: transient failure degrades, never escapes"
        assert_equal 1, warned.size, "transient wake failure must log exactly once"
        assert_equal :repl, warned.first.first
        assert_includes warned.first.last, "Errno::EBADF"
        assert_empty signals
      end
    ensure
      Rubik::Log.reset_warn_once!
    end
  end

  def test_wake_absorbs_non_transient_raise_fault_and_logs_once
    Rubik::Log.reset_warn_once!
    begin
      reline = WakeReline.new
      guard = Rubik::REPL::TerminalGuard.new(output: StringIO.new, reline: reline)

      with_reader_thread(guard, reline) do |_reader, signals|
        guard.instance_variable_get(:@reader_thread).define_singleton_method(:raise) do |*_args|
          ::Kernel.raise ThreadError, "dead thread"
        end
        warned = []
        result = Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
          [guard.wake!, guard.wake!]
        end

        assert_equal [false, false], result
        assert_equal 1, warned.size
        assert_includes warned.first.last, "ThreadError"
        assert_empty signals
      end
    ensure
      Rubik::Log.reset_warn_once!
    end
  end

  # --- Lifecycle routing (bare-double harness) -----------------------------

  def test_idle_event_without_reader_only_queues
    shell = wake_shell(nil, reline: WakeReline.new)

    shell.handle_subagent_event(Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT,
                                { id: "sub-1", role: "Tester", state: :completed })

    assert shell.pending_wake_notices?, "wake-worthy idle notice must queue"
    assert_includes shell.output.string, "[Subagent Completed] [sub-1]"
    assert_includes shell.conversation_history.last[:content], "<subagent_notifications>"
  end

  def test_idle_event_while_reading_empty_signals_reader
    reline = WakeReline.new
    shell = wake_shell(nil, reline: reline)
    guard = shell.terminal_guard

    with_reader_thread(guard, reline) do |reader, signals|
      shell.handle_subagent_event(Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT,
                                  { id: "sub-1", role: "Tester", state: :completed })
      assert_kind_of Rubik::REPL::WakeSignal, pop_signal(signals)
      assert reader.join(3), "reader did not finish"
    end
    assert shell.pending_wake_notices?, "notice stays queued until the notice turn drains it"
  end

  def test_surplus_wake_coalesces_while_a_wake_is_in_flight
    reline = WakeReline.new
    guard = Rubik::REPL::TerminalGuard.new(output: StringIO.new, reline: reline)

    with_reader_thread(guard, reline, parks: 2) do |_reader, signals|
      assert guard.wake!, "first wake signals the idle reader"
      refute guard.wake!, "surplus wake coalesces while the first is in flight"
      assert_kind_of Rubik::REPL::WakeSignal, pop_signal(signals)
      assert_empty signals, "only one WakeSignal delivered"
      # The reader's wake handler clears the inflight flag after console restore.
      guard.clear_wake_inflight
      reline.release("done")
      assert reline.entered.pop(timeout: 3), "reader resumed reading"
      assert guard.wake!, "a subsequent wake works again after the handler clears inflight"
      assert_kind_of Rubik::REPL::WakeSignal, pop_signal(signals)
    end
  end

  def test_each_wake_worthy_event_attempts_wake
    # No empty->non-empty coalescing by design: a wake refused earlier
    # (typing/paste) must retry on the next event. Surplus signals while a
    # wake is already in flight coalesce; one notice turn drains the queue.
    reline = WakeReline.new
    shell = wake_shell(nil, reline: reline)
    guard = shell.terminal_guard

    delivered = nil
    with_reader_thread(guard, reline, parks: 3) do |_reader, signals|
      3.times do |i|
        shell.handle_subagent_event(Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT,
                                    { id: "sub-#{i}", role: "Tester", state: :completed })
      end
      delivered = signals
    end

    assert_equal 1, delivered.size, "only one WakeSignal delivered for rapid events"
    assert_equal 3, shell.drain_pending_wake_notices!.size
  end

  # #1389: wake! is total, so the kworker survives a raising fault and the
  # enqueued notice remains for the next prompt.
  def test_non_transient_wake_fault_keeps_notice_queued_and_kworker_alive
    Rubik::Log.reset_warn_once!
    begin
      reline = WakeReline.new
      shell = wake_shell(nil, reline: reline)
      guard = shell.terminal_guard

      with_reader_thread(guard, reline) do |_reader, signals|
        guard.instance_variable_get(:@reader_thread).define_singleton_method(:raise) do |*_args|
          ::Kernel.raise "real wake bug"
        end
        warned = []
        Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
          shell.handle_subagent_event(Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT,
                                      { id: "sub-1", role: "Tester", state: :completed })
        end

        assert shell.pending_wake_notices?, "enqueued notice survives a failed wake"
        assert_equal 1, warned.size, "wake failure must log exactly once"
        assert_equal :repl, warned.first.first
        assert_includes warned.first.last, "RuntimeError"
        assert_empty signals
      end
    ensure
      Rubik::Log.reset_warn_once!
    end
  end

  # #1389 prompt-chain degrade: a fault in the pre-read notice-turn check
  # logs once and falls through to the normal read instead of breaking prompt.
  def test_faulty_pre_read_notice_turn_does_not_break_prompt_chain
    Rubik::Log.reset_warn_once!
    begin
      shell = wired_shell
      seed_pending(shell, id: "sub-1", kind: :completed)
      shell.define_singleton_method(:execute_subagent_notice_turn!) do
        drain_pending_wake_notices!
        raise "real wake bug"
      end

      warned = []
      result = Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
        shell.read_and_process_line([], nil)
      end

      refute result[:stop]
      refute_includes shell.output.string, "[REPL Error]", "prompt chain must not report a fatal loop error"
      assert_equal 1, warned.size
      assert_equal :repl, warned.first.first
      assert_includes warned.first.last, "RuntimeError"
    ensure
      Rubik::Log.reset_warn_once!
    end
  end

  # #1372: a failing notice-turn executor on the WAKE_RESULT path must degrade
  # like the pre-read path (log once, fall through to read the next prompt).
  def test_faulty_wake_result_notice_turn_does_not_break_prompt_chain
    Rubik::Log.reset_warn_once!
    begin
      shell = wired_shell
      queue = shell.pending_notice_queue
      calls = 0
      shell.define_singleton_method(:safe_readline) do |*_args, **_kwargs|
        calls += 1
        if calls == 1
          queue.enqueue({ kind: :completed, id: "sub-1", role: "Worker", state: "completed" })
          Rubik::REPL::ConsoleIoErrors::WAKE_RESULT
        else
          "hello"
        end
      end
      shell.define_singleton_method(:execute_subagent_notice_turn!) { raise "real wake bug" }

      warned = []
      results = Rubik::Log.stub(:warn, ->(subsystem, message) { warned << [subsystem, message] }) do
        [shell.read_and_process_line([], nil), shell.read_and_process_line([], nil)]
      end

      refute(results.any? { |r| r[:stop] })
      assert_equal 2, calls, "the loop proceeded to read the next prompt"
      refute_includes shell.output.string, "[REPL Error]"
      assert_includes shell.output.string, "Turn completed successfully."
      assert_equal 2, warned.size, "one log per degrade path (wake result + next pre-read)"
      assert(warned.all? { |subsystem, message| subsystem == :repl && message.include?("RuntimeError") })
    ensure
      Rubik::Log.reset_warn_once!
    end
  end

  def test_context_compacted_never_queues_nor_wakes
    reline = WakeReline.new
    shell = wake_shell(nil, reline: reline)

    with_reader_thread(shell.terminal_guard, reline) do |_reader, signals|
      shell.handle_subagent_event(Rubik::Orchestrator::Subagent::Notices::COMPACTED_EVENT,
                                  { id: "sub-1", role: "Tester", state: :running, reason: "recovered" })
      assert_empty signals
    end

    refute shell.pending_wake_notices?
    assert_includes shell.output.string, "Compacted", "non-wake kinds still print"
  end

  def test_kill_switch_false_keeps_today_behavior
    config = Object.new
    config.define_singleton_method(:fetch) { |key, default = nil| key == "subagents.reactive_wakeup" ? false : default }
    reline = WakeReline.new
    shell = wake_shell(nil, config: config, reline: reline)

    with_reader_thread(shell.terminal_guard, reline) do |_reader, signals|
      shell.handle_subagent_event(Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT,
                                  { id: "sub-1", role: "Tester", state: :completed })
      assert_empty signals
    end

    refute shell.pending_wake_notices?, "kill-switch: queue stays empty"
    assert_includes shell.output.string, "[Subagent Completed] [sub-1]", "print still happens"
    assert_includes shell.conversation_history.last[:content], "<subagent_notifications>", "inject still happens"
  end

  def test_active_loop_event_never_queues
    received = []
    mock_loop = Object.new
    mock_loop.define_singleton_method(:enqueue_subagent_notice) { |n| received << n }
    shell = wake_shell(mock_loop)

    shell.handle_subagent_event(Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT,
                                { id: "sub-1", role: "Tester", state: :completed })

    assert_equal 1, received.size
    refute shell.pending_wake_notices?, "active path carries no wake debt"
  end

  def test_unit_event_idle_queues_as_task_kind
    shell = wake_shell(nil)

    shell.handle_unit_event({ type: :task, unit_id: "task-9", to_state: :completed, reason: "exit 0" })

    assert shell.pending_wake_notices?, "background task completions wake too (user decision)"
    assert_includes shell.output.string, "Task Done"
  end

  # --- Notice turn delivery + acceptance (real Shell) ----------------------

  def test_pending_notices_run_notice_turn_before_read
    shell = wired_shell(parking: true)
    seed_pending(shell, id: "sub-1", kind: :completed)

    result = shell.read_and_process_line([], nil)

    refute result[:stop]
    assert_empty shell.terminal_guard.reline.entered, "pre-read check skips safe_readline entirely"
    assert_equal 1, shell.test_llm.turns, "the wake must run a real agent turn"
    assert_includes shell.output.string, "Turn completed successfully."
    assert shell.conversation_history.any? { |m| m[:role] == "user" && m[:content].to_s.start_with?("[reactive subagent wake-up]") },
           "marker-prefixed synthetic prompt recorded honestly"
    assert shell.conversation_history.any? { |m| m[:role] == "user" && m[:content].to_s.include?("sub-1:completed") },
           "roster names ids and kinds"
    refute shell.pending_wake_notices?, "queue drained by the notice turn"
  end

  def test_wake_signal_runs_exactly_one_notice_turn_with_console_restored
    shell = wired_shell(parking: true)
    reline = shell.terminal_guard.reline
    restores = 0
    Rubik::UI::InterruptHandler.stub(:restore_console_after_interrupt, -> { restores += 1 }) do
      reader = Thread.new { shell.read_and_process_line([], nil) }
      assert reline.entered.pop(timeout: 3), "reader never entered readline"
      shell.handle_subagent_event(Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT,
                                  { id: "sub-1", role: "Tester", state: :completed })
      assert reader.join(3), "reader did not finish"
    end

    assert_equal 1, shell.test_llm.turns, "exactly one notice turn per wake"
    assert_includes shell.output.string, "Turn completed successfully."
    refute_includes shell.output.string, "^C", "a reactive wake is not a user cancel"
    assert_equal 1, restores, "editor/gate state restored after the wake"
    assert_equal 1, reline.restores, "Reline unwound and restored terminal modes"
    refute shell.pending_wake_notices?
    refute shell.terminal_guard.reading?
  end

  def test_rapid_events_coalesce_into_one_signal_and_one_notice_turn
    shell = wired_shell(parking: true)
    reline = shell.terminal_guard.reline
    reader = Thread.new { shell.read_and_process_line([], nil) }
    assert reline.entered.pop(timeout: 3), "reader never entered readline"

    2.times do |i|
      shell.handle_subagent_event(Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT,
                                  { id: "sub-#{i}", role: "Tester", state: :completed })
    end
    assert reader.join(3), "reader did not finish"

    assert_equal 1, reline.signal_count, "surplus wake coalesced while the first was in flight"
    assert_equal 1, shell.test_llm.turns, "one notice turn drains both queued notices"
    refute_includes shell.output.string, "^C", "no fake ^C turn cancel"
    refute shell.terminal_guard.instance_variable_get(:@wake_inflight), "handler cleared the inflight flag"
    refute shell.pending_wake_notices?

    # A subsequent wake still works after the handler cleared the flag.
    reader2 = Thread.new { shell.read_and_process_line([], nil) }
    assert reline.entered.pop(timeout: 3), "reader never re-entered readline"
    shell.handle_subagent_event(Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT,
                                { id: "sub-2", role: "Tester", state: :completed })
    assert reader2.join(3), "second reader did not finish"
    assert_equal 2, reline.signal_count
    assert_equal 2, shell.test_llm.turns
  end

  # A wake that raced with typing (passed idle_and_empty? just before the user
  # typed) must preserve the draft through restore_console_after_interrupt,
  # defer the notice turn until the user submits, and re-present the draft.
  def test_wake_with_draft_preserves_text_and_defers_notice_turn
    shell = wired_shell
    reline = shell.terminal_guard.reline
    reline.singleton_class.attr_accessor(:pre_input_hook, :inserted)
    reline.define_singleton_method(:insert_text) do |text|
      self.inserted = text
      @line_buffer = text
    end
    reline.define_singleton_method(:readline) do |*_args|
      @line_buffer = "draft"
      shell.pending_notice_queue.enqueue({ kind: :completed, id: "sub-1", role: "Worker", state: "completed" })
      Thread.current.raise(Rubik::REPL::WakeSignal)
    end
    reline.define_singleton_method(:readmultiline) do |*_args, &_confirm|
      pre_input_hook&.call
      inserted
    end

    result = shell.read_and_process_line([], nil)

    refute result[:stop]
    assert_equal "draft", reline.inserted, "the in-progress draft was restored via @prompt_restore"
    assert_nil shell.instance_variable_get(:@prompt_restore), "restored prompt consumed once"
    assert_includes shell.conversation_history.map { |m| m[:content] }, "draft"
    refute shell.conversation_history.any? { |m| m[:content].to_s.start_with?("[reactive subagent wake-up]") },
           "notice turn deferred: the user's own text wins"
    refute shell.pending_wake_notices?, "the real turn consumed the wake debt"
  end

  # Restored-prompt reads nil @prompt_restore at entry before the pre_input_hook
  # inserts the saved text; a wake mid-read must re-stash that text for the next read.
  def test_wake_during_restored_prompt_read_keeps_restored_text
    shell = wired_shell
    reline = shell.terminal_guard.reline
    shell.instance_variable_set(:@prompt_restore, "saved")
    reads = 0
    reline.singleton_class.attr_accessor(:pre_input_hook, :inserted)
    reline.define_singleton_method(:insert_text) do |text|
      self.inserted = text
      @line_buffer = text
    end
    reline.define_singleton_method(:readmultiline) do |*_args, &_confirm|
      reads += 1
      pre_input_hook&.call
      if reads == 1
        shell.pending_notice_queue.enqueue({ kind: :completed, id: "sub-1", role: "Worker", state: "completed" })
        Thread.current.raise(Rubik::REPL::WakeSignal)
      end
      inserted
    end

    result = shell.read_and_process_line([], nil)

    refute result[:stop]
    assert_equal 2, reads, "the saved line was restored and read again"
    assert_equal "saved", reline.inserted
    assert_includes shell.conversation_history.map { |m| m[:content] }, "saved"
    refute(shell.conversation_history.any? { |m| m[:content].to_s.start_with?("[reactive subagent wake-up]") })
  end

  def test_wake_while_typing_is_deferred_and_settled_by_user_turn
    shell = wired_shell(parking: true)
    reline = shell.terminal_guard.reline
    reline.line_buffer = "half-typed"
    reader = Thread.new { shell.read_and_process_line([], nil) }
    assert reline.entered.pop(timeout: 3), "reader never entered readline"

    shell.handle_subagent_event(Rubik::Orchestrator::Subagent::Notices::COMPLETED_EVENT,
                                { id: "sub-1", role: "Tester", state: :completed })
    assert shell.pending_wake_notices?, "wake refused while typing; notice stays queued"
    assert_equal 0, shell.test_llm.turns, "no notice turn while the user is typing"

    reline.line_buffer = ""
    reline.release("hello")
    assert reader.join(3), "reader did not finish"
    assert_equal 1, shell.test_llm.turns, "the user's own line ran undisturbed"
    assert_includes shell.output.string, "Turn completed successfully."
    refute shell.pending_wake_notices?, "staleness: the real turn consumed the wake debt"
  end

  def test_user_enter_on_empty_never_starts_a_notice_turn
    shell = wired_shell
    queue = shell.pending_notice_queue
    # Notice lands after the pre-read check but the readline returns an empty
    # user line without a WakeSignal: Enter-on-empty is an ordinary empty line.
    shell.define_singleton_method(:safe_readline) do |*_args, **_kwargs|
      queue.enqueue({ kind: :completed, id: "sub-late", role: "Worker", state: "completed" })
      ""
    end

    result = shell.read_and_process_line([], nil)

    refute result[:stop]
    refute_includes shell.output.string, "Turn completed successfully.", "Enter-on-empty must not start a notice turn"
    assert shell.pending_wake_notices?, "the notice waits for the next prompt's pre-read check"
  end

  def test_ctrl_c_still_echoes_caret_c_and_recovers
    shell = wired_shell
    shell.terminal_guard.reline.define_singleton_method(:readline) { |*_args| raise Interrupt }

    result = shell.read_and_process_line([], nil)

    refute result[:stop]
    assert_includes shell.output.string, "^C", "Ctrl+C still prints ^C"
    assert_equal 0, shell.test_llm.turns, "Ctrl+C is not a notice turn"
  end

  def test_empty_enter_without_pending_is_ordinary_noop
    shell = wired_shell

    result = shell.read_and_process_line([], nil)

    refute result[:stop]
    assert_equal 0, shell.test_llm.turns
    refute_includes shell.output.string, "Turn completed successfully."
  end

  def test_empty_line_during_heredoc_is_body_not_a_turn
    shell = wired_shell
    seed_pending(shell, id: "sub-1", kind: :completed)

    result = shell.read_and_process_line([], "EOF")

    assert_equal "EOF", result[:delimiter], "heredoc collection must survive the wake"
    assert_equal [""], result[:buffer]
    assert_equal 0, shell.test_llm.turns
    assert shell.pending_wake_notices?, "pending survives to the heredoc's real turn"
  end

  def test_real_free_text_turn_clears_pending
    shell = wired_shell
    seed_pending(shell, id: "sub-1", kind: :completed)

    shell.execute_input("Hello there")

    assert_includes shell.output.string, "Turn completed successfully."
    refute shell.pending_wake_notices?, "staleness: a real turn consumed the wake debt"
  end

  def test_bang_command_clears_pending
    shell = wired_shell
    seed_pending(shell, id: "sub-1", kind: :completed)

    shell.execute_input("!subagents")

    refute shell.pending_wake_notices?
  end

  def test_empty_noop_does_not_clear_pending
    shell = wired_shell
    seed_pending(shell, id: "sub-1", kind: :completed)

    shell.execute_input("")

    assert shell.pending_wake_notices?, "an empty line must not self-clear (it is no longer the wake interception)"
  end

  private

  # Runs a reader thread parked inside guard.with_reading (optionally
  # with_collecting) and captures every WakeSignal delivered by wake! on the
  # calling thread. Releases any remaining parks before joining.
  def with_reader_thread(guard, reline, line_buffer: "", collecting: false, parks: 1)
    reline.line_buffer = line_buffer
    signals = Queue.new
    body = lambda do
      parks.times do
        reline.park
      rescue Rubik::REPL::WakeSignal => e
        signals << e
      end
    end
    reader = Thread.new do
      if collecting
        guard.with_collecting { guard.with_reading(&body) }
      else
        guard.with_reading(&body)
      end
    end
    assert reline.entered.pop(timeout: 3), "reader never entered readline"
    yield reader, signals
    parks.times { reline.release("done") }
    assert reader.join(3), "reader did not finish"
  ensure
    reader&.kill
    reader&.join(1)
  end

  def pop_signal(signals)
    signal = signals.pop(timeout: 3)
    refute_nil signal, "WakeSignal was not delivered to the reader"
    signal
  end

  # Bare-double harness: guard (when a reline is given) and shell share ONE
  # output so print assertions observe the same stream the notices went to.
  def wake_shell(active_loop, config: nil, reline: nil)
    output = StringIO.new
    guard = reline ? Rubik::REPL::TerminalGuard.new(output: output, reline: reline) : nil
    Class.new do
      include Rubik::REPL::Lifecycle

      attr_accessor :active_loop, :output, :running, :replaying, :config, :terminal_guard, :conversation_history

      def initialize(active_loop, config, terminal_guard, output)
        @active_loop = active_loop
        @output = output
        @running = true
        @replaying = false
        @config = config
        @terminal_guard = terminal_guard
        @conversation_history = []
      end
    end.new(active_loop, config, guard, output)
  end

  # Real Shell + FakeLLM + router override (test_non_blocking_repl mold) so
  # wake delivery exercises the full read_and_process_line -> notice turn
  # -> execute_free_text path. Teardown stops the shells.
  def wired_shell(parking: false)
    temp_dir = Dir.mktmpdir("rubik_wake_test")
    temp_home = Dir.mktmpdir("rubik_wake_home")
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)
    output = StringIO.new
    shell = Rubik::REPL::Shell.new(config: config, output: output, root_dir: temp_dir,
                                   reline: WakeReline.new(parking: parking))
    shell.instance_variable_set(:@running, true)

    llm = FakeLLM.new
    shell.runtime_manager.provide(:llm_client, llm)
    router = shell.router
    router.instance_variable_set(:@test_llm, llm)
    def router.route(**)
      { provider: @test_llm, model: "test-model", context_limit: 8192, max_output_tokens: 1024 }
    end
    shell.define_singleton_method(:test_llm) { llm }

    (@wired ||= []) << [shell, temp_dir, temp_home]
    shell
  end

  def seed_pending(shell, id:, kind:)
    state = kind == :completed ? "completed" : "running"
    shell.pending_notice_queue.enqueue({ kind: kind, id: id, role: "Worker", state: state })
  end

  def teardown
    (@wired || []).each do |shell, temp_dir, temp_home|
      shell&.stop
      FileUtils.remove_entry(temp_dir) if temp_dir && File.exist?(temp_dir)
      FileUtils.remove_entry(temp_home) if temp_home && File.exist?(temp_home)
    end
    @wired = []
  end
end
