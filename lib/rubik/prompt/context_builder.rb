# frozen_string_literal: true

require_relative "../platform"
require_relative "../sandbox/shell_resolver"
require_relative "../context/repo_context_reader"
# All doctrine prose (rules, headers, guidance) lives in Prompt::Doctrine;
# this module is the assembler: structure + service data only.
require_relative "doctrine"
require_relative "services"
require_relative "../tools/builtins/lsp"
require_relative "../buffer/path_validator"
# Sanctioned prompt→orchestrator reverse edge (see
# TestArchitecturalBoundaries::SANCTIONED_PROMPT_LEAVES): WorkspaceMode is a
# vocabulary leaf carrying no logic, and its DEFAULT constant is shared
# deliberately so the rendered `default_workspace` and the spawn path's
# resolution cannot drift apart.
require_relative "../orchestrator/subagent/workspace_mode"

module Rubik
  module Prompt
    class ContextBuilder
      # Root prompts show every built-in plus only the newest eight active
      # session-defined profiles. Registry ownership and direct lookup are
      # unaffected by this display-only bound.
      MAX_CUSTOM_SUBAGENTS_IN_PROMPT = 8

      # A single server message must not crowd out the rest of the system
      # prompt (issue #697).
      MAX_DIAGNOSTIC_MESSAGE_CHARS = 2000
      # Aggregate ceiling for the whole <lsp_diagnostics> block: escaping can
      # inflate a message several-fold, so a per-message cap alone is not
      # enough (issue #771).
      MAX_DIAGNOSTICS_SECTION_CHARS = 24_000
      # Aggregate ceiling for the whole <skills> index block so a large set of
      # skills or verbose descriptions cannot crowd out the rest of the system
      # prompt (issue #1135).
      MAX_SKILLS_SECTION_CHARS = 12_000

      def self.find_protocol_files(root_dir = Dir.pwd)
        Rubik::Context::RepoContextReader.new(root_dir: root_dir).find_protocol_files
      end

      def self.build_protocol_xml(root_dir = Dir.pwd, config: nil)
        Rubik::Context::RepoContextReader.new(root_dir: root_dir, config: config).read_protocol_xml
      end

      def self.build_workspace_xml(context_index = nil, root_dir = Dir.pwd)
        esc = Rubik::Platform.method(:xml_escape)
        proj_name = File.basename(root_dir)
        git_branch = detect_git_branch(root_dir) || "no-git"

        summary = context_index&.status_summary || { file_count: 0, languages: [] }
        file_count = summary[:file_count] || 0
        langs = (summary[:languages] || []).join(", ")
        langs_str = langs.empty? ? "none detected" : langs

        files_hash = context_index&.files || {}

        structure_xml = if file_count.positive? && file_count <= 30
                          file_tags = files_hash.map do |path, info|
                            lang_attr = info[:language] ? " lang=\"#{esc.call(info[:language])}\"" : ""
                            "    <file#{lang_attr}>#{esc.call(path)}</file>"
                          end.join("\n")
                          <<~FILES.strip
                            <workspace_files count="#{file_count}">
                            #{file_tags}
                            </workspace_files>
                          FILES
                        elsif file_count > 30
                          top_dirs = files_hash.keys.filter_map { |f| f.include?("/") ? f.split("/").first : nil }.uniq.sort
                          entry_points = files_hash.keys.select do |f|
                            ["Gemfile", "package.json", "Cargo.toml", "go.mod", "Makefile", "pyproject.toml", "Rakefile", "index.html",
                             "README.md"].include?(File.basename(f)) ||
                              f.start_with?("bin/") || f.start_with?("main.") || f.start_with?("app.") || f.start_with?("index.")
                          end

                          dirs_str = top_dirs.empty? ? "root" : top_dirs.map { |d| "#{esc.call(d)}/" }.join(", ")
                          entries_str = entry_points.empty? ? "none" : entry_points.map { |e| esc.call(e) }.join(", ")

                          <<~STRUCT.strip
                            <workspace_structure count="#{file_count}">
                              <top_level_directories>#{dirs_str}</top_level_directories>
                              <entry_points>#{entries_str}</entry_points>
                            </workspace_structure>
                          STRUCT
                        else
                          "<workspace_files count=\"0\" />"
                        end

        <<~XML.strip
          <workspace_status>
            <project_name>#{esc.call(proj_name)}</project_name>
            <working_directory>#{esc.call(root_dir)}</working_directory>
            <git_branch>#{esc.call(git_branch)}</git_branch>
            <languages>#{esc.call(langs_str)}</languages>
            #{structure_xml}
          </workspace_status>
        XML
      end

      def self.build_buffer_xml(buffer_manager = nil, snapshot_store = nil, auto_apply: "manual")
        dirty = buffer_manager&.dirty? || false
        dirty_list = if buffer_manager.nil?
                       []
                     elsif buffer_manager.dirty_files.is_a?(Hash)
                       buffer_manager.dirty_files.keys
                     else
                       Array(buffer_manager.dirty_files)
                     end
        conflicts = if buffer_manager.respond_to?(:last_conflicts)
                      Array(buffer_manager.last_conflicts)
                    else
                      []
                    end
        snap_count = if snapshot_store.respond_to?(:snapshots)
                       snapshot_store.snapshots.size
                     elsif snapshot_store.respond_to?(:history)
                       snapshot_store.history.size
                     else
                       0
                     end

        dirty_tags = dirty_list.map { |f| "    <file>#{Rubik::Platform.xml_escape(f)}</file>" }.join("\n")
        dirty_section = dirty_list.empty? ? "" : "\n#{dirty_tags}\n  "
        conflict_section = if conflicts.any?
                             tags = conflicts.map do |c|
                               "    <conflict path=\"#{Rubik::Platform.xml_escape(c)}\" reason=\"externally modified on disk\" />"
                             end.join("\n")
                             "\n  <conflicts count=\"#{conflicts.size}\">\n#{tags}\n  </conflicts>"
                           else
                             ""
                           end
        notice = if conflicts.any?
                   "\n    <notice>⚠️ Conflict: #{conflicts.size} file(s) had external disk modifications during apply. " \
                     "Use 'read_file(path: ..., reload: true)' to inspect latest disk content.</notice>"
                 elsif dirty
                   "\n    <notice>⚠️ Notice: #{dirty_list.size} unapplied buffer changes in memory. " \
                     "External shell and test tools run against disk. Use 'apply_buffer' to sync.</notice>"
                 else
                   ""
                 end

        <<~XML.strip
          <buffer_status dirty="#{dirty}" auto_apply="#{auto_apply}">
            <dirty_files count="#{dirty_list.size}">#{dirty_section}</dirty_files>
            <snapshot_count>#{snap_count}</snapshot_count>#{conflict_section}#{notice}
          </buffer_status>
        XML
      end

      def self.build_commands_xml(shell_or_commands = nil)
        commands = if shell_or_commands.is_a?(Hash)
                     shell_or_commands
                   elsif shell_or_commands.respond_to?(:commands)
                     shell_or_commands.commands
                   else
                     {}
                   end

        return "" if commands.empty?

        sections = []
        agent_xml = build_agent_commands_xml(commands)
        sections << agent_xml unless agent_xml.empty?
        custom_xml = build_custom_commands_xml(commands)
        sections << custom_xml unless custom_xml.empty?

        return "" if sections.empty?

        sections.join("\n")
      end

      # Built-in commands published to the agent (audience contract, Plan 53).
      def self.build_agent_commands_xml(commands)
        agent_names = commands.select do |_name, meta|
          meta.is_a?(Hash) && !meta[:custom] && [:agent, :both].include?(meta[:audience])
        end.keys.sort
        return "" if agent_names.empty?

        name_list = agent_names.map { |n| "!#{n}" }.join(", ")
        "<agent_commands via=\"exec_repl_command\">#{name_list}</agent_commands>"
      end

      def self.build_custom_commands_xml(commands)
        custom = commands.select { |_k, v| v.is_a?(Hash) && v[:custom] }
        return "" if custom.empty?

        esc = Rubik::Platform.method(:xml_escape)
        cmd_tags = custom.sort.map do |name, meta|
          desc = (meta.is_a?(Hash) ? meta[:description] : meta) || ""
          "  <command name=\"!#{esc.call(name.to_s)}\">#{esc.call(desc.to_s)}</command>"
        end.join("\n")
        "<custom_commands>\n#{cmd_tags}\n</custom_commands>"
      end

      # Level-1 progressive disclosure (agentskills.io): name + description
      # (+ scope) only; the `skill` tool fetches the full SKILL.md on demand.
      def self.build_skills_xml(skills_index = nil, max_chars: MAX_SKILLS_SECTION_CHARS)
        return "" if skills_index.nil? || skills_index.empty?

        esc = Rubik::Platform.method(:xml_escape)
        sorted = skills_index.sort_by { |s| s[:name].to_s }
        header = "<skills count=\"#{sorted.size}\">\n#{Doctrine.skills_preamble}\n"
        footer = "\n</skills>"
        notice_reserve = 96
        budget = max_chars - header.length - footer.length

        tags = []
        used = 0
        omitted = 0

        sorted.each_with_index do |s, idx|
          tag = "  <skill name=\"#{esc.call(s[:name])}\" scope=\"#{esc.call(s[:scope].to_s)}\">#{esc.call(s[:description])}</skill>"
          cost = tag.length + (tags.empty? ? 0 : 1)
          remaining_after = sorted.size - idx - 1
          needed = cost + (remaining_after.positive? ? notice_reserve : 0)

          if used + needed > budget
            omitted = sorted.size - idx
            break
          end

          tags << tag
          used += cost
        end

        tags << "  <truncated omitted=\"#{omitted}\">#{omitted} more skill(s) omitted (prompt budget).</truncated>" if omitted.positive?
        "#{header}#{tags.join("\n")}#{footer}"
      end

      def self.build_subagents_xml(type_registry = nil, active_tools: nil)
        return "" if type_registry.nil?

        types = prompt_visible_subagent_types(type_registry)
        return "" if types.empty?

        esc = Rubik::Platform.method(:xml_escape)
        tags = types.map do |t|
          name = esc.call(t.name.to_s)
          tools_mode = Rubik::Orchestrator::Subagent::AdmissionPolicy.capability_label(t)
          # Must equal what the spawn path resolves when `workspace` is omitted
          # (SpecNormalizer/DependencyGraph/SpawnSupervisor all read
          # WorkspaceMode::DEFAULT). A per-archetype hardcode here once told the
          # model coder was isolated while the spawn path gave it the root's
          # shared mutable buffer.
          workspace = Rubik::Orchestrator::Subagent::WorkspaceMode::DEFAULT
          desc = esc.call(t.description.to_s)
          "  <subagent name=\"#{name}\" tools=\"#{tools_mode}\" default_workspace=\"#{workspace}\">#{desc}</subagent>"
        end.join("\n")

        guidance = Doctrine.orchestration_guidance_bullets(active_tools: active_tools).map { |bullet| "    • #{bullet}" }.join("\n")

        <<~XML.strip
          <subagents count="#{types.size}">
          Available archetypes for `invoke_subagent`:
          #{tags}
            <orchestration_guidance>
          #{guidance}
            </orchestration_guidance>
          </subagents>
        XML
      end

      def self.prompt_visible_subagent_types(type_registry)
        available = if type_registry.respond_to?(:builtins) && type_registry.respond_to?(:dynamics)
                      type_registry.builtins + type_registry.dynamics
                    elsif type_registry.respond_to?(:list)
                      type_registry.list
                    elsif type_registry.is_a?(Array)
                      type_registry
                    else
                      []
                    end
        builtins, custom = available.partition { |type| !type.respond_to?(:custom_prompt) || !type.custom_prompt }
        newest_custom = custom.sort_by do |type|
          revision = type.respond_to?(:revision) ? type.revision : nil
          [revision.respond_to?(:to_i) ? revision.to_i : -1, type.name.to_s]
        end.last(MAX_CUSTOM_SUBAGENTS_IN_PROMPT)

        builtins + newest_custom
      end
      private_class_method :prompt_visible_subagent_types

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
            sev = d["severity"].nil? ? "error" : Rubik::Tools::LSPSeverity.label(d["severity"])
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

        Rubik::Buffer::PathValidator.contained_under_roots?(norm, roots)
      end
      private_class_method :lsp_diagnostic_path_allowed?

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
      private_class_method :prompt_allowed_roots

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

      # `services:` is the only input: a frozen Prompt::Services view built
      # at the composition boundary (Shell integration happens once, in
      # Services.from_shell — see orchestrator/loop.rb). Defaults live in
      # Prompt::Services; unsatisfied slots degrade to omitted sections.
      def self.build_system_context(services:, active_tools: nil, mode: :default)
        svc = services
        plan_mode = mode&.to_sym == :plan
        sections = []

        rules_xml = Doctrine.operational_rules_xml(active_tools: active_tools, mode: mode)
        sections << rules_xml unless rules_xml.empty?

        # Machine-readable shell facts (Plan 55 D-6), generated from the same
        # ShellResolver the sandbox driver spawns through.
        sections << Rubik::Sandbox::ShellResolver.environment_line(svc.config&.fetch("sandbox.shell", "auto") || "auto")

        protocol_xml = build_protocol_xml(svc.root_dir, config: svc.config)
        sections << protocol_xml unless protocol_xml.empty?

        workspace_xml = build_workspace_xml(svc.context_index, svc.root_dir)
        sections << workspace_xml unless workspace_xml.empty?

        auto_apply_mode = svc.config&.fetch("buffer.auto_apply", "manual") || "manual"
        buffer_xml = build_buffer_xml(svc.buffer_manager, svc.snapshot_store, auto_apply: auto_apply_mode)
        sections << buffer_xml unless buffer_xml.empty?

        lsp_xml = build_lsp_xml(svc.lsp_manager, allowed_roots: prompt_allowed_roots(svc.buffer_manager))
        sections << lsp_xml unless lsp_xml.empty?

        ast_xml = build_ast_status_xml(svc.respond_to?(:ast_graph) ? svc.ast_graph : nil)
        sections << ast_xml unless ast_xml.empty?

        sections << "<context_budget limit=\"#{svc.context_limit.to_i}\" unit=\"tokens\" />" if svc.context_limit&.to_i&.positive?
        sections << "<output_budget limit=\"#{svc.max_output_tokens.to_i}\" unit=\"tokens\" />" if svc.max_output_tokens&.to_i&.positive?

        unless plan_mode
          commands_xml = build_commands_xml(svc.commands)
          sections << commands_xml unless commands_xml.empty?

          if Doctrine.tool_active?("skill", active_tools)
            skills_xml = build_skills_xml(svc.skills_index)
            sections << skills_xml unless skills_xml.empty?
          end

          if Doctrine.tool_active?("invoke_subagent", active_tools)
            subagents_xml = build_subagents_xml(svc.type_registry, active_tools: active_tools)
            sections << subagents_xml unless subagents_xml.empty?
          end
        end

        sections << "<extra_context>\n#{Rubik::Platform.xml_escape(svc.extra_context.to_s.strip)}\n</extra_context>" unless svc.extra_context.to_s.strip.empty?

        <<~XML.strip
          <system_context>
          #{sections.join("\n\n")}
          </system_context>
        XML
      end

      # native_tools: true when the tool schemas are also sent via the
      # provider's native function-calling parameter. In that case the prompt
      # carries only a compact name listing (the full JSON dump would double
      # the token cost every step); the JSON-block convention is documented
      # as a fallback only.
      def self.build_system_prompt(services:, mode: :default, tool_schemas: nil, native_tools: false)
        # Plan mode is text-only: never publish the toolbelt, regardless of
        # what callers pass. Execution-side gating lives in Orchestrator::Loop.
        tool_schemas = [] if mode.to_sym == :plan
        active_tools = extract_active_tool_names(tool_schemas, mode: mode)

        xml_context = build_system_context(services: services, active_tools: active_tools, mode: mode)

        role_header = Doctrine.role_header(mode, goal_ledger: ledger_enabled?(services), active_tools: active_tools)

        tool_section = if tool_schemas.nil? || tool_schemas.empty?
                         ""
                       elsif native_tools
                         names = tool_schemas.filter_map { |t| t[:name] || t["name"] }.join(", ")
                         Doctrine.native_tools_note(names)
                       else
                         Doctrine.json_tools_note(tool_schemas)
                       end

        <<~PROMPT.strip
          #{role_header.strip}
          #{tool_section}

          #{xml_context}
        PROMPT
      end

      def self.extract_active_tool_names(tool_schemas, mode: :default)
        return [] if mode&.to_sym == :plan
        return nil if tool_schemas.nil? || tool_schemas.empty?

        tool_schemas.filter_map { |t| (t[:name] || t["name"])&.to_s }
      end

      def self.format_user_task(prompt)
        <<~XML.strip
          <user_task>
          #{Rubik::Platform.xml_escape(prompt.to_s.strip)}
          </user_task>
        XML
      end

      # Goal-ledger öğretisinin koşulu (goal-ledger planı A): config'te
      # goal.ledger.enabled açıkken goal-mode header'a eklenir. Dotted-key
      # okuması çift-diyalekt değildir — Prompt::Services.config slot'u bir
      # Rubik::Config taşır (svc.config&.fetch önsemini sandbox.shell izler);
      # düz-Hash golden config'lerinde dotted anahtar yoktur → nil → false →
      # golden drift YOK (default-ON gerçek config'te yaşar).
      def self.ledger_enabled?(services)
        config = services.respond_to?(:config) ? services.config : nil
        config&.fetch("goal.ledger.enabled", nil) == true
      end

      def self.detect_git_branch(root_dir)
        Rubik::Context::RepoContextReader.new(root_dir: root_dir).read_git_branch
      rescue StandardError => e
        Rubik::Log.warn(:context, "detect_git_branch failed: #{e.class}: #{e.message}")
        nil
      end
    end
  end
end
