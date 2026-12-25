# frozen_string_literal: true

module Rubik
  module Text
    # Single source of truth for LSP DiagnosticSeverity (spec 3.17:
    # 1=Error, 2=Warning, 3=Information, 4=Hint). Both the tool's human-facing
    # output and the prompt builder's <diagnostic> tags map through here so a
    # style hint can never be overstated as an error/warning (issue #546).
    module LSPSeverity
      # severity => [canonical label (prompt), display label (tool output)]
      SEVERITIES = {
        1 => ["error", "ERROR"].freeze,
        2 => ["warning", "WARN"].freeze,
        3 => ["info", "INFO"].freeze,
        4 => ["hint", "HINT"].freeze
      }.freeze
      DEFAULT = SEVERITIES[4]

      module_function

      def entry(severity)
        SEVERITIES.fetch(severity.to_s.to_i, DEFAULT)
      end

      def label(severity)
        entry(severity)[0]
      end

      def display(severity)
        entry(severity)[1]
      end
    end
  end
end
