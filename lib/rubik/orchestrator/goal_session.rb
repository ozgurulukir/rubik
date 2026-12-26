# frozen_string_literal: true

require_relative "goal_session/start"
require_relative "goal_session/turn"
require_relative "goal_session/resume"

module Rubik
  module Orchestrator
    # Goal-session domain (issue #404, split in issue #1244): the ONE home
    # for the !goal run lifecycle — start (GoalSession::Start), the shared
    # turn driver (GoalSession::Turn: budget extensions, the single error
    # channel, terminal mapping), and suspension/resume plus registry
    # plumbing (GoalSession::Resume). Keeps the public module-function
    # facade and private test seams intact.
    module GoalSession
      module_function

      def initialize_goal_ledger(ctx, goal_text)
        Start.initialize_goal_ledger(ctx, goal_text)
      end

      def execute_goal(ctx, goal_text, custom_steps)
        Start.execute_goal(ctx, goal_text, custom_steps)
      end

      def drive_goal_turn(ctx, orchestrator:, goal_state:, goal_ledger:,
                          goal_text:, goal_id:, record_pair:, start:)
        Turn.drive_goal_turn(ctx, orchestrator: orchestrator, goal_state: goal_state,
                                  goal_ledger: goal_ledger, goal_text: goal_text, goal_id: goal_id,
                                  record_pair: record_pair, start: start)
      end

      def finalize_goal_ledger(ctx, goal_ledger, goal_state, status)
        Turn.finalize_goal_ledger(ctx, goal_ledger, goal_state, status)
      end

      def fail_goal_turn(ctx, goal_state:, goal_ledger:, goal_id:, record_pair:,
                         reason:, tokens: nil, steps: nil)
        Turn.fail_goal_turn(ctx, goal_state: goal_state, goal_ledger: goal_ledger, goal_id: goal_id,
                                 record_pair: record_pair, reason: reason, tokens: tokens, steps: steps)
      end

      def suspend_goal_turn(ctx, orchestrator:, goal_state:, goal_ledger:,
                            goal_text:, goal_id:, record_pair:, reason:, tokens: nil, transient: false)
        Turn.suspend_goal_turn(ctx, orchestrator: orchestrator, goal_state: goal_state,
                                    goal_ledger: goal_ledger, goal_text: goal_text, goal_id: goal_id,
                                    record_pair: record_pair, reason: reason, tokens: tokens, transient: transient)
      end

      def handle_goal_budget_extensions(ctx, orchestrator:, goal_state:, res:)
        Turn.handle_goal_budget_extensions(ctx, orchestrator: orchestrator, goal_state: goal_state, res: res)
      end

      def handle_goal_completion(ctx, res:, goal_state:, goal_ledger:,
                                 goal_id:, record_pair:)
        Turn.handle_goal_completion(ctx, res: res, goal_state: goal_state, goal_ledger: goal_ledger,
                                         goal_id: goal_id, record_pair: record_pair)
      end

      def resume_suspended_goal(ctx)
        Resume.resume_suspended_goal(ctx)
      end

      def resume_in_process(ctx, entry)
        Resume.resume_in_process(ctx, entry)
      end

      def resume_cross_process(ctx)
        Resume.resume_cross_process(ctx)
      end

      def resume_drive(ctx, orchestrator:, goal_state:, ledger:, goal_text:, goal_id:, start:)
        Resume.resume_drive(ctx, orchestrator: orchestrator, goal_state: goal_state, ledger: ledger,
                                 goal_text: goal_text, goal_id: goal_id, start: start)
      end
      private_class_method :resume_drive

      def list_suspended_goals(ctx)
        Resume.list_suspended_goals(ctx)
      end

      def suspended_rows(store)
        Resume.suspended_rows(store)
      end

      def suspend_stamp_meta(goal_state, goal_id, reason, attempt)
        Resume.suspend_stamp_meta(goal_state, goal_id, reason, attempt)
      end

      def suspended_attempt(ctx, goal_id)
        Resume.suspended_attempt(ctx, goal_id)
      end

      def goal_registry_for(ctx)
        Resume.goal_registry_for(ctx)
      end

      def forget_suspended_goal(ctx, goal_id)
        Resume.forget_suspended_goal(ctx, goal_id)
      end

      def build_goal_on_step(ctx, goal_state)
        Start.build_goal_on_step(ctx, goal_state)
      end

      def build_goal_record_pair(ctx, goal_text)
        Start.build_goal_record_pair(ctx, goal_text)
      end

      def build_goal_orchestrator(ctx, goal_state:, routed:, steps:)
        Start.build_goal_orchestrator(ctx, goal_state: goal_state, routed: routed, steps: steps)
      end
      private_class_method :build_goal_orchestrator

      def parse_suspended_at(value)
        Resume.parse_suspended_at(value)
      end

      def goal_active_subagent_count(ctx)
        Turn.goal_active_subagent_count(ctx)
      end
    end
  end
end
