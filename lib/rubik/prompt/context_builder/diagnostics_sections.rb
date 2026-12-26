# frozen_string_literal: true

require_relative "../../platform"
require_relative "../../text/lsp_severity"
require_relative "../../path_validator"

module Rubik
  module Prompt
    class ContextBuilder
      module DiagnosticsSections
        # A single server message must not crowd out the rest of the system
        # prompt (issue #697).
        MAX_DIAGNOSTIC_MESSAGE_CHARS = 2000
        # Aggregate ceiling for the whole <lsp_diagnostics> block: escaping can
        # inflate a message several-fold, so a per-message cap alone is not
        # enough (issue #771).
        MAX_DIAGNOSTICS_SECTION_CHARS = 24_000

        def self.build_lsp_xml(lsp_manager = nil, max_diagnostics: 50, allowed_roots: nil)
          return "" unless lsp_manager&.enabled?

          summary = lsp_manager.status_summary
          active_servers = summary[:servers].select { |_k, v| v[:running] }.keys

          # Diagnostics from a scratch copy outside every authorized root must
          # not be presented as workspace source (issue #721). Default to the
          # LSP manager's primary root when the caller has no richer root list.
          roots = allowed_roots || default_lsp_roots(lsp_manager)
          all_diags = lsp_manager.all_diagnostics
          total_errors = 0
          parsed_diags = []

          all_diags.each do |fpath, diags|
            next unless lsp_diagnostic_path_allowed?(fpath, roots)

            Array(diags).each do |d|
              next unless d.is_a?(Hash)

              # Missing severity is an error (matching Diagnostics::Collector),
              # not a hint; malformed payloads must not abort prompt building.
              sev = d["severity"].nil? ? "error" : Rubik::Text::LSPSeverity.label(d["severity"])
              total_errors += 1 if sev == "error"
              range = d["range"].is_a?(Hash) ? d["range"] : {}
              start = range["start"].is_a?(Hash) ? range["start"] : {}
              line_no = start["line"].is_a?(Numeric) ? start["line"] : 0
              start_line = line_no + 1
              # Escape first, then cap: capping the raw text lets a message of
              # `<` characters expand past the budget several times over.
              msg = truncate_diagnostic_message(Rubik::Platform.xml_escape(d["message"]))
              parsed_diags << {
                severity: sev,
                tag: "    <diagnostic file=\"#{Rubik::Platform.xml_escape(fpath)}\" line=\"#{start_line}\" severity=\"#{sev}\">#{msg}</diagnostic>"
              }
            end
          end

          if active_servers.empty?
            # Session review B2: "clean=true" with zero connected servers read
            # as "all good" while every LSP tool was dead for the session's
            # language. Name the no-server state explicitly instead.
            <<~XML.strip
              <lsp_status enabled="true" active_servers="" state="no_servers" />
              LSP is enabled but NO language server is connected (no server
              registered for this project's languages, or all failed to start).
              lsp_diagnostics/lsp_hover will return nothing — use run_command or
              read tools instead.
            XML
          elsif parsed_diags.empty?
            <<~XML.strip
              <lsp_status enabled="true" active_servers="#{Rubik::Platform.xml_escape(active_servers.join(', '))}" clean="true" />
            XML
          else
            # Prioritize errors before warnings when capping, then stop before
            # the aggregate section budget is exhausted (issue #771).
            sorted_diags = parsed_diags.sort_by { |d| d[:severity] == "error" ? 0 : 1 }
            shown_diags = []
            budget = MAX_DIAGNOSTICS_SECTION_CHARS
            sorted_diags.first(max_diagnostics).each do |diagnostic|
              tag = diagnostic[:tag]
              break if tag.length + 1 > budget

              shown_diags << tag
              budget -= tag.length + 1
            end
            omitted_count = parsed_diags.size - shown_diags.size
            omitted_notice = omitted_count.positive? ? "\n    <!-- #{omitted_count} additional diagnostics omitted for brevity -->" : ""
            shown_attr = omitted_count.positive? ? " shown=\"#{shown_diags.size}\"" : ""

            <<~XML.strip
              <lsp_diagnostics active_servers="#{Rubik::Platform.xml_escape(active_servers.join(', '))}" total_issues="#{parsed_diags.size}" errors="#{total_errors}"#{shown_attr}>
              #{shown_diags.join("\n")}#{omitted_notice}
              </lsp_diagnostics>
            XML
          end
        end

        def self.build_ast_status_xml(ast_graph)
          return "" unless ast_graph

          count = if ast_graph.respond_to?(:symbol_count)
                    ast_graph.symbol_count
                  else
                    symbols = ast_graph.respond_to?(:symbols) ? ast_graph.symbols : nil
                    symbols.respond_to?(:size) ? symbols.size : 0
                  end
          count = 0 unless count.is_a?(Integer) && count >= 0
          status = ast_graph.respond_to?(:warmup_status) ? ast_graph.warmup_status : nil
          state_value = nil
          indexed = nil
          total = nil
          if status.is_a?(Hash)
            state_value = status.key?(:state) ? status[:state] : status["state"]
            indexed = status.key?(:indexed) ? status[:indexed] : status["indexed"]
            total = status.key?(:total) ? status[:total] : status["total"]
          end
          state = ["ready", "warming", "failed"].include?(state_value.to_s) ? state_value.to_s : "ready"
          esc = Rubik::Platform.method(:xml_escape)
          attrs = ["state=\"#{esc.call(state)}\"", "symbols=\"#{esc.call(count.to_s)}\""]
          attrs << "indexed=\"#{esc.call(indexed.to_s)}\"" if indexed.is_a?(Integer) && indexed >= 0
          attrs << "total=\"#{esc.call(total.to_s)}\"" if total.is_a?(Integer) && total >= 0
          "<ast_status #{attrs.join(' ')} />"
        rescue StandardError => e
          Rubik::Log.warn(:context, "build_ast_status_xml failed: #{e.class}: #{e.message}")
          ""
        end

        # Root list for prompt-side diagnostic filtering: primary + additional
        # workspace roots + allowed external dirs, mirroring the write contract.
        def self.prompt_allowed_roots(buffer_manager)
          return nil unless buffer_manager

          roots = []
          roots << buffer_manager.root_dir if buffer_manager.respond_to?(:root_dir)
          roots.concat(Array(buffer_manager.additional_roots)) if buffer_manager.respond_to?(:additional_roots)
          roots.concat(Array(buffer_manager.allowed_external_dirs)) if buffer_manager.respond_to?(:allowed_external_dirs)
          roots.compact.uniq
        end

        def self.default_lsp_roots(lsp_manager)
          root = lsp_manager.respond_to?(:root_dir) ? lsp_manager.root_dir : nil
          root ? [root] : nil
        end
        private_class_method :default_lsp_roots

        def self.lsp_diagnostic_path_allowed?(fpath, roots)
          norm = fpath.to_s.tr("\\", "/")
          # Relative paths are workspace-relative; only absolute paths can lie
          # outside the workspace. Without an explicit root list, absolute paths
          # are dropped rather than shown as source (fail closed, issue #721).
          return true unless norm.start_with?("/") || norm.match?(%r{\A[a-zA-Z]:/})
          return false if roots.nil? || roots.empty?

          Rubik::PathValidator.contained_under_roots?(norm, roots)
        end
        private_class_method :lsp_diagnostic_path_allowed?

        def self.truncate_diagnostic_message(message)
          text = message.to_s
          return text if text.length <= MAX_DIAGNOSTIC_MESSAGE_CHARS

          # Do not cut an XML entity in half. CGI.escapeHTML emits named
          # (&amp;), decimal (&#39;) and hex (&#x27;) forms; a dangling one
          # makes the prompt XML malformed. Strip any partial entity at the cut.
          truncated = text[0, MAX_DIAGNOSTIC_MESSAGE_CHARS].sub(/&(?:#[xX][0-9a-fA-F]*|#\d*|[a-zA-Z]*)\z/, "")
          "#{truncated}…"
        end
        private_class_method :truncate_diagnostic_message
      end
    end
  end
end
