# frozen_string_literal: true

require_relative "../base"
require_relative "../../coeffects"
require_relative "../output"
require_relative "../../platform"
require_relative "../../llm/tool_call_id"

module Rubik
  module Tools
    # Single source of truth for LSP DiagnosticSeverity (spec 3.17:
    # 1=Error, 2=Warning, 3=Information, 4=Hint). Both the tool's human-facing
    # output and the prompt builder's <diagnostic> tags map through here so a
    # style hint can never be overstated as an error/warning (issue #546).
    module LSPSeverity
      # severity => [canonical label (prompt), display label (tool output)]
      SEVERITIES = {
        1 => ["error", "ERROR"].freeze,
        2 => ["warning", "WARN"].freeze,
        3 => ["info", "INFO"].freeze,
        4 => ["hint", "HINT"].freeze
      }.freeze
      DEFAULT = SEVERITIES[4]

      module_function

      def entry(severity)
        SEVERITIES.fetch(severity.to_s.to_i, DEFAULT)
      end

      def label(severity)
        entry(severity)[0]
      end

      def display(severity)
        entry(severity)[1]
      end
    end

    class BaseLSPTool < BaseTool
      REQUIRES = [Rubik::Coeffects::LSP_MANAGER].freeze

      attr_reader :lsp_manager, :buffer_manager, :runtime_context

      def initialize(declaration, lsp_manager = nil, buffer_mgr = nil, buffer_manager: nil, runtime_context: nil, context: nil)
        super(declaration)
        @lsp_manager = lsp_manager
        @buffer_manager = buffer_manager || buffer_mgr
        @runtime_context = runtime_context || context
      end

      def effective_lsp_manager
        service(:lsp_manager, @lsp_manager)
      end

      def effective_buffer_manager
        service(:buffer_manager, @buffer_manager)
      end

      private

      def buffer_dirty?(path)
        bm = effective_buffer_manager
        return false unless bm && !path.to_s.empty?

        if bm.respond_to?(:dirty?)
          begin
            bm.method(:dirty?).arity.zero? ? bm.dirty? : bm.dirty?(path)
          rescue ArgumentError
            bm.dirty?
          end
        else
          false
        end
      end

      def append_buffer_tip(msg, path)
        return msg unless buffer_dirty?(path)

        tip = "\n\n💡 Tip: '#{path}' has unapplied in-memory buffer modifications. " \
              "Call 'apply_buffer' to persist changes to disk for language servers requiring disk-based indexing."
        "#{msg}#{tip}"
      end
    end

    class LSPDiagnosticsTool < BaseLSPTool
      DECLARATION = Declaration.new(
        name: "lsp_diagnostics", aliases: ["get_diagnostics", "diagnostics"],
        description: "Get real-time compiler and linter diagnostics (errors, warnings) for a file or all active project files via LSP",
        risk: :read, archetypes: [:research, :coder],
        params_schema: {
          type: "object",
          properties: {
            file_path: { type: "string", description: "Optional specific file path to query diagnostics for" }
          }
        }
      )

      def initialize(lsp_manager = nil, buffer_mgr = nil, buffer_manager: nil, runtime_context: nil, context: nil)
        super(DECLARATION, lsp_manager, buffer_mgr, buffer_manager: buffer_manager, runtime_context: runtime_context, context: context)
      end

      def execute(args = {})
        mgr = effective_lsp_manager
        return ToolOutput.error("LSP manager is not connected.") unless mgr
        return ToolOutput.error("LSP is currently disabled in configuration (enable via '!lsp on').") unless mgr.enabled?

        raw_path = (args["file_path"] || args[:file_path] || "").to_s
        trimmed_path = Rubik::LLM::ToolCallId.trim_unicode_whitespace(raw_path)
        return ToolOutput.error("File path contains invalid encoding.") if trimmed_path.nil?

        path = trimmed_path
        bm = effective_buffer_manager
        mgr.sync_buffer_file_if_needed(path, bm) if bm && mgr.respond_to?(:sync_buffer_file_if_needed)

        if path.empty?
          all = mgr.all_diagnostic_snapshots
          pending = all.values.count { |snapshot| snapshot[:state] == :pending }
          # Pull-capable servers (diagnosticProvider) never push
          # publishDiagnostics; pending-heavy workspaces trigger a bounded
          # pull refresh (issue #583) instead of reporting "pending" forever.
          if pending.positive? && mgr.respond_to?(:refresh_pending_diagnostic_snapshots)
            mgr.refresh_pending_diagnostic_snapshots
            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + diagnostic_refresh_timeout
            loop do
              all = mgr.all_diagnostic_snapshots
              pending = all.values.count { |snapshot| snapshot[:state] == :pending }
              break if pending.zero? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

              sleep 0.05
            end
          end
          total_issues = all.values.sum { |snapshot| snapshot[:diagnostics].size }
          unversioned = all.values.count { |snapshot| snapshot[:state] == :unversioned }
          if total_issues.zero?
            if pending.positive?
              "LSP analysis pending for #{pending} workspace file(s); no clean result is available yet."
            elsif unversioned.positive?
              "No diagnostics were reported for #{unversioned} workspace file(s), but the server omitted document versions; freshness is unverified."
            elsif all.empty?
              "No active LSP diagnostics have been published for open workspace documents."
            else
              "No LSP diagnostics were reported for #{all.size} analyzed workspace file(s)."
            end
          else
            lines = ["=== Active Workspace LSP Diagnostics (#{total_issues} issue(s)) ==="]
            all.each do |fpath, snapshot|
              diags = snapshot[:diagnostics]
              next if diags.empty?

              freshness = if snapshot[:state] == :pending
                            "PENDING; previous results may be stale"
                          else
                            (snapshot[:state] == :unversioned ? "VERSION UNVERIFIED" : "current")
                          end
              lines << "\nFile: #{fpath} (#{diags.size}; #{freshness}):"
              diags.each do |d|
                sev = LSPSeverity.display(d["severity"])
                start_line = (d.dig("range", "start", "line") || 0) + 1
                lines << "  • [#{sev}] Line #{start_line}: #{d['message']}"
              end
            end
            lines.join("\n")
          end
        else
          snapshot = if mgr.respond_to?(:wait_for_diagnostics)
                       mgr.wait_for_diagnostics(path, timeout: diagnostic_refresh_timeout)
                     else
                       mgr.diagnostics_snapshot_for(path)
                     end
          diags = snapshot[:diagnostics]
          if diags.empty?
            message = case snapshot[:state]
                      when :pending then "LSP analysis is pending for '#{path}'; no clean result is available yet."
                      when :unversioned then "No LSP diagnostics were reported for '#{path}', but the server omitted document versions; freshness is unverified."
                      when :fresh then "No LSP diagnostics or errors for '#{path}'."
                      else "No LSP diagnostic result is available for '#{path}'."
                      end
            append_buffer_tip(message, path)
          else
            freshness = if snapshot[:state] == :pending
                          "pending; previous results may be stale"
                        else
                          (snapshot[:state] == :unversioned ? "version unverified" : "current")
                        end
            lines = ["=== LSP Diagnostics for #{path} (#{diags.size} issue(s); #{freshness}) ==="]
            diags.each do |d|
              sev = LSPSeverity.display(d["severity"])
              range = d["range"] || {}
              start_line = (range.dig("start", "line") || 0) + 1
              start_char = (range.dig("start", "character") || 0) + 1
              lines << "  • [#{sev}] Line #{start_line}:#{start_char} - #{d['message']}"
            end
            lines.join("\n")
          end
        end
      end

      private

      # Bounded wait after workspace-wide diagnostic pulls (issue #583);
      # reuses lsp.feedback_timeout (config/defaults.rb) so the tool never
      # hangs on a wedged server.
      def diagnostic_refresh_timeout
        timeout = effective_lsp_manager&.config&.fetch("lsp.feedback_timeout", nil)
        timeout.is_a?(Numeric) && timeout.positive? ? timeout.to_f : 0.5
      rescue StandardError
        0.5
      end
    end

    class LSPHoverTool < BaseLSPTool
      # Intentionally research-only (pinned by CODER_PARITY in test_tool_declaration_catalog.rb, issue #1111)
      # to keep the :coder toolbelt and prompt token footprint compact.
      DECLARATION = Declaration.new(
        name: "lsp_hover", aliases: ["get_hover", "hover"],
        description: "Get compiler-level type signature, docstring, and symbol details at a specific line and character position via LSP",
        risk: :read, archetypes: [:research],
        params_schema: {
          type: "object",
          properties: {
            file_path: { type: "string", description: "Path to source file" },
            line: { type: "integer", description: "1-based line number" },
            character: { type: "integer", description: "1-based character position" }
          },
          required: ["file_path", "line", "character"]
        }
      )

      def initialize(lsp_manager = nil, buffer_mgr = nil, buffer_manager: nil, runtime_context: nil, context: nil)
        super(DECLARATION, lsp_manager, buffer_mgr, buffer_manager: buffer_manager, runtime_context: runtime_context, context: context)
      end

      def execute(args = {})
        mgr = effective_lsp_manager
        return ToolOutput.error("LSP manager is not connected.") unless mgr
        return ToolOutput.error("LSP is currently disabled in configuration (enable via '!lsp on').") unless mgr.enabled?

        path = Rubik::LLM::ToolCallId.trim_unicode_whitespace((args["file_path"] || args[:file_path]).to_s).to_s
        line = (args["line"] || args[:line]).to_i
        char = (args["character"] || args[:character] || args["col"] || args[:col]).to_i

        return ToolOutput.error("File path is required.") if path.empty?
        return ToolOutput.error("Line number must be >= 1.") if line < 1

        bm = effective_buffer_manager
        mgr.sync_buffer_file_if_needed(path, bm) if bm && mgr.respond_to?(:sync_buffer_file_if_needed)

        res = mgr.hover(path, [line - 1, 0].max, [char - 1, 0].max)
        if res[:ok]
          contents = res.dig(:result, "contents")
          if contents.nil? || contents.empty?
            append_buffer_tip("No hover information available at #{path}:#{line}:#{char}", path)
          elsif contents.is_a?(Hash) && contents["value"]
            contents["value"]
          elsif contents.is_a?(Array)
            contents.map { |c| c.is_a?(Hash) ? c["value"] : c.to_s }.join("\n")
          else
            contents.to_s
          end
        else
          ToolOutput.error("LSP Hover failed: #{res[:error]}")
        end
      end
    end

    class LSPDefinitionTool < BaseLSPTool
      DECLARATION = Declaration.new(
        name: "lsp_definition", aliases: ["goto_definition", "definition"],
        description: "Jump to exact type-safe declaration and definition location of a symbol at line/character position via LSP",
        risk: :read, archetypes: [:research],
        params_schema: {
          type: "object",
          properties: {
            file_path: { type: "string", description: "Path to source file" },
            line: { type: "integer", description: "1-based line number" },
            character: { type: "integer", description: "1-based character position" }
          },
          required: ["file_path", "line", "character"]
        }
      )

      def initialize(lsp_manager = nil, buffer_mgr = nil, buffer_manager: nil, runtime_context: nil, context: nil)
        super(DECLARATION, lsp_manager, buffer_mgr, buffer_manager: buffer_manager, runtime_context: runtime_context, context: context)
      end

      def execute(args = {})
        mgr = effective_lsp_manager
        return ToolOutput.error("LSP manager is not connected.") unless mgr
        return ToolOutput.error("LSP is currently disabled in configuration (enable via '!lsp on').") unless mgr.enabled?

        path = Rubik::LLM::ToolCallId.trim_unicode_whitespace((args["file_path"] || args[:file_path]).to_s).to_s
        line = (args["line"] || args[:line]).to_i
        char = (args["character"] || args[:character] || args["col"] || args[:col]).to_i

        return ToolOutput.error("File path is required.") if path.empty?
        return ToolOutput.error("Line number must be >= 1.") if line < 1

        bm = effective_buffer_manager
        mgr.sync_buffer_file_if_needed(path, bm) if bm && mgr.respond_to?(:sync_buffer_file_if_needed)

        res = mgr.definition(path, [line - 1, 0].max, [char - 1, 0].max)
        if res[:ok]
          result = res[:result]
          if result.nil? || (result.is_a?(Array) && result.empty?)
            append_buffer_tip("No definition found for symbol at #{path}:#{line}:#{char}", path)
          else
            locs = result.is_a?(Array) ? result : [result]
            lines = ["Found #{locs.size} definition location(s):"]
            locs.each do |loc|
              uri = loc["uri"] || loc["targetUri"]
              clean_file = Rubik::Platform.from_file_uri(uri)
              range = loc["range"] || loc["targetSelectionRange"] || {}
              s_line = (range.dig("start", "line") || 0) + 1
              s_char = (range.dig("start", "character") || 0) + 1
              lines << "  • #{clean_file}:#{s_line}:#{s_char}"
            end
            lines.join("\n")
          end
        else
          ToolOutput.error("LSP Definition failed: #{res[:error]}")
        end
      end
    end

    class LSPReferencesTool < BaseLSPTool
      DECLARATION = Declaration.new(
        name: "lsp_references", aliases: ["find_references_lsp", "lsp_refs"],
        description: "Find all compiler-accurate usages, call sites, and references of a symbol across the project via LSP",
        risk: :read, archetypes: [:research],
        params_schema: {
          type: "object",
          properties: {
            file_path: { type: "string", description: "Path to source file containing the symbol" },
            line: { type: "integer", description: "1-based line number" },
            character: { type: "integer", description: "1-based character position" }
          },
          required: ["file_path", "line", "character"]
        }
      )

      def initialize(lsp_manager = nil, buffer_mgr = nil, buffer_manager: nil, runtime_context: nil, context: nil)
        super(DECLARATION, lsp_manager, buffer_mgr, buffer_manager: buffer_manager, runtime_context: runtime_context, context: context)
      end

      def execute(args = {})
        mgr = effective_lsp_manager
        return ToolOutput.error("LSP manager is not connected.") unless mgr
        return ToolOutput.error("LSP is currently disabled in configuration (enable via '!lsp on').") unless mgr.enabled?

        path = Rubik::LLM::ToolCallId.trim_unicode_whitespace((args["file_path"] || args[:file_path]).to_s).to_s
        line = (args["line"] || args[:line]).to_i
        char = (args["character"] || args[:character] || args["col"] || args[:col]).to_i

        return ToolOutput.error("File path is required.") if path.empty?
        return ToolOutput.error("Line number must be >= 1.") if line < 1

        bm = effective_buffer_manager
        mgr.sync_buffer_file_if_needed(path, bm) if bm && mgr.respond_to?(:sync_buffer_file_if_needed)

        res = mgr.references(path, [line - 1, 0].max, [char - 1, 0].max)
        if res[:ok]
          result = res[:result]
          if result.nil? || (result.is_a?(Array) && result.empty?)
            append_buffer_tip("No references found for symbol at #{path}:#{line}:#{char}", path)
          else
            locs = result.is_a?(Array) ? result : [result]
            lines = ["Found #{locs.size} reference location(s):"]
            locs.each do |loc|
              uri = loc["uri"] || loc["targetUri"]
              clean_file = Rubik::Platform.from_file_uri(uri)
              range = loc["range"] || loc["targetSelectionRange"] || {}
              s_line = (range.dig("start", "line") || 0) + 1
              s_char = (range.dig("start", "character") || 0) + 1
              lines << "  • #{clean_file}:#{s_line}:#{s_char}"
            end
            lines.join("\n")
          end
        else
          ToolOutput.error("LSP References failed: #{res[:error]}")
        end
      end
    end
  end
end
