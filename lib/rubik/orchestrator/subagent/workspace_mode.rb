# frozen_string_literal: true

module Rubik
  module Orchestrator
    module Subagent
      # Single source of truth for the subagent workspace vocabulary.
      #
      # The prompt surface (Prompt::ContextBuilder renders
      # `default_workspace` per archetype) and the spawn surface
      # (SpecNormalizer / DependencyGraph / SpawnSupervisor resolve a
      # missing workspace) both read DEFAULT from here. That is the fix for a
      # real orchestration failure: the archetype XML used to hardcode
      # `default_workspace="branch"` for coder while the spawn path resolved
      # `inherit`, so the maestro was told coder had a private buffer while
      # three concurrent coders actually shared the root's mutable buffer —
      # one agent's apply flushed another's staged work.
      #
      # 'inherit' = the SAME mutable buffer as the root and every other
      # concurrently running subagent: an apply by one can flush another's
      # staged (unfinished) files to disk. Independent file surfaces do NOT
      # imply independent buffers.
      #
      # Standalone-requireable on purpose: no requires, no dependencies, so
      # both the prompt and orchestrator trees can require it without a cycle.
      module WorkspaceMode
        # Resolution when the caller omits `workspace` (and the value the
        # prompt surface must therefore advertise).
        DEFAULT = "inherit"

        # Accepted values; 'share' is accepted by the validator but is not
        # taught anywhere yet (known gap, tracked separately).
        VALID = ["inherit", "branch", "share"].freeze
      end
    end
  end
end
