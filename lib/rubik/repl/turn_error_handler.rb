# frozen_string_literal: true

require_relative "../log"

module Rubik
  module REPL
    # Issue #1026: rescue bodies and ensure teardown for free-text turns.
    # Self stays the Shell; `interrupted` is the orchestrator's local, passed
    # explicitly so cleanup never masks the in-flight exception. Included by
    # InputExecution — every collaborator called below is a Shell method.
    #
    # Issue #1027: the notice/reap verbs below are mandatory Shell members
    # (Lifecycle is always included in Shell), so they are called directly —
    # no respond_to? guard may silently skip a required cleanup.
    module TurnErrorHandler
      # Interrupt rescue body: the user cancelled — queued wake debts settle
      # here. Each queued notice already lives in @conversation_history (idle
      # path injects at route time), so draining loses nothing the model
      # needed. `interrupted = true` stays in the orchestrator so the ensure
      # reads the flag before this runs.
      def handle_interrupted_free_text!(text, task, orchestrator)
        clear_pending_wake_notices!
        Rubik::REPL::InterruptHandler.restore_console_after_interrupt
        # Propagate the cancellation to owned work (issue #125) and report the
        # fact: with nothing owned running this reads as an interrupted wait,
        # with owned descendants it reads as a cancelled task tree.
        task_cancellation_lines(cancel_foreground_task!(task)).each { |line| @output.puts line }
        # Dedicated event type: restore_session must NOT hydrate this as a
        # dialogue turn (the user_turn recorded at method entry already
        # carries the question; a repl_command-style pair would duplicate it).
        @recorder&.record("cancelled_turn",
                          "question" => text.to_s.strip[0, 80],
                          "reason" => "Interrupted by user (^C)")
        @output.puts "\n⚠️ [Rubik::Agent] Task cancelled by user (^C)."
        record_failed_turn_unless_outcome!(text, "cancelled", "Interrupted by user (^C)", orchestrator)
        merge_failed_turn_tool_history!(orchestrator)
      end

      # LLM::ClientError rescue body. e.message may carry binary bytes (raw
      # HTTP error bodies). Printing or recording those would raise INSIDE the
      # rescue clause, bypassing every sibling handler and surfacing as a bare
      # Encoding::CompatibilityError at the REPL prompt instead of the real
      # LLM error. Sanitize before use.
      def handle_llm_client_error!(text, error, orchestrator)
        message = Rubik::Platform.safe_utf8(error.message)
        @output.puts "[Rubik::LLM Error] #{message}"
        record_failed_turn_unless_outcome!(text, "failed", message, orchestrator)
        merge_failed_turn_tool_history!(orchestrator)
        stash_and_announce_resume!(orchestrator) unless @autonomous_turn
      end

      # StandardError rescue body: same binary-byte sanitization as the LLM
      # error path above.
      def handle_unexpected_error!(text, error, orchestrator)
        message = Rubik::Platform.safe_utf8(error.message)
        @output.puts "[Error] #{error.class}: #{message}"
        record_failed_turn_unless_outcome!(text, "failed", "#{error.class}: #{message}", orchestrator)
        merge_failed_turn_tool_history!(orchestrator)
      end

      # #686: a successful outcome is already in history. A later error in the
      # settle tail is logged instead of posting a second turn_finished event
      # and a contradictory "[Turn failed: …]" row.
      def record_failed_turn_unless_outcome!(text, kind, reason, orchestrator)
        if @turn_outcome_recorded
          Rubik::Log.warn(:repl, "[rubik] late turn error after the outcome was recorded: #{reason}")
          return
        end
        record_failed_turn!(text, kind, reason, orchestrator)
      end

      # Ensure-phase teardown. Cleanup must never mask the in-flight exception
      # (Interrupt, LLM error): each step reports its own failure to stderr
      # instead of raising. `interrupted` is the orchestrator's local, passed
      # explicitly (Wakeloop fix 2026-10-09: an interrupted turn must not
      # re-arm the wake cycle).
      def teardown_free_text_turn!(interrupted, orchestrator, renderer, md_stream)
        @active_loop = nil
        @active_task = nil
        # Flush a half-streamed markdown tail so an interrupt never eats the last
        # line.
        begin
          md_stream&.finish { |seg| @output.print seg }
        rescue StandardError => e
          Rubik::Log.warn(:repl, "[rubik] markdown tail flush failed: #{e.class}: #{e.message}")
        end
        kill_spinner!(renderer&.spinner)
        flush_subagent_notices!
        # #686: quiet notices buffered during the turn have no interactive
        # prompt to drain them in stream/agent-only sessions. A failing
        # output must not mask the in-flight exception from this ensure.
        begin
          @terminal_guard&.flush_notices!
        rescue StandardError => e
          Rubik::Log.warn(:repl, "[rubik] turn notice flush failed: #{e.class}: #{e.message}")
        end
        # Session review B3: notices stranded in the ended loop's inbox never
        # reached the model channel and owed no wake — an idle maestro learned
        # about a budget pause only at the next manual prompt (11 min in the
        # reported session). Deliver them into history and arm the wake.
        # Wakeloop fix 2026-10-09: NOT after an interrupt (the user cancelled;
        # the cycle must not resume) and NOT from an autonomous notice turn
        # (a synthetic turn must never spawn another — the prompt comes back).
        deliver_stranded_loop_notices!(
          orchestrator,
          arm_wake: !interrupted && !@autonomous_turn
        )
        reap_dead_kernel_units!
      end
    end
  end
end
