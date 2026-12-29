# frozen_string_literal: true

require_relative "capability"
require_relative "markdown_block_splitter"
require_relative "markdown_preprocessor"

module Rubik
  module UI
    # Live markdown renderer for the streaming token flow.
    #
    # Enabled mode (styling on, theme color-capable) is block-buffered
    # (issue #1290): complete lines accumulate in a MarkdownBlockSplitter
    # until a block is provably complete, then the whole block goes through
    # TTY::Markdown.parse — the same full renderer the batch path uses — so
    # italics, links, blockquotes, GFM tables and fenced code render live
    # instead of leaking raw markdown markers. Partial chunks are never
    # parsed. Blocks are separated by one blank line, mirroring the batch
    # renderer's inter-block spacing.
    #
    # Disabled mode (non-TTY / ui.markdown: off) keeps the byte-identical
    # passthrough contract: every segment is stripped of ANSI escapes and
    # yielded verbatim, line by line, exactly as before.
    #
    # Until a step's first visible content arrives, blank lines are
    # suppressed: the spinner's erased line plus the model's habitual
    # leading "\n\n" would otherwise paint 2-3 empty rows at every step
    # boundary. #finish ends one streamed response (Shell calls it on
    # :chunk_end) and re-arms the suppression for the next step.
    class MarkdownStream
      # Unordered marker + content; the trailing \s+ requirement keeps `---`
      # rules, `***` rules and `*emphasis*` from being eaten as list items.
      LIST_UNORDERED_RE = /\A(\s*)([-*+])\s+(.*)\z/
      LIST_ORDERED_RE = /\A(\s*)(\d{1,9})[.)]\s+(.*)\z/
      # Markdown thematic break (horizontal rule): three or more of the same
      # marker, optionally space-separated. Never an emphasis span.
      THEMATIC_BREAK_RE = /\A\s*([-*_])(?:\s*\1){2,}\s*\z/
      # Soft pending-buffer bound so a newline-free stream cannot grow
      # @pending unboundedly.
      MAX_PENDING_BYTES = 8 * 1024

      @tty_markdown_mutex = Mutex.new
      @tty_markdown_loaded = false

      # Lazily loads tty-markdown (and transitive rouge) on the first enabled
      # render so CLI/REPL boot does not pay their require cost (#1292).
      def self.tty_markdown
        return ::TTY::Markdown if @tty_markdown_loaded

        @tty_markdown_mutex.synchronize do
          require "tty-markdown" unless @tty_markdown_loaded
          @tty_markdown_loaded = true
        end
        ::TTY::Markdown
      end

      def initialize(theme, enabled: true)
        @theme = theme
        @enabled = enabled && theme.color?
        @pending = +""
        @in_fence = false
        @content_started = false
        @bold_open = false
        @splitter = MarkdownBlockSplitter.new if @enabled
        @emitted_any = false
      end

      # Feeds a streaming delta. Yields ready-to-print segments (including
      # their trailing newline) to the block as they complete.
      def push(delta, &)
        return if delta.nil? || delta.empty?

        @pending << delta
        pos = 0
        begin
          while (idx = @pending.index("\n", pos))
            line = @pending[pos..idx]
            pos = idx + 1
            next if suppress_leading_blank?(line)

            emit_line(line, &)
          end
        ensure
          @pending.slice!(0, pos) if pos.positive?
        end
        flush_overflow(&) if @pending.bytesize >= MAX_PENDING_BYTES
      end

      # Flushes the buffered tail at end-of-stream. Yields the final segment
      # (plus a terminating newline when anything was streamed mid-line) so
      # the caller never leaves the cursor hanging. Always re-arms leading
      # blank suppression: one #finish call == one streamed step (:chunk_end).
      # All block, fence and bold state is reset so nothing bleeds into the
      # next step.
      def finish(&)
        unless @pending.empty?
          tail = @pending
          @pending = +""
          unless suppress_leading_blank?(tail)
            if @enabled
              @splitter.feed(Rubik::UI::Capability.strip_ansi(tail)) do |block|
                rendered = render_block(block)
                yield rendered if rendered
              end
            else
              yield "#{render_segment(tail)}\n"
            end
          end
        end
        flush_splitter(&) if @enabled
        reset_step_state
      end

      # Renders a complete markdown document in one shot (batch mode /
      # command output). Splits into blocks with MarkdownBlockSplitter and
      # renders each through the same TTY pipeline as the live stream (#1295)
      # so headings, fences, blockquotes and empty fences behave identically.
      # Falls back to ANSI-stripped raw text when styling is off (#559).
      def self.render_document(text, theme, enabled: true)
        return text if text.nil? || text.empty?

        safe_text = Rubik::UI::Capability.strip_ansi(text)
        return safe_text unless enabled && theme.color?

        split_blocks(safe_text).filter_map { |block| render_parsed_block(block, theme) }.join("\n")
      end

      # Splits an ANSI-stripped document into complete blocks using the same
      # splitter as the live stream. Unterminated fences and bold spans at
      # EOF are closed identically to #flush_splitter.
      def self.split_blocks(safe_text)
        splitter = MarkdownBlockSplitter.new
        blocks = []
        safe_text.each_line { |line| splitter.feed(line) { |block| blocks << block } }
        if splitter.pending_block?
          was_in_fence = splitter.in_fence?
          splitter.flush { |block| blocks << close_unterminated(block, was_in_fence) }
        end
        blocks
      end

      # Renders one provably complete block via TTY::Markdown. Returns nil
      # for whitespace-only output (e.g. a lone fence marker). The block is
      # ANSI-stripped before parsing and the fallback keeps the same
      # guarantee (#559): any StandardError degrades to the stripped raw
      # block (or nil for fence-only blocks) instead of crashing.
      def self.render_parsed_block(block, theme = nil)
        safe = Rubik::UI::Capability.strip_ansi(block)
        preprocessed = MarkdownPreprocessor.preprocess(safe, theme: theme)
        rendered = parse_block_or_fallback(preprocessed, raw_safe: safe)
        return nil if rendered.nil?

        rendered = MarkdownPreprocessor.restore(rendered)
        rendered = "#{rendered}\n" unless rendered.end_with?("\n")
        rendered.strip.empty? ? nil : rendered
      end

      # TTY crashes on empty fences ("```\n```"); a fence-only block has no
      # visible content, so it renders as nil instead of raw markers. Any
      # other parser failure degrades to the stripped raw block (#559-safe).
      def self.parse_block_or_fallback(safe, raw_safe: safe)
        tty_markdown.parse(safe, color: :always)
      rescue StandardError
        fence_only?(raw_safe) ? nil : raw_safe
      end

      def self.fence_only?(text)
        lines = text.lines
        !lines.empty? && lines.all? { |l| l.strip.start_with?("```") }
      end

      # An unclosed fence is passed through TTY::Markdown literally, so
      # synthesize the closing fence before parsing at finish/EOF. Outside a
      # fence, an odd count of "**" markers means an unterminated bold span;
      # closing it keeps the marker out of the output (never inside code
      # fences, where "**" is syntax).
      def self.close_unterminated(block, was_in_fence)
        safe = block
        safe = "#{safe}\n```" if was_in_fence
        safe = "#{safe}**" if !was_in_fence && safe.scan("**").size.odd?
        safe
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

      def reset_step_state
        @content_started = false
        @bold_open = false
        @in_fence = false
        @emitted_any = false
        @splitter&.reset!
      end

      # --- enabled (block-buffered) path -----------------------------------

      def emit_line(line)
        if @enabled
          if @splitter.locked?
            # Overflow lock inside an open fence: continue on the legacy
            # line renderer until the fence closes (see flush_overflow),
            # then reset the splitter so the stale fence opener cannot trap
            # subsequent blocks in code mode.
            yield render_segment(line)
            @splitter.reset! unless @in_fence
          elsif @splitter.in_fence? && fence_line?(line)
            # Closing fence line: legacy state ends together with the block.
            @in_fence = false
            safe = Rubik::UI::Capability.strip_ansi(line)
            @splitter.feed(safe) do |block|
              rendered = render_block(block)
              yield rendered if rendered
            end
          else
            safe = Rubik::UI::Capability.strip_ansi(line)
            @splitter.feed(safe) do |block|
              rendered = render_block(block)
              yield rendered if rendered
            end
          end
        else
          yield render_segment(line)
        end
      end

      def fence_line?(line)
        Rubik::UI::Capability.strip_ansi(line).lstrip.start_with?("```")
      end

      # Renders one provably complete block via the shared batch/live
      # pipeline and prepends the inter-block blank line after the first
      # visible block. Returns nil for empty/fence-only output.
      def render_block(block)
        rendered = self.class.render_parsed_block(block, @theme)
        return nil if rendered.nil?

        prefix = @emitted_any ? "\n" : ""
        @emitted_any = true
        "#{prefix}#{rendered}"
      end

      def flush_splitter
        return unless @splitter&.pending_block?

        was_in_fence = @splitter.in_fence?
        block = nil
        @splitter.flush { |b| block = b }
        safe = self.class.close_unterminated(block, was_in_fence) if block
        return unless safe && !safe.strip.empty?

        rendered = render_block(safe)
        yield rendered if rendered
      end

      # --- MAX_PENDING_BYTES overflow --------------------------------------
      #
      # Redefined for block mode (issue #1290): on overflow the buffered
      # block flushes through TTY first, then the oversized newline-free
      # partial chunk goes through the legacy line renderer, which keeps
      # @in_fence/@bold_open semantics for that path. The guarantee is
      # unchanged: a newline-free pending line >= 8 KB always flushes
      # something and never grows unboundedly.
      def flush_overflow(&)
        if @enabled
          # One fence state, two renderers: while the splitter has an open
          # fence buffered, the oversized chunk renders through the legacy
          # line path (rail + @in_fence semantics preserved) and the splitter
          # locks so the wrapped lines keep their order; once the fence closes
          # the splitter resets so subsequent blocks render normally. Any other
          # buffered block flushes through TTY first.
          @in_fence = @splitter.in_fence?
          if @splitter.in_fence?
            @splitter.lock!
          else
            flush_splitter(&)
          end
          chunk = @pending
          @pending = +""
          yield render_segment(chunk) unless suppress_leading_blank?(chunk)
        else
          chunk = @pending
          @pending = +""
          yield render_segment(chunk)
        end
      end

      # --- disabled / legacy line path -------------------------------------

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
      # rather than swallowing text. Legacy path only: block mode delegates
      # inline styling to TTY::Markdown, and this renderer now serves the
      # disabled passthrough and the MAX_PENDING_BYTES overflow fallback.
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
