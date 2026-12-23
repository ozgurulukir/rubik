# frozen_string_literal: true

module Rubik
  module LLM
    # Buffers raw bytes from a stream and emits complete events.
    # Default delimiter is the SSE blank line (\n\n); pass
    # `terminator: "\n"` to parse NDJSON streams (one JSON object per line).
    # One event is a Hash like:
    #   { type: "message", data: "json-string" }
    # In SSE mode, multi-line `data:` fields are joined with \n. In NDJSON
    # mode (`terminator: "\n"`), the `type` field is always "message" and
    # the entire line is the `data`. Incomplete events are held in the
    # internal buffer until the next feed.
    class SSEParser
      SSE_EVENT_SEP = /\r\n\r\n|\r\n\n|\n\r\n|\r\n\r|\n\n|\n\r|\r\r/
      SSE_EVENT_SEP_BIN = Regexp.new(SSE_EVENT_SEP.source.b, Regexp::NOENCODING)
      SSE_TERMINATOR = "\n\n"
      NDJSON_TERMINATOR = "\n"

      # Issue #634: a keepalive-only stream never produces an event, so the
      # full-body fallback buffer used to grow for the whole connection. Only
      # the tail is retained; once a real SSE event surfaces the fallback is
      # disabled, so the cap never affects genuine event parsing.
      MAX_RAW_BODY_BYTES = 64 * 1024

      # A provider that ignores `stream: true` answers with ONE plain JSON
      # body. Retain that body whole (within a still-bounded cap) so the
      # flush fallback can parse it; the small cap above applies only to
      # keepalive/comment-only streams (issue #674 finding 1).
      MAX_PLAIN_BODY_BYTES = 8 * 1024 * 1024

      # A line that is neither blank, an SSE comment, nor an SSE field marks
      # a plain body. Checked against the raw bytes, so it also works when a
      # chunk boundary splits a multi-byte character.
      PLAIN_BODY_LINE = /(?:\A|[\r\n])[ \t]*(?![:\r\n])(?!(?:data|event|id|retry):)[^\r\n]/

      # Detect the body kind from its beginning, never from the capped tail:
      # byteslicing a keepalive stream can leave a partial line that would
      # otherwise look like a plain body.
      RAW_HEAD_BYTES = 4096

      # Matches any line that is neither blank nor an SSE comment (`: ...`).
      # Checked on @buffer only after it crosses MAX_RAW_BODY_BYTES so
      # keepalive-only streams without blank lines stay capped cleanly.
      NON_COMMENT_LINE_BIN = Regexp.new('(?:\A|[\r\n])[ \t]*(?![:\r\n])[^\r\n]'.b, Regexp::NOENCODING)

      def initialize(terminator: SSE_TERMINATOR)
        @terminator = terminator
        @terminator_bin = terminator.is_a?(String) ? terminator.b : terminator
        @sse_mode = @terminator == SSE_TERMINATOR || @terminator == SSE_EVENT_SEP
        @buffer = String.new(encoding: Encoding::ASCII_8BIT)
        # Full-body fallback (issue #556): a provider that ignores `stream:
        # true` answers with one plain JSON body carrying no SSE fields.
        # Remember that body until flush so the turn is not silently empty.
        @raw_body = String.new(encoding: Encoding::ASCII_8BIT)
        @raw_body_head = String.new(encoding: Encoding::ASCII_8BIT)
        @any_event = false
      end

      # Feed raw bytes; returns an array of complete events parsed from this
      # chunk. Partial events stay in the buffer.
      def feed(chunk_bytes)
        bytes = chunk_bytes.to_s.b
        @buffer << bytes
        # Stop remembering once a real event surfaced — from then on this is
        # a genuine SSE stream and the fallback must never fire.
        if @sse_mode && !@any_event
          @raw_body << bytes
          @raw_body_head << bytes.byteslice(0, RAW_HEAD_BYTES - @raw_body_head.bytesize) if @raw_body_head.bytesize < RAW_HEAD_BYTES
          cap = plain_body?(@raw_body_head) ? MAX_PLAIN_BODY_BYTES : MAX_RAW_BODY_BYTES
          @raw_body = @raw_body.byteslice(-cap, cap) if @raw_body.bytesize > cap
        end
        events = drain_complete_events(final: false)
        cap_buffer!
        events
      end

      # Flush any trailing event (no trailing terminator) and reset.
      def flush
        events = []
        unless @buffer.empty? && @raw_body.empty?
          events = drain_complete_events(final: true)

          unless @buffer.empty?
            remaining = @buffer.dup
            parsed_events = if @sse_mode && !@any_event && single_newline_framed?(remaining)
                              split_single_newline_events(remaining)
                            else
                              [parse_event(remaining)].compact
                            end
            parsed_events.each do |parsed|
              events << parsed
              @any_event = true
            end
          end

          # No SSE event ever surfaced but the body carried real content: emit
          # the whole body as one message event so formatters can parse it and
          # the turn reports text instead of an empty response.
          events << { type: "message", data: full_body_data(@raw_body) } if @sse_mode && !@any_event && substantive_body?(@raw_body)
        end

        @buffer = String.new(encoding: Encoding::ASCII_8BIT)
        @raw_body = String.new(encoding: Encoding::ASCII_8BIT)
        @raw_body_head = String.new(encoding: Encoding::ASCII_8BIT)
        @any_event = false
        events
      end

      private

      # The one drain loop, shared by feed and flush. The SSE and NDJSON
      # branches differ only in how they locate the next terminator. The
      # chunk-boundary \r guard applies only while feeding: if the match
      # ends on \r at the very end of the buffer, wait for the next feed
      # to see if \n follows (e.g. \r\r could become \r\r\n). At flush
      # there is no next feed, so the trailing \r is a real separator.
      def drain_complete_events(final:)
        events = []
        if @sse_mode
          while (m = @buffer.match(SSE_EVENT_SEP_BIN))
            break if !final && m.end(0) == @buffer.bytesize && @buffer.end_with?("\r".b)

            event_block = @buffer.byteslice(0, m.begin(0))
            @buffer = @buffer.byteslice(m.end(0)..-1) || String.new(encoding: Encoding::ASCII_8BIT)
            parsed = parse_event(event_block)
            next unless parsed

            events << parsed
            @any_event = true
          end
        else
          while (idx = @buffer.index(@terminator_bin))
            event_block = @buffer.byteslice(0, idx)
            @buffer = @buffer.byteslice((idx + @terminator_bin.bytesize)..-1) || String.new(encoding: Encoding::ASCII_8BIT)
            parsed = parse_event(event_block)
            next unless parsed

            events << parsed
            @any_event = true
          end
        end
        events
      end

      # Issue #1124: bound @buffer so keepalive-only streams without blank
      # lines (e.g. `: ping\n`) or runaway unterminated payloads cannot grow
      # memory without bound. Keepalive-only buffers cap at MAX_RAW_BODY_BYTES
      # (trimmed to a line boundary so partial comments do not masquerade as
      # content); buffers carrying event/data/plain lines cap at
      # MAX_PLAIN_BODY_BYTES so genuine large tool-call payloads still parse.
      def cap_buffer!
        return if @buffer.bytesize <= MAX_RAW_BODY_BYTES

        if @sse_mode && !@buffer.match?(NON_COMMENT_LINE_BIN)
          @buffer = @buffer.byteslice(-MAX_RAW_BODY_BYTES, MAX_RAW_BODY_BYTES)
          nl = @buffer.index("\n".b) || @buffer.index("\r".b)
          @buffer = nl ? (@buffer.byteslice((nl + 1)..-1) || String.new(encoding: Encoding::ASCII_8BIT)) : String.new(encoding: Encoding::ASCII_8BIT)
        elsif @buffer.bytesize > MAX_PLAIN_BODY_BYTES
          @buffer = @buffer.byteslice(-MAX_PLAIN_BODY_BYTES, MAX_PLAIN_BODY_BYTES)
        end
      end

      # True when the raw body holds at least one line that is neither blank
      # nor an SSE comment. Pure keepalive/comment bodies must not trigger the
      # full-body fallback (they are not a provider answer).
      def plain_body?(raw)
        PLAIN_BODY_LINE.match?(raw)
      end

      # Some gateways omit the SSE blank line and separate `data:` lines with
      # a single newline. At flush the whole body is known, so each field
      # line can become its own event without disturbing the feed-time
      # multi-line `data:` joining used by standards-compliant streams
      # (issue #674 finding 4).
      def single_newline_framed?(text)
        lines = text.split(/\r\n|\r|\n/).map(&:strip).reject(&:empty?)
        return false if lines.count { |line| line.start_with?("data:", "event:") } < 2

        lines.all? { |line| line.start_with?("data:", "event:", ":") || line == "[DONE]" }
      end

      def split_single_newline_events(text)
        events = []
        pending_type = nil
        text.split(/\r\n|\r|\n/).each do |line|
          stripped = line.strip
          next if stripped.empty? || stripped.start_with?(":")

          if (m = stripped.match(/\Aevent:\s*(.+)\z/))
            pending_type = m[1]
          elsif stripped.start_with?("data:") || stripped == "[DONE]"
            field = stripped == "[DONE]" ? "data: [DONE]" : stripped
            field = "event: #{pending_type}\n#{field}" if pending_type
            pending_type = nil
            parsed = parse_event(field)
            events << parsed if parsed
          end
        end
        events
      end

      def substantive_body?(raw)
        utf8 = decode_utf8(raw)
        utf8.each_line do |line|
          stripped = line.strip
          next if stripped.empty? || stripped.start_with?(":")

          return true
        end
        false
      end

      def full_body_data(raw)
        decode_utf8(raw).sub(/\s+\z/, "")
      end

      def decode_utf8(bytes)
        text = bytes.to_s.dup.force_encoding(Encoding::UTF_8)
        text.valid_encoding? ? text : text.scrub
      end

      def parse_event(block)
        return nil if block.nil?

        utf8 = block.to_s.dup.force_encoding(Encoding::UTF_8)
        utf8 = utf8.scrub unless utf8.valid_encoding?
        return { type: "message", data: utf8.chomp } unless @sse_mode

        lines = utf8.split(/\r\n|\r|\n/)
        return nil if lines.empty?

        event_type = "message"
        data_lines = []
        has_field = false

        lines.each do |line|
          next if line.empty?
          next if line.start_with?(":")

          if (m = line.match(/\Aevent:\s*(.+)\z/))
            event_type = m[1]
            has_field = true
          elsif (m = line.match(/\Adata:\s?(.*)\z/))
            data_lines << m[1]
            has_field = true
          end
        end

        return nil unless has_field

        { type: event_type, data: data_lines.join("\n") }
      end
    end
  end
end
