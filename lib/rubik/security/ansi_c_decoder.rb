# frozen_string_literal: true

module Rubik
  module Security
    # Single source of truth for decoding Bash ANSI-C quoted strings ($'...')
    # and bare hex/octal/Unicode escapes before lexical path inspection.
    # Shared by PathPolicy and Classifier::Engine without coupling the two.
    module AnsiCDecoder
      ESCAPES = {
        "a" => "\a",
        "b" => "\b",
        "f" => "\f",
        "n" => "\n",
        "r" => "\r",
        "t" => "\t",
        "v" => "\v"
      }.freeze

      # Disjoint alternatives (`\\.` consumes the backslash, `[^'\\]` never
      # matches one) so `$'` followed by many `\&` cannot backtrack
      # exponentially (CodeQL ReDoS alerts #59/#60).
      ANSI_C_SEGMENT = /\$'((?:\\.|[^'\\])*)'/

      module_function

      def decode_token(token)
        s = token.to_s
        return s.gsub(ANSI_C_SEGMENT) { decode(Regexp.last_match(1)) } if s.match?(ANSI_C_SEGMENT)

        # tree-sitter already strips the `$'...'` wrapper but leaves the
        # \xNN / \nnn escapes in the token. Decode them before matching.
        s = decode(s) if s.match?(/\\[xXuU0-7]/)
        s
      end

      def decode(inner)
        inner.gsub(/\\x([0-9a-fA-F]{1,2})/) { [Regexp.last_match(1).to_i(16)].pack("C") }
             .gsub(/\\u([0-9a-fA-F]{4})/) { unicode_char(Regexp.last_match(1)) }
             .gsub(/\\U([0-9a-fA-F]{8})/) { unicode_char(Regexp.last_match(1)) }
             .gsub(/\\([0-7]{1,3})/) { [Regexp.last_match(1).to_i(8)].pack("C") }
             .gsub(/\\([\\'"abfnrtv])/) { ESCAPES.fetch(Regexp.last_match(1), Regexp.last_match(1)) }
      end

      # Bash expands \uHHHH / \UHHHHHHHH to a Unicode codepoint (UTF-8).
      # Invalid codepoints collapse to U+FFFD so they never decode to a
      # path character the kernel would accept.
      def unicode_char(hex)
        codepoint = hex.to_i(16)
        return "\uFFFD" if codepoint > 0x10FFFF || (0xD800..0xDFFF).cover?(codepoint)

        [codepoint].pack("U")
      end
      private_class_method :unicode_char
    end
  end
end
