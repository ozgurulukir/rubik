# frozen_string_literal: true

require_relative "base"
require_relative "subagents_render"
require_relative "../../orchestrator/subagent/budget"
require_relative "../../orchestrator/subagent/notices"

module Rubik
  module REPL
    module Commands
      # REPL bang command (!subagents) for monitoring and supervising autonomous
      # subagents (Plan 94 - Linux Init PID 1 Supervisor Model).
      module Subagents
        extend Base

        # Whole-command synopsis: shared by the spine registration (usage:)
        # and the unknown-subcommand fallback branch, so the two cannot drift.
        USAGE_SUBAGENTS = "Usage: !subagents [list | status <id> | wait [id] [sec] | extend <id> [steps] | resume [id] | reuse <id> <prompt> | clean | kill <id> | kill-all]"

        def self.register(shell)
          handler = lambda do |args, ctx|
            # Issue #985: subcommand through ProviderKey.normalize —
            # absent stays nil (list), padded matches, blank -> unknown.
            subcmd = args.first.nil? ? nil : Rubik::LLM::ProviderKey.normalize(args.first)
            sup = resolve_supervisor(ctx)

            unless sup
              ctx.out.puts "SubagentSupervisor is not available."
              return
            end
            case subcmd
            when nil, "list" then SubagentsRender.render_list(ctx, sup)
            when "status" then SubagentsRender.render_status(ctx, sup, args[1])
            when "types" then SubagentsRender.render_types(ctx, sup)
            when "extend", "grant", "steps" then handle_extend(ctx, sup, args[1], args[2])
            when "resume", "retry" then handle_resume(ctx, sup, args[1])
            when "reuse", "redeploy" then handle_reuse(ctx, sup, args[1], args[2..])
            when "clean", "reap" then handle_clean(ctx, sup)
            when "wait" then handle_wait(ctx, sup, args[1], args[2])
            when "kill" then handle_kill(ctx, sup, args[1])
            when "kill-all", "killall"
              return ctx.out.puts("Security Error: !subagents kill-all is operator-only.") if ctx.agent_caller

              sup.kill_all
              ctx.out.puts "All subagents terminated."
            else
              ctx.out.puts "Unknown !subagents subcommand: '#{subcmd}'. #{USAGE_SUBAGENTS}"
            end
          end

          description = "Supervise and manage autonomous subagents (list, status, types, extend, resume, kill, kill-all)"
          shell.register_command("subagents", description: description, usage: USAGE_SUBAGENTS, audience: :both, &handler)
          shell.register_command("subagent", description: "Alias for !subagents", usage: USAGE_SUBAGENTS, audience: :both, &handler)
          # NB: no "agents" alias — System owns !agents; a second registration
          # would silently overwrite it (register_command refuses custom-over-builtin).
        end

        def self.resolve_supervisor(ctx) = ctx.subagent_supervisor

        def self.handle_kill(ctx, sup, id)
          # Issue #985: Unicode-trim blank check (id payload untouched).
          return ctx.out.puts "Usage: !subagents kill <subagent_id>" if Rubik::LLM::ToolCallId.trim_unicode_whitespace(id.to_s).to_s.empty?

          if sup.kill(id)
            ctx.out.puts "Subagent '#{id}' and child tree killed."
          else
            ctx.out.puts "Subagent '#{id}' not found."
          end
        end

        def self.handle_extend(ctx, sup, id, steps_arg)
          # Issue #985: Unicode-trim blank check (id payload untouched).
          return ctx.out.puts "Usage: !subagents extend <subagent_id> [additional_steps]" if Rubik::LLM::ToolCallId.trim_unicode_whitespace(id.to_s).to_s.empty?

          steps = Rubik::Orchestrator::Subagent::Budget.normalize_grant(steps_arg)
          inst = sup.get(id)
          if sup.extend_budget(id, steps)
            ceiling = inst.respond_to?(:max_total_steps) ? "/#{inst.max_total_steps}" : ""
            ctx.out.puts "Extended budget for #{id} by #{steps} steps (total: #{inst.max_steps}#{ceiling}, " \
                         "state: #{inst.state.to_s.upcase})."
          elsif inst.respond_to?(:max_total_steps) && inst.max_steps >= inst.max_total_steps
            ctx.out.puts "Could not extend budget for #{id}: lifetime step limit of #{inst.max_total_steps} reached."
          else
            ctx.out.puts "Could not extend budget for #{id} (not found or inactive)."
          end
        end

        def self.handle_resume(ctx, sup, id)
          # Issue #985: Unicode-trim blank check (id payload untouched).
          if Rubik::LLM::ToolCallId.trim_unicode_whitespace(id.to_s).to_s.empty?
            report = sup.resume_all
            return ctx.out.puts "No paused subagents to resume." if report[:resumed].empty? && report[:expired].empty?

            msg = "Resumed #{report[:resumed].size} subagent(s): #{report[:resumed].join(', ')}."
            msg += " #{report[:expired].size} paused subagent(s) had already expired to :failed and were not resumed." unless report[:expired].empty?
            ctx.out.puts msg
          elsif sup.resume(id)
            inst = sup.get(id)
            ctx.out.puts "Resumed subagent '#{id}' (state: #{inst.state.to_s.upcase})."
          else
            ctx.out.puts "Could not resume subagent '#{id}' (not found or not in pausable state)."
          end
        end

        # Context-preserving reuse of a finished subagent (maestro persona).
        def self.handle_reuse(ctx, sup, id, words)
          prompt = Rubik::LLM::ToolCallId.trim_unicode_whitespace(Array(words).join(" ")).to_s
          # Issue #985: Unicode-trim blank check (id payload untouched).
          return ctx.out.puts "Usage: !subagents reuse <subagent_id> <new task prompt>" if Rubik::LLM::ToolCallId.trim_unicode_whitespace(id.to_s).to_s.empty? || prompt.empty?

          begin
            inst = sup.redeploy(id, prompt: prompt)
            ctx.out.puts "Redeployed '#{id}' with a new task — context preserved (state: #{inst.state.to_s.upcase})."
          rescue ArgumentError => e
            ctx.out.puts e.message
          end
        end

        def self.handle_clean(ctx, sup)
          reaped = sup.reap_finished!(force: true)
          return ctx.out.puts "No finished subagents to reap." if reaped.empty?

          ctx.out.puts "Reaped #{reaped.size} finished subagent(s): #{reaped.join(', ')} (transcripts persist)."
        end

        def self.handle_wait(ctx, sup, arg1, arg2)
          ids = nil
          timeout = Rubik::Orchestrator::Subagent::Notices::DEFAULT_WAIT_TIMEOUT
          # Issue #985: digit tokens through ProviderKey.normalize before
          # the regex — a padded timeout is a timeout, not an id.
          normalized_arg1 = Rubik::LLM::ProviderKey.normalize(arg1)
          if normalized_arg1 =~ /^\d+$/
            timeout = normalized_arg1.to_i
          elsif arg1 && !arg1.empty?
            ids = [arg1]
            normalized_arg2 = Rubik::LLM::ProviderKey.normalize(arg2)
            timeout = normalized_arg2.to_i if normalized_arg2 =~ /^\d+$/
          end

          ctx.out.puts "Waiting for subagents (timeout: #{timeout}s)..."
          results = sup.wait_for(ids, timeout: timeout)
          return ctx.out.puts "No active subagents tracked." if results.empty?

          ctx.out.puts "=== Subagents Wait Finished (#{results.size}) ==="
          results.each { |r| ctx.out.puts "  • #{r[:id].ljust(12)} [#{r[:state].to_s.upcase}]: #{r[:role]}" }
        end
      end
    end
  end
end
