# frozen_string_literal: true

require "io/console"

module Rubik
  module UI
    # Minimal rounded frame drawing used by the banner, approval cards and
    # the input-box prompt. The glyphs come from the active Theme (unicode
    # rounded or ascii), so the same code degrades gracefully on legacy
    # consoles.
    module Frame
      # Terminal width of the given output (or the controlling console).
      def self.width(io = nil)
        w = if io.respond_to?(:winsize)
              begin
                io.winsize[1]
              rescue SystemCallError, IOError
                nil
              end
            end
        w = w.to_i
        return w if w.positive?

        console = begin
          IO.console
        rescue SystemCallError
          nil
        end
        cols = console&.winsize&.[](1).to_i
        cols.positive? ? cols : 80
      end

      # Standalone top border with an optional title segment; shared by
      # #draw and the input-box prompt (ui.input_box).
      def self.top_border(theme, width:, title: nil)
        g = theme.glyphs
        inner = [width - 4, 8].max
        # A model-authored title longer than the inner width used to overflow
        # the border (issue #700).
        safe_title = title ? truncate_plain(theme, Capability.strip_ansi(title.to_s), [inner - 2, 0].max) : nil
        title_part = safe_title ? "#{g[:dash]} #{safe_title} " : ""
        # title_part begins after the two-cell corner+dash prefix; measure it
        # from that column so a tab inside the title lands on the real stop.
        title_pad = [inner + 1 - display_width(title_part, start_column: 2), 0].max
        "#{g[:corner_tl]}#{g[:dash]}#{title_part}#{g[:dash] * title_pad}#{g[:corner_tr]}"
      end

      # Standalone bottom border matching #top_border.
      def self.bottom_border(theme, width:)
        g = theme.glyphs
        inner = [width - 4, 8].max
        "#{g[:corner_bl]}#{g[:dash] * (inner + 2)}#{g[:corner_br]}"
      end

      # Draws a one-cell padded frame around content lines.
      # Returns the frame as a single string (with trailing newline).
      def self.draw(lines, theme:, width: 60, title: nil)
        return "" if lines.empty?

        inner = [width - 4, 8].max
        # A model-authored question can embed newlines; each becomes its own
        # row or the frame's right rail breaks (issue #700).
        content = split_lines(lines).map { |l| truncate_plain(theme, Capability.strip_ansi(l.to_s), inner) }

        out = +""
        out << "#{top_border(theme, width: width, title: title)}\n"
        # Content starts after the two-cell rail+space prefix; measuring from
        # that column keeps tab stops (and the right rail) aligned.
        content.each { |l| out << "#{theme.glyph(:rail)} #{l}#{' ' * [inner - display_width(l, start_column: 2), 0].max} #{theme.glyph(:rail)}\n" }
        out << "#{bottom_border(theme, width: width)}\n"
        out
      end

      # Truncates to exactly `max` display cells, reserving room for the
      # theme's ellipsis glyph ("…" unicode / "..." ascii) so every row
      # keeps the frame's uniform width.
      def self.truncate_plain(theme, str, max)
        ellipsis = theme.glyph(:ellipsis)
        return str if display_width(str) <= max

        # Slice by accumulated display cells, not characters: a CJK/emoji run
        # sliced by character count can still overrun the frame (#559).
        budget = [max - display_width(ellipsis), 0].max
        kept = +""
        used = 0
        str.to_s.each_grapheme_cluster do |cluster|
          width = display_width(cluster)
          break if used + width > budget

          kept << cluster
          used += width
        end
        "#{kept}#{ellipsis}"
      end

      # Splits embedded newlines into separate rows, preserving empty rows.
      def self.split_lines(lines)
        lines.flat_map do |line|
          parts = line.to_s.split(/\r\n|\n|\r/, -1)
          parts.empty? ? [""] : parts
        end
      end
      private_class_method :split_lines

      # East-Asian wide + common emoji blocks that render two columns wide
      # in terminals; padding must account for them or the right rail
      # drifts (e.g. the 🎲 banner row).
      WIDE_RANGES = [
        [0x1100, 0x115F], [0x2E80, 0xA4CF], [0xAC00, 0xD7A3],
        [0xF900, 0xFAFF], [0xFE30, 0xFE4F], [0xFF00, 0xFF60],
        [0xFFE0, 0xFFE6], [0x1F000, 0x1F0FF], [0x1F1E6, 0x1F1FF],
        [0x1F300, 0x1F64F], [0x1F680, 0x1F6FF], [0x1F900, 0x1F9FF],
        [0x1FA70, 0x1FAFF], [0x20000, 0x3FFFD]
      ].freeze

      # Combining marks, joiners, variation selectors and format controls
      # occupy no cell of their own inside a grapheme cluster (issue #700).
      ZERO_WIDTH_RANGES = [
        [0x0300, 0x036F], [0x0483, 0x0489], [0x0591, 0x05BD], [0x05BF, 0x05BF],
        [0x05C1, 0x05C2], [0x05C4, 0x05C5], [0x0610, 0x061A], [0x064B, 0x065F],
        [0x0670, 0x0670], [0x06D6, 0x06DC], [0x06DF, 0x06E4], [0x06E7, 0x06E8],
        [0x06EA, 0x06ED], [0x0711, 0x0711], [0x0730, 0x074A], [0x07A6, 0x07B0],
        [0x1AB0, 0x1AFF], [0x1DC0, 0x1DFF], [0x200B, 0x200F], [0x202A, 0x202E],
        [0x2060, 0x206F], [0x20D0, 0x20F0], [0xFE00, 0xFE0F], [0xFE20, 0xFE2F],
        [0xFFF9, 0xFFFB], [0xE0100, 0xE01EF]
      ].freeze

      # Tab stops advance to the next multiple of 8 columns; the right rail
      # used to drift because a tab counted as a single cell (issue #775).
      TAB_WIDTH = 8

      # Grapheme-aware width: an emoji ZWJ sequence is ONE visible glyph, not
      # the sum of its code points; a variation selector adds no cell. Tabs
      # advance to the next tab stop and C0 controls occupy no cell.
      def self.display_width(str, start_column: 0)
        column = start_column
        Capability.strip_ansi(str.to_s).each_grapheme_cluster do |cluster|
          points = cluster.codepoints
          if points == [0x09] # tab: advance to the next tab stop
            column += TAB_WIDTH - (column % TAB_WIDTH)
          elsif points.all? { |cp| control?(cp) || zero_width?(cp) }
            next
          else
            column += points.any? { |cp| wide?(cp) } ? 2 : 1
          end
        end
        column - start_column
      end

      def self.control?(codepoint)
        codepoint < 0x20 || codepoint == 0x7F
      end
      private_class_method :control?

      def self.zero_width?(codepoint)
        ZERO_WIDTH_RANGES.any? { |(a, b)| codepoint.between?(a, b) }
      end
      private_class_method :zero_width?

      def self.wide?(codepoint)
        WIDE_RANGES.any? { |(a, b)| codepoint.between?(a, b) }
      end
      private_class_method :wide?
    end
  end
end
