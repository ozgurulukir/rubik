# frozen_string_literal: true

module Rubik
  module REPL
    # Issue #810 item 6: session-level ledger of tokens billed on streams that
    # failed mid-flight and were discarded. A retry storm is otherwise
    # invisible (the failed attempt's tokens are never added to total_tokens),
    # so the wasted cost is accumulated here and surfaced in the usage report.
    module WastedTokens
      def record_wasted_tokens!(usage)
        @wasted_tokens ||= { input: 0, output: 0 }
        @wasted_tokens[:input] += usage[:input_tokens].to_i
        @wasted_tokens[:output] += usage[:output_tokens].to_i
        self
      end

      def wasted_tokens
        { input: (@wasted_tokens && @wasted_tokens[:input]) || 0,
          output: (@wasted_tokens && @wasted_tokens[:output]) || 0 }
      end
    end
  end
end
