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
        in_block_comment = false

        (start_idx..(@lines.size - 1)).each do |idx|
          cleaned, in_block_comment = strip_strings_and_comments(@lines[idx], in_block_comment)
          cleaned.each_char do |char|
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

      private

      # Skip string literals, line comments (//, #), and block comments (/* */)
      # so braces inside them cannot skew block boundary matching (issue #1132).
      def strip_strings_and_comments(line, in_block_comment)
        out = +""
        i = 0
        len = line.length
        quote = nil

        while i < len
          ch = line[i]
          nxt = line[i + 1]

          if in_block_comment
            if ch == "*" && nxt == "/"
              in_block_comment = false
              i += 2
            else
              i += 1
            end
          elsif quote
            if ch == "\\"
              i += 2
            else
              quote = nil if ch == quote
              i += 1
            end
          elsif ch == "/" && nxt == "*"
            in_block_comment = true
            i += 2
          elsif (ch == "/" && nxt == "/") || ch == "#"
            break
          elsif ["\"", "'"].include?(ch)
            quote = ch
            i += 1
          else
            out << ch
            i += 1
          end
        end

        [out, in_block_comment]
      end
    end
  end
end
