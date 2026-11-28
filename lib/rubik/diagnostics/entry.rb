# frozen_string_literal: true

module Rubik
  module Diagnostics
    class Entry
      CATEGORIES = [:syntax, :type, :undefined_ref, :memory_safety, :test_failure, :lint, :unknown].freeze

      attr_reader :file, :line, :col, :severity, :code, :message, :category, :raw_text

      def initialize(file: nil, line: nil, col: nil, severity: :error, code: nil, message: "", category: :unknown, raw_text: "")
        @file = file
        @line = line&.to_i
        @col = col&.to_i
        @severity = severity.to_sym
        @code = code
        @message = message.to_s.strip
        @category = CATEGORIES.include?(category.to_sym) ? category.to_sym : :unknown
        @raw_text = raw_text
      end

      def to_h
        {
          file: @file,
          line: @line,
          col: @col,
          severity: @severity,
          code: @code,
          message: @message,
          category: @category
        }
      end

      # Cap the file read so an arbitrarily large (or hostile) source file
      # cannot flood the prompt (issue #698).
      MAX_SNIPPET_BYTES = 64 * 1024

      def format_prompt_snippet(_graph = nil, root_dir = Dir.pwd, buffer_manager = nil)
        lines = []
        lines << "Diagnostic [#{@category.upcase}]: #{@message}"
        lines << "File: #{@file}:#{@line}:#{@col}" if @file && @line

        # An absolute @file must be used as-is; File.join(root, "/abs") would
        # mangle it into a non-existent nested path (issue #698).
        source_path = @file && (File.absolute_path?(@file) ? @file : File.join(root_dir, @file))
        file_content_str = if buffer_manager && @file
                             buffer_manager.read(@file)
                           elsif source_path && File.file?(source_path) && File.size(source_path) <= MAX_SNIPPET_BYTES
                             File.read(source_path)
                           end

        if file_content_str && @line
          file_lines = file_content_str.to_s[0, MAX_SNIPPET_BYTES].lines
          start_line = [@line - 10, 0].max
          end_line = [@line + 10, file_lines.size - 1].min

          lines << "<diagnostic_snippet>"
          (start_line..end_line).each do |idx|
            prefix = (idx + 1) == @line ? "=> " : "   "
            lines << "#{prefix}#{idx + 1}: #{file_lines[idx]}"
          end
          lines << "</diagnostic_snippet>"
        end

        lines.join("\n")
      end
    end
  end
end
