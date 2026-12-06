# frozen_string_literal: true

require_relative "../log"
require_relative "../storage/layout"

module Rubik
  module Orchestrator
    # Issue #820: bounded automatic re-entry for a goal run that suspended on
    # a transient provider error. Reuses GoalSession's in-process resume seam
    # (resume_in_process → Loop#resume!) rather than inventing a second path;
    # the attempt counter is the hard ceiling, and exhaustion leaves the goal
    # honestly suspended for `!goal resume`.
    module GoalAutoResume
      module_function

      def maybe_resume!(ctx, goal_id, transient:)
        return unless transient

        max = Rubik::Storage::Layout.config_get(ctx.config, "llm.max_transient_auto_continues", 0).to_i
        return unless max.positive?

        registry = Rubik::Coeffects.get(ctx.runtime_manager&.context, Rubik::Coeffects::GOAL_REGISTRY)
        entry = registry&.fetch(goal_id)
        return unless entry && entry.attempt <= max

        Rubik::Log.info(:orchestrator,
                        "[rubik] transient goal suspension (#{entry.reason}); auto-resuming " \
                        "#{entry.attempt}/#{max} without operator input")
        ctx.out.puts "🤖 [Rubik::Goal] Transient provider error — auto-resuming " \
                     "(#{entry.attempt}/#{max}) without `!goal resume`."
        GoalSession.resume_in_process(ctx, entry)
      end
    end
  end
end
