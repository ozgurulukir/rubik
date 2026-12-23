# frozen_string_literal: true

require_relative "../base"
require_relative "../../coeffects"
require_relative "../index_messages"
require_relative "../uri_resolver"
require_relative "../output"
require_relative "../diagnostic_reporter"
require_relative "../fuzzy_matcher"
require_relative "../../buffer/path_validator"
require_relative "../line_ending_preserver"

module Rubik
  module Tools
    class ReadFileTool < BaseTool
      DECLARATION = Declaration.new(
        name: "read_file", aliases: ["view_file", "read"],
        description: "Read content of a file from buffer or disk with 1-based line numbers (optional 1-based offset and line limit for paging)",
        risk: :read, archetypes: [:research, :coder], buffer_bound: true,
        params_schema: {
          type: "object",
          properties: {
            path: { type: "string", description: "File path, or virtual rubik:// URI: 'rubik://storage/<project>/<type>/<id>' " \
                                                 "(browse from 'rubik://storage/index'), 'rubik://goal/state', " \
                                                 "'rubik://subagent/<storage-id>/transcript' (the UNIQUE storage id from " \
                                                 "manage_subagents status 'transcript_ref' or wait rows — live while running, " \
                                                 "persisted after the first save; a display id like 'subagent-2' or a disk path " \
                                                 "is NOT a transcript address), 'rubik://subagent/<storage-id>/result[/<run>]' " \
                                                 "(retained completed results)" },
            offset: { type: "integer", description: "1-based line number to start reading from (optional)" },
            limit: { type: "integer", description: "Maximum number of lines to read (optional)" },
            from_disk: { type: "boolean", description: "Read current disk content without modifying in-memory buffer" },
            reload: { type: "boolean", description: "Discard dirty buffer and reload from disk (resets pending changes)" }
          },
          required: ["path"]
        }
      )
      def initialize(buffer_manager, runtime_context: nil)
        super(DECLARATION)
        @buffer_manager = buffer_manager
        @runtime_context = runtime_context
      end

      def execute(args = {})
        path = param(args, :path, type: :stripped_string)
        # rubik:// sevk tek yerde: UriResolver (bilinmeyen şema/gramer reddi
        # nil döndürür ve buffer düzlemine düşer — bugünkü düşüş sözleşmesi).
        virt = UriResolver.resolve(path, ctx: @runtime_context, buffer_manager: @buffer_manager)
        return virt unless virt.nil?

        if path.start_with?("file://")
          clean = path.sub(%r{\Afile://}, "")
          path = clean.sub(%r{\A/([A-Za-z]:)}, '\1')
        end

        content = if param(args, :reload, type: :flag)
                    @buffer_manager.read(path, reload: true)
                  elsif param(args, :from_disk, type: :flag)
                    @buffer_manager.read(path, from_disk: true)
                  else
                    @buffer_manager.read(path)
                  end

        return ToolOutput.error(BaseTool.file_not_found_message(@buffer_manager, path)) unless content

        offset = param(args, :offset, type: :integer)
        limit = param(args, :limit, type: :integer)
        return "[empty file (0 lines)]" if content.empty?

        start_idx = [offset, 1].max - 1
        end_idx = limit.positive? ? start_idx + limit : nil
        slice = []
        total = 0
        content.each_line do |line|
          slice << line if total >= start_idx && (end_idx.nil? || total < end_idx)
          total += 1
        end
        return ToolOutput.error("No content at offset #{offset} (file has #{total} lines).") if slice.empty?

        numbered = slice.each_with_index.map { |line, idx| "#{start_idx + idx + 1}: #{line}" }.join
        offset > 1 || limit.positive? ? "[lines #{start_idx + 1}-#{start_idx + slice.length} of #{total} total]\n#{numbered}" : numbered
      rescue Rubik::Buffer::FileTooLargeError => e
        ToolOutput.error("Error: #{e.message}")
      rescue Errno::EACCES => e
        ToolOutput.error(DiagnosticReporter.render_permission_denied(path, operation: "read", reason: e.message))
      rescue SystemCallError, ArgumentError => e
        ToolOutput.error(DiagnosticReporter.render_io_error(path, e, operation: "read"))
      rescue Rubik::Buffer::InvalidPathError => e
        ToolOutput.error(e.message.include?("null byte") ? DiagnosticReporter.render_io_error(path, e, operation: "read") : DiagnosticReporter.render_traversal_blocked(path))
      end
    end

    class WriteFileTool < BaseTool
      MAX_CONTENT_BYTES = 10 * 1024 * 1024

      DECLARATION = Declaration.new(
        name: "write_file", aliases: ["create_file", "save_file", "overwrite_file"],
        description: "Write full content to the in-memory buffer (does not write to disk until apply_buffer is called). " \
                     "For surgical edits to existing files, use replace_file_content instead. " \
                     "Use apply_buffer to persist the buffer to disk before running tests or tests will not see your changes.",
        risk: :write, archetypes: [:coder], write_grant: true, maestro_blocked: true, buffer_bound: true,
        buffer_sync_writer: true,
        params_schema: {
          type: "object",
          properties: {
            path: { type: "string", description: "File path relative to the project root (e.g. 'lib/app.rb', 'Gemfile'), or an authorized absolute path" },
            content: { type: "string", description: "Full file content to write (overwrites entire file)" }
          },
          required: ["path", "content"]
        }
      )
      def initialize(buffer_manager)
        super(DECLARATION)
        @buffer_manager = buffer_manager
      end

      def execute(args = {})
        path = param(args, :path, type: :stripped_string)
        content = param(args, :content)

        return ToolOutput.error("Error: `path` parameter is required.") if path.empty?
        return ToolOutput.error(BaseTool.uri_write_error(path)) if Rubik::Uris::VIRTUAL_PATH.match?(path)
        return ToolOutput.error("Error: `content` parameter is required.") if content.nil?
        return ToolOutput.error("Error: `content` parameter must be a string, got #{content.class}.") unless content.is_a?(String)
        return ToolOutput.error("Error: `content` exceeds the #{MAX_CONTENT_BYTES}-byte limit.") if content.bytesize > MAX_CONTENT_BYTES
        return ToolOutput.error(BaseTool.invalid_path_error(path)) unless Rubik::Buffer::PathValidator.valid?(path)

        # Containment is delegated to Buffer::Manager#sanitize_path — the single
        # write contract (additional roots, --rw grants, symlinks; issue #721).

        # NB: reset_baseline defaults to false on purpose. The buffer only
        # replaces the tracked baseline for files that have no baseline yet
        # (new files). Passing reset_baseline: true here would overwrite the
        # original baseline of an ALREADY-loaded file, defeating undo and
        # conflict restoration — the buffer could never restore the file's
        # true original state after a full overwrite.
        @buffer_manager.write(path, content)
        "Successfully wrote to in-memory buffer: #{path}"
      rescue Rubik::Buffer::FileTooLargeError => e
        ToolOutput.error("Error: #{e.message}")
      rescue Errno::EACCES => e
        ToolOutput.error(DiagnosticReporter.render_permission_denied(path, operation: "write", reason: e.message))
      rescue SystemCallError => e
        ToolOutput.error(DiagnosticReporter.render_io_error(path, e, operation: "write"))
      rescue Rubik::Buffer::InvalidPathError
        ToolOutput.error(DiagnosticReporter.render_traversal_blocked(path))
      end
    end

    class ListFilesTool < BaseTool
      # Declared coeffects: hidden from schemas (PENDING) until satisfied (AGENTS.md §2).
      REQUIRES = [Rubik::Coeffects::CONTEXT_INDEX].freeze

      DECLARATION = Declaration.new(
        name: "list_files", aliases: ["list_directory", "list_dir", "ls"],
        description: "List project files matching an optional path prefix or extension filter. " \
                     "Returns at most 50 files; narrow the query with 'path' and 'extension' for larger trees.",
        risk: :read, archetypes: [:research, :coder],
        params_schema: {
          type: "object",
          properties: {
            path: { type: "string",
                    description: "Subdirectory or path prefix relative to the project root (e.g. 'lib', 'src'). " \
                                 "Absolute paths are converted automatically. (optional)" },
            extension: { type: "string", description: "File extension filter, e.g. .rb, .go, .zig (optional)" }
          }
        }
      )
      # Honest not-ready answer for the empty-index window: names the cause,
      # the escape hatch, and that ignore-excluded dirs never enter the index.
      INDEX_NOT_READY_MESSAGE = "#{IndexMessages::INDEX_NOT_READY_PREFIX}" \
                                "browse with run_command (e.g. `ls`) / read files by absolute path. " \
                                "Note: directories excluded by ignore rules (.gitignore / default excludes) never enter the index.".freeze
      def initialize(context_index = nil, root_dir: Dir.pwd, runtime_context: nil, context: nil)
        super(DECLARATION)
        @context_index = context_index
        @runtime_context = runtime_context || context
        @root_dir = File.expand_path(root_dir)
      end

      def context_index
        service(:context_index, @context_index)
      end

      def execute(args = {})
        path_filter = param(args, :path)
        ext_filter = param(args, :extension)
        idx = context_index
        return ToolOutput.error(IndexMessages::INDEX_UNAVAILABLE_MESSAGE) unless idx

        filter, error = BaseTool.normalize_path_filter(path_filter, @root_dir, additional_roots: BaseTool.additional_traversal_roots(idx))
        return ToolOutput.error(BaseTool.traversal_blocked_message(path_filter, @root_dir, idx)) if error

        # Tools never scan: an empty index answers honestly instead of
        # triggering a synchronous full_scan inside the tool call.
        return ToolOutput.error(INDEX_NOT_READY_MESSAGE) if idx.files.empty?

        files = idx.files
        # A no-match/ignored verdict from a PARTIAL index is the dangerous
        # case — the file may exist but the aborted walk never saw it — so
        # every answer below carries the disclosure.
        partial_note = IndexMessages.note_for(idx)
        # Path-filtered list drives the B9 explanation: an extension miss in
        # an INDEXED directory must read "no such files here", not "ignored".
        path_filtered = filter.empty? ? files.keys : files.keys.select { |f| f == filter || f.start_with?("#{filter}/") }
        file_list = ext_filter && !ext_filter.empty? ? path_filtered.select { |f| f.end_with?(ext_filter) } : path_filtered

        return with_note(ignored_directory_message(filter, ext_filter), partial_note) if path_filtered.empty? && existing_but_unindexed?(@root_dir, filter)

        return with_note(BaseTool.no_match_message(filter), partial_note) if file_list.empty?

        listing = "Found #{file_list.size} file(s):\n#{file_list.first(50).map { |f| " - #{f}" }.join("\n")}"
        partial_note ? "#{listing}#{partial_note}" : listing
      rescue Errno::EACCES => e
        ToolOutput.error(DiagnosticReporter.render_permission_denied(path_filter || @root_dir, operation: "read", reason: e.message))
      rescue SystemCallError, ArgumentError => e
        ToolOutput.error(DiagnosticReporter.render_io_error(path_filter || @root_dir, e, operation: "read"))
      end

      private

      def with_note(message, note)
        note ? "#{message}#{note}" : message
      end

      # Session review B9: `list_files(path: 'lib')` answered "No matching
      # files" for a directory that exists — the context index prunes ignore
      # rules (.gitignore, DEFAULT_IGNORES) silently. Say so and hand the
      # escape hatch instead of letting the model doubt the directory.
      def existing_but_unindexed?(root_dir, filter)
        return false if filter.to_s.empty?

        File.directory?(File.join(root_dir, filter.to_s))
      end

      def ignored_directory_message(filter, ext_filter)
        ext_note = ext_filter && !ext_filter.to_s.empty? ? " matching '#{ext_filter}'" : ""
        "No indexed files#{ext_note} under '#{filter}', but the directory EXISTS on disk — its contents are " \
          "excluded by ignore rules (.gitignore / default excludes) and never entered the context index. " \
          "Browse it with run_command (e.g. `ls -la #{filter}`) or read files directly by absolute path."
      end
    end

    # Surgical, targeted chunk replacement tool for frontier coding models (Plan 56).
    class ReplaceFileContentTool < BaseTool
      DECLARATION = Declaration.new(
        name: "replace_file_content", aliases: ["edit_file", "edit_chunk", "str_replace", "patch_file"],
        description: "Replace an exact chunk of code within an existing file. Requires exact verbatim matching of target_content " \
                     "(including whitespace and indentation). Optional start_line and end_line narrow the search range.",
        risk: :write, archetypes: [:coder], write_grant: true, maestro_blocked: true, buffer_bound: true,
        buffer_sync_writer: true,
        params_schema: {
          type: "object",
          properties: {
            path: { type: "string", description: "Path to the file to edit" },
            target_content: { type: "string", description: "The exact contiguous block of code/text to replace (must match verbatim)" },
            replacement_content: { type: "string", description: "The new replacement text to insert in place of target_content" },
            start_line: { type: "integer", description: "1-based starting line number to restrict search scope (optional)" },
            end_line: { type: "integer", description: "1-based ending line number to restrict search scope (optional)" },
            allow_multiple: { type: "boolean",
                              description: "If true, replaces all occurrences. " \
                                           "If false, fails safely when multiple matches exist (optional, default: false)" }
          },
          required: ["path", "target_content", "replacement_content"]
        }
      )
      def initialize(buffer_manager)
        super(DECLARATION)
        @buffer_manager = buffer_manager
      end

      def execute(args = {})
        path = param(args, :path, type: :stripped_string)
        target = param(args, :target_content, :old_content, :old_str, :target)
        replacement = param(args, :replacement_content, :new_content, :new_str, :replacement)
        start_line = param(args, :start_line, type: :integer)
        end_line = param(args, :end_line, type: :integer)
        start_line = nil unless start_line.positive?
        end_line = nil unless end_line.positive?
        allow_multiple = param(args, :allow_multiple, type: :flag)

        return ToolOutput.error("Error: `path` parameter is required.") if path.empty?
        return ToolOutput.error(BaseTool.uri_write_error(path)) if Rubik::Uris::VIRTUAL_PATH.match?(path)
        return ToolOutput.error(BaseTool.invalid_path_error(path)) unless Rubik::Buffer::PathValidator.valid?(path)
        # Containment is delegated to Buffer::Manager (single write contract).
        return ToolOutput.error("Error: `target_content` parameter is required.") if target.nil?
        return ToolOutput.error("Error: `target_content` cannot be empty.") if target.to_s.empty?
        return ToolOutput.error("Error: `replacement_content` parameter is required.") if replacement.nil?
        if replacement.to_s.bytesize > WriteFileTool::MAX_CONTENT_BYTES
          return ToolOutput.error("Error: `replacement_content` exceeds the #{WriteFileTool::MAX_CONTENT_BYTES}-byte limit.")
        end

        content = @buffer_manager.read(path)
        return ToolOutput.error(BaseTool.file_not_found_message(@buffer_manager, path)) unless content

        raw_file = content.to_s
        norm_file, raw_index = Rubik::Tools::LineEndingPreserver.normalize(raw_file)
        first_ending = raw_file[/\r\n|\n/]
        eol = first_ending == "\r\n" ? "\r\n" : "\n"
        norm_target = target.to_s.gsub("\r\n", "\n")
        norm_replacement = replacement.to_s.gsub("\r\n", "\n")
        # Only the replaced text adopts the file's line ending; every other
        # byte (including mixed CRLF/LF lines) is carried over verbatim.
        insert_text = norm_replacement.gsub("\n") { eol }

        if start_line || end_line
          perform_scoped_replace(path, raw_file, norm_file, raw_index, norm_target, insert_text, start_line, end_line, allow_multiple)
        else
          perform_full_replace(path, raw_file, norm_file, raw_index, norm_target, insert_text, norm_replacement, allow_multiple)
        end
      rescue Rubik::Buffer::FileTooLargeError => e
        ToolOutput.error("Error: #{e.message}")
      rescue Errno::EACCES => e
        ToolOutput.error(DiagnosticReporter.render_permission_denied(path, operation: "write", reason: e.message))
      rescue SystemCallError, ArgumentError => e
        ToolOutput.error(DiagnosticReporter.render_io_error(path, e, operation: "write"))
      rescue Rubik::Buffer::InvalidPathError
        ToolOutput.error(DiagnosticReporter.render_traversal_blocked(path))
      end

      private

      def perform_scoped_replace(path, raw_file, norm_file, raw_index, norm_target, insert_text, start_line, end_line, allow_multiple)
        s_line = start_line || 1
        e_line = end_line || norm_file.lines.size
        s_line, e_line = e_line, s_line if s_line > e_line

        lines = norm_file.lines
        slice_start_idx = s_line - 1
        slice_len = [e_line - s_line + 1, 0].max
        slice_text = lines[slice_start_idx, slice_len]&.join || ""
        range_start = lines[0...slice_start_idx]&.sum(&:length) || 0
        range_end = range_start + slice_text.length
        match_count = slice_text.scan(norm_target).size

        if match_count.zero?
          closest = FuzzyMatcher.find_closest_subsequence(norm_target, slice_text)
          adjusted_range = closest ? ((s_line + closest[:range].begin - 1)..(s_line + closest[:range].end - 1)) : nil
          return ToolOutput.error(DiagnosticReporter.render_target_not_found(
                                    path, norm_target, closest_snippet: closest&.fetch(:snippet, nil),
                                                       closest_range: adjusted_range, similarity: closest&.fetch(:similarity, nil),
                                                       start_line: s_line, end_line: e_line
                                  ))
        end

        if match_count > 1 && !allow_multiple
          occurrences = find_line_occurrences(slice_text, norm_target, line_offset: s_line)
          return ToolOutput.error(DiagnosticReporter.render_target_not_unique(path, norm_target, match_count, occurrences))
        end

        final_content = Rubik::Tools::LineEndingPreserver.replace_in_range(raw_file, norm_file, raw_index, range_start, range_end, norm_target, insert_text, allow_multiple)
        return ToolOutput.error("Error: resulting content exceeds the #{WriteFileTool::MAX_CONTENT_BYTES}-byte limit.") if final_content.bytesize > WriteFileTool::MAX_CONTENT_BYTES

        @buffer_manager.write(path, final_content)
        "Successfully replaced content in in-memory buffer: #{path} (scoped to lines #{s_line}..#{e_line})"
      end

      def perform_full_replace(path, raw_file, norm_file, raw_index, norm_target, insert_text, norm_replacement, allow_multiple)
        match_count = norm_file.scan(norm_target).size

        if match_count.zero?
          closest = FuzzyMatcher.find_closest_subsequence(norm_target, norm_file)
          return ToolOutput.error(DiagnosticReporter.render_target_not_found(
                                    path, norm_target, closest_snippet: closest&.fetch(:snippet, nil),
                                                       closest_range: closest&.fetch(:range, nil), similarity: closest&.fetch(:similarity, nil)
                                  ))
        end

        if match_count > 1 && !allow_multiple
          occurrences = find_line_occurrences(norm_file, norm_target, line_offset: 1)
          return ToolOutput.error(DiagnosticReporter.render_target_not_unique(path, norm_target, match_count, occurrences))
        end

        final_content = Rubik::Tools::LineEndingPreserver.replace_in_range(raw_file, norm_file, raw_index, 0, norm_file.length, norm_target, insert_text, allow_multiple)
        return ToolOutput.error("Error: resulting content exceeds the #{WriteFileTool::MAX_CONTENT_BYTES}-byte limit.") if final_content.bytesize > WriteFileTool::MAX_CONTENT_BYTES

        first_occ_idx = norm_file.index(norm_target)
        first_occ_line = first_occ_idx ? (norm_file[0...first_occ_idx].count("\n") + 1) : 1
        rep_lines_size = norm_replacement.lines.size
        end_mod_line = [first_occ_line + rep_lines_size - 1, first_occ_line].max

        @buffer_manager.write(path, final_content)
        "Successfully replaced content in in-memory buffer: #{path} (modified lines #{first_occ_line}..#{end_mod_line})"
      end

      def find_line_occurrences(text, target, line_offset: 1)
        occurrences = []
        current_pos = 0
        while (idx = text.index(target, current_pos))
          occurrences << (text[0...idx].count("\n") + line_offset)
          current_pos = idx + target.length
        end
        occurrences.uniq
      end
    end
  end
end
