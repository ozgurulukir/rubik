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
    #
    # Trimming is Unicode-aware (#931): Ruby's String#strip is ASCII-only,
    # so an NBSP/em-space-only id would otherwise leak to the wire as a
    # real identity. Scope is deliberately this wire edge only — the
    # orchestrator's presence check returns padded ids unchanged by pin,
    # and ContentBlocks.present? guards url/data/text payloads, so a
    # shared helper would change persisted-history and payload semantics
    # far beyond id normalization. \uFEFF (zero-width no-break space) is
    # not Unicode White_Space but is equally invisible padding on an id.
    module ToolCallId
      module_function

      def present(value)
        return nil unless value.is_a?(String) || value.is_a?(Symbol) || value.is_a?(Numeric)

        text = trim_unicode_whitespace(value.to_s)
        return nil if text.nil?

        text.empty? ? nil : text
      end

      # Invalid byte sequences (a mis-decoding gateway) cannot run the
      # Unicode regex — and ASCII strip raises on them too — so a
      # garbage-encoding id counts as missing (nil) instead of
      # detonating the formatter that asked.
      def trim_unicode_whitespace(text)
        text.gsub(/\A[\p{White_Space}\uFEFF]+|[\p{White_Space}\uFEFF]+\z/, "")
      rescue ArgumentError, EncodingError
        nil
      end
    end
  end
end
