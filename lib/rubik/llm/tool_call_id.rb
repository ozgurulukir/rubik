# frozen_string_literal: true

module Rubik
  module LLM
    # Single spelling of "this call has no provider id": nil (#908).
    # "" and whitespace-only ids are provider noise, not identities — a bare
    # `||` chain treats "" as present and can block a later real id for the
    # same logical call. Pass-through layers normalize through here so the
    # assembler only ever sees nil or a real id. A real id is returned
    # stripped (#923): padded spellings would otherwise dedupe and replay
    # inconsistently. Non-scalar shapes (bool/array/hash in malformed
    # JSON) count as missing rather than stringifying into garbage ids.
    # The orchestrator keeps its own Rubik::Orchestrator::ToolCallId
    # (mint + presence) for the history side; this module is the LLM
    # wire-edge spelling only.
    module ToolCallId
      module_function

      def present(value)
        return nil unless value.is_a?(String) || value.is_a?(Symbol) || value.is_a?(Numeric)

        text = value.to_s.strip
        text.empty? ? nil : text
      end
    end
  end
end
