# frozen_string_literal: true

module Rubik
  module AST
    # Shared helper for extractors that defer a symbol's body slice.
    #
    # The factory MUST be a method: invoking it creates a fresh binding, so
    # the returned lambda captures THIS call's argument values forever. A
    # `->(s = line_num) {}` written inline in a `while` loop does NOT work —
    # lambda default args are evaluated at CALL time, and a while body has no
    # scope of its own, so every loader would resolve the loop's LAST
    # line_num/end_line (regression: test_lazy_hash_and_lazy_body.rb).
    module BodyLoader
      # A Ruby block always captures its defining `self`, so a lambda built
      # inside an extractor pins that extractor (and its @content) for as long
      # as the symbol lives. Build the lambda from a detached owner instead:
      # its binding then holds only the small body string, not the source.
      LOADER_FACTORY = Object.new

      def LOADER_FACTORY.build(body)
        -> { body }
      end

      def body_loader_for(start_line, end_line)
        LOADER_FACTORY.build(extract_lines(start_line, end_line))
      end

      # One line array is shared across symbols from a single extraction.
      # Skip symbols that already carry an eager body or body_loader so we do
      # not retain both a joined body string and the shared line array (#1132).
      def share_body_source(symbols)
        return symbols if symbols.empty?

        shared = respond_to?(:lines, true) ? lines : @lines
        symbols.each do |sym|
          next unless sym.respond_to?(:shared_body_source=)
          next if sym.respond_to?(:body_loader?) && sym.body_loader?

          sym.shared_body_source = shared
        end
        symbols
      end

      def extract_lines(start_line, end_line)
        src_lines = respond_to?(:lines, true) ? lines : @lines
        return "" if src_lines.nil? || src_lines.empty?

        s_idx = [start_line - 1, 0].max
        e_idx = [end_line - 1, src_lines.size - 1].min
        return "" if e_idx < s_idx

        src_lines[s_idx..e_idx]&.join || ""
      end
    end
  end
end
