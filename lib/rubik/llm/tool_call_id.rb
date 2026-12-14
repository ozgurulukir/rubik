# frozen_string_literal: true

module Rubik
  module LLM
    # Single spelling of "this call has no provider id": nil (#908).
    # "" and whitespace-only ids are provider noise, not identities — a bare
    # `||` chain treats "" as present and can block a later real id for the
    # same logical call. Pass-through layers normalize through here so the
    # assembler only ever sees nil or a real id.
    module ToolCallId
      module_function

      def present(value)
        return nil if value.nil?

        text = value.to_s
        text.strip.empty? ? nil : text
      end

      # First non-empty id on a tool-call-shaped Hash (string or symbol key).
      def from(item)
        return nil unless item.is_a?(Hash)

        present(item["id"] || item[:id])
      end
    end
  end
end
