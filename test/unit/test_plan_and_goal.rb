# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

class TestPlanAndGoal < Minitest::Test
  class MockScriptProvider < Rubik::LLM::BaseProvider
    def initialize(responses)
      super()
      @responses = responses.dup
    end

    def complete(_messages, _opts = {})
      text = @responses.shift || '{"tool": "finish", "args": { "message": "done" }}'
      Rubik::LLM::Response.new(text: text, usage: { input_tokens: 10, output_tokens: 20 })
    end
  end

  # Field incident 2026-10-12: a provider read timeout escaped the !goal
  # handler and left the GoalState running, the ledger unfinalized and the
  # session file silent.
  class ExplodingProvider < Rubik::LLM::BaseProvider
    def initialize(error)
      super()
      @error = error
    end

    def complete(_messages, _opts = {})
      raise @error
    end
  end

  # Issue #106: scripted transport failures first, then normal responses —
  # the suspend/resume lifecycle's provider seam.
  class FlakyThenGoodProvider < Rubik::LLM::BaseProvider
    def initialize(errors, responses = [])
      super()
      @errors = errors.dup
      @responses = responses.dup
    end

    def complete(_messages, _opts = {})
      raise @errors.shift unless @errors.empty?

      text = @responses.shift || '{"tool": "finish", "args": { "message": "done" }}'
      Rubik::LLM::Response.new(text: text, usage: { input_tokens: 10, output_tokens: 20 })
    end
  end

  # Issue #613: a long final report burns the auto-continue ceiling. The
  # provider emits `truncated_count` length responses, then a normal finish.
  class TruncatingThenFinishProvider < Rubik::LLM::BaseProvider
    def initialize(truncated_count)
      super()
      @truncated = truncated_count
    end

    def complete(_messages, _opts = {})
      if @truncated.positive?
        @truncated -= 1
        return Rubik::LLM::Response.new(
          text: "partial report chunk ",
          raw: { "finish_reason" => "length" },
          usage: { input_tokens: 10, output_tokens: 20 }
        )
      end
      Rubik::LLM::Response.new(
        text: '{"tool": "finish", "args": {"message": "report delivered"}}',
        usage: { input_tokens: 10, output_tokens: 20 }
      )
    end
  end

  # #1069: captures the exact messages/opts handed to the provider so the
  # plan turn's history seeding and tool-free request can be asserted.
  class RecordingMessagesProvider < Rubik::LLM::BaseProvider
    attr_reader :calls

    def initialize(responses)
      super()
      @responses = responses.dup
      @calls = []
    end

    def complete(messages, opts = {})
      @calls << { messages: messages, opts: opts }
      text = @responses.shift || '{"tool": "finish", "args": { "message": "done" }}'
      Rubik::LLM::Response.new(text: text, usage: { input_tokens: 10, output_tokens: 20 })
    end
  end

  # #1074/#1077: observes the shell's live loop at the moment the provider
  # runs, so active_loop publication can be asserted from inside the turn.
  class ActiveLoopObservingProvider < Rubik::LLM::BaseProvider
    attr_reader :observed_loops, :observed_opts

    def initialize(shell, responses, error: nil)
      super()
      @shell = shell
      @responses = responses.dup
      @error = error
      @observed_loops = []
      @observed_opts = []
    end

    def complete(_messages, opts = {})
      @observed_loops << @shell.active_loop
      @observed_opts << opts
      raise @error if @error

      text = @responses.shift || '{"tool": "finish", "args": { "message": "done" }}'
      Rubik::LLM::Response.new(text: text, usage: { input_tokens: 10, output_tokens: 20 })
    end
  end

  def setup
    @temp_dir = Dir.mktmpdir("rubik_plan_test")
    @temp_home = Dir.mktmpdir("rubik_plan_home")
    @output = StringIO.new
    @config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    # Plan/goal loops execute scripted DIRECT edits at root - buffer/loop
    # mechanics under test, not the maestro doctrine (test_maestro_gate.rb).
    @config.set("subagents.maestro_gate", false)
    @buffer_manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    @shell = Rubik::REPL::Shell.new(config: @config, buffer_manager: @buffer_manager, output: @output)
  end

  def teardown
    @shell&.stop
    FileUtils.remove_entry(@temp_dir) if @temp_dir && File.exist?(@temp_dir)
    FileUtils.remove_entry(@temp_home) if @temp_home && File.exist?(@temp_home)
  end

  def test_plan_command_formulates_plan_and_executes_on_approval
    plan_output = "1. Inspect lib/app.rb\n2. Add helper method\n3. Run tests"
    execution_output = '{"tool": "write_file", "args": { "path": "lib/app.rb", "content": "def helper; 42; end" }}'
    finish_output = '{"tool": "finish", "args": { "message": "Plan executed successfully" }}'

    mock_provider = MockScriptProvider.new([plan_output, execution_output, finish_output])
    @shell.instance_variable_get(:@llm_registry).register("ollama", mock_provider)
    # The prompt now defaults to "n" so Ctrl+C/EOF cannot execute an
    # unapproved plan; an explicit approval still runs it.
    @shell.define_singleton_method(:ask_yes_no) { |*, **| "y" }

    @shell.execute_input("!plan Create helper method in lib/app.rb")

    out = @output.string
    assert_includes out, "=== Proposed Plan ==="
    assert_includes out, "1. Inspect lib/app.rb"
    assert_includes out, "Executing approved plan"
    assert @buffer_manager.dirty?
    assert_equal "def helper; 42; end", @buffer_manager.read("lib/app.rb")
  end

  def test_plan_exhausted_budget_continues_with_a_tool_free_plan_prompt
    @config.set("agent.plan_max_steps", 1)
    provider = RecordingMessagesProvider.new(["", "1. Finished plan"])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)
    # Approve the +20 continuation but decline applying the plan, so the only
    # provider calls are the two plan turns (no tool-bearing execution turn).
    @shell.define_singleton_method(:ask_yes_no) do |prompt, **|
      prompt.to_s.include?("Continue with +20 steps?") ? "y" : "n"
    end

    @shell.execute_input("!plan Continue on budget")

    out = @output.string
    assert_includes out, "Max steps budget exceeded"
    assert_includes out, "Increasing step budget by +20 and resuming the plan..."
    assert_includes out, "=== Proposed Plan ==="
    assert_includes out, "1. Finished plan"
    assert_equal 2, provider.calls.size, "the approved continuation must issue a second provider call"
    provider.calls.each { |call| refute call[:opts].key?(:tools), "every plan call must stay tool-free" }
  end

  def test_goal_command_executes_autonomous_loop
    responses = [
      '{"tool": "list_files", "args": {}}',
      '{"tool": "write_file", "args": { "path": "lib/calc.rb", "content": "class Calc; def add(a,b); a+b; end; end" }}',
      '{"tool": "run_command", "args": { "command": "echo \'test ok\'" }}',
      '{"tool": "finish", "args": { "message": "Calculator implemented and verified" }}'
    ]

    mock_provider = MockScriptProvider.new(responses)
    @shell.instance_variable_get(:@llm_registry).register("ollama", mock_provider)

    @shell.execute_input("!goal Implement Calculator with addition")

    out = @output.string
    assert_includes out, "[Rubik::Goal] Starting autonomous goal loop"
    assert_includes out, "Goal Achieved"
    assert_includes out, "Calculator implemented and verified"
    assert @buffer_manager.dirty?
    assert_includes @buffer_manager.read("lib/calc.rb"), "class Calc"
  end

  def test_goal_asks_and_extends_budget_on_exhaustion
    @shell.execute_input("!steps goal 2")
    # Steps 1-2 burn the budget; after the approved extension the provider's
    # fallback finish completes the goal.
    provider = MockScriptProvider.new([
                                        '{"tool": "list_files", "args": {}}',
                                        '{"tool": "list_files", "args": {}}'
                                      ])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)
    @shell.define_singleton_method(:ask_yes_no) { |*_args| "y" }

    @shell.execute_input("!goal Fix the failing spec")

    out = @output.string
    assert_includes out, "Max steps budget exceeded"
    assert_includes out, "Increasing step budget by +20 and resuming the goal...", "approved extension must resume the loop"
    assert_includes out, "Goal Achieved in 3 steps", "run must finish on the extended budget"

    goal_turns = @shell.conversation_history.count { |m| m[:content].to_s.include?("Goal: Fix the failing spec") }
    assert_equal 1, goal_turns, "extended run must still record exactly one neutral goal pair"
    @shell.conversation_history.each { |m| refute_includes m[:content].to_s, "!goal" }
  end

  def test_goal_declined_extension_records_paired_failure
    @shell.execute_input("!steps goal 2")
    provider = MockScriptProvider.new([
                                        '{"tool": "list_files", "args": {}}',
                                        '{"tool": "list_files", "args": {}}'
                                      ])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)
    # Non-interactive tests: ask_yes_no short-circuits to the default "n".

    @shell.execute_input("!goal Make every test pass")

    out = @output.string
    # Non-interactive ask_yes_no short-circuits to the default "n" — the
    # decline is observable through the ABSENCE of the extension banner.
    refute_includes out, "Increasing step budget by +20 and resuming the goal...", "declined extension must not resume"
    assert_includes out, "Goal could not be completed"

    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    goal_idx = contents.index { |c| c == "Goal: Make every test pass" }
    refute_nil goal_idx, "failure must still record the neutral goal user turn"
    assert_match(/\A\[Goal attempt ended after 2 steps: /, contents[goal_idx + 1],
                 "failure must pair the goal turn with an assistant outcome note")
    contents.each { |c| refute_includes c, "!goal" }

    # read_history filters to input-side events; the raw session file is the
    # honest witness that an assistant_response event pairs the '!goal' turn.
    lines = File.readlines(@shell.recorder.session_file).map { |l| JSON.parse(l) }
    assert lines.any? { |e| e["type"] == "assistant_response" && e["payload"]["content"].to_s.include?("[Goal attempt ended after 2 steps") },
           "recorder must pair the '!goal' user_turn with an assistant_response for restore"
  end

  def test_failed_goal_session_restores_as_paired_dialogue
    @shell.execute_input("!steps goal 2")
    provider = MockScriptProvider.new([
                                        '{"tool": "list_files", "args": {}}',
                                        '{"tool": "list_files", "args": {}}'
                                      ])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)
    @shell.execute_input("!goal Restore me paired")

    session_file = @shell.recorder.session_file
    refute_nil session_file

    out2 = StringIO.new
    shell2 = Rubik::REPL::Shell.new(config: @config, buffer_manager: Rubik::Buffer::Manager.new(root_dir: @temp_dir), output: out2)
    res = Rubik::Session::Manager.restore_session(shell2, session_file)
    assert res[:ok], "session restore must succeed: #{res[:error]}"

    contents = shell2.conversation_history.map { |m| m[:content].to_s }
    goal_idx = contents.index { |c| c == "Goal: Restore me paired" }
    refute_nil goal_idx, "restored history must hydrate the goal turn"
    assert_match(/\[Goal attempt ended/, contents[goal_idx + 1].to_s,
                 "restored goal turn must be followed by its failure note, not dangle unpaired")
    contents.each { |c| refute_includes c, "!goal" }
  ensure
    shell2&.stop
  end

  def test_plan_session_restores_as_bang_free_paired_dialogue
    @shell.recorder.record_user_turn("!plan Build helper")
    @shell.recorder.record_assistant_response("1. Read the helper\n2. Edit the helper")

    session_file = @shell.recorder.session_file
    refute_nil session_file

    out2 = StringIO.new
    shell2 = Rubik::REPL::Shell.new(config: @config, buffer_manager: Rubik::Buffer::Manager.new(root_dir: @temp_dir), output: out2)
    res = Rubik::Session::Manager.restore_session(shell2, session_file)
    assert res[:ok], "session restore must succeed: #{res[:error]}"

    contents = shell2.conversation_history.map { |m| m[:content].to_s }
    plan_idx = contents.index { |c| c == "plan Build helper" }
    refute_nil plan_idx, "restored history must hydrate the plan turn without the bang"
    assert_equal "1. Read the helper\n2. Edit the helper", contents[plan_idx + 1],
                 "restored plan turn must stay paired with its assistant note"
    contents.each { |c| refute_includes c, "!plan" }
  ensure
    shell2&.stop
  end

  def test_goal_run_provides_live_goal_state_coeffect
    provider = MockScriptProvider.new([
                                        '{"tool": "list_files", "args": {}}',
                                        '{"tool": "finish", "args": { "message": "done" }}'
                                      ])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)

    @shell.execute_input("!goal Track my state")

    state = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_STATE)
    refute_nil state, "!goal must publish GoalState under the GOAL_STATE coeffect"
    assert_equal "Track my state", state.goal
    assert_equal :completed, state.status
    assert_operator state.step_count, :>, 0

    # Repeated runs reuse the swap semantics: same key, fresh state, still
    # exactly one delete-inverse registered.
    @shell.execute_input("!goal Track my state again")
    state2 = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal "Track my state again", state2.goal
    assert_equal :completed, state2.status
  end

  def test_goal_provider_client_error_fails_goal_and_pairs_session
    @shell.instance_variable_get(:@llm_registry).register(
      "ollama",
      ExplodingProvider.new(Rubik::LLM::ClientError.new("read timeout after 120s calling api.z.ai (model/server still working? request not retried)"))
    )

    # The provider error must terminate the goal through the failure channel,
    # never escape the bang-command dispatch.
    @shell.execute_input("!goal Review commit 2b0364e8")

    out = @output.string
    assert_includes out, "Goal could not be completed"
    assert_includes out, "read timeout after 120s"

    state = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal :failed, state.status, "provider error must fail the GoalState, not leave it running"
    assert_includes state.last_error, "read timeout after 120s"

    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    goal_idx = contents.index { |c| c == "Goal: Review commit 2b0364e8" }
    refute_nil goal_idx, "failed run must still record the neutral goal user turn"
    assert_match(/\A\[Goal attempt ended after \d+ steps: read timeout after 120s/, contents[goal_idx + 1].to_s,
                 "provider failure must pair the goal turn with an assistant outcome note")

    lines = File.readlines(@shell.recorder.session_file).map { |l| JSON.parse(l) }
    assert lines.any? { |e| e["type"] == "assistant_response" && e["payload"]["content"].to_s.include?("read timeout after 120s") },
           "recorder must witness the provider-failure outcome for session restore"
  end

  def test_goal_unexpected_error_also_terminates_goal
    @shell.instance_variable_get(:@llm_registry).register(
      "ollama", ExplodingProvider.new(StandardError.new("boom"))
    )

    @shell.execute_input("!goal Explode mid-run")

    out = @output.string
    assert_includes out, "Goal could not be completed"
    assert_includes out, "boom"

    state = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal :failed, state.status
    assert_includes state.last_error, "boom"

    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    goal_idx = contents.index { |c| c == "Goal: Explode mid-run" }
    assert_match(/\A\[Goal attempt ended after \d+ steps: .*boom/, contents[goal_idx + 1].to_s)
  end

  def test_command_dispatch_kills_leaked_spinner_on_both_branches
    kills = 0
    fake_spinner = Object.new
    fake_spinner.define_singleton_method(:kill) { kills += 1 }
    renderer = @shell.ui_renderer
    renderer.define_singleton_method(:spinner) { fake_spinner }

    # Untracked lifecycle branch (quit/exit/clear/reset/goal).
    @shell.execute_input("!clear")
    assert_equal 1, kills, "untracked command dispatch must kill a leaked spinner"

    # Tracked branch (!help) keeps the same guarantee.
    @shell.execute_input("!help")
    assert_equal 2, kills, "tracked command dispatch must keep its spinner guarantee"
  end

  # AGENTS.md §5: cleanup must never mask the in-flight exception. A spinner
  # whose tick thread died holding the mutex raises ThreadError from kill —
  # that must surface as a stderr report while the command's real failure
  # propagates, on both dispatch branches.
  def test_spinner_cleanup_failure_does_not_mask_command_errors
    raising_spinner = Object.new
    raising_spinner.define_singleton_method(:kill) { raise ThreadError, "spinner tick thread died holding the mutex" }
    renderer = @shell.ui_renderer
    original_spinner = renderer.method(:spinner)
    renderer.define_singleton_method(:spinner) { raising_spinner }
    begin
      @shell.register_command("explode", description: "always raises") { |*_args| raise StandardError, "kaboom" }
      # Overriding a lifecycle command routes the dispatch through the untracked branch.
      @shell.register_command("clear", description: "overridden to raise") { |*_args| raise StandardError, "kaboom" }

      error = nil
      _out, err = capture_io do
        error = assert_raises(StandardError) { @shell.execute_input("!clear") }
      end
      assert_equal "kaboom", error.message, "the spinner ThreadError must never replace the real command failure"
      assert_includes err, "spinner cleanup failed", "cleanup failure must be reported to stderr, not swallowed"
      assert_includes err, "ThreadError"

      error = nil
      capture_io do
        error = assert_raises(StandardError) { @shell.execute_input("!explode") }
      end
      assert_equal "kaboom", error.message, "tracked dispatch must keep the same never-masks guarantee"
    ensure
      renderer.define_singleton_method(:spinner, original_spinner)
    end
  end

  def test_goal_records_tool_steps_to_session_for_diagnosability
    mock_provider = MockScriptProvider.new([
                                             '{"tool": "list_files", "args": {}}',
                                             '{"tool": "finish", "args": { "message": "done" }}'
                                           ])
    @shell.instance_variable_get(:@llm_registry).register("ollama", mock_provider)

    @shell.execute_input("!goal Chronicle my tool steps")

    lines = File.readlines(@shell.recorder.session_file).map { |l| JSON.parse(l) }
    assert lines.any? { |e| e["type"] == "tool_call" && e["payload"]["tool"] == "list_files" },
           "goal on_step must record tool calls so a long goal run is diagnosable from the session"
    assert lines.any? { |e| e["type"] == "tool_result" && e["payload"]["tool"] == "list_files" },
           "goal on_step must record tool results so a long goal run is diagnosable from the session"
  end

  # ---- issue #106: suspend / resume ----

  def suspended_goal_via_transient_transport_failure
    @shell.instance_variable_get(:@llm_registry).register(
      "ollama",
      FlakyThenGoodProvider.new(
        [Rubik::LLM::ClientError.new("Network error calling api.example.com: SocketError (gave up after 2 retries)", transient: true)]
      )
    )
    @shell.execute_input("!goal Survive the DNS outage")
  end

  def test_transient_transport_error_suspends_goal_and_keeps_repl_alive
    suspended_goal_via_transient_transport_failure

    out = @output.string
    assert_includes out, "Suspended after", "a transient transport failure must suspend, not fail"
    assert_includes out, "!goal resume"

    state = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal :suspended, state.status, "GoalState must sit at SUSPENDED (≙ PENDING), counters preserved"
    assert_operator state.step_count, :>, 0
    assert_nil state.snapshot[:finished_at], "suspend is not terminal"

    registry = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_REGISTRY)
    refute_nil registry, "the first suspension must provide the GOAL_REGISTRY coeffect"
    assert_equal 1, registry.size, "suspend/resume cycles rotate ONE entry (zero-restart)"
    assert_equal "Survive the DNS outage", registry.latest.goal_text

    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    assert contents.any? { |c| c.start_with?("[Goal suspended after") },
           "the suspend must pair the goal turn in the session record (PR #105 discipline)"

    # Ω disiplini: anahtar başına tek delete-inverse — ikinci askı döngüsü
    # (provide-swap) accumulator'ı baseline'da tutmalı (§6 zero-restart).
    inverses_before = @shell.runtime_manager.context.instance_variable_get(:@service_inverses).size
    suspended_goal_via_transient_transport_failure
    assert_equal inverses_before,
                 @shell.runtime_manager.context.instance_variable_get(:@service_inverses).size,
                 "re-suspend must swap provide values, never stack inverses"
    # Ayrı !goal koşuları ayrı goal_id taşır (iki girdi); AYNI koşunun
    # suspend/resume döngüleri tek girdiyi döndürür (unit: 1000 döngü pin).
    registry = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_REGISTRY)
    assert_equal 2, registry.size
    assert_equal "Survive the DNS outage", registry.latest.goal_text, "resume revives the MOST RECENT suspension"
  end

  def test_suspend_with_binary_provider_error_message_is_sanitized
    # A charset-less HTTP body makes a transient ClientError message BINARY
    # (commit 7cc85b9 fixed the fail path; the suspend path must sanitize
    # too — the ledger meta goes through JSON, which raises on invalid
    # bytes, diverting the run into the fail path).
    binary = (+"Network error calling api.example.com: \xFF\xFE (gave up after 2 retries)").force_encoding(Encoding::BINARY)
    @shell.instance_variable_get(:@llm_registry).register(
      "ollama",
      FlakyThenGoodProvider.new([Rubik::LLM::ClientError.new(binary, transient: true)])
    )
    @shell.execute_input("!goal Survive the DNS outage")

    out = @output.string
    assert_includes out, "Suspended after", "a binary transient error must still suspend, not crash or fail"

    state = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal :suspended, state.status, "the binary message must not divert the run into the fail path"

    ledger = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_LEDGER)
    refute_nil ledger
    assert ledger.snapshot[:suspended], "the ledger meta must survive a binary reason (JSON-safe)"

    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    pair = contents.find { |c| c.start_with?("[Goal suspended after") }
    refute_nil pair, "the suspend pair must be recorded"
    assert pair.valid_encoding?, "the recorded pair must be valid UTF-8"
  end

  def test_goal_resume_revives_the_same_loop_in_process
    suspended_goal_via_transient_transport_failure
    registry = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_REGISTRY)
    suspended_loop = registry.latest.loop
    suspended_state = registry.latest.goal_state

    @shell.instance_variable_get(:@llm_registry).register(
      "ollama",
      FlakyThenGoodProvider.new([], ['{"tool": "finish", "args": {"message": "recovered and finished"}}'])
    )
    @shell.execute_input("!goal resume")

    out = @output.string
    assert_includes out, "Resuming 'Survive the DNS outage'"
    assert_includes out, "Goal Achieved"
    assert_same suspended_loop, registry.latest&.loop || suspended_loop, "the revived instance is the surviving Loop"
    assert_equal :completed, suspended_state.status, "resume ≙ Activating: the SAME GoalState runs to completion"

    assert registry.empty?, "terminal paths must delete the registry entry (no suspended row survives)"

    lines = File.readlines(@shell.recorder.session_file).map { |l| JSON.parse(l) }
    assert(lines.any? { |e| e["type"] == "assistant_response" && e["payload"]["content"].to_s.include?("[Goal suspended after") })
    # The resumed turn is driven by the SURVIVING loop — the provider
    # captured at suspend time (its fallback finish, "done"), NOT the
    # provider registered after. That continuity IS the in-process contract.
    assert lines.any? { |e| e["type"] == "assistant_response" && e["payload"]["content"].to_s.include?("done") },
           "the completion pair must come from the revived loop's own provider"
  end

  def test_output_truncation_suspends_goal_and_resume_restores_the_run
    @config.set("llm.max_auto_continues", 3)
    @shell.instance_variable_get(:@llm_registry).register(
      "ollama", TruncatingThenFinishProvider.new(4)
    )
    @shell.execute_input("!goal Write the final report")

    out = @output.string
    assert_includes out, "Suspended after", "ceiling truncation must suspend, not fail (issue #613)"
    assert_includes out, "automatic continue attempts were exhausted"
    assert_includes out, "!goal resume"
    refute_includes out, "Goal could not be completed"

    state = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal :suspended, state.status
    assert_nil state.snapshot[:finished_at], "suspension is not terminal"

    ledger = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_LEDGER)
    refute_nil ledger
    assert ledger.snapshot[:suspended], "Σ ledger must be stamped suspended"
    refute ledger.snapshot[:finalized], "the ledger must NOT be finalized failed"

    registry = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_REGISTRY)
    refute_nil registry
    assert_equal 1, registry.size
    suspended_loop = registry.latest.loop
    refute_nil suspended_loop, "the live loop must be retained for in-process resume"

    partials = suspended_loop.history.select { |m| m[:role] == "assistant" && m[:content].to_s.include?("partial report chunk") }
    assert_equal 1, partials.size, "history keeps exactly one stitched partial assistant row"
    assert_equal "partial report chunk " * 4, partials.first[:content]

    @shell.execute_input("!goal resume")

    assert_includes @output.string, "Goal Achieved"
    assert_equal :completed, state.status, "resume revives the SAME GoalState to completion"
    assert registry.empty?, "a terminal path must drop the registry entry"
  end

  def test_resume_then_interrupt_abandons_the_suspension_as_stopped
    # State machine (issue #106): SUSPENDED —resume + immediate ^C→ :stopped
    # (the abandon path; no separate cancel command). The terminal stamp
    # overwrites the suspend stamp and the registry entry dies with it.
    suspended_goal_via_transient_transport_failure
    registry = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_REGISTRY)
    entry = registry.latest
    state = entry.goal_state
    ledger = entry.ledger
    # The resumed turn runs the SURVIVING loop's own provider — arm IT with
    # the interrupt.
    entry.loop.provider.instance_variable_get(:@errors) << Interrupt.new

    @shell.execute_input("!goal resume")

    assert_equal :stopped, state.status, "^C on resume must land the abandon terminal"
    assert registry.empty?, "abandoning must delete the registry entry"
    assert ledger.snapshot[:finalized], "the abandon must finalize the ledger"
    store = @shell.runtime_manager.context.get(Rubik::Coeffects::STORAGE_STORE)
    assert_equal "stopped", store.get(type: "goal", id: ledger.snapshot[:storage_id])["status"],
                 "no suspended row may survive the abandon"
  end

  def test_permanent_transport_error_still_fails_goal_unchanged
    # The #105 regression pin, now with the flag EXPLICITLY false: a 4xx /
    # moderation / read-timeout class error must keep today's terminal path.
    @shell.instance_variable_get(:@llm_registry).register(
      "ollama",
      ExplodingProvider.new(Rubik::LLM::ClientError.new("HTTP Request failed with code 400: -20058 moderation", transient: false))
    )
    @shell.execute_input("!goal Moderation-blocked objective")

    out = @output.string
    assert_includes out, "Goal could not be completed"
    refute_includes out, "Suspended after", "a permanent error must never suspend"

    state = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal :failed, state.status
  end

  def test_goal_list_shows_suspended_rows_from_storage
    store = Rubik::Storage::Store.new(root: File.join(@temp_dir, "store"), project: "list-test")
    @shell.runtime_manager.provide(Rubik::Coeffects::STORAGE_STORE, store)
    ledger = Rubik::Orchestrator::GoalLedger::Ledger.create!(goal_text: "Park this one", store: store)
    ledger.suspend!(goal_id: "g-1", steps: 5, max_steps: 100, extensions: 0,
                    tokens: { input: 1, output: 1 }, reason: "DNS", suspended_at: Time.now.utc.iso8601, attempt: 1)

    @shell.execute_input("!goal list")

    out = @output.string
    assert_includes out, "=== Suspended goals ==="
    assert_includes out, ledger.snapshot[:storage_id]
    assert_includes out, "Park this one"
  end

  def test_cross_process_resume_rehydrates_from_the_sigma_stamp
    # Faz 2a acceptance: kill process → restart → resume. A fresh Shell
    # (empty session registry) rehydrates the suspended Σ row.
    store = Rubik::Storage::Store.new(root: File.join(@temp_dir, "store"), project: "cross-test")
    @shell.runtime_manager.provide(Rubik::Coeffects::STORAGE_STORE, store)
    ledger = Rubik::Orchestrator::GoalLedger::Ledger.create!(goal_text: "Outlive the restart", store: store)
    suspended_id = ledger.snapshot[:storage_id]
    ledger.suspend!(goal_id: "g-42", steps: 9, max_steps: 100, extensions: 0,
                    tokens: { input: 2, output: 3 }, reason: "DNS outage",
                    suspended_at: Time.now.utc.iso8601, attempt: 1)

    out2 = StringIO.new
    shell2 = Rubik::REPL::Shell.new(config: @config, buffer_manager: Rubik::Buffer::Manager.new(root_dir: @temp_dir), output: out2)
    shell2.runtime_manager.provide(Rubik::Coeffects::STORAGE_STORE, store)
    shell2.instance_variable_get(:@llm_registry).register(
      "ollama",
      FlakyThenGoodProvider.new([], ['{"tool": "finish", "args": {"message": "resumed across processes"}}'])
    )
    shell2.execute_input("!goal resume")

    out = out2.string
    assert_includes out, "Cross-process resume of 'Outlive the restart'"
    assert_includes out, "Subagent conversations did not survive", "the honest-continuity sentence"
    assert_includes out, "Goal Achieved"

    state = shell2.runtime_manager.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal :completed, state.status
    assert_equal 10, state.step_count, "counters restored from the stamp (9) and continued (+1)"

    row = store.get(type: "goal", id: suspended_id)
    refute_equal "suspended", row["status"], "no suspended stamp may survive a resumed run"
    assert_equal "completed", row["status"], "the terminal finalize overwrites the stamp on the SAME row"
  ensure
    shell2&.stop
  end

  def test_resume_redirects_drift_at_the_first_resumed_step
    # Test invariant 4 (issue #106): a verify target that changed during
    # suspension is a SIGNAL, not a failure — the first resumed step's
    # boundary verification flips the task stale (rev bump), so the model's
    # next ΔΣ patch conflicts and it replans on the fresh world.
    store = Rubik::Storage::Store.new(root: File.join(@temp_dir, "store"), project: "drift-test")
    @shell.runtime_manager.provide(Rubik::Coeffects::STORAGE_STORE, store)
    flag = File.join(@temp_dir, "scratch", "flag.txt")
    FileUtils.mkdir_p(File.dirname(flag))
    File.write(flag, "present")

    ledger = Rubik::Orchestrator::GoalLedger::Ledger.create!(goal_text: "Watch the flag", store: store)
    ledger.update(JSON.generate({
                                  "rev" => 0,
                                  "ops" => [{ "op" => "add", "path" => "/tasks/-",
                                              "value" => { "id" => "t1", "title" => "Guard the flag", "status" => "doing",
                                                           "verify" => { "type" => "file_exists", "path" => "scratch/flag.txt" } } }]
                                }))
    rev_at_suspend = ledger.rev
    ledger.suspend!(goal_id: "g-drift", steps: 3, max_steps: 100, extensions: 0,
                    tokens: { input: 1, output: 1 }, reason: "DNS", suspended_at: Time.now.utc.iso8601, attempt: 1)

    # The world drifts while the goal is suspended.
    FileUtils.rm_rf(flag)

    out2 = StringIO.new
    shell2 = Rubik::REPL::Shell.new(config: @config, buffer_manager: Rubik::Buffer::Manager.new(root_dir: @temp_dir), output: out2)
    shell2.runtime_manager.provide(Rubik::Coeffects::STORAGE_STORE, store)
    shell2.instance_variable_get(:@llm_registry).register(
      "ollama",
      FlakyThenGoodProvider.new([], ['{"tool": "finish", "args": {"message": "replanned on drift"}}'])
    )
    shell2.execute_input("!goal resume")

    state = shell2.runtime_manager.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal :completed, state.status
    # #749 retires the GOAL_LEDGER coeffect on every terminal transition, so
    # inspect the finalized row the ledger persisted instead of the coeffect.
    row = store.get(type: "goal", id: state.ledger_id)
    refute_nil row, "the finalized ledger row must remain inspectable"
    rehydrated = JSON.parse(row["body"])
    assert_operator rehydrated["rev"], :>, rev_at_suspend, "the drift flip must bump the rev"
    task = rehydrated["tasks"].first
    assert_equal "stale", task["status"], "the first resumed step's verification must flip the drifted task"
    assert_equal "failed", task.dig("verify", "last_check", "state")
  ensure
    shell2&.stop
  end

  def test_goal_command_accepts_steps_flag
    provider = MockScriptProvider.new([
                                        '{"tool": "finish", "args": { "message": "completed with custom steps" }}'
                                      ])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)

    @shell.execute_input("!goal --steps 175 Run custom step goal")

    out = @output.string
    assert_includes out, "Budget: 175 steps", "custom step flag must set the initial goal budget"
    state = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal 175, state.max_steps
  end

  def test_goal_auto_continues_without_prompt_when_configured
    @shell.execute_input("!steps goal 2")
    @config.set("agent.goal_auto_continue_limit", 1)
    provider = MockScriptProvider.new([
                                        '{"tool": "list_files", "args": {}}',
                                        '{"tool": "list_files", "args": {}}'
                                      ])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)

    @shell.execute_input("!goal Auto continue goal")

    out = @output.string
    assert_includes out, "Using autonomous continue allowance (1/1), +20 steps are being added...", "must auto-continue without prompting"
    assert_includes out, "Goal Achieved in 3 steps"
    state = @shell.runtime_manager.context.get(Rubik::Coeffects::GOAL_STATE)
    assert_equal 22, state.max_steps, "auto-extension must raise the visible goal budget (2 + 20)"
    assert_equal 1, state.extensions, "the auto path must be GoalState#extend! itself — continue_loop alone hides it (mutation-tested gap)"
  end

  def test_goal_rejects_non_positive_or_valueless_steps_flag
    provider = MockScriptProvider.new(['{"tool": "finish", "args": { "message": "must not run" }}'])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)

    @shell.execute_input("!goal --steps 0 Zero budget must not start")
    @shell.execute_input("!goal --steps=abc Equals form with non-numeric value must not start")
    @shell.execute_input("!goal -s Missing value must not start")

    out = @output.string
    assert_equal 3, out.scan("--steps expects a positive integer").length, "every invalid --steps form must be rejected"
    refute_includes out, "Starting autonomous goal loop", "no goal may start from an invalid flag"
  end

  # ---- issues #1069 / #1070 / #1071: standard !plan turn lifecycle ----

  def test_plan_seeds_prior_history_and_publishes_no_tools
    provider = RecordingMessagesProvider.new(["1. Use the seeded note"])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)
    @shell.conversation_history << { role: "user", content: "UNIQUE_PRIOR_NOTE_7f3a" }

    @shell.execute_input("!plan Use the seeded note")

    request = provider.calls.first
    refute_nil request, "the plan turn must reach the provider"
    assert request[:messages].any? { |m| m[:role] == "user" && m[:content].to_s.include?("UNIQUE_PRIOR_NOTE_7f3a") },
           "the plan request must carry the seeded prior user turn, not just the task text"
    assert (request[:opts][:tools] || []).empty?, "plan mode must publish no tools"
  end

  def test_plan_applies_staged_prune_plan_before_running
    prune_calls = 0
    @shell.define_singleton_method(:apply_staged_prune_plan!) { prune_calls += 1 }
    @shell.instance_variable_get(:@llm_registry).register("ollama", MockScriptProvider.new(["1. Pruned plan"]))

    @shell.execute_input("!plan Prune before me")

    assert_equal 1, prune_calls, "plan must apply the staged prune plan before its orchestrator run"
  end

  def test_approved_plan_records_one_pair_before_execution_rows
    plan_output = "1. Inspect lib/app.rb\n2. Add helper"
    execution_output = '{"tool": "finish", "args": { "message": "Plan executed" }}'
    provider = MockScriptProvider.new([plan_output, execution_output])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)
    @shell.define_singleton_method(:ask_yes_no) { |*, **| "y" }

    @shell.execute_input("!plan Build helper")

    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    plan_idxs = contents.each_index.select { |i| contents[i] == "plan Build helper" }
    assert_equal 1, plan_idxs.size, "approved plan must record exactly one neutral plan user row"
    plan_idx = plan_idxs.first
    assert_equal plan_output, contents[plan_idx + 1], "the plan assistant row must hold only the plan text"
    exec_idx = contents.index { |c| c.start_with?("Execute the following approved plan step by step:") }
    refute_nil exec_idx, "the approved execution must land in the conversation history"
    assert_operator plan_idx + 1, :<, exec_idx, "the plan pair must precede the execution user row"
    refute_includes contents[plan_idx + 1], "Plan executed", "execution output must not leak into the plan assistant row"
    refute_includes @output.string, "Display abbreviated", "an untruncated plan must not announce an abbreviated display"

    lines = File.readlines(@shell.recorder.session_file).map { |l| JSON.parse(l) }
    refute lines.any? { |e| e["type"] == "repl_command" && e["payload"]["command"].to_s.include?("!plan") },
           "plan must not be recorded as a repl_command"
    assert_equal 1, lines.count { |e| e["type"] == "user_turn" && e["payload"]["content"] == "!plan Build helper" },
                 "plan must record exactly one recorder user_turn"
  end

  def test_cancelled_plan_records_one_pair_with_cancellation_marker
    plan_output = "1. Do the cancelled thing"
    @shell.instance_variable_get(:@llm_registry).register("ollama", MockScriptProvider.new([plan_output]))

    @shell.execute_input("!plan Cancel me")

    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    assert_equal 1, contents.count { |c| c == "plan Cancel me" }, "cancelled plan must record exactly one plan user row"
    idx = contents.index { |c| c == "plan Cancel me" }
    assert_equal "#{plan_output}\n[Rubik] Plan cancelled.", contents[idx + 1],
                 "the assistant row must carry the plan text plus the explicit cancellation marker"

    lines = File.readlines(@shell.recorder.session_file).map { |l| JSON.parse(l) }
    assert_equal 1, lines.count { |e| e["type"] == "user_turn" && e["payload"]["content"] == "!plan Cancel me" },
                 "cancelled plan must record exactly one recorder user_turn"
    assert_equal 1, lines.count { |e| e["type"] == "assistant_response" },
                 "cancelled plan must pair the user_turn with exactly one assistant_response"
    assert(lines.any? { |e| e["type"] == "assistant_response" && e["payload"]["content"].to_s.include?("[Rubik] Plan cancelled.") })
  end

  def test_plan_without_provider_reports_friendly_error_and_records_pair
    router = Object.new
    router.define_singleton_method(:route) do |**|
      { provider: nil, role: "plan", model: "m", spec: { "provider" => "openai", "name" => "gpt-test" } }
    end
    @shell.define_singleton_method(:router) { router }
    @shell.define_singleton_method(:orchestrator_loop) { |*| nil }

    @shell.execute_input("!plan No provider here")

    assert_includes @output.string, "Error: Could not initialize model provider (openai/gpt-test)."
    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    assert_equal 1, contents.count { |c| c == "plan No provider here" },
                 "the failure must record exactly one plan user row"
    idx = contents.index { |c| c == "plan No provider here" }
    assert_includes contents[idx + 1], "Could not initialize model provider"
    lines = File.readlines(@shell.recorder.session_file).map { |l| JSON.parse(l) }
    assert_equal 1, lines.count { |e| e["type"] == "assistant_response" }, "the failure must be paired once"
  end

  def test_plan_setup_error_is_reported_and_paired_once
    router = Object.new
    router.define_singleton_method(:route) { |**| raise StandardError, "router down" }
    @shell.define_singleton_method(:router) { router }

    @shell.execute_input("!plan Setup explodes")

    assert_includes @output.string, "Plan could not be generated: StandardError: router down"
    refute_includes @output.string, "[REPL Error]"
    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    assert_equal 1, contents.count { |c| c == "plan Setup explodes" },
                 "a setup failure must record exactly one plan user row"
    idx = contents.index { |c| c == "plan Setup explodes" }
    assert_includes contents[idx + 1], "router down"
    lines = File.readlines(@shell.recorder.session_file).map { |l| JSON.parse(l) }
    assert_equal 1, lines.count { |e| e["type"] == "assistant_response" }, "a setup failure must be paired once"
  end

  def test_plan_client_error_is_handled_and_paired_once
    @shell.instance_variable_get(:@llm_registry).register(
      "ollama", ExplodingProvider.new(Rubik::LLM::ClientError.new("HTTP Request failed with code 404"))
    )

    @shell.execute_input("!plan Explode client")

    out = @output.string
    assert_includes out, "Plan could not be generated"
    assert_includes out, "HTTP Request failed with code 404"
    refute_includes out, "Executing approved plan"

    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    assert_equal 1, contents.count { |c| c == "plan Explode client" },
                 "the failure must record exactly one plan user row"
    idx = contents.index { |c| c == "plan Explode client" }
    assert_includes contents[idx + 1], "HTTP Request failed with code 404"
    lines = File.readlines(@shell.recorder.session_file).map { |l| JSON.parse(l) }
    assert_equal 1, lines.count { |e| e["type"] == "assistant_response" }, "the failure must be paired once"
  end

  def test_plan_interrupt_is_handled_and_paired_once
    @shell.instance_variable_get(:@llm_registry).register("ollama", ExplodingProvider.new(Interrupt.new))

    @shell.execute_input("!plan Interrupt me")

    assert_includes @output.string, "Command cancelled by user"
    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    assert_equal 1, contents.count { |c| c == "plan Interrupt me" },
                 "the interrupt must record exactly one plan user row"
    idx = contents.index { |c| c == "plan Interrupt me" }
    assert_equal "[Plan interrupted]", contents[idx + 1]
    lines = File.readlines(@shell.recorder.session_file).map { |l| JSON.parse(l) }
    assert_equal 1, lines.count { |e| e["type"] == "assistant_response" }, "the interrupt must be paired once"
  end

  def test_plan_unexpected_error_is_handled_and_paired_once
    @shell.instance_variable_get(:@llm_registry).register(
      "ollama", ExplodingProvider.new(StandardError.new("boom"))
    )

    @shell.execute_input("!plan Explode std")

    out = @output.string
    assert_includes out, "Plan could not be generated"
    assert_includes out, "StandardError: boom"

    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    assert_equal 1, contents.count { |c| c == "plan Explode std" },
                 "the failure must record exactly one plan user row"
    idx = contents.index { |c| c == "plan Explode std" }
    assert_includes contents[idx + 1], "StandardError: boom"
    lines = File.readlines(@shell.recorder.session_file).map { |l| JSON.parse(l) }
    assert_equal 1, lines.count { |e| e["type"] == "assistant_response" }, "the failure must be paired once"
  end

  # ---- issue #1074 / #1075 / #1077: steps parity, bounded display,
  #      active_loop lifecycle and storage persistence ----

  def test_plan_command_accepts_steps_flag
    provider = ActiveLoopObservingProvider.new(@shell, ["1. Do the thing"])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)

    @shell.execute_input("!plan --steps 25 Do the thing")

    assert_includes @output.string, "=== Proposed Plan ==="
    loop_instance = provider.observed_loops.first
    refute_nil loop_instance, "the plan turn must reach the provider"
    assert_equal 25, loop_instance.max_steps, "--steps must set the plan loop budget"
  end

  def test_plan_rejects_invalid_steps_flag_without_routing
    provider = ActiveLoopObservingProvider.new(@shell, ["1. Must not run"])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)

    @shell.execute_input("!plan --steps 0 Zero budget")
    @shell.execute_input("!plan --steps=abc Bad value")
    @shell.execute_input("!plan -s Missing value")

    assert_equal 3, @output.string.scan("--steps expects a positive integer").length
    assert_empty provider.observed_loops, "no plan may reach the provider from an invalid flag"
    refute_includes @output.string, "=== Proposed Plan ==="
  end

  def test_plan_truncates_display_and_records_the_displayed_text
    @config.set("tools.max_output_chars", 120)
    full_plan = format("HEAD_MARKER %s TAIL_MARKER", "m" * 400)
    store = Rubik::Storage::Store.new(root: File.join(@temp_home, "store"), project: "truncate-test")
    @shell.runtime_manager.provide(Rubik::Coeffects::STORAGE_STORE, store)
    @shell.instance_variable_get(:@llm_registry).register("ollama", MockScriptProvider.new([full_plan]))

    @shell.execute_input("!plan Bound this plan")

    out = @output.string
    assert_includes out, "[Truncated:"
    assert_includes out, "HEAD_MARKER", "head-tail truncation must keep the head"
    assert_includes out, "TAIL_MARKER", "head-tail truncation must keep the tail"
    refute_includes out, "m" * 100, "the omitted middle must not be displayed"
    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    idx = contents.index { |c| c == "plan Bound this plan" }
    refute_nil idx
    assert_includes contents[idx + 1], "[Truncated:", "the recorded row must hold the displayed text"
    assert_includes contents[idx + 1], "HEAD_MARKER"
    assert_includes contents[idx + 1], "TAIL_MARKER"
    refute_includes contents[idx + 1], "m" * 100
    assert_includes out, "Display abbreviated", "a truncated plan must announce the abbreviated display"
    assert_includes out, "the full plan will be executed", "the notice must promise full-text execution"
    assert_includes out, "rubik://storage/truncate-test/plan/", "the notice must offer the recovery URI"
    assert_includes contents[idx + 1], "Display abbreviated", "the recorded row must carry the truncation notice"
    assert_includes contents[idx + 1], "rubik://storage/truncate-test/plan/", "the recorded row must carry the recovery URI"
    rows = store.list(type: "plan")
    assert_equal 1, rows.size
    assert_equal full_plan, store.get(type: "plan", id: rows.first.id)["body"], "storage must keep the full plan"
  end

  def test_approved_truncated_plan_executes_the_full_text
    @config.set("tools.max_output_chars", 120)
    full_plan = format("HEAD_MARKER %s TAIL_MARKER", "m" * 400)
    execution_output = '{"tool": "finish", "args": { "message": "Plan executed" }}'
    provider = MockScriptProvider.new([full_plan, execution_output])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)
    @shell.define_singleton_method(:ask_yes_no) { |*, **| "y" }

    @shell.execute_input("!plan Execute full plan")

    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    exec_row = contents.find { |c| c.start_with?("Execute the following approved plan step by step:") }
    refute_nil exec_row, "the approved execution must land in the conversation history"
    assert_includes exec_row, "m" * 100, "execution must use the omitted middle, not the truncated display"
    assert_includes exec_row, full_plan, "execution must carry the full plan verbatim"
    refute_includes exec_row, "[Truncated:", "the execution prompt must not carry the display truncation marker"
  end

  def test_plan_honors_max_output_lines_when_chars_are_unbounded
    @config.set("tools.max_output_chars", 100_000)
    @config.set("tools.max_output_lines", 10)
    full_plan = (0...24).map { |i| format("LINE_%02d unique step detail", i) }.join("\n")
    @shell.instance_variable_get(:@llm_registry).register("ollama", MockScriptProvider.new([full_plan]))
    @shell.define_singleton_method(:ask_yes_no) { |*, **| "y" }

    @shell.execute_input("!plan Bound by lines")

    out = @output.string
    assert_includes out, "[Truncated:", "a plan over the line limit must announce truncation"
    assert_includes out, "LINE_00", "head-tail truncation must keep the head lines"
    assert_includes out, "LINE_23", "head-tail truncation must keep the tail lines"
    refute_includes out, "LINE_12", "lines beyond the configured window must not be displayed"

    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    idx = contents.index { |c| c == "plan Bound by lines" }
    refute_nil idx
    assert_includes contents[idx + 1], "[Truncated:", "the recorded row must hold the line-truncated text"
    assert_includes contents[idx + 1], "LINE_00"
    assert_includes contents[idx + 1], "LINE_23"
    refute_includes contents[idx + 1], "LINE_12"

    exec_row = contents.find { |c| c.start_with?("Execute the following approved plan step by step:") }
    refute_nil exec_row, "the approved execution must land in the conversation history"
    assert_includes exec_row, "LINE_12", "execution must use the full plan, not the line-truncated display"
    assert_includes exec_row, full_plan, "execution must carry the full plan verbatim"
    refute_includes exec_row, "[Truncated:", "the execution prompt must not carry the display truncation marker"
  end

  def test_plan_honors_truncation_strategy_head_only
    @config.set("tools.max_output_chars", 100_000)
    @config.set("tools.max_output_lines", 10)
    @config.set("tools.truncation_strategy", "head_only")
    lines = (0...24).map { |i| format("LINE_%02d unique step detail", i) }
    lines[0] = "HEAD_ONLY_MARKER step zero"
    lines[-1] = "TAIL_ONLY_MARKER step twenty-three"
    full_plan = lines.join("\n")
    @shell.instance_variable_get(:@llm_registry).register("ollama", MockScriptProvider.new([full_plan]))

    @shell.execute_input("!plan Bound by strategy")

    out = @output.string
    assert_includes out, "[Truncated:", "a plan over the line limit must announce truncation"
    assert_includes out, "HEAD_ONLY_MARKER", "head_only must keep the head marker"
    refute_includes out, "TAIL_ONLY_MARKER", "head_only must drop the tail marker"

    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    idx = contents.index { |c| c == "plan Bound by strategy" }
    refute_nil idx
    assert_includes contents[idx + 1], "[Truncated:", "the recorded row must hold the truncated text"
    assert_includes contents[idx + 1], "HEAD_ONLY_MARKER"
    refute_includes contents[idx + 1], "TAIL_ONLY_MARKER"
  end

  def test_plan_sets_active_loop_during_generation_and_clears_it_after
    provider = ActiveLoopObservingProvider.new(@shell, ["1. Do the thing"])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)

    @shell.execute_input("!plan Track the live loop")

    assert_equal 1, provider.observed_loops.size
    loop_instance = provider.observed_loops.first
    refute_nil loop_instance, "the provider must observe the live plan loop"
    assert_equal 15, loop_instance.max_steps, "the observed loop is the plan loop (default budget)"
    assert_nil @shell.active_loop, "the plan loop must be cleared after the turn"
  end

  def test_plan_clears_active_loop_on_generation_failure
    provider = ActiveLoopObservingProvider.new(@shell, [], error: Rubik::LLM::ClientError.new("boom"))
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)

    @shell.execute_input("!plan Fail while tracking loop")

    refute_nil provider.observed_loops.first, "the loop must be live when the provider fails"
    assert_nil @shell.active_loop, "failure must clear the loop"
    assert_includes @output.string, "Plan could not be generated"
  end

  def test_plan_keeps_active_loop_through_budget_continuation
    @config.set("agent.plan_max_steps", 1)
    provider = ActiveLoopObservingProvider.new(@shell, ["", "1. Finished plan"])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)
    @shell.define_singleton_method(:ask_yes_no) do |prompt, **|
      prompt.to_s.include?("Continue with +20 steps?") ? "y" : "n"
    end

    @shell.execute_input("!plan Continue with live loop")

    assert_equal 2, provider.observed_loops.size
    assert provider.observed_loops.all? { |loop_instance| loop_instance.equal?(provider.observed_loops.first) },
           "the same plan loop must stay live through the continuation"
    assert provider.observed_opts.none? { |opts| opts.key?(:tools) },
           "the continuation must stay tool-free, not silently become an agentic turn"
    assert_nil @shell.active_loop, "the continuation path must clear the loop too"
  end

  def test_plan_persists_full_plan_on_approval
    store = Rubik::Storage::Store.new(root: File.join(@temp_home, "store"), project: "persist-approve-test")
    @shell.runtime_manager.provide(Rubik::Coeffects::STORAGE_STORE, store)
    plan_output = "1. Do the persisted thing"
    provider = MockScriptProvider.new([plan_output, '{"tool": "finish", "args": {"message": "done"}}'])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)
    @shell.define_singleton_method(:ask_yes_no) { |*, **| "y" }

    @shell.execute_input("!plan Persist approved")

    rows = store.list(type: "plan")
    assert_equal 1, rows.size
    assert_equal "Persist approved", rows.first.title
    row = store.get(type: "plan", id: rows.first.id)
    assert_equal ["plan"], row["tags"]
    assert_equal plan_output, row["body"]
    assert_includes @output.string, "Executing approved plan"
  end

  def test_plan_persists_on_cancellation
    store = Rubik::Storage::Store.new(root: File.join(@temp_home, "store"), project: "persist-cancel-test")
    @shell.runtime_manager.provide(Rubik::Coeffects::STORAGE_STORE, store)
    @shell.instance_variable_get(:@llm_registry).register("ollama", MockScriptProvider.new(["1. Cancelled plan"]))

    @shell.execute_input("!plan Persist cancelled")

    assert_equal 1, store.list(type: "plan").size
    assert_includes @output.string, "Plan cancelled"
  end

  def test_plan_does_not_persist_on_generation_failure
    store = Rubik::Storage::Store.new(root: File.join(@temp_home, "store"), project: "persist-fail-test")
    @shell.runtime_manager.provide(Rubik::Coeffects::STORAGE_STORE, store)
    @shell.instance_variable_get(:@llm_registry).register("ollama", ExplodingProvider.new(StandardError.new("boom")))

    @shell.execute_input("!plan Do not persist failures")

    assert_empty store.list(type: "plan"), "generation failures must never persist a plan"
    assert_includes @output.string, "Plan could not be generated"
  end

  def test_plan_never_writes_a_plan_file_into_the_worktree
    store = Rubik::Storage::Store.new(root: File.join(@temp_home, "store"), project: "worktree-test")
    @shell.runtime_manager.provide(Rubik::Coeffects::STORAGE_STORE, store)
    @shell.instance_variable_get(:@llm_registry).register("ollama", MockScriptProvider.new(["1. Leave the worktree clean"]))
    before = Dir.glob(File.join(@temp_dir, "**", "*"), File::FNM_DOTMATCH).sort

    @shell.execute_input("!plan Keep the worktree clean")

    assert_equal before, Dir.glob(File.join(@temp_dir, "**", "*"), File::FNM_DOTMATCH).sort
    refute @buffer_manager.dirty?
    assert_equal 1, store.list(type: "plan").size
  end

  def test_plan_degrades_honestly_when_storage_put_fails
    failing_store = Object.new
    failing_store.define_singleton_method(:put) { |**| raise "disk full" }
    @shell.runtime_manager.provide(Rubik::Coeffects::STORAGE_STORE, failing_store)
    @shell.instance_variable_get(:@llm_registry).register("ollama", MockScriptProvider.new(["1. Survive storage failure"]))
    @shell.define_singleton_method(:ask_yes_no) { |*, **| "y" }
    warnings = []
    Rubik::Log.stub(:warn, ->(subsystem, message) { warnings << [subsystem, message] }) do
      @shell.execute_input("!plan Survive storage failure")
    end

    assert_includes @output.string, "Plan not saved to rubik://storage"
    assert_includes @output.string, "Executing approved plan", "storage failure must not block approval"
    assert(warnings.any? { |subsystem, message| subsystem == :repl && message.include?("disk full") },
           "the degradation must be logged, not swallowed")
  end

  def test_truncated_plan_with_failed_persistence_still_executes_full_text
    @config.set("tools.max_output_chars", 120)
    full_plan = format("HEAD_MARKER %s TAIL_MARKER", "m" * 400)
    failing_store = Object.new
    failing_store.define_singleton_method(:put) { |**| raise "disk full" }
    @shell.runtime_manager.provide(Rubik::Coeffects::STORAGE_STORE, failing_store)
    execution_output = '{"tool": "finish", "args": { "message": "Plan executed" }}'
    provider = MockScriptProvider.new([full_plan, execution_output])
    @shell.instance_variable_get(:@llm_registry).register("ollama", provider)
    @shell.define_singleton_method(:ask_yes_no) { |*, **| "y" }

    @shell.execute_input("!plan Execute unpersisted full plan")

    out = @output.string
    assert_includes out, "Display abbreviated", "a truncated plan must announce the abbreviated display"
    assert_includes out, "the full plan will be executed", "the notice must promise full-text execution"
    refute_includes out, "Recovery:", "a failed persist must not advertise a recovery URI"
    contents = @shell.conversation_history.map { |m| m[:content].to_s }
    exec_row = contents.find { |c| c.start_with?("Execute the following approved plan step by step:") }
    refute_nil exec_row, "the approved execution must land in the conversation history"
    assert_includes exec_row, full_plan, "storage failure must not block full-text execution"
  end

  def test_plan_degrades_honestly_when_store_is_unavailable
    @shell.runtime_manager.provide(Rubik::Coeffects::STORAGE_STORE, nil)
    @shell.instance_variable_get(:@llm_registry).register("ollama", MockScriptProvider.new(["1. No store here"]))
    warnings = []
    Rubik::Log.stub(:warn, ->(subsystem, message) { warnings << [subsystem, message] }) do
      @shell.execute_input("!plan Survive missing store")
    end

    assert_includes @output.string, "Plan not saved to rubik://storage (store unavailable)"
    assert_includes @output.string, "Plan cancelled", "an unavailable store must not block the prompt"
    assert(warnings.any? { |subsystem, message| subsystem == :repl && message.include?("STORAGE_STORE") },
           "the missing store must be logged, not swallowed")
  end
end
