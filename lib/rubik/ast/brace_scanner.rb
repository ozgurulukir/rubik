# frozen_string_literal: true

module Rubik
  module AST
    # Shared brace-matching helper for regex-based language extractors.
    # Scans forward from `start_idx` (0-based line index) in `@lines` until
    # the opening `{` balance returns to zero, returning a 1-based line number.
    module BraceScanner
      def find_closing_brace(start_idx, fallback: start_idx + 1)
        return fallback if @lines.nil? || @lines.empty?

        brace_count = 0
        found_open = false

        (start_idx..(@lines.size - 1)).each do |idx|
          @lines[idx].each_char do |char|
            if char == "{"
              brace_count += 1
              found_open = true
            elsif char == "}"
              brace_count -= 1
            end
          end

          return idx + 1 if found_open && brace_count <= 0
        end

        fallback
      end
    end
  end
end
