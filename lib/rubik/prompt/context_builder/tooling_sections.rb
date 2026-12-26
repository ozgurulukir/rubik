# frozen_string_literal: true

require_relative "../../platform"
require_relative "../doctrine"
# Core vocabulary leaf: WorkspaceMode::DEFAULT is shared between the prompt
# surface (`default_workspace`) and the orchestrator spawn path so they
# cannot drift apart.
require_relative "../../workspace_mode"

module Rubik
  module Prompt
    class ContextBuilder
      module ToolingSections
        # Root prompts show every built-in plus only the newest eight active
        # session-defined profiles. Registry ownership and direct lookup are
        # unaffected by this display-only bound.
        MAX_CUSTOM_SUBAGENTS_IN_PROMPT = 8

        # Aggregate ceiling for the whole <skills> index block so a large set of
        # skills or verbose descriptions cannot crowd out the rest of the system
        # prompt (issue #1135).
        MAX_SKILLS_SECTION_CHARS = 12_000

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
            workspace = Rubik::WorkspaceMode::DEFAULT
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

        def self.extract_active_tool_names(tool_schemas, mode: :default)
          return [] if mode&.to_sym == :plan
          return nil if tool_schemas.nil? || tool_schemas.empty?

          tool_schemas.filter_map { |t| (t[:name] || t["name"])&.to_s }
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
      end
    end
  end
end
