# frozen_string_literal: true

require_relative "../prompt"
require_relative "../coeffects"
require_relative "provider_recovery"
require_relative "goal_ledger"

module Rubik
  module Orchestrator
    # Step-budget warnings, token accounting and context-compaction decisions
    # (Plan 54 D-6). Stateless collaborator over Loop-held state: counters are
    # read through accessors at call time (tests may poke them between calls)
    # and the total_tokens hash is mutated in place so Loop's reader keeps its
    # object identity.
    class BudgetManager
      # Plan 87 E-1: state is reached through the ShellDeps façade. Accepts a
      # bare loop for compatibility with existing test doubles (wrapped).
      def initialize(loop_or_deps)
        @deps = ShellDeps.wrap(loop_or_deps)
      end

      def evaluate_step_budget_warning!(warned)
        # Threshold computed at call time: a live `!steps <n>` extension raises
        # max_steps mid-run, and the next evaluation must use the new budget's
        # 75% point instead of a stale pre-extension threshold.
        warn_step = (@deps.max_steps * @deps.warn_at_ratio).ceil
        return warned if warned || @deps.step_count < warn_step || @deps.step_count >= @deps.max_steps

        remaining = @deps.max_steps - @deps.step_count
        # Plan 61 D-14: send as its own user message — concatenating onto
        # @history.last can weld the XML onto a tool result or a
        # content-less assistant message, which provider formatters mangle.
        warning_xml = "<step_budget current=\"#{@deps.step_count}\" max=\"#{@deps.max_steps}\" remaining=\"#{remaining}\" " \
                      "alert=\"Step budget nearing limit (#{remaining} steps left). Please begin concluding your work, " \
                      "verify with tests/diagnostics, and call finish. If the task genuinely needs more room, you may " \
                      "raise the live step budget with exec_repl_command('!steps <n>') where n is the new total.\" />"
        @deps.history << { role: "user", content: warning_xml }
        @deps.on_step&.call(type: :step_warning, current: @deps.step_count, max: @deps.max_steps, remaining: remaining)
        true
      end

      # Ceiling precedence lives in ContextCompactor: config > per-call > default;
      # the hard context_limit is never configurable and reserved tokens precede the floor (#1008).
      def evaluate_context_compaction!
        project_goal_ledger_observations! if @deps.respond_to?(:goal_mode?) && @deps.goal_mode?

        return unless @deps.context_limit

        context_cfg = ProviderRecovery.compaction_config(@deps.config)
        reserved = if @deps.respond_to?(:tool_registry) && @deps.tool_registry&.schemas
                     Rubik::Prompt::TokenEstimator.estimate_tool_schemas(@deps.tool_registry.schemas)
                   else
                     0
                   end
        needs = Rubik::Prompt::ContextCompactor.needs_compaction?(
          @deps.history, context_limit: @deps.context_limit,
                         max_output_tokens: @deps.max_output_tokens, config: context_cfg,
                         reserved_tokens: reserved
        )
        return unless needs

        # compact_history is pure and returns a new array, so the history
        # reference itself must be rebound on Loop. absorb (plan D): the
        # directive is nil unless goal-mode + knobs + coeffect + rev ≥ 1
        # all hold — otherwise compaction stays byte-identical.
        @deps.replace_history!(Rubik::Prompt::ContextCompactor.compact_history(
                                 @deps.history, context_limit: @deps.context_limit,
                                                max_output_tokens: @deps.max_output_tokens, config: context_cfg,
                                                absorb: GoalLedger::ObservationProjection.directive_for(deps: @deps),
                                                reserved_tokens: reserved, store: storage_store
                               ))
        manager = @deps.runtime_manager if @deps.respond_to?(:runtime_manager)
        Rubik::Storage::Vakanuvis::Orientation.inject_after_compaction!(@deps.history, manager, config: @deps.config)
      end

      def project_goal_ledger_observations!
        directive = GoalLedger::ObservationProjection.directive_for(deps: @deps)
        directive&.apply!(@deps.history)
      rescue StandardError => e
        Rubik::Log.warn(:orchestrator, "goal ledger observation projection failed (#{e.class}: #{e.message}); step continues")
      end

      def track_token_usage!(res)
        return unless res.respond_to?(:usage) && res.usage

        usage = res.usage
        # Provider-reported cached prompt tokens still occupy the context
        # window; Anthropic's input_tokens excludes them, so sum them in
        # (default-on prompt caching would otherwise undercount and silence
        # the truncation warning).
        in_tokens = usage_field(usage, :input_tokens) +
                    usage_field(usage, :cache_read_input_tokens) +
                    usage_field(usage, :cache_creation_input_tokens)
        @deps.total_tokens[:input] += in_tokens
        @deps.total_tokens[:output] += usage_field(usage, :output_tokens)
        warn_context_truncation!(in_tokens)
      end

      def usage_field(usage, key)
        (usage[key] || usage[key.to_s]).to_i
      end
      private :usage_field

      # Plan 61 D-1: usage input_tokens is the server's ground truth. When
      # it approaches the configured window the provider (not the compactor)
      # is clipping the prompt head — surface it once so silent context loss
      # becomes visible instead of reading as "the model forgot everything".
      def warn_context_truncation!(in_tokens)
        return if @deps.context_limit.nil? || in_tokens.to_i <= 0
        return if in_tokens.to_i < (@deps.context_limit * 0.9)
        return if @deps.context_warning_emitted

        @deps.flag_context_warning!
        @deps.on_step&.call(
          type: :context_truncation_warning,
          input_tokens: in_tokens.to_i,
          context_limit: @deps.context_limit,
          step: @deps.step_count,
          max_steps: @deps.max_steps
        )
      end

      def estimate_tokens_from_history
        # Use the same estimator as the compaction math (Plan 61 D-1): the
        # usage fallback must agree with the window the request was sized for.
        Rubik::Prompt::TokenEstimator.estimate_history(@deps.history)
      end

      # The central store is a coeffect on the runtime context; nil when no
      # store is wired (the pointer seam then stays a no-op).
      def storage_store
        return nil unless @deps.respond_to?(:runtime_manager)

        ctx = @deps.runtime_manager&.context
        Rubik::Coeffects.get(ctx, Rubik::Coeffects::STORAGE_STORE)
      end
      private :storage_store
    end
  end
end
