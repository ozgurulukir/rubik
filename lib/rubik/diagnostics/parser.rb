# frozen_string_literal: true

require_relative "entry"

module Rubik
  module Diagnostics
    class Parser
      # Match the FIRST ":line:col:" so a location mentioned inside the
      # diagnostic message cannot be mistaken for the file location. The
      # message tail is outside the matched portion, so colon-heavy input
      # cannot trigger catastrophic backtracking (CodeQL ReDoS).
      GO_DIAGNOSTIC = /^(\S+?):(\d+):(\d+):(.*)$/m

      # Ruby's "file:line: message" header is split by scanning for the
      # marker instead of a regex: a `:(\d+): (….*)\z` pattern backtracks
      # across repeated ":9: syntax error, unexpected " fragments in
      # compiler output (CodeQL ReDoS).
      SYNTAX_ERROR_MARKER = ": syntax error, unexpected ".b

      def self.parse(output, lang = :unknown)
        new.parse(output, lang)
      end

      def parse(output, lang = :unknown)
        text = output.to_s
        return [Entry.new(message: "Empty compiler output", category: :unknown)] if text.strip.empty?

        entries = []
        entries = case lang.to_sym
                  when :ruby
                    parse_ruby(text)
                  when :go
                    parse_go(text)
                  when :rust
                    parse_rust(text)
                  when :zig, :c, :cpp, :"c++", :cxx
                    parse_zig_c(text)
                  when :python, :py
                    parse_python(text)
                  when :typescript, :javascript, :ts, :js
                    parse_ts_js(text)
                  else
                    parse_generic(text)
                  end

        entries.empty? ? [Entry.new(message: text, category: :unknown, raw_text: text)] : entries
      rescue StandardError => e
        [Entry.new(message: "Parsing failed: #{e.message}\nRaw: #{text}", category: :unknown, raw_text: text)]
      end

      private

      def parse_ruby(text)
        entries = []
        lines = text.lines
        lines.each_with_index do |line, idx|
          if (parts = ruby_syntax_location_parts(line))
            file, line_no, message = parts
            entries << Entry.new(file: file, line: line_no, message: message, category: :syntax, raw_text: line)
          elsif (m = line.match(/\Aruby:\s+(\S+):(\d+):\s+syntax errors? found\b/i))
            # Ruby 3.4+ ruby -c emits a annotated multi-line diagnostic whose
            # first line names the file and line; keep it as one syntax entry.
            entries << Entry.new(file: m[1], line: m[2], message: line.strip, category: :syntax, raw_text: line)
          elsif line.match?(/^\s*\d+\)\s+Failure:/)
            # Minitest puts the "FooTest#test_x [test/foo_test.rb:12]:" header
            # on the line AFTER the "1) Failure:" marker.
            header = lines[idx + 1].to_s.strip
            file, line_no, message = ruby_failure_header_parts(header)
            entries << Entry.new(file: file, line: line_no, message: message,
                                 category: :test_failure, raw_text: line)
          elsif (idx = line.index("Failure/Error:"))
            message = line[(idx + "Failure/Error:".length)..].to_s.strip
            entries << Entry.new(message: message, category: :test_failure, raw_text: line) unless message.empty?
          end
        end
        entries
      end

      # Split at the FIRST ":digits: syntax error" header, leaving every
      # earlier colon (notably a Windows drive) inside the file path. A
      # single forward scan is linear even for a message with thousands of
      # repeated location-like fragments (CodeQL ReDoS).
      def ruby_syntax_location_parts(line)
        bytes = line.b
        cursor = 0
        while (colon = bytes.index(":", cursor))
          if colon.zero?
            cursor = colon + 1
            next
          end

          digits_end = colon + 1
          digits_end += 1 while digits_end < bytes.length && bytes.getbyte(digits_end).between?(48, 57)
          if digits_end > colon + 1 && bytes[digits_end, SYNTAX_ERROR_MARKER.length] == SYNTAX_ERROR_MARKER
            return [line.byteslice(0...colon), line.byteslice((colon + 1)...digits_end),
                    line.byteslice((digits_end + 1)..)]
          end

          cursor = colon + 1
        end
        nil
      end

      # Minitest failure headers are "[path:line]:"-shaped. String scans keep
      # the work linear even for a colon-heavy or unterminated header, which
      # the equivalent bracket regex made quadratic (CodeQL ReDoS).
      def ruby_failure_header_parts(header)
        close = header.rindex("]")
        open = close && header.rindex("[", close)
        file = nil
        line_no = nil
        message = header
        if open && close
          inner = header[(open + 1)...close]
          sep = inner.rindex(":")
          if sep && inner[(sep + 1)..].match?(/\A\d+\z/)
            file = inner[0...sep]
            line_no = inner[(sep + 1)..]
          end
          tail = header[(close + 1)..].to_s.strip
          message = header[0...open].rstrip if tail.empty? || tail == ":"
        end
        [file, line_no, message.strip]
      end

      def parse_go(text)
        text.each_line.filter_map do |line|
          parts = go_diagnostic_parts(line.chomp)
          next unless parts

          file, line_no, col, msg = parts
          category = msg.start_with?("undefined:") ? :undefined_ref : :syntax
          Entry.new(file: file, line: line_no, col: col, message: msg,
                    category: category, raw_text: line)
        end
      end

      def go_diagnostic_parts(text)
        m = GO_DIAGNOSTIC.match(text)
        m && [m[1], m[2], m[3], m[4].strip]
      end

      def parse_rust(text)
        entries = []
        current_error = nil

        text.each_line do |line|
          if (m = line.match(/^error(?:\[(E\d+)\])?:[ \t]*(\S.*)?$/))
            # rustc emits summary headers ("could not compile `x`") that have
            # no following location. Keep each header as its own entry so a
            # later `-->` can fill in the location without losing the error.
            current_error = rust_error_header(m, line, :type, :error)
            current_error[:entry_index] = entries.length
            entries << current_error[:entry]
          elsif (m = line.match(/^warning(?:\[(\w+)\])?:[ \t]*(\S.*)?$/))
            current_error = rust_error_header(m, line, :lint, :warning)
            current_error[:entry_index] = entries.length
            entries << current_error[:entry]
          elsif current_error && (m = line.match(/-->\s*+([^:\s]++):(\d++):(\d++)/))
            located = Entry.new(
              file: m[1],
              line: m[2],
              col: m[3],
              severity: current_error[:severity],
              code: current_error[:code],
              message: current_error[:message],
              category: current_error[:category],
              raw_text: current_error[:raw_text]
            )
            entries[current_error[:entry_index]] = located
            current_error = nil
          end
        end
        entries
      end

      # Build a rustc header record. The Entry is installed in the result
      # list immediately; a following location line replaces that same slot
      # with a located Entry (see #parse_rust). Header and entry share one
      # message computation so a deferred location never changes the payload.
      def rust_error_header(match, line, category, severity)
        message = match[2].to_s.strip
        code = match[1]
        header = Entry.new(code: code, message: message, category: category, severity: severity, raw_text: line)
        {
          code: code,
          message: message,
          category: category,
          severity: severity,
          raw_text: line,
          entry: header
        }
      end

      def parse_zig_c(text)
        entries = []
        text.each_line do |line|
          next unless (m = line.match(/^([^:]+):(\d+):(\d+):\s*error:(.*)$/))

          msg = m[4].strip
          cat = msg.include?("undeclared identifier") || msg.include?("use of undeclared") ? :undefined_ref : :syntax
          entries << Entry.new(file: m[1], line: m[2], col: m[3], message: msg, category: cat, raw_text: line)
        end
        entries
      end

      def parse_python(text)
        entries = []
        current_file = nil
        current_line = nil

        text.each_line do |line|
          if (m = line.match(/File "([^"]+)", line (\d+)(?:, in .*)?/))
            current_file = m[1]
            current_line = m[2].to_i
          elsif (m = line.match(/^([A-Za-z0-9_]+Error|Exception):(.*)$/))
            cat = m[1] =~ /\A(?:Syntax|Indentation|Tab)Error\z/ ? :syntax : :type
            entries << Entry.new(
              file: current_file,
              line: current_line,
              message: "#{m[1]}: #{m[2].strip}",
              category: cat,
              raw_text: line
            )
            current_file = nil
            current_line = nil
          end
        end
        entries.empty? ? parse_generic(text) : entries
      end

      def parse_ts_js(text)
        entries = []
        text.each_line do |line|
          next unless (m = line.match(%r{^((?:[a-zA-Z]:[\\/])?[^(:\s]++)(?:\((\d++),(\d++)\)|:(\d++):(\d++))(?::\s*+-\s*+|:\s*+|\s*+-\s*+|\s++)error(?:\s++(TS\d++))?:?(.*)$}i))

          file = m[1]
          line_num = (m[2] || m[4]).to_i
          col_num = (m[3] || m[5]).to_i
          code = m[6]
          msg = m[7].strip
          entries << Entry.new(
            file: file,
            line: line_num,
            col: col_num,
            code: code,
            message: msg,
            category: :syntax,
            raw_text: line
          )
        end
        entries.empty? ? parse_generic(text) : entries
      end

      def parse_generic(text)
        entries = []
        text.each_line do |line|
          if (m = line.match(/^([^:\s]+):(\d+):(?:\d+:)?(.*)$/))
            entries << Entry.new(file: m[1], line: m[2], message: m[3].strip, category: :unknown, raw_text: line)
          end
        end
        entries
      end
    end
  end
end
