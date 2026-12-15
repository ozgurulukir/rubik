# frozen_string_literal: true

require_relative "../../llm/tool_call_id"
require_relative "../../orchestrator/subagent/admission_policy"

module Rubik
  module REPL
    module Commands
      # Read-only renderers for !subagents (list/status/types),
      # extracted from subagents.rb (issue #991) so the handler file
      # stays under its line cap. Presentation only — no supervisor
      # mutation happens here.
      module SubagentsRender
        def self.render_list(ctx, sup)
          instances = sup.list
          if instances.empty?
            ctx.out.puts "No subagents currently running or tracked."
            return
          end

          ctx.out.puts "=== Subagent Process Hierarchy (#{instances.size} tracked, #{sup.active_count} active) ==="
          instances.each do |inst|
            # A :spawning spec is mid-launch, not ended — ask spec vocabulary directly.
            dur = if inst.running?
                    "up #{inst.uptime.round(1)}s"
                  elsif inst.respond_to?(:spawning?) && (inst.queued? || inst.spawning?)
                    "queued/launching (waiting on: #{inst.depends_on.join(', ')})"
                  else
                    "ended (#{inst.uptime.round(1)}s)"
                  end
            ctx.out.puts "  • [#{inst.id}] #{inst.state.to_s.upcase} (role: #{inst.role}, type: #{inst.type_name}, #{dur})"
          end
        end

        def self.render_status(ctx, sup, id)
          # Issue #985: Unicode-trim blank check (id payload untouched).
          if Rubik::LLM::ToolCallId.trim_unicode_whitespace(id.to_s).to_s.empty?
            ctx.out.puts "Usage: !subagents status <subagent_id>"
            return
          end

          inst = sup.get(id)
          unless inst
            ctx.out.puts "Subagent '#{id}' not found."
            return
          end

          ctx.out.puts "Subagent: #{inst.id} (Parent: #{inst.parent_id})"
          ctx.out.puts "  Role:        #{inst.role}"
          ctx.out.puts "  Type:        #{inst.type_name}"
          ctx.out.puts "  State:       #{inst.state.to_s.upcase}"
          ctx.out.puts "  Steps:       #{inst.current_step}/#{inst.max_steps}"
          ctx.out.puts "  Uptime:      #{inst.uptime.round(2)}s"
          ctx.out.puts "  Workspace:   #{inst.workspace}"
          ctx.out.puts "  Transcript:  #{inst.transcript_uri}"
          # Canonical read reference (issue #123): the path above is diagnostic.
          ctx.out.puts "  Read Ref:    #{inst.transcript_ref}" if inst.respond_to?(:transcript_ref)
          ctx.out.puts "  Last Error:  #{inst.last_error}" if inst.last_error
          ctx.out.puts "  Result:      #{inst.result.to_s.slice(0, 150)}..." if inst.result
        end

        def self.render_types(ctx, sup)
          types = sup.type_registry.list
          ctx.out.puts "=== Available Subagent Archetypes (#{types.size}) ==="
          types.each do |t|
            label = Rubik::Orchestrator::Subagent::AdmissionPolicy.capability_label(t)
            # Same capability vocabulary the prompt's tools= attribute uses.
            flag_str = t.enable_subagent_tools ? "#{label}, nesting" : label
            ctx.out.puts "  • #{t.name.ljust(12)} [#{flag_str}]: #{t.description}"
          end
        end
      end
    end
  end
end
