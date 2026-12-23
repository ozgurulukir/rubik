# frozen_string_literal: true

require_relative "entry"
require_relative "parser"
require_relative "../buffer/path_validator"
require_relative "../log"

module Rubik
  module Diagnostics
    # Unified Diagnostic Fusion Engine (Plan 57 D-3).
    # Fuses LSP compiler diagnostics, static analysis / linter outputs, and test
    # runner error streams into a normalized, deduplicated, priority-ordered model.
    class Collector
      SEVERITY_ORDER = { error: 0, warning: 1, info: 2, hint: 3, unknown: 4 }.freeze
      LSP_SEVERITY_MAP = { 1 => :error, 2 => :warning, 3 => :info, 4 => :hint }.freeze

      # Issue #601: the collector must not grow without bound. CLI/parsed
      # entries are evicted oldest-first past this cap; LSP entries are keyed
      # by file, so a re-harvest REPLACES that file's slice instead of
      # appending stale duplicates forever.
      MAX_ENTRIES = 2000

      # A successful test run produces no diagnostics; its summary line is
      # not an error just because no parser pattern matched it (issue #698).
      SUCCESSFUL_RUN_PATTERN = /(?:Finished in \d|\b\d+ runs?, \d+ assertions?\b|\b\d+ examples?, \d+ failures?\b)/

      attr_reader :root_dir, :lsp_manager

      def initialize(lsp_manager: nil, root_dir: Dir.pwd, additional_roots: [], allowed_external_dirs: [])
        @lsp_manager = lsp_manager
        @root_dir = if root_dir.to_s.match?(%r{\A[a-zA-Z]:[\\/]})
                      root_dir.to_s.tr("\\", "/")
                    else
                      File.expand_path(root_dir)
                    end
        # Diagnostic ingestion honours the SAME containment contract as write
        # authorization (issue #721): paths outside the primary root and every
        # authorized root are discarded instead of being presented as source
        # files in the prompt.
        @allowed_roots = ([@root_dir] + Array(additional_roots) + Array(allowed_external_dirs))
                         .compact.map { |r| Rubik::Platform.expand_path(r.to_s, @root_dir) }.uniq
        @entries = []
        @mutex = Mutex.new
      end

      # Clears all collected diagnostics
      def clear!
        @mutex.synchronize { @entries.clear }
      end

      # Adds a normalized Entry object
      def add_entry(entry)
        return unless entry.is_a?(Entry)

        @mutex.synchronize do
          @entries << entry
          evict_oldest_beyond_cap
        end
      end

      # Parses CLI compiler/linter output and adds entries
      def add_parsed(output, lang: :unknown, source: :compiler) # rubocop:disable Lint/UnusedMethodArgument -- cagiran arayüzüyle uyum için source kwarg'i korunuyor
        parsed = Parser.parse(output, lang)
        @mutex.synchronize do
          parsed.each do |e|
            # Only a successful test-run summary is ignored. The parser's
            # no-match fallback also carries real compiler errors in formats
            # it does not recognize yet — dropping those would hide them
            # (issue #698 must not regress the diagnostic fusion E2E).
            next if e.category == :unknown && e.message == output.to_s.strip &&
                    SUCCESSFUL_RUN_PATTERN.match?(output.to_s)

            rel_file, source_root = resolve_entry_path(e.file)
            next if rel_file.nil? # outside every authorized root — not this workspace's source

            @entries << Entry.new(
              file: rel_file,
              line: e.line,
              col: e.col,
              severity: e.severity || :error,
              code: e.code,
              message: e.message,
              category: e.category,
              raw_text: e.raw_text,
              source_root: source_root
            )
          end
          evict_oldest_beyond_cap
        end
      end

      # Ingests raw LSP diagnostics from a file path. Keyed by file: the
      # previous slice for that file is replaced per harvest (issue #601),
      # so repeated collect_lsp! calls stay bounded instead of accreting
      # stale entries.
      # Returns the Entry objects added for this file (an explicit, testable
      # result instead of whatever Hash#reject! happened to return).
      def add_lsp_diagnostics(file_path, lsp_diags)
        # An empty harvest is meaningful: it clears the file's old errors.
        # Replacing the slice (even with nothing) must not be skipped (issue #698).
        rel_file, source_root = resolve_entry_path(file_path)
        return [] if rel_file.nil? # outside every authorized root — discard harvest

        @mutex.synchronize do
          @entries.reject! { |e| e.file == rel_file && e.source_root == source_root }
          added = []
          Array(lsp_diags).each do |d|
            next unless d.is_a?(Hash)

            range = lsp_hash(d, "range")
            start_pos = lsp_hash(range, "start")
            severity = lsp_field(d, "severity")
            line = lsp_int(lsp_field(start_pos, "line")) + 1
            col = lsp_int(lsp_field(start_pos, "character")) + 1
            sev = LSP_SEVERITY_MAP[severity] || :error
            cat = severity == 1 ? :type : :lint

            added << Entry.new(
              file: rel_file,
              line: line,
              col: col,
              severity: sev,
              code: lsp_field(d, "code"),
              message: lsp_field(d, "message").to_s.strip,
              category: cat,
              raw_text: d.to_s,
              source_root: source_root
            )
          end
          @entries.concat(added)
          evict_oldest_beyond_cap
          added
        end
      end

      # Harvests live diagnostics from the LSP manager across all active servers
      def collect_lsp!(manager = @lsp_manager)
        return [] unless manager.respond_to?(:all_diagnostics)

        all_diags = manager.all_diagnostics
        all_diags.each do |file_path, diags|
          add_lsp_diagnostics(file_path, diags)
        rescue StandardError => e
          Rubik::Log.warn(:diagnostics, "LSP diagnostic harvest failed for #{file_path}: #{e.class}: #{e.message}")
        end
        entries
      end

      # Returns deduplicated, priority-sorted list of entries
      def entries(max_limit: 50)
        all = all_entries
        max_limit ? all.first(max_limit) : all
      end

      # Counts must describe ALL collected diagnostics, not just the first
      # `entries` page (issue #698).
      def errors
        all_entries.select { |e| e.severity == :error }
      end

      def warnings
        all_entries.select { |e| e.severity == :warning }
      end

      def empty?
        all_entries.empty?
      end

      def count
        all_entries.size
      end

      def error_count
        errors.size
      end

      def warning_count
        warnings.size
      end

      # Formats diagnostics as an XML block for LLM prompt context
      def format_for_context(max_limit: 30)
        current = entries(max_limit: max_limit)
        return "" if current.empty?

        lines = ["<diagnostics>"]
        current.each do |e|
          loc = e.file ? " file=\"#{escape_xml(e.file)}\"" : ""
          loc += " line=\"#{e.line}\"" if e.line
          loc += " col=\"#{e.col}\"" if e.col
          lines << "  <issue severity=\"#{e.severity}\" category=\"#{e.category}\"#{loc}>#{escape_xml(e.message)}</issue>"
        end
        lines << "</diagnostics>"
        lines.join("\n")
      end

      # Formats diagnostics for terminal/REPL display
      def format_for_terminal
        current = entries
        return "No active compiler or linter diagnostics." if current.empty?

        lines = ["Diagnostic Fusion Summary (#{error_count} error(s), #{warning_count} warning(s)):"]
        current.each do |e|
          icon = e.severity == :error ? "❌ [ERROR]" : "⚠️ [WARN]"
          loc = e.file ? " #{e.file}:#{e.line || 1}" : ""
          loc += ":#{e.col}" if e.col
          lines << "  #{icon}#{loc} - #{e.message} (#{e.category})"
        end
        lines.join("\n")
      end

      private

      def lsp_field(hash, key)
        return nil unless hash.is_a?(Hash)

        hash.key?(key) ? hash[key] : hash[key.to_sym]
      end

      def lsp_hash(hash, key)
        value = lsp_field(hash, key)
        value.is_a?(Hash) ? value : {}
      end

      # LSP positions arrive from an external process: coerce every numeric
      # field instead of letting a String/Symbol abort the whole harvest.
      def lsp_int(value)
        Integer(value, exception: false) || 0
      end

      def relative_path?(norm_path)
        !norm_path.start_with?("/") && !norm_path.match?(%r{\A[a-zA-Z]:/})
      end

      def all_entries
        @mutex.synchronize do
          deduped = {}
          @entries.each do |e|
            key = [e.source_root, e.file, e.line, e.col, e.message]
            existing = deduped[key]
            deduped[key] = e if existing.nil? || SEVERITY_ORDER.fetch(e.severity, 4) < SEVERITY_ORDER.fetch(existing.severity, 4)
          end

          deduped.values.sort_by do |e|
            [
              SEVERITY_ORDER.fetch(e.severity, 4),
              e.file.to_s,
              e.line.to_i,
              e.col.to_i
            ]
          end
        end
      end

      # Issue #601: keeps @entries bounded — drops the oldest entries once the
      # cap is exceeded. Called with @mutex held.
      def evict_oldest_beyond_cap
        return if @entries.size <= MAX_ENTRIES

        @entries.shift(@entries.size - MAX_ENTRIES)
      end

      def escape_xml(str)
        str.to_s
           .gsub("&", "&amp;")
           .gsub("<", "&lt;")
           .gsub(">", "&gt;")
           .gsub('"', "&quot;")
      end

      def normalize_rel_path(path)
        resolve_entry_path(path)&.first
      end

      def resolve_entry_path(path)
        return nil if path.nil? || path.to_s.empty?

        norm_path = path.to_s.tr("\\", "/")
        # Relative paths are workspace-relative by construction; a ".." segment
        # would let a malformed payload name a host file outside the root.
        return nil if relative_path?(norm_path) && norm_path.split("/").include?("..")
        return [norm_path, nil] if relative_path?(norm_path)

        matched_root = Rubik::Buffer::PathValidator.containing_root(norm_path, @allowed_roots)
        return nil unless matched_root

        norm_root = matched_root.to_s.tr("\\", "/")
        pattern = %r{^#{Regexp.escape(norm_root)}/}
        pattern = Regexp.new(pattern.source, Regexp::IGNORECASE) if Rubik::Platform.windows? || norm_root.match?(%r{\A[a-zA-Z]:/})
        rel_path = norm_path.sub(pattern, "")
        source_root = norm_root == @root_dir.to_s.tr("\\", "/") ? nil : matched_root
        [rel_path, source_root]
      end
    end
  end
end
