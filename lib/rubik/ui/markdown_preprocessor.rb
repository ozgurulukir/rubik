# frozen_string_literal: true

module Rubik
  module UI
    # Shared GFM preprocessor for MarkdownStream (issue #1294).
    #
    # TTY::Markdown / kramdown does not natively style GFM strikethrough
    # (~~text~~), task lists (- [x] / - [ ]), or bare http(s) autolinks.
    # Running this layer inside MarkdownStream.render_parsed_block keeps
    # live streaming and batch render_document in exact parity while
    # leaving disabled/non-color passthrough byte-identical.
    #
    # Strikethrough uses control-char sentinels restored to ANSI SGR 9/29
    # *after* TTY::Markdown.parse so kramdown never escapes "\e[" inside
    # links or headings.
    module MarkdownPreprocessor
      FENCE_RE = /\A\s*```/
      INDENTED_CODE_RE = /\A(?:\t| {4})/
      LIST_ITEM_RE = /\A\s*(?:>\s*)*(?:[-*+]\s+|\d{1,9}[.)]\s+)/
      TASK_LIST_RE = /\A((?:\s*>\s*)*\s*[-*+]\s+)\[([ xX])\](?=\s|\z)/
      TRAILING_PUNCT_RE = /[.,;:!?]+\z/

      STRIKE_OPEN = "\u0001"
      STRIKE_CLOSE = "\u0002"
      ANSI_STRIKE_ON = "\e[9m"
      ANSI_STRIKE_OFF = "\e[29m"

      # Priority-ordered inline tokenizer:
      #   1. Inline code spans (backtick-run matched) — verbatim
      #   2. Existing <http(s)://...> autolinks       — verbatim
      #   3. Existing [label](url) markdown links     — dest verbatim
      #   4. ~~strikethrough~~                        — sentinel-wrapped
      #   5. Bare http(s)://... URLs                  — <url> wrapped
      INLINE_TOKEN_RE = %r{
        (?<ticks>`+)(?<code>.+?)\k<ticks>
        | (?<autolink><https?://[^\s<>]+>)
        | \[(?<link_label>[^\]]*)\]\((?<link_dest>[^)]*)\)
        | ~~(?=\S)(?<strike>.+?)(?<=\S)~~
        | (?<![\w/])(?<url>https?://[^\s<>\[\]`"']+)
      }x

      STRIKE_IN_LABEL_RE = /
        (?<ticks>`+)(?<code>.+?)\k<ticks>
        | ~~(?=\S)(?<strike>.+?)(?<=\S)~~
      /x

      module_function

      # Preprocesses one complete, ANSI-stripped markdown block before
      # TTY::Markdown.parse. Fenced code blocks are returned untouched.
      def preprocess(block, theme: nil)
        return block if block.nil? || block.empty?
        return block if FENCE_RE.match?(block)

        done_glyph = theme ? theme.glyph(:task_done) : "☑"
        todo_glyph = theme ? theme.glyph(:task_todo) : "☐"

        block.lines.map do |line|
          transform_line(line, done_glyph: done_glyph, todo_glyph: todo_glyph)
        end.join
      end

      # Restores strikethrough sentinels after TTY::Markdown.parse completes.
      def restore(rendered)
        return rendered unless rendered.include?(STRIKE_OPEN)

        rendered.gsub(STRIKE_OPEN, ANSI_STRIKE_ON).gsub(STRIKE_CLOSE, ANSI_STRIKE_OFF)
      end

      def transform_line(line, done_glyph:, todo_glyph:)
        is_list = LIST_ITEM_RE.match?(line)
        return line if INDENTED_CODE_RE.match?(line) && !is_list

        out = line.sub(TASK_LIST_RE) do
          prefix = Regexp.last_match(1)
          marker = Regexp.last_match(2)
          glyph = marker == " " ? todo_glyph : done_glyph
          "#{prefix}#{glyph}"
        end

        transform_inline(out)
      end

      def transform_inline(line)
        line.gsub(INLINE_TOKEN_RE) do
          match = Regexp.last_match
          if match[:link_label]
            "[#{transform_label(match[:link_label])}](#{match[:link_dest]})"
          elsif match[:strike]
            "#{STRIKE_OPEN}#{wrap_bare_urls(match[:strike])}#{STRIKE_CLOSE}"
          elsif match[:url]
            wrap_url(match[:url])
          else
            match[0]
          end
        end
      end

      def transform_label(label)
        label.gsub(STRIKE_IN_LABEL_RE) do
          match = Regexp.last_match
          match[:strike] ? "#{STRIKE_OPEN}#{match[:strike]}#{STRIKE_CLOSE}" : match[0]
        end
      end

      def wrap_bare_urls(text)
        text.gsub(INLINE_TOKEN_RE) do
          match = Regexp.last_match
          match[:url] ? wrap_url(match[:url]) : match[0]
        end
      end

      def wrap_url(raw_url)
        trailing = +""
        url = raw_url.dup

        loop do
          if (punct = url.slice!(TRAILING_PUNCT_RE))
            trailing.prepend(punct)
          elsif url.end_with?(")") && url.count(")") > url.count("(")
            trailing.prepend(url.slice!(-1))
          else
            break
          end
        end

        "<#{url}>#{trailing}"
      end
    end
  end
end
