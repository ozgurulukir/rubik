# frozen_string_literal: true

module Rubik
  module LLM
    # Single spelling of "this call has no provider id": nil (#908).
    # "" and whitespace-only ids are provider noise, not identities — a bare
    # `||` chain treats "" as present and can block a later real id for the
    # same logical call. Pass-through layers normalize through here so the
    # assembler only ever sees nil or a real id. The orchestrator keeps its
    # own Rubik::Orchestrator::ToolCallId (mint + presence) for the history
    # side; this module is the LLM wire-edge spelling only.
    module ToolCallId
      module_function

      def present(value)
        return nil if value.nil?

        text = value.to_s
        text.strip.empty? ? nil : text
      end
    end
  end
end
