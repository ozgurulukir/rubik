# frozen_string_literal: true

require "json"
require_relative "../../log"

module Rubik
  module MCP
    module Transport
      # Bounded newline-delimited stdout reader for MCP::Transport::Stdio.
      # Uses readpartial with a hard byte cap so a newline-free flood from a
      # runaway server cannot grow memory without bound (issue #676), and
      # fails a pending request immediately when an oversized line carries a
      # leading JSON-RPC id (issue #746).
      class StdioLineFramer
        # A single stdout line is JSON-RPC; anything larger is a runaway server.
        MAX_STDOUT_LINE_BYTES = 1_048_576
        OVERSIZED_LINE_ERROR_CODE = -32_600

        def initialize(stdout:, max_bytes: MAX_STDOUT_LINE_BYTES, on_oversized_error: nil)
          @stdout = stdout
          @max_bytes = max_bytes
          @on_oversized_error = on_oversized_error
          @buffer = +""
          @eof = false
        end

        # Read one newline-terminated line through a bounded buffer. An
        # oversized line is logged and drained to its newline instead of being
        # accumulated in memory.
        def read_line
          loop do
            if (index = @buffer.index("\n"))
              return @buffer.slice!(0, index + 1).strip
            end
            return nil if @eof && @buffer.empty?

            if @buffer.bytesize > @max_bytes
              fail_oversized_line
              next
            end

            begin
              @buffer << @stdout.readpartial(4096)
            rescue EOFError
              @eof = true
              return nil if @buffer.empty?

              line = @buffer
              @buffer = +""
              return line.strip
            end
          end
        end

        # The id sits near the start of a JSON-RPC response; scan only a small
        # prefix so a runaway line is never duplicated just to find it.
        def extract_leading_response_id(buffer)
          prefix = buffer.byteslice(0, 512) || buffer
          match = prefix.match(/"id"\s*:\s*("(?:\\.|[^"\\])*"|-?\d+)/)
          return nil unless match

          JSON.parse(match[1])
        rescue JSON::ParserError, ArgumentError
          nil
        end

        private

        # An oversized line is dropped rather than buffered without bound. If
        # its leading "id" names a pending request, fail that request NOW with
        # a protocol error naming the cap instead of leaving the caller to hit
        # an opaque timeout (issue #746).
        def fail_oversized_line
          id = extract_leading_response_id(@buffer)
          Rubik::Log.warn(:mcp, "dropping oversized MCP stdout line (> #{@max_bytes} bytes)")
          discard_oversized_line
          return if id.nil?

          @on_oversized_error&.call({
                                      "jsonrpc" => "2.0",
                                      "id" => id,
                                      "error" => {
                                        "code" => OVERSIZED_LINE_ERROR_CODE,
                                        "message" => "MCP response exceeded the #{@max_bytes}-byte stdout line cap and was dropped"
                                      }
                                    })
        end

        def discard_oversized_line
          loop do
            if (index = @buffer.index("\n"))
              @buffer.slice!(0, index + 1)
              return
            end
            begin
              @buffer << @stdout.readpartial(4096)
            rescue EOFError
              @eof = true
              @buffer = +""
              return
            end
          end
        end
      end
    end
  end
end
