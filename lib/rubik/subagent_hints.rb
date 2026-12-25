# frozen_string_literal: true

module Rubik
  # Core vocabulary leaf for prompt-facing `manage_subagents` hint snippets.
  #
  # Shared between Prompt::Doctrine (which teaches the model how to wait,
  # extend budget, and resume paused subagents) and
  # Orchestrator::Subagent::Notices (which embeds the same snippets in
  # reactive notifications) so the two surfaces cannot drift without
  # introducing a prompt -> orchestrator require edge.
  module SubagentHints
    module_function

    DEFAULT_WAIT_TIMEOUT = 30
    DEFAULT_GRANT_STEPS = 20

    def wait_hint_template
      "manage_subagents(action: 'wait', conversation_ids: [...], timeout: #{DEFAULT_WAIT_TIMEOUT})"
    end

    def extend_budget_hint(id, steps: DEFAULT_GRANT_STEPS)
      "manage_subagents(action: 'extend_budget', conversation_id: '#{id}', steps: #{steps})"
    end

    def resume_hint(id)
      "manage_subagents(action: 'resume', conversation_id: '#{id}')"
    end
  end
end
