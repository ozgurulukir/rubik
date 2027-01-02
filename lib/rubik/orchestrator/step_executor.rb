# frozen_string_literal: true

require_relative "../log"
require_relative "../coeffects"
require_relative "finish_message_selector"
require_relative "auto_apply"
require_relative "tool_call_id"
require_relative "tool_history"
require_relative "tool_circuit_breaker"
require_relative "tool_timeout"
require_relative "maestro_gate"
require_relative "tool_approval_gate"
require_relative "lsp_feedback"
require_relative "../tools/result_normalizer"

module Rubik
  module Orchestrator
    # Dispatches a single normalized tool call against the registry (Plan 54
    # D-6). The executor is a stateless collaborator: every piece of loop
    # state (history, counters, shell wiring, streamed flag) physically stays
    # on Loop and is reached through the ShellDeps façade (Plan 87 E-1), so
    # send-based tests and the res[:streamed] contract keep working unchanged.
    class StepExecutor
      include MaestroGate

      # Single home is Tools::ResultNormalizer; this alias keeps the
      # historical constant address (tests reference it) while the lexicon
      # is owned by the shared normalizer both planes delegate to.
      ERROR_PREFIXES = Rubik::Tools::ResultNormalizer::ERROR_PREFIXES

      # Plan 87 E-1: state is reached through the ShellDeps façade. Accepts a
      # bare loop for compatibility with existing test doubles (wrapped).
      def initialize(loop_or_deps)
        @deps = ShellDeps.wrap(loop_or_deps)
      end

      def execute_single_tool_call(tool_call, text_resp, auto_apply_mode = nil)
        tool_name = tool_call["tool"] || tool_call[:tool]
        tool_args = tool_call["args"] || tool_call[:args] || {}
        call_id = ToolCallId.present_id(tool_call) || ToolCallId.mint(@deps.step_count, unique: true)

        tool_instance = @deps.respond_to?(:tool_registry) && @deps.tool_registry ? @deps.tool_registry.get(tool_name) : nil
        canonical_name = tool_instance ? tool_instance.name : tool_name.to_s.downcase

        finish_call = (tool_instance.respond_to?(:terminal?) && tool_instance.terminal?) ||
                      canonical_name == "finish" # unresolved case variant degrades to the name compare
        return handle_finish_tool(tool_args, text_resp, auto_apply_mode, call_id) if finish_call

        # Maestro gate: maestro'nun doğrudan yürütme araçları reddedilir
        # (detay ve config semantics: maestro_gate.rb). Evaluated before
        # pre-execution AutoApply so a blocked root-agent call never flushes
        # dirty buffers to disk.
        if maestro_gate_blocks?(canonical_name, tool_args, tool: tool_instance)
          maestro_refusal(canonical_name, tool_name, call_id)
          return nil
        end

        # Issue #1375: headless approval preflight before pre-execution AutoApply
        # so a denied call never flushes staged edits to disk.
        emit_tool_call = -> { @deps.on_step&.call(type: :tool_call, tool: tool_name, args: tool_args, step: @deps.step_count, max_steps: @deps.max_steps, call_id: call_id) }
        preflight_opts = { breaker_factory: -> { circuit_breaker_for }, on_tool_call: emit_tool_call }
        preflight = Rubik::Orchestrator::ToolApprovalGate.execution_preflight(
          @deps.runtime_manager&.context, tool_instance, tool_args, call_id: call_id, **preflight_opts
        )
        return deny_tool_call(tool_name, tool_args, call_id) if preflight && !preflight[:allowed]

        tool_args = preflight[:args] if preflight

        # Auto-apply buffer before running tests or shell commands on disk if
        # configured (decision: AutoApply; explicit mode = test injection seam)
        if AutoApply.apply?(@deps.config, trigger: :pre_execution, tool: canonical_name, mode: auto_apply_mode) && @deps.buffer_manager&.dirty?
          applied = AutoApply.apply_and_sync(@deps.buffer_manager, @deps.shell)
          @deps.on_step&.call(type: :auto_apply, reason: "pre_execution", files: applied, step: @deps.step_count, max_steps: @deps.max_steps)
        end

        if tool_instance
          execute_registered_tool(tool_instance, tool_name, tool_args, call_id, auto_apply_mode, preflight: preflight)
          nil
        else
          handle_invalid_tool(tool_name, call_id)
        end
      end

      def handle_finish_tool(tool_args, text_resp, auto_apply_mode = nil, call_id = nil)
        if AutoApply.apply?(@deps.config, trigger: :finish, mode: auto_apply_mode) && @deps.buffer_manager&.dirty?
          applied = AutoApply.apply_and_sync(@deps.buffer_manager, @deps.shell)
          @deps.on_step&.call(type: :auto_apply, reason: "finish", files: applied, step: @deps.step_count, max_steps: @deps.max_steps)
        end

        clean_text_resp = clean_llm_text(text_resp)
        tool_msg = (tool_args["message"] || tool_args[:message]).to_s.strip

        # Review Finding 5: message-selection heuristic extracted to
        # FinishMessageSelector (documented, named constants, unit-pinned).
        final_msg = FinishMessageSelector.select(clean_text_resp, tool_msg)

        # Plan 61: the marker must know where the content went — streamed
        # turns already printed it above, batch turns render right below.
        @deps.on_step&.call(type: :finish, message: final_msg, streamed: @deps.last_turn_streamed == true,
                            step: @deps.step_count, max_steps: @deps.max_steps)
        # The assistant row carries the finish tool_use; it needs a pairing
        # tool row or strict providers reject the next request (issue #548).
        # The deferred-goal path in UserChannel writes the same shape.
        if call_id
          Rubik::Orchestrator::ToolHistory.write(
            @deps.history, tool_call_id: call_id, tool_name: "finish",
                           status: :ok, duration_ms: 0.0, content: final_msg.to_s
          )
        end
        # streamed must reflect the FINISHING turn's reality: its text may
        # have been streamed as chunks before the finish call. A hardcoded
        # false made the free-text render treat an already-printed answer as
        # unprinted and print it a second time.
        { ok: true, output: final_msg, steps: @deps.step_count, tokens: @deps.total_tokens,
          streamed: @deps.last_turn_streamed == true, loop_instance: @deps.loop_instance }
      end

      def execute_registered_tool(tool_instance, tool_name, tool_args, call_id, auto_apply_mode = nil, preflight: nil)
        unless preflight
          @deps.on_step&.call(type: :tool_call, tool: tool_name, args: tool_args, step: @deps.step_count, max_steps: @deps.max_steps, call_id: call_id)
          # Issue #1375: additive approval coeffect (nil in the REPL).
          allowed, tool_args = Rubik::Orchestrator::ToolApprovalGate.resolve(
            @deps.runtime_manager&.context, tool_instance, tool_args, call_id: call_id
          )
          return deny_tool_call(tool_name, tool_args, call_id) unless allowed
        end

        # Opt-in circuit breaker (G19): open circuit raises into the normal
        # error-result plumbing so the loop sees a failed tool result.
        breaker = preflight ? preflight[:breaker] : circuit_breaker_for
        blocked_by_circuit = preflight ? preflight[:blocked_by_circuit] : (breaker && !breaker.allow?(tool_instance.name))

        raw_output, tool_result = invoke_tool_and_normalize(tool_instance, tool_name, tool_args, call_id, blocked_by_circuit: blocked_by_circuit)

        record_circuit_breaker_result(breaker, tool_instance.name, tool_result.status) if breaker && !blocked_by_circuit

        # always-mode flush after every tool — was historically silent; the
        # post_tool event makes the disk write visible like every other apply
        perform_post_tool_auto_apply(auto_apply_mode)

        # Real-time LSP In-Buffer Diagnostics feedback loop (Plan 56 D-5,
        # extracted to LspFeedback for the line budget).
        tool_result = LspFeedback.refresh(deps: @deps, tool_instance: tool_instance,
                                          tool_args: tool_args, tool_result: tool_result)

        # Ekrana-bas sözleşmesi (storage-show-surface planı A): display
        # çıktısı tam içerikle kullanıcıya :user_output olarak akar; model,
        # history ve :tool_result özeti yalnız stub görür. Event birincil
        # teslimat olduğu için onsuz stub yalan olur — kaynak yoksa warn.
        tool_result = handle_user_display_output(raw_output, tool_result, tool_name, call_id)

        record_tool_execution_results(tool_name, tool_args, call_id, tool_result)
        @deps.reset_invalid_tools!
        tool_result
      end

      def handle_invalid_tool(tool_name, call_id)
        @deps.record_invalid_tool!
        @deps.activity.record(tool_name, {}, :error) if @deps.respond_to?(:activity)
        if @deps.invalid_tool_count >= 2
          # The first strike wrote its row; the terminal strike must too, or
          # the invalid tool_use id stays orphaned in the assistant row (#548).
          Rubik::Orchestrator::ToolHistory.write(
            @deps.history, tool_call_id: call_id, tool_name: tool_name,
                           status: :error, duration_ms: 0.0, content: "Repeated invalid tool call '#{tool_name}'"
          )
          return { ok: false, error: "Repeated invalid tool call '#{tool_name}'", steps: @deps.step_count,
                   tokens: @deps.total_tokens, loop_instance: @deps.loop_instance }
        end

        registry = @deps.respond_to?(:tool_registry) && @deps.tool_registry
        all_tool_names = registry ? registry.list.map(&:name) : []
        all_lookup_names = if registry
                             (registry.list.map(&:name) + (registry.respond_to?(:aliases_map) ? registry.aliases_map.keys : [])).uniq
                           else
                             []
                           end

        matched_candidates = Rubik::Text::FuzzyMatcher.best_matches(tool_name, all_lookup_names)
        candidate_tools = matched_candidates.map { |c| registry&.get(c)&.name || c }.uniq
        diagnostic_msg = Rubik::Tools::DiagnosticReporter.render_unknown_tool(tool_name, candidate_tools: candidate_tools, all_tools: all_tool_names)

        err_result = Rubik::Tools::Result.new(
          tool_name: tool_name, call_id: call_id, status: :error,
          error: "Tool '#{tool_name}' does not exist.", output: diagnostic_msg, duration_ms: 0.0
        )
        Rubik::Orchestrator::ToolHistory.write(@deps.history, tool_call_id: call_id, tool_name: tool_name,
                                                              status: :error, duration_ms: 0.0, content: err_result.to_xml)
        nil
      end

      private

      # Denial flows through regular tool-result plumbing (history + observers).
      def deny_tool_call(tool_name, tool_args, call_id)
        result = Rubik::Orchestrator::ToolApprovalGate.denied_result(tool_name, call_id)
        record_tool_execution_results(tool_name, tool_args, call_id, result)
        result
      end

      def invoke_tool_and_normalize(tool_instance, tool_name, tool_args, call_id, blocked_by_circuit:)
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raw_output = nil

        tool_result = begin
          if blocked_by_circuit
            raise ToolCircuitBreaker::CircuitOpenError,
                  "circuit open for '#{tool_instance.name}' — repeated failures; waiting out the cooldown before retrying"
          end

          raw_output = ToolTimeout.call(tool_instance, config: resolve_deps_config,
                                                       canonical_name: tool_instance.name,
                                                       ctx: @deps.runtime_manager&.context) do
            tool_instance.execute(tool_args)
          end
          t1 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          dur = ((t1 - t0) * 1000).round(1)

          normalize_raw_output(raw_output, tool_name, call_id, dur)
        rescue ToolTimeout::BudgetExceeded => e
          t1 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          dur = ((t1 - t0) * 1000).round(1)
          ToolTimeout.emit_timeout_event(tool_name: tool_instance.name, budget_seconds: e.budget_seconds,
                                         elapsed_seconds: e.elapsed_seconds, context: @deps.runtime_manager&.context)
          ToolTimeout.timeout_result(tool_name: tool_name, call_id: call_id, exceeded: e, duration_ms: dur)
        rescue StandardError => e
          t1 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          dur = ((t1 - t0) * 1000).round(1)
          err_msg = "Error executing tool '#{tool_name}': #{e.class} - #{e.message}"
          Rubik::Tools::Result.new(tool_name: tool_name, call_id: call_id, status: :error, error: e.message, output: err_msg, duration_ms: dur)
        end

        [raw_output, tool_result]
      end

      # Thin delegator: carrier classification and truncation limits live in
      # Tools::ResultNormalizer (single home for both orchestrator planes).
      def normalize_raw_output(raw_output, tool_name, call_id, dur)
        Rubik::Tools::ResultNormalizer.normalize(raw_output, tool_name: tool_name, call_id: call_id,
                                                             duration_ms: dur, config: resolve_deps_config,
                                                             store: storage_store)
      end

      def resolve_deps_config
        cfg = @deps.config if @deps.respond_to?(:config)
        cfg.nil? && @deps.respond_to?(:shell) ? @deps.shell&.config : cfg
      end

      # The central store is a coeffect on the runtime context; nil when no
      # store is wired (the pointer seam then stays a no-op).
      def storage_store
        return nil unless @deps.respond_to?(:runtime_manager)

        ctx = @deps.runtime_manager&.context
        Rubik::Coeffects.get(ctx, Rubik::Coeffects::STORAGE_STORE)
      end

      def record_circuit_breaker_result(breaker, tool_name, status)
        if status == :ok
          breaker.record_success(tool_name)
        else
          breaker.record_failure(tool_name)
        end
      end

      def perform_post_tool_auto_apply(auto_apply_mode)
        return unless AutoApply.apply?(@deps.config, trigger: :post_tool, mode: auto_apply_mode) && @deps.buffer_manager&.dirty?

        applied = AutoApply.apply_and_sync(@deps.buffer_manager, @deps.shell)
        @deps.on_step&.call(type: :auto_apply, reason: "post_tool", files: applied, step: @deps.step_count, max_steps: @deps.max_steps)
      end

      def handle_user_display_output(raw_output, tool_result, tool_name, call_id)
        return tool_result unless raw_output.respond_to?(:user_display?) && raw_output.user_display? && tool_result.status == :ok

        sink = @deps.respond_to?(:on_step) ? @deps.on_step : nil
        if sink
          sink.call(type: :user_output, content: raw_output.to_s, label: raw_output.display_stub,
                    step: @deps.step_count, max_steps: @deps.max_steps)
        else
          Rubik::Log.warn(:orchestrator, "[show_file] no :user_output sink wired — display content dropped: #{raw_output.display_stub}")
        end

        Rubik::Tools::Result.new(
          tool_name: tool_name, call_id: call_id, status: :ok, output: raw_output.display_stub, duration_ms: tool_result.duration_ms
        )
      end

      def record_tool_execution_results(tool_name, tool_args, call_id, tool_result)
        @deps.on_step&.call(
          type: :tool_result, tool: tool_name, output: tool_result.output, status: tool_result.status,
          duration_ms: tool_result.duration_ms, step: @deps.step_count, max_steps: @deps.max_steps,
          call_id: call_id, exit_code: tool_result.exit_code, metadata: tool_result.metadata,
          line_count: tool_result.output.to_s.lines.size, byte_size: tool_result.output.to_s.bytesize, tokens: @deps.total_tokens
        )

        Rubik::Orchestrator::ToolHistory.write(
          @deps.history, tool_call_id: call_id, tool_name: tool_name, status: tool_result.status,
                         duration_ms: tool_result.duration_ms, content: tool_result.to_xml, exit_code: tool_result.exit_code, metadata: tool_result.metadata
        )

        @deps.activity.record(tool_name, tool_args, tool_result.status) if @deps.respond_to?(:activity)
      end

      # G19: one breaker per executor, rebuilt whenever the live
      # tools.circuit_breaker signature (enabled, threshold, cooldown_seconds)
      # changes via !config set.
      def circuit_breaker_for
        settings = resolve_deps_config&.fetch("tools.circuit_breaker", nil)
        unless settings.is_a?(Hash) && settings["enabled"]
          @circuit_breaker = nil
          @circuit_breaker_sig = nil
          return nil
        end

        sig = [true, settings.fetch("threshold", 5), settings.fetch("cooldown_seconds", 60)].freeze
        return @circuit_breaker if @circuit_breaker && @circuit_breaker_sig == sig

        @circuit_breaker_sig = sig
        @circuit_breaker = ToolCircuitBreaker.new(
          threshold: sig[1],
          cooldown_seconds: sig[2]
        )
      end

      def clean_llm_text(text)
        str = text.to_s.strip
        return "" if str.empty?

        # If whole text is raw JSON tool call e.g. {"tool": "finish", "args": {...}}
        if str.start_with?("{") && str.end_with?("}")
          parsed = begin
            JSON.parse(str)
          rescue JSON::ParserError
            nil
          end
          return "" if parsed.is_a?(Hash) && (parsed.key?("tool") || parsed.key?(:tool))
          # A {...} envelope that failed to parse is itself a malformed tool
          # call; swallow it to "" rather than leaking the raw text as content.
          return "" if parsed.nil?
        end

        # Strip ```json ... ``` blocks
        str.gsub(/```(?:json)?\s*\{[^`]*\}\s*```/m, "").strip
      end
    end
  end
end
