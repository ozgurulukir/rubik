# frozen_string_literal: true

module Rubik
  class Config
    # Single spelling of "this call has no provider id": nil (#908).
    # "" and whitespace-only ids are provider noise, not identities — a bare
    # `||` chain treats "" as present and can block a later real id for the
    # same logical call. Pass-through layers normalize through here so the
    # assembler only ever sees nil or a real id. A real id is returned
    # stripped (#923): padded spellings would otherwise dedupe and replay
    # inconsistently. Non-scalar shapes (bool/array/hash in malformed
    # JSON) count as missing rather than stringifying into garbage ids.
    # The orchestrator keeps its own Rubik::Orchestrator::ToolCallId
    # (mint) for the history side, but its presence probe delegates here
    # since #978 — dispatch probing and wire-edge replay share this one
    # spelling, so the two vocabularies cannot diverge again.
    #
    # Trimming is Unicode-aware (#931): Ruby's String#strip is ASCII-only,
    # so an NBSP/em-space-only id would otherwise leak to the wire as a
    # real identity. ContentBlocks.present? guards url/data/text
    # payloads, so a shared helper would change payload semantics far
    # beyond id normalization. \uFEFF (zero-width no-break space) is
    # not Unicode White_Space but is equally invisible padding on an id.
    module ToolCallId
      module_function

      # Explicit codepoint set instead of a quantified character-class regex:
      # CodeQL rb/redos flags quantified regexes on ids as polynomial on
      # FEFF-heavy input, while membership scans stay linear. White_Space is
      # a stable property across Unicode versions, so the list does not drift;
      # U+FEFF joins it as invisible padding (see the module doc above).
      # U+0000 joins it too (issue #991 minor note B): Ruby's String#strip
      # removes NUL, and the pre-#985 ASCII-strip sites all trimmed it, so
      # excluding it silently changed scalar/command parsing for
      # NUL-padded values ("\x00true\x00" stopped parsing as boolean true).
      UNICODE_WHITESPACE = Set.new([
        0x00, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x1680,
        0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF
      ] + (0x2000..0x200A).to_a).freeze

      def present(value)
        return nil unless value.is_a?(String) || value.is_a?(Symbol) || value.is_a?(Numeric)

        text = trim_unicode_whitespace(value.to_s)
        return nil if text.nil?

        text.empty? ? nil : text
      end

      # Invalid byte sequences (a mis-decoding gateway) cannot run the
      # Unicode trim — and ASCII strip raises on them too — so a
      # garbage-encoding id counts as missing (nil) instead of
      # detonating the formatter that asked. Valid ids in non-UTF-8
      # encodings (UTF-16, Latin-1, BINARY) are transcoded to UTF-8 and
      # trimmed instead; only genuinely invalid byte sequences count as
      # missing.
      def trim_unicode_whitespace(text)
        unicode_trim(text)
      rescue Encoding::CompatibilityError
        transcode_and_trim(text)
      rescue ArgumentError, EncodingError
        nil
      end

      def transcode_and_trim(text)
        unicode_trim(text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace))
      rescue ArgumentError, EncodingError
        nil
      end

      def unicode_trim(text)
        # Non-UTF-8 encodings take the transcode path (which emits UTF-8):
        # the old regex raised CompatibilityError for them on its own, while
        # each_char would otherwise trim UTF-16/Latin-1 in place and leak the
        # source encoding to the wire.
        raise Encoding::CompatibilityError, "non-UTF-8 id encoding" unless text.encoding == Encoding::UTF_8

        # An invalid byte in the interior (never reached by the edge
        # ord scans below) would otherwise leak through the join and
        # detonate the next downcase/strip caller — invalid counts as
        # missing wherever it sits, not only at the edges (#979).
        return nil unless text.valid_encoding?

        chars = text.each_char.to_a
        lo = 0
        lo += 1 while lo < chars.length && UNICODE_WHITESPACE.include?(chars[lo].ord)
        hi = chars.length - 1
        hi -= 1 while hi >= lo && UNICODE_WHITESPACE.include?(chars[hi].ord)
        return "" if lo > hi

        chars[lo..hi].join
      end
    end
  end
end
