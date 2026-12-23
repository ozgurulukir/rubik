# frozen_string_literal: true

require "tty-markdown"
require_relative "capability"

module Rubik
  module UI
    # Line-oriented live markdown renderer for the streaming token flow.
    # Completed lines are styled the moment their newline arrives (bold
    # headings, list bullets, inline code, fenced code rails); the tail is
    # flushed on chunk_end. When styling is disabled (non-TTY / ui.markdown:
    # off) every segment passes through verbatim so piped output stays
    # byte-identical with the pre-UI streaming behavior.
    #
    # Until a step's first visible content arrives, blank lines are
    # suppressed: the spinner's erased line plus the model's habitual
    # leading "\n\n" would otherwise paint 2-3 empty rows at every step
    # boundary. #finish ends one streamed response (Shell calls it on
    # :chunk_end) and re-arms the suppression for the next step.
    #
    # A "**" pair regularly straddles a token/line boundary ("iki satıra\n"
    # / "yayılan kalın** metin."), so bold is tracked as a cross-line state
    # (@bold_open) instead of a per-line regex: the continuation line is
    # styled from column 0 and the markers never survive into the output.
    class MarkdownStream
      # Unordered marker + content; the trailing \s+ requirement keeps `---`
      # rules, `***` rules and `*emphasis*` from being eaten as list items.
      LIST_UNORDERED_RE = /\A(\s*)([-*+])\s+(.*)\z/
      LIST_ORDERED_RE = /\A(\s*)(\d{1,9})[.)]\s+(.*)\z/
      # Markdown thematic break (horizontal rule): three or more of the same
      # marker, optionally space-separated. Never an emphasis span.
      THEMATIC_BREAK_RE = /\A\s*([-*_])(?:\s*\1){2,}\s*\z/
      # Soft pending-buffer bound so a newline-free stream cannot grow
      # @pending unboundedly while preserving @in_fence / @bold_open state.
      MAX_PENDING_BYTES = 8 * 1024

      def initialize(theme, enabled: true)
        @theme = theme
        @enabled = enabled && theme.color?
        @pending = +""
        @in_fence = false
        @content_started = false
        @bold_open = false
      end

      # Feeds a streaming delta. Yields ready-to-print segments (including
      # their trailing newline) to the block as they complete.
      def push(delta)
        return if delta.nil? || delta.empty?

        @pending << delta
        while (idx = @pending.index("\n"))
          line = @pending.slice!(0..idx)
          next if suppress_leading_blank?(line)

          yield render_segment(line)
        end
        return unless @pending.bytesize >= MAX_PENDING_BYTES

        chunk = @pending
        @pending = +""
        yield render_segment(chunk) unless suppress_leading_blank?(chunk)
      end

      # Flushes the buffered tail at end-of-stream. Yields the final segment
      # (plus a terminating newline when anything was streamed mid-line) so
      # the caller never leaves the cursor hanging. Always re-arms leading
      # blank suppression: one #finish call == one streamed step (:chunk_end).
      # An unterminated "**" span must not bleed into the next step either.
      def finish
        unless @pending.empty?
          tail = @pending
          @pending = +""
          yield "#{render_segment(tail)}\n" unless suppress_leading_blank?(tail)
        end
        @content_started = false
        @bold_open = false
      end

      # Renders a complete markdown document in one shot (batch mode /
      # command output). Falls back to the raw text when styling is off.
      def self.render_document(text, theme, enabled: true)
        return text if text.nil? || text.empty?

        # Strip OSC/CSI from model text before it reaches the terminal (or
        # TTY::Markdown, which preserves those sequences). The streaming
        # instance path already strips per line; batch must match (#559).
        safe_text = Rubik::UI::Capability.strip_ansi(text)
        return safe_text unless enabled && theme.color?

        TTY::Markdown.parse(safe_text, color: :always)
      end

      private

      # Leading-blank suppression (enabled styling only — piped output keeps
      # its byte-identical contract). Marks the first visible line and lets
      # everything after it through untouched.
      def suppress_leading_blank?(line)
        return false unless @enabled
        return false if @content_started

        if line.strip.empty?
          true
        else
          @content_started = true
          false
        end
      end

      def render_segment(segment)
        segment = Rubik::UI::Capability.strip_ansi(segment)
        return segment unless @enabled

        line = segment.chomp
        rendered =
          if line.start_with?("```")
            @in_fence = !@in_fence
            @theme.paint(line, :dim)
          elsif @in_fence
            "#{@theme.paint("#{@theme.glyph(:rail)} ", :dim)}#{@theme.paint(line, :dim)}"
          elsif line =~ /\A(#+)\s+(.*)\z/
            @theme.paint("#{Regexp.last_match(1)} #{Regexp.last_match(2)}", :bold)
          elsif (list_item = render_list_item(line))
            list_item
          else
            style_inline(line)
          end
        "#{rendered}#{"\n" if segment.end_with?("\n")}"
      end

      # Renders a single list line (bullet swapped for the theme glyph, or the
      # model's own ordering number preserved verbatim) and returns nil when
      # the line is not a list item so `render_segment` can fall through.
      # Nested indentation is carried over untouched.
      def render_list_item(line)
        if (m = LIST_UNORDERED_RE.match(line))
          "#{m[1]}#{@theme.paint(@theme.glyph(:bullet), :info)} #{style_inline(m[3])}"
        elsif (m = LIST_ORDERED_RE.match(line))
          "#{m[1]}#{@theme.paint("#{m[2]}.", :info)} #{style_inline(m[3])}"
        end
      end

      # Inline styles: **bold** and `code`. Bold is a cross-line state machine
      # (a span may open on one line and close on the next); code spans are
      # painted with their backticks visible. Unmatched markers stay visible
      # rather than swallowing text.
      def style_inline(line)
        return line if line.empty?
        # Thematic breaks (`---`, `***`, `___`) are literal decoration, never
        # emphasis: "***" would otherwise split into one "**" pair plus a
        # stray "*", leaving the cross-line bold state flipped for the line
        # after the rule (pre-existing behavior kept "**"-pairs with no inner
        # text literal, so this guard restores it).
        return line if THEMATIC_BREAK_RE.match?(line)

        out = +""
        open = @bold_open
        # idx 0 is the text before the first marker (it inherits the state the
        # previous line left behind); every segment after a marker flips state
        # before it is decorated.
        line.split("**", -1).each_with_index do |seg, idx|
          open = !open if idx.positive?
          out << decorate_segment(seg, open)
        end
        @bold_open = open if line.include?("**")
        out
      end

      # Backtick spans are painted first (whole match, backticks included) so
      # a following `code` span is never swallowed by the surrounding bold.
      def decorate_segment(segment, bold)
        painted = segment.gsub(/`([^`]+)`/) { @theme.paint(Regexp.last_match(0), :info) }
        return painted unless bold && !segment.empty?

        @theme.paint(painted, :bold)
      end
    end
  end
end
