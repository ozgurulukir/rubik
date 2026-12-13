# frozen_string_literal: true

module Rubik
  module Orchestrator
    # THE single vocabulary home for the orchestrator family's tool-call
    # id spellings (previously three independent interpolations: Loop's
    # response normalizer, Subagent::StepRunner, StepExecutor's defensive
    # fallback). One prefix and joining convention; TWO deliberate
    # uniqueness policies — the sites' collision realities differ:
    #
    # - Loop (unique: true): production builds a fresh Loop per turn while
    #   the session history persists, so step_count restarts every turn
    #   and a deterministic "call_3_1" WILL recur inside one history —
    #   duplicate tool_use ids break strict providers' tool_result
    #   pairing. The 4-digit random suffix is load-bearing, not decor.
    # - Subagent StepRunner (deterministic): (subagent id, run, step,
    #   index) is unique by construction and determinism keeps ids
    #   greppable across subagents in transcripts. The run component is
    #   load-bearing (issue #593): Redeploy preserves @history and mints
    #   a fresh Budget, so step restarts at 0 while the OLD ids stay in
    #   the re-sent history — run_seq (incremented by every start_async,
    #   spawn and redeploy alike) is what keeps the redeployed run's ids
    #   disjoint from the preserved ones.
    # - StepExecutor (unique: true): dead on the production path (the
    #   TurnExecutor normalizes ids before dispatch) but live on the
    #   executor's own seam — test doubles call it with bare, id-less tool
    #   calls, and no turn-local index exists there.
    #
    # mint is spelling-only by design: the id PRECEDENCE chain
    # (tc["id"] || tc[:id] || mint) lives in one place now — the shared
    # TurnExecutor normalizer — while the mint policy per channel is
    # supplied through Channel#mint_call_id. Both channels receive fresh
    # normalized {"id","tool","args"} hashes; the llm/ layer leaves a
    # provider-less id nil and its formatters synthesize deterministic
    # positional ids only for id-less legacy history rows (issue #885):
    # llm must never require orchestrator (layering).
    module ToolCallId
      module_function

      # mint(3, 2)                        -> "call_3_2"
      # mint("subagent-2", 5, 3)          -> "call_subagent-2_5_3"
      # mint(4, unique: true)             -> "call_4_4821"
      # mint(3, 2, unique: true)          -> "call_3_2_4821"
      # Byte-compatible with every pre-extraction spelling.
      def mint(*parts, unique: false)
        id = "call_#{parts.join('_')}"
        id = "#{id}_#{rand(1000..9999)}" if unique
        id
      end

      # First present (non-nil, non-blank) provider id in a call hash, or nil.
      # "" is truthy in Ruby, so a bare `call["id"] || call[:id]` chain never
      # reaches the mint fallback and persists "" as the history id (#893).
      # Whitespace-only ids are missing too; a padded real id is returned
      # unchanged.
      def present_id(call)
        [call["id"], call[:id]].find { |v| !v.nil? && !v.to_s.strip.empty? }
      end
    end
  end
end
