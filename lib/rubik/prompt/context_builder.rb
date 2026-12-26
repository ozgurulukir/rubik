# frozen_string_literal: true

require_relative "../platform"
require_relative "../shell_resolver"
# All doctrine prose (rules, headers, guidance) lives in Prompt::Doctrine;
# this module is the assembler: structure + service data only.
require_relative "doctrine"
require_relative "services"
require_relative "context_builder/workspace_sections"
require_relative "context_builder/tooling_sections"
require_relative "context_builder/diagnostics_sections"

module Rubik
  module Prompt
    class ContextBuilder
      MAX_CUSTOM_SUBAGENTS_IN_PROMPT = ToolingSections::MAX_CUSTOM_SUBAGENTS_IN_PROMPT
      MAX_DIAGNOSTIC_MESSAGE_CHARS = DiagnosticsSections::MAX_DIAGNOSTIC_MESSAGE_CHARS
      MAX_DIAGNOSTICS_SECTION_CHARS = DiagnosticsSections::MAX_DIAGNOSTICS_SECTION_CHARS
      MAX_SKILLS_SECTION_CHARS = ToolingSections::MAX_SKILLS_SECTION_CHARS

      def self.find_protocol_files(root_dir = Dir.pwd)
        WorkspaceSections.find_protocol_files(root_dir)
      end

      def self.build_protocol_xml(root_dir = Dir.pwd, config: nil)
        WorkspaceSections.build_protocol_xml(root_dir, config: config)
      end

      def self.build_workspace_xml(context_index = nil, root_dir = Dir.pwd)
        WorkspaceSections.build_workspace_xml(context_index, root_dir)
      end

      def self.build_buffer_xml(buffer_manager = nil, snapshot_store = nil, auto_apply: "manual")
        WorkspaceSections.build_buffer_xml(buffer_manager, snapshot_store, auto_apply: auto_apply)
      end

      def self.build_commands_xml(shell_or_commands = nil)
        ToolingSections.build_commands_xml(shell_or_commands)
      end

      def self.build_agent_commands_xml(commands)
        ToolingSections.build_agent_commands_xml(commands)
      end

      def self.build_custom_commands_xml(commands)
        ToolingSections.build_custom_commands_xml(commands)
      end

      def self.build_skills_xml(skills_index = nil, max_chars: MAX_SKILLS_SECTION_CHARS)
        ToolingSections.build_skills_xml(skills_index, max_chars: max_chars)
      end

      def self.build_subagents_xml(type_registry = nil, active_tools: nil)
        ToolingSections.build_subagents_xml(type_registry, active_tools: active_tools)
      end

      def self.build_lsp_xml(lsp_manager = nil, max_diagnostics: 50, allowed_roots: nil)
        DiagnosticsSections.build_lsp_xml(lsp_manager, max_diagnostics: max_diagnostics, allowed_roots: allowed_roots)
      end

      def self.build_ast_status_xml(ast_graph)
        DiagnosticsSections.build_ast_status_xml(ast_graph)
      end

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
        sections << Rubik::ShellResolver.environment_line(svc.config&.fetch("sandbox.shell", "auto") || "auto")

        protocol_xml = build_protocol_xml(svc.root_dir, config: svc.config)
        sections << protocol_xml unless protocol_xml.empty?

        workspace_xml = build_workspace_xml(svc.context_index, svc.root_dir)
        sections << workspace_xml unless workspace_xml.empty?

        auto_apply_mode = svc.config&.fetch("buffer.auto_apply", "manual") || "manual"
        buffer_xml = build_buffer_xml(svc.buffer_manager, svc.snapshot_store, auto_apply: auto_apply_mode)
        sections << buffer_xml unless buffer_xml.empty?

        lsp_xml = build_lsp_xml(svc.lsp_manager, allowed_roots: DiagnosticsSections.prompt_allowed_roots(svc.buffer_manager))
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
        ToolingSections.extract_active_tool_names(tool_schemas, mode: mode)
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
        WorkspaceSections.detect_git_branch(root_dir)
      end
    end
  end
end
