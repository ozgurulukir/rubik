# frozen_string_literal: true

require_relative "../llm/tool_call_id"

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
    # mint is spelling-only by design: the id PRECEDENCE chain lives in
    # one place now — present_id below (tool_call_id/call_id/id, the
    # spellings extract_call_id resolves at replay) feeding the shared
    # TurnExecutor normalizer's mint fallback — while the mint policy
    # per channel is supplied through Channel#mint_call_id. Both channels receive fresh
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

      # First present provider id in a call hash, or nil. Probes the same
      # spellings extract_call_id resolves at replay — tool_call_id,
      # call_id, then id (symbol and string twins) — delegating each value
      # to LLM::ToolCallId.present so dispatch and replay can never
      # disagree (issue #978): ""/whitespace-only ids are missing, so the
      # mint fallback fires instead of persisting "" (#893); padded ids
      # are trimmed (settling the #893 padded-unchanged pin — one
      # normalized id flows to both history rows and replay already
      # trims, so pairing is unchanged); non-scalars count as missing and
      # fall through to the next spelling instead of stringifying into
      # garbage ids; invalid encodings count as missing, not a raise.
      def present_id(call)
        return nil unless call.is_a?(Hash)

        [:tool_call_id, :call_id, :id].each do |key|
          [key, key.to_s].each do |k|
            value = Rubik::LLM::ToolCallId.present(call[k])
            return value if value
          end
        end
        nil
      end
    end
  end
end
