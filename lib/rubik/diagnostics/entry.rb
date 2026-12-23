# frozen_string_literal: true

module Rubik
  module Diagnostics
    class Entry
      CATEGORIES = [:syntax, :type, :undefined_ref, :memory_safety, :test_failure, :lint, :unknown].freeze

      attr_reader :file, :line, :col, :severity, :code, :message, :category, :raw_text, :source_root

      def initialize(file: nil, line: nil, col: nil, severity: :error, code: nil, message: "", category: :unknown, raw_text: "", source_root: nil)
        @file = file
        @line = line&.to_i
        @col = col&.to_i
        @severity = severity.to_sym
        @code = code
        @message = message.to_s.strip
        @category = CATEGORIES.include?(category.to_sym) ? category.to_sym : :unknown
        @raw_text = raw_text
        @source_root = source_root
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

        effective_root = @source_root || root_dir
        source_path = confined_source_path(effective_root)
        file_content_str = begin
          buffer_manager.read(@source_root ? source_path : @file) if buffer_manager && @file && source_path
        rescue Rubik::Buffer::InvalidPathError
          # An external source_root may be authorized for diagnostics but not
          # granted to this buffer manager; fall back to the guarded disk read.
          nil
        end
        file_content_str ||= if source_path &&
                                Rubik::Platform.resolved_path_under?(source_path, effective_root) &&
                                File.file?(source_path) && File.size(source_path) <= MAX_SNIPPET_BYTES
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

      private

      # Compiler output is untrusted: an absolute path (or a relative path
      # with "..") must never pull a host file into the prompt. Keep the
      # candidate only when it is lexically under root_dir; the disk read
      # additionally re-checks the resolved path so a symlink cannot escape.
      def confined_source_path(root_dir)
        return nil unless @file

        root = File.expand_path(root_dir.to_s)
        candidate = File.expand_path(File.absolute_path?(@file) ? @file : File.join(root, @file))
        prefix = root.end_with?(File::SEPARATOR) ? root : "#{root}#{File::SEPARATOR}"
        candidate == root || candidate.start_with?(prefix) ? candidate : nil
      end
    end
  end
end
