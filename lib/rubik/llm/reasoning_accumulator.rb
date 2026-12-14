# frozen_string_literal: true

module Rubik
  module LLM
    class Chunk
      # Issue #888/#908: accumulates verbatim provider reasoning fragments
      # (block start / thinking delta / signature delta) per content-block
      # index so the finished Response carries replayable blocks, ordered
      # numerically by index. Extracted from Chunk::Assembler to keep the
      # assembler under the module hygiene cap.
      class ReasoningAccumulator
        def initialize
          @blocks = {}
        end

        def add(fragment)
          return unless fragment.is_a?(Hash)

          idx = fragment["index"] || fragment[:index] || 0
          start = fragment["block"] || fragment[:block]
          if start.is_a?(Hash) && ["thinking", "redacted_thinking", "reasoning"].include?(start["type"] || start[:type])
            block = start.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
            block["thinking"] ||= +"" if block["type"] == "thinking"
            block["signature"] ||= +"" if block["type"] == "thinking"
            @blocks[idx] = block
            return
          end

          block = @blocks[idx]
          return unless block && block["type"] == "thinking"

          thinking_delta = fragment["thinking_delta"] || fragment[:thinking_delta]
          block["thinking"] = "#{block['thinking']}#{thinking_delta}" if thinking_delta
          signature_delta = fragment["signature_delta"] || fragment[:signature_delta]
          block["signature"] = "#{block['signature']}#{signature_delta}" if signature_delta
        end

        def to_a
          @blocks.keys.sort_by { |key| sort_key(key) }.map { |key| @blocks[key] }
        end

        private

        # Integer / numeric-string indexes sort numerically (index 10 must
        # not precede index 2); anything else falls back to string order
        # after the numeric keys.
        def sort_key(key)
          str = key.to_s
          str.match?(/\A-?\d+\z/) ? [0, str.to_i, str] : [1, 0, str]
        end
      end
    end
  end
end
