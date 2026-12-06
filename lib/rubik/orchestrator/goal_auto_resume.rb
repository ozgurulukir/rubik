# frozen_string_literal: true

require_relative "../log"
require_relative "../storage/layout"

module Rubik
  module Orchestrator
    # Issue #820: bounded automatic re-entry for a goal run that suspended on
    # a transient provider error. Reuses GoalSession's in-process resume seam
    # (resume_in_process → Loop#resume!) rather than inventing a second path;
    # `auto_attempt` is a dedicated ceiling (NOT the total suspension count),
    # and exhaustion leaves the goal honestly suspended for `!goal resume`.
    module GoalAutoResume
      module_function

      def maybe_resume!(ctx, goal_id, transient:)
        return unless transient

        max = Rubik::Storage::Layout.config_get(ctx.config, "llm.max_transient_auto_continues", 0).to_i
        return unless max.positive?

        registry = Rubik::Coeffects.get(ctx.runtime_manager&.context, Rubik::Coeffects::GOAL_REGISTRY)
        entry = registry&.fetch(goal_id)
        # Gate on the dedicated auto-continue counter, not entry.attempt: a
        # non-transient suspension (output truncation, manual re-suspend) must
        # not consume a transient auto-continue allowance.
        used = entry&.auto_attempt.to_i
        return unless entry && used < max

        entry.auto_attempt = used + 1
        Rubik::Log.info(:orchestrator,
                        "[rubik] transient goal suspension (#{entry.reason}); auto-resuming " \
                        "#{entry.auto_attempt}/#{max} without operator input")
        ctx.out.puts "🤖 [Rubik::Goal] Transient provider error — auto-resuming " \
                     "(#{entry.auto_attempt}/#{max}) without `!goal resume`."
        GoalSession.resume_in_process(ctx, entry)
      rescue StandardError => e
        # A failed auto-resume must leave the goal suspended for the operator
        # instead of replacing the suspension path with a crash.
        Rubik::Log.warn(:orchestrator, "goal auto-resume failed: #{e.class}: #{e.message}")
      end
    end
  end
end
