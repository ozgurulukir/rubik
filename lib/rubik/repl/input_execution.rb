# frozen_string_literal: true

require "stringio"
require_relative "../log"
require_relative "../coeffects"
require_relative "../llm/provider_key"
require_relative "../tools/fuzzy_matcher"
require_relative "../tools/full_text_pointer"
require_relative "tee_io"
require_relative "../storage/layout"
require_relative "turn_cancellation"
require_relative "turn_error_handler"
require_relative "turn_resume"

module Rubik
  module REPL
    # Öneri 3 (Kademe 2): Shell'den ayrılan girdi yürütme ve çıktı yakalama
    # sorumluluğu. with_output/capture_output I/O geçişini; execute_command
    # bang-komut dispatch'ini (kayıt, truncation, konuşma geçmişi işleme);
    # execute_free_text serbest metin turn'inin tam yaşam döngüsünü kodlar
    # (route → loop kurulum → devam sorusu → araç-geçmişi birleştirme →
    # kayıt → akış/render → hata/iptal temizliği).
    # Durum Shell'de yaşar (@output, @recorder, @conversation_history,
    # @active_loop, ...); bu modül yalnızca yürütme politikasını kodlar.
    module InputExecution
      # Issue #1026: cohesive collaborators are mixed in, not delegated to —
      # `self` stays the Shell and every method below still reads shell state.
      # Include order is irrelevant here (no name collisions); each collaborator
      # calls only Shell methods supplied by a sibling module.
      include TurnCancellation
      include TurnErrorHandler
      include TurnResume

      def with_output(new_io)
        orig = @output
        @output = new_io
        @terminal_guard.output = new_io if @terminal_guard
        yield
      ensure
        @output = orig
        @terminal_guard.output = orig if @terminal_guard
      end

      def capture_output(&)
        StringIO.new.tap { |io| with_output(io, &) }.string
      end

      # Per-dispatch closed view handed to bang-command handlers (see
      # CommandContext). Cheap by design — holds only the shell reference;
      # the capture-aware IO is read live off the shell, so it reflects
      # with_output's swap at call time.
      def command_context
        Rubik::REPL::CommandContext.new(self)
      end

      def execute_command(parsed)
        # Plan 109 staleness rule: this turn's context already includes the
        # idle-injected notices in @conversation_history — a surviving
        # pending wake would turn the next stray Enter into a redundant
        # notice turn.
        clear_pending_wake_notices!
        # Issue #985: normalize once before lookup in both branches — NBSP-
        # padded names reach their handler/alias, invalid counts as ""
        # and falls to the unknown-command path below.
        normalized = Rubik::LLM::ProviderKey.normalize(parsed.command_name).delete_prefix("!")
        cmd_name = @plugin_manager ? @plugin_manager.resolve_alias(normalized) : normalized
        cmd_meta = @commands[cmd_name]

        if cmd_meta
          @hooks.trigger(:before_command, parsed.command_name, parsed.args)

          # Lifecycle cmds + goal/plan (which self-manage their own history
          # turns). Issue #757: the check must see the RESOLVED command name —
          # an alias to an untracked lifecycle command ("k" -> "clear") must
          # take the same untracked branch, or the cleared window gets the
          # command's own output pushed back as a user/assistant pair and a
          # repl_command row is recorded.
          untracked_commands = ["quit", "exit", "clear", "reset", "goal", "plan"]
          if untracked_commands.include?(cmd_name)
            begin
              cmd_meta[:handler].call(parsed.args, command_context)
            rescue Interrupt
              Rubik::REPL::InterruptHandler.restore_console_after_interrupt
              @output.puts "\n⚠️ [Rubik] Command cancelled by user (^C)."
            ensure
              # !goal dahil lifecycle komutları tracked dal ile aynı spinner
              # garantisini taşır (field incident 2026-10-12: !goal'ten kaçan
              # ClientError'da öksüz spinner terminali kilitli gösterdi).
              kill_command_spinner!
            end
          else
            captured = StringIO.new
            cmd_interrupted = false
            with_output(TeeIO.new(@output, captured)) do
              # Built INSIDE the capture swap so ctx.out is the TeeIO — the
              # handler's prints reach the recorder and LLM-history truncation.
              cmd_meta[:handler].call(parsed.args, command_context)
            rescue Interrupt
              cmd_interrupted = true
              Rubik::REPL::InterruptHandler.restore_console_after_interrupt
              @output.puts "\n⚠️ [Rubik] Command cancelled by user (^C)."
            ensure
              # A command (!plan/!goal) may leave a live spinner if it died mid-wait.
              kill_command_spinner!
            end
            output_text = captured.string.strip
            if !cmd_interrupted && !output_text.empty?
              clean_raw = Rubik::Security::Redactor.redact(parsed.raw)
              # Issue #757: replay re-executes recorded commands for history
              # hydration, but must not re-record them into the live session
              # — this is the only recorder write without the @replaying
              # guard, and the row lands in the very JSONL file !replay is
              # iterating. Every sibling recorder write carries the guard.
              @recorder&.record_repl_command(clean_raw, output_text) unless @replaying
              # Plan 61 D-8: bound what a bang command leaves in LLM memory; the recorder keeps the full text.
              max_chars = Rubik::Storage::Layout.config_get(@config, "tools.max_output_chars", Rubik::Tools::Truncator::DEFAULT_MAX_CHARS)
              # Deliberately context-scoped (issue #349 F8): truncation_strategy is a
              # tool-output contract (the two orchestrator planes); bang-command echo
              # is REPL history capture and stays head_tail, outside the knob's promise.
              trunc = Rubik::Tools::Truncator.truncate(output_text, max_chars: max_chars, strategy: :head_tail)
              store_ctx = @runtime_manager&.context
              # Coeffects.get is nil-safe: an unwired context yields nil and the
              # pointer seam stays a no-op (byte-identical output).
              store = Rubik::Coeffects.get(store_ctx, Rubik::Coeffects::STORAGE_STORE)
              pointer = Rubik::Tools::FullTextPointer.attach(
                store: store, full_text: output_text, trunc: trunc, title: "bang command output: #{parsed.command_name}"
              )
              @conversation_history << { role: "user", content: clean_raw.delete_prefix("!") } # bangs stay out of LLM history; recorder keeps the literal
              @conversation_history << { role: "assistant", content: trunc[:truncated] ? "#{trunc[:text]}#{pointer}" : output_text }
              trim_conversation_window!
            end
          end

          @hooks.trigger(:after_command, parsed.command_name, parsed.args)
          reap_dead_kernel_units!
        else
          # Issue #1022: a bounded did-you-mean hint replaces the full 24+
          # command dump. `normalized` (not the raw parsed name) keeps the
          # #985 NBSP/UTF-8 normalization contract.
          near = Rubik::Tools::FuzzyMatcher.best_matches(normalized, @commands.keys, limit: 3)
          hint = if near.empty?
                   ""
                 else
                   names = near.map { |c| "!#{c}" }.join(" or ")
                   " Did you mean #{names}?"
                 end
          @output.puts "Unknown command: !#{parsed.command_name}.#{hint} (see !help)."
        end
      end

      # Plan 109 Faz B4: marker prefix makes the system-initiated origin
      # visible in the recorder/session (user decision: honest provenance).
      NOTICE_TURN_MARKER = "[reactive subagent wake-up]"

      # Plan 109 Faz B4: the autonomous notice-evaluation turn. The queued
      # notices ALREADY ride @conversation_history as
      # <subagent_notifications> XML (idle-branch injection); the drained
      # payload only builds a roster so the model can target ids
      # immediately — the prompt never duplicates the XML. Reentrancy is
      # excluded by construction: inside execute_free_text, @active_loop
      # is set before orchestrator.run, so any event arriving mid-turn
      # takes the ACTIVE path (loop inbox), never the idle path — no
      # recursive wake. Wakeloop fix 2026-10-09: the residual idle-path
      # windows (an event landing before @active_loop is set, or in the
      # ensure tail after it is cleared) are closed by @autonomous_turn —
      # route_subagent_notice's idle branch still injects and prints but
      # does not arm the wake while this flag is up, so an autonomous turn
      # can never chain into another one.
      def execute_subagent_notice_turn!
        notices = drain_pending_wake_notices!
        return false if notices.empty?

        roster = notices.map { |n| "#{n[:id]}:#{n[:kind]}" }.uniq.join(", ")
        # Wakeloop fix 2026-10-09: an AUTONOMOUS turn must not spawn another
        # one. Stranded notices this turn leaves behind still reach history
        # (no loss), but they do not re-arm the wake — the prompt comes back
        # and the backlog waits for the user's next Enter.
        begin
          @autonomous_turn = true
          execute_free_text(
            "#{NOTICE_TURN_MARKER} Background subagent activity arrived while the prompt was idle " \
            "(#{roster}). Evaluate the <subagent_notifications> blocks in your conversation history: " \
            "extend the budget of paused-but-promising subagents (manage_subagents action: 'extend_budget'), " \
            "steer with send_message, retrieve finished results (manage_subagents action: 'wait'), " \
            "wrap up or kill stale work, or report outcomes to the user. The user did not type this " \
            "turn — it fired automatically. If nothing needs your attention, finish with a one-line status summary."
          )
        ensure
          @autonomous_turn = false
        end
        true
      end

      # Named phases of the free-text turn (issue #445): execute_free_text is
      # the orchestrator — arming → routing → display/loop assembly → run →
      # settle, with the rescue ladder and ensure teardown delegated to their
      # own helpers below. All helpers run on the Shell (self stays the shell,
      # so @output/@recorder reads are unchanged); every piece of state that
      # was a local of the old monolith (task, renderer, md_stream, theme,
      # md_enabled, orchestrator, interrupted) reaches its consumer explicitly
      # as a parameter — nothing is passed through self or ambient state.
      def execute_free_text(text)
        # Wakeloop fix 2026-10-09: ^C settles the wake debt instead of
        # letting the interrupted turn's own ensure re-arm the cycle. Bound
        # FIRST: every line between here and the rescue clauses can raise
        # (recorder file IO, bus emit), and the ensure reads this local —
        # an unbound read would mask the in-flight exception with a
        # NameError, breaking the "cleanup must never mask" contract.
        interrupted = false
        # Resume bayatlaşması: kullanıcı yeni bir görev yazdıysa duraklatılmış
        # turn teklifi geçersizdir (otonom notice turn'i stash'i ezmez —
        # kullanıcının "devam et"i bir notice turn'ine kurban edilmesin).
        @resumable_turn = nil unless @autonomous_turn
        task = start_free_text_turn!(text)
        renderer = md_stream = orchestrator = nil
        routed = route_free_text!(text)
        return if routed.nil?

        # #685: re-providing the SAME provider object forces a full fiber
        # reconcile and rebuilds every active fiber injecting llm_client.
        ctx = @runtime_manager&.context
        @runtime_manager.provide(:llm_client, routed[:provider]) unless Rubik::Coeffects.get(ctx, Rubik::Coeffects::LLM_CLIENT).equal?(routed[:provider])

        # Pruner apply seam (context-pruner 2026-10-09): budayıcı bir plan
        # aşamaladıysa pencereyi turn tohumlanmadan ÖNCE takas et (knob
        # kapalıysa no-op; !plan'ın execute_free_text devri ve otonom notice
        # turn'leri buradan geçer).
        apply_staged_prune_plan!

        max_steps = Rubik::Storage::Layout.config_get(@config, "agent.max_steps", 40).to_i
        warn_ratio = Rubik::Storage::Layout.config_get(@config, "agent.warn_at_ratio", 0.75).to_f
        theme = self.theme
        renderer, md_stream, md_enabled = build_turn_display(theme, max_steps)
        orchestrator = build_turn_orchestrator(routed, max_steps, warn_ratio, renderer, md_stream)

        res = run_free_text_loop_with_auto_continue!(orchestrator, text, renderer, md_stream)
        settle_free_text_result!(text, res, orchestrator: orchestrator, theme: theme, md_enabled: md_enabled)
      rescue Interrupt
        interrupted = true
        handle_interrupted_free_text!(text, task, orchestrator)
      rescue Rubik::LLM::ClientError => e
        handle_llm_client_error!(text, e, orchestrator)
      rescue StandardError => e
        handle_unexpected_error!(text, e, orchestrator)
      ensure
        teardown_free_text_turn!(interrupted, orchestrator, renderer, md_stream)
      end

      # Arming phase: publishes the turn's task-cancellation token (issue #125
      # — the turn owns the subagents it spawns; ^C cancels it and the
      # supervisor stops exactly the owned descendants; detached work and
      # older turns' executions carry different tokens and survive), settles
      # the wake debt and records the turn's entry events. Returns the token
      # for the rescue ladder.
      def start_free_text_turn!(text)
        @turn_outcome_recorded = false
        task = Rubik::Orchestrator::TaskCancellation.new
        @active_task = task
        @runtime_manager&.provide(Rubik::Coeffects::TASK_CANCELLATION, task)
        # Plan 109 staleness rule (see execute_command): a real turn's
        # context already includes the idle-injected notices. The notice
        # turn itself drains first, so this clear is a no-op for it.
        clear_pending_wake_notices!
        @recorder&.record_user_turn(text) unless @replaying
        @event_bus.emit(:prompt_received, prompt: text)
        task
      end

      # Routing phase: resolves the turn route; when no LLM provider is
      # available, reports the failure (message + failed-turn record) and
      # returns nil so the caller aborts the turn — ensure still unwinds.
      def route_free_text!(text)
        routed = resolve_turn_route(text)
        return routed if routed[:provider]

        spec_str = routed[:spec].is_a?(Hash) ? "#{routed[:spec]['provider']}/#{routed[:spec]['name']}" : routed[:spec].to_s
        @output.puts "Error: Could not initialize model provider (#{spec_str})."
        record_failed_turn!(text, "failed", "no LLM provider available (#{spec_str})", nil)
        nil
      end

      # Display phase: builds the step renderer and the live markdown stream.
      # Returns [renderer, md_stream, md_enabled]; md_enabled flows to the
      # batch-render path in settle_free_text_result!.
      def build_turn_display(theme, max_steps)
        renderer = @ui_renderer || Rubik::UI::Renderer.new(config: @config, max_steps: max_steps, output: @output, theme: theme)
        md_enabled = Rubik::Storage::Layout.config_get(@config, "ui.markdown", "live") != "off"
        md_stream = Rubik::UI::MarkdownStream.new(theme, enabled: md_enabled)
        [renderer, md_stream, md_enabled]
      end

      # Loop-assembly phase: builds the orchestrator loop with the turn's
      # step handler wired to the turn's renderer and markdown stream.
      def build_turn_orchestrator(routed, max_steps, warn_ratio, renderer, md_stream)
        orchestrator_loop(
          provider: routed[:provider],
          model: routed[:model],
          max_steps: max_steps,
          warn_at_ratio: warn_ratio,
          context_limit: routed[:context_limit],
          max_output_tokens: routed[:max_output_tokens],
          on_step: turn_step_handler(renderer, md_stream)
        )
      end

      # The per-step streaming policy for free-text turns. The lambda closes
      # over renderer/md_stream (passed explicitly) and the Shell's live
      # @output/@recorder — self at invocation time is still the Shell, the
      # same closure the inline version had.
      def turn_step_handler(renderer, md_stream)
        lambda { |step_info|
          case step_info[:type]&.to_sym
          when :chunk
            renderer.render(step_info) # stops spinner before raw output
            md_stream.push(step_info[:delta]) { |seg| @output.print seg }
            @output.flush if @output.respond_to?(:flush)
          when :chunk_end
            renderer.render(step_info)
            md_stream.finish { |seg| @output.print seg }
            @output.flush if @output.respond_to?(:flush)
          when :tool_call
            @recorder&.record_tool_call(step_info[:tool], step_info[:args], call_id: step_info[:call_id]) unless @replaying
            formatted = renderer.render(step_info)
            @output.puts formatted if formatted && !formatted.empty?
            @output.flush if @output.respond_to?(:flush)
          when :tool_result
            @recorder&.record_tool_result(step_info[:tool], step_info[:output], status: step_info[:status] || :ok, call_id: step_info[:call_id]) unless @replaying
            formatted = renderer.render(step_info)
            @output.puts formatted if formatted && !formatted.empty?
            @output.flush if @output.respond_to?(:flush)
          else
            formatted = renderer.render(step_info)
            if formatted && !formatted.empty?
              @output.puts formatted
              @output.flush if @output.respond_to?(:flush)
            end
          end
        }
      end

      # Run phase: publishes @active_loop before the loop starts (the
      # reentrancy guard relied on by execute_subagent_notice_turn! and
      # route_subagent_notice's idle branch) and drives the
      # budget-exhausted continue prompt. Returns the final loop result.
      def run_free_text_loop(orchestrator, text)
        @active_loop = orchestrator
        res = orchestrator.run(text, conversation_history: @conversation_history)
        drive_budget_continuations!(orchestrator, res)
      end

      # Issue #820: bounded auto-continue for a transient provider error on
      # the main turn. A transient ClientError (429/5xx/network/stream-abort)
      # normally ends the turn and passes through a typed `continue`; unattended
      # runs have no human, so re-enter through the SAME resume seam the
      # typed continue uses (Loop#resume_turn! — run() is never re-called, so
      # already-completed tool calls are not re-executed). The cap is a hard
      # ceiling; exhaustion re-raises so the existing handler stashes a
      # resumable turn for the operator. Non-transient errors never
      # auto-continue.
      #
      # Issue #827 item 2: an operator-resumed turn (`execute_resumed_turn!`)
      # starts ON the resume seam, so it passes resume_first: true and gets
      # the same recovery wrapper — a transient error during a resumed turn
      # no longer ends the turn when its full allowance remains.
      def run_free_text_loop_with_auto_continue!(orchestrator, text, renderer, md_stream, resume_first: false)
        max_continues = Rubik::Storage::Layout.config_get(@config, "llm.max_transient_auto_continues", 0).to_i
        attempts = 0
        # The rescue lives INSIDE the loop so a transient error raised by a
        # resumed turn is caught again and consumes the next allowance; a
        # bare begin/rescue/resume only ever continues once, making the cap
        # behave as a boolean.
        loop do
          return attempts.zero? && !resume_first ? run_free_text_loop(orchestrator, text) : resume_free_text_loop(orchestrator, renderer, md_stream)
        rescue Rubik::LLM::ClientError => e
          raise unless e.respond_to?(:transient?) && e.transient? && attempts < max_continues

          attempts += 1
          message = Rubik::Platform.safe_utf8(e.message)
          Rubik::Log.info(:repl,
                          "[rubik] transient LLM error on the main turn (#{e.class}: #{message}); " \
                          "auto-continuing #{attempts}/#{max_continues} without operator input")
          @output.puts "\n⚠️ [Rubik::LLM] Transient provider error — auto-continuing " \
                       "(#{attempts}/#{max_continues}) without a keystroke."
        end
      end

      # Budget-continue döngüsü (run_free_text_loop'tan çıkarıldı): taze
      # turn ile resume koşusu aynı devam-sorusu kalıbını paylaşır.
      def drive_budget_continuations!(orchestrator, res)
        while !res[:ok] && res[:reason] == :budget_exhausted && Rubik::Storage::Layout.config_get(@config, "agent.ask_continue_on_limit", true)
          @output.puts "\n⚠️ [Rubik::Agent] #{res[:error]}"
          ans = ask_yes_no(" [Rubik::Agent] Continue with +20 steps?", default: "n")
          break unless ["y", "yes", "evet"].include?(ans)

          @output.puts " [Rubik::Agent] Increasing step budget by +20 and resuming task..."
          res = orchestrator.continue_loop(20)

        end
        res
      end

      # Settle phase: records the outcome FIRST, then merges the turn's tool
      # history and reports the result. theme and md_enabled arrive from the
      # display phase for the batch render.
      def settle_free_text_result!(text, res, orchestrator:, theme:, md_enabled:)
        if res[:ok]
          record_turn_outcome!(text, res[:output].to_s, tokens: res[:tokens], streamed: res[:streamed] == true)
          # Plan 85 D-7: copy in-turn tool steps into conversation_history so
          # a follow-up sees them. This MUST follow record_turn_outcome! —
          # its trim drops leading rows until a user row leads the window,
          # so merging first evicts every tool row on a fresh/cleared window
          # (issue #557). All rescue paths already use this ordering.
          merge_unseen_turn_tool_history!(res[:loop_instance])

          # Only print the final answer when it was not already streamed
          # live; batch answers get full markdown rendering on capable TTYs.
          # res[:streamed] reflects the FINISHING turn (chunks streamed
          # before a finish tool call count as printed).
          if res[:streamed] != true && !res[:output].to_s.empty?
            rendered = Rubik::UI::MarkdownStream.render_document(res[:output], theme, enabled: md_enabled)
            @output.puts rendered
          end

          @output.puts "\n[Rubik] In-memory buffer updated. Type `!diff` to view, `!apply` to save." if @buffer_manager.dirty?

          # Kök-turn kroniği (root-turn planı 2026-10-04): başarılı turn da
          # vakanüvis'e düşer — subagent'siz geçen oturumlar kroniğe girsin.
          # Bu dalın SON deyimi olmalı: sonrasındaki bir istisna (^C, render
          # hatası) rescue merdivenine düşüp record_failed_turn! ile İKİNCİ
          # bir :turn_finished üretmesin — tek turn, tek kronik satırı.
          emit_turn_finished(kind: "success", prompt: text, outcome: res[:output].to_s,
                             orchestrator: orchestrator, tokens: res[:tokens])
        else
          @output.puts "Task could not be completed: #{res[:error]}"
          record_failed_turn!(text, "incomplete", res[:error], orchestrator)
          merge_unseen_turn_tool_history!(res[:loop_instance])
        end
      end

      # Turn-exit tool-history merge for non-settle exits (LLM error,
      # unexpected error, ^C). Same policy as settle_free_text_result!'s
      # merge: the loop's in-turn @history carries the tool steps the next
      # turn needs, and merge_turn_tool_history!'s own contract is
      # path-independent ("hata veya başarı fark etmez"). Without this the
      # failure handlers persist only the 15-line chronicle, and "devam et"
      # after a mid-run LLM error makes the model re-discover terrain from
      # a summary instead of the actual last tool results (2026-11-16
      # field report: [41/50] Net::ReadTimeout → re-discovery turn).
      # Ordering contract: call AFTER record_failed_turn! — the outcome
      # text (user + failure pair) must lead the window, otherwise trim's
      # leading-role guard evicts the freshly merged tool messages on a
      # fresh/empty conversation window (first-turn failure).
      def merge_failed_turn_tool_history!(orchestrator)
        return unless orchestrator.respond_to?(:history)

        merge_unseen_turn_tool_history!(orchestrator)
      end

      def merge_unseen_turn_tool_history!(loop_instance)
        return unless loop_instance.respond_to?(:history)

        history = loop_instance.history
        return if history.nil?

        @merged_history_cursors ||= ObjectSpace::WeakMap.new
        cursor = @merged_history_cursors[loop_instance] || 0
        cursor = 0 if cursor > history.length
        unseen = history[cursor..]
        @merged_history_cursors[loop_instance] = history.length
        return if unseen.nil? || unseen.empty?

        merge_turn_tool_history!(
          unseen,
          max_entries: Rubik::Storage::Layout.config_get(@config, "context.merge_turn_tool_max_entries", 20).to_i
        )
      end
    end
  end
end
