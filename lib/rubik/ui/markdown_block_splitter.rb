# frozen_string_literal: true

module Rubik
  module UI
    # Splits a stream of complete markdown lines into provably complete
    # blocks for the block-buffered TTY renderer (issue #1290). Lines are
    # stripped of ANSI escapes by the caller before classification, so every
    # line seen here is plain model text. feed/1 yields each completed block
    # (lines joined with "\n", no trailing newline) the moment the block is
    # provably complete; flush yields whatever remains at end-of-stream.
    #
    # When in doubt the splitter buffers one more line over flushing early:
    # TTY::Markdown.parse on a partial block is what produces marker noise
    # (half-tables, literal "**"), so only structural boundaries flush.
    class MarkdownBlockSplitter
      FENCE_RE = /\A\s*```/
      HEADING_RE = /\A\#{1,6}(?:\s|\z)/
      THEMATIC_BREAK_RE = /\A\s*(?:-{3,}|_{3,}|\*{3,}|(?:-\s+){2,}-|(?:_\s+){2,}_|(?:\*\s+){2,}\*)\s*\z/
      SETEXT_DASHES_RE = /\A\s*-+\s*\z/
      LIST_ITEM_RE = /\A\s*(?:[-*+]\s+|\d{1,9}[.)]\s+)/
      BLOCKQUOTE_RE = /\A\s{0,3}>/
      TABLE_DELIMITER_CHARS_RE = /\A[\s:\-|]+\z/

      def initialize
        reset!
      end

      # Feeds one complete, ANSI-stripped line (trailing "\n" optional).
      # Yields each completed block (without trailing newline).
      def feed(line, &)
        append(line.chomp, &)
        nil
      end

      # Yields the remaining buffered block, if any, and resets all state.
      # An unclosed fence stays unclosed here; MarkdownStream synthesizes the
      # closing fence before parsing (TTY.pm passes it through literally
      # otherwise).
      # Yields the remaining buffered block, if any, and resets all state.
      # Callers that need the fence state (to synthesize a closing fence)
      # must read in_fence? BEFORE calling flush — reset happens here.
      def flush
        block = @lines.join("\n") unless @lines.empty?
        reset!
        yield block if block
        nil
      end

      # True while an unclosed fenced code block is being buffered.
      def in_fence?
        @in_fence
      end

      # True when at least one complete line is buffered; MarkdownStream
      # uses this to flush a buffered block before the legacy overflow path.
      def pending_block?
        !@lines.empty?
      end

      # Resets every piece of block state so a truncated block (unclosed
      # fence included) never leaks into the next streamed step.
      def reset!
        @lines = []
        @kind = nil
        @in_fence = false
        @locked = false
        nil
      end

      # True while the splitter is locked to the legacy line renderer (the
      # MAX_PENDING_BYTES overflow path inside an open fence). Locked lines
      # are still classified, but MarkdownStream skips feeding them here.
      def locked?
        @locked
      end

      # Locks the splitter: further lines bypass it until unlock!.
      def lock!
        @locked = true
      end

      # Unlocks the splitter after an overflow segment inside a fence; the
      # buffered fence then continues accumulating normally.
      def unlock!
        @locked = false
      end

      private

      def append(line, &emit)
        return handle_blank(line, &emit) if line.strip.empty?

        if @in_fence
          @lines << line
          emit.call(take_block) if fence?(line)
          return
        end
        return append_inside_block(line, &emit) if @kind

        append_fresh(line, &emit)
      end

      # Blank lines flush para/list/quote/table blocks and emit nothing
      # themselves (spacing is the renderer's separator job); inside a fence
      # they are verbatim content.
      def handle_blank(line, &emit)
        if @in_fence
          @lines << line
        elsif @kind
          emit.call(take_block)
        end
        nil
      end

      def append_fresh(line, &emit)
        if fence?(line)
          @in_fence = true
          @kind = :fence
          @lines << line
        elsif heading?(line)
          @lines = [line]
          @kind = :heading
          emit.call(take_block)
        elsif THEMATIC_BREAK_RE.match?(line)
          @lines = [line]
          @kind = :thematic_break
          emit.call(take_block)
        elsif BLOCKQUOTE_RE.match?(line)
          @kind = :blockquote
          @lines << line
        elsif LIST_ITEM_RE.match?(line)
          @kind = :list
          @lines << line
        else
          # Plain lines and pipe-containing table candidates alike start as
          # a paragraph; a following delimiter row promotes a single-line
          # pipe paragraph into a GFM table (see append_to_paragraph).
          @kind = :paragraph
          @lines << line
        end
      end

      def append_inside_block(line, &)
        case @kind
        when :paragraph then append_to_paragraph(line, &)
        when :list then append_to_list(line, &)
        when :blockquote then append_to_blockquote(line, &)
        when :table then append_to_table(line, &)
        else @lines << line
        end
      end

      def append_to_paragraph(line, &emit)
        if SETEXT_DASHES_RE.match?(line) && @lines.size == 1
          # "Title\n---" is a setext H2, never a thematic break: one block.
          @lines << line
          emit.call(take_block)
        elsif table_delimiter?(line) && @lines.size == 1 && pipe_line?(@lines.first)
          @kind = :table
          @lines << line
        elsif interrupting?(line)
          emit.call(take_block)
          append_fresh(line, &emit)
        else
          @lines << line
        end
      end

      def append_to_list(line, &emit)
        if heading?(line) || fence?(line) || THEMATIC_BREAK_RE.match?(line)
          emit.call(take_block)
          append_fresh(line, &emit)
        else
          # List items, indented continuations and lazy continuations all
          # belong to the open list block.
          @lines << line
        end
      end

      def append_to_blockquote(line, &emit)
        if heading?(line) || fence?(line) || THEMATIC_BREAK_RE.match?(line)
          emit.call(take_block)
          append_fresh(line, &emit)
        else
          @lines << line
        end
      end

      def append_to_table(line, &emit)
        if pipe_line?(line)
          @lines << line
        else
          emit.call(take_block)
          append_fresh(line, &emit)
        end
      end

      def interrupting?(line)
        heading?(line) || fence?(line) || BLOCKQUOTE_RE.match?(line) ||
          LIST_ITEM_RE.match?(line) || THEMATIC_BREAK_RE.match?(line)
      end

      def take_block
        block = @lines.join("\n")
        @lines = []
        @kind = nil
        @in_fence = false
        block
      end

      def fence?(line)
        FENCE_RE.match?(line)
      end

      def heading?(line)
        HEADING_RE.match?(line)
      end

      def pipe_line?(line)
        line.include?("|")
      end

      def table_delimiter?(line)
        pipe_line?(line) && line.include?("-") && TABLE_DELIMITER_CHARS_RE.match?(line)
      end
    end
  end
end
