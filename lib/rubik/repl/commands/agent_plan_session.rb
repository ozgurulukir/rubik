# frozen_string_literal: true

require_relative "../../coeffects"
require_relative "../../log"
require_relative "../../uris"
require_relative "../../tools/truncator"

module Rubik
  module REPL
    module Commands
      # The !plan run lifecycle (issues #1069/#1070/#1071): history seeding
      # and prune, one recording contract, and provider/error handling live
      # here so the command block keeps only argument parsing. REPL-plane
      # analogue of Orchestrator::GoalSession.
      module AgentPlanSession
        module_function

        def execute(ctx, task, custom_steps: nil)
          # Record before routing so setup failures still get one honest pair.
          ctx.recorder&.record_user_turn("!plan #{task}")
          record_pair = build_record_pair(ctx, task)

          plan_steps = custom_steps || Rubik::Storage::Layout.config_get(ctx.config, "agent.plan_max_steps", 15).to_i
          routed = ctx.router.route(task_type: :plan, prompt: task)
          ctx.runtime_manager.provide(:llm_client, routed[:provider]) if routed[:provider]

          orchestrator = ctx.orchestrator_loop(
            provider: routed[:provider],
            model: routed[:model],
            max_steps: plan_steps,
            context_limit: routed[:context_limit],
            max_output_tokens: routed[:max_output_tokens],
            on_step: ->(step_info) { ctx.render_step_event(step_info) }
          )

          unless orchestrator
            spec = routed[:spec].is_a?(Hash) ? "#{routed[:spec]['provider']}/#{routed[:spec]['name']}" : routed[:spec].to_s
            message = "Error: Could not initialize model provider (#{spec})."
            ctx.out.puts message
            record_pair.call(message)
            return
          end

          # The live loop is published before prune/run so reactive notices
          # landing mid-turn take the active path (same contract as !goal).
          ctx.active_loop = orchestrator
          begin
            ctx.out.puts "[Rubik::Plan] Generating plan using #{routed[:role]} model (#{routed[:model]})..."
            ctx.apply_staged_prune_plan!
            res = orchestrator.run(task, plan_only: true, conversation_history: ctx.conversation_history)
            res = continue_on_budget_exhaustion(ctx, orchestrator, res)

            if res[:ok]
              full_plan_text = res[:output].to_s
              max_chars = Rubik::Storage::Layout.config_get(ctx.config, "tools.max_output_chars", Rubik::Tools::Truncator::DEFAULT_MAX_CHARS)
              max_lines = Rubik::Storage::Layout.config_get(ctx.config, "tools.max_output_lines", Rubik::Tools::Truncator::DEFAULT_MAX_LINES)
              strategy = Rubik::Tools::Truncator.resolve_strategy(
                Rubik::Storage::Layout.config_get(ctx.config, "tools.truncation_strategy", Rubik::Tools::Truncator::DEFAULT_STRATEGY)
              )
              trunc = Rubik::Tools::Truncator.truncate(full_plan_text, max_chars: max_chars, max_lines: max_lines, strategy: strategy)
              # Display stays bounded for readability, but execution uses the
              # full in-memory plan; the user is told about this before approving.
              plan_text = trunc[:text]
              saved_plan = persist_plan(ctx, task, full_plan_text)
              ctx.out.puts "\n=== Proposed Plan ==="
              ctx.out.puts plan_text
              ctx.out.puts "=====================\n"
              notice = plan_abbreviation_notice(trunc, saved_plan) if trunc[:truncated]
              ctx.out.puts notice if notice
              recorded_plan_text = notice ? "#{plan_text}\n#{notice}" : plan_text
              # Fail closed: ask_yes_no returns the default on Ctrl+C/EOF, so
              # "y" would execute an unapproved plan on a non-interactive turn.
              ans = ctx.ask_yes_no("[Rubik::Plan] Should the plan be applied?", default: "n")
              if ["y", "yes", "evet"].include?(ans)
                ctx.out.puts "[Rubik::Act] Executing approved plan..."
                # Record the plan pair BEFORE the nested turn so its rows follow
                # in chronology and the execution output is never duplicated.
                record_pair.call(recorded_plan_text)
                ctx.execute_free_text("Execute the following approved plan step by step:\n#{full_plan_text}")
              else
                ctx.out.puts "[Rubik] Plan cancelled."
                record_pair.call("#{recorded_plan_text}\n[Rubik] Plan cancelled.")
              end
            else
              message = "Plan could not be generated: #{res[:error]}"
              ctx.out.puts message
              record_pair.call(message)
            end
          ensure
            ctx.active_loop = nil
          end
        rescue Interrupt
          record_pair&.call("[Plan interrupted]")
          raise
        rescue Rubik::LLM::ClientError => e
          # No transient auto-continue here: the resume seam is free-text-only.
          message = "Plan could not be generated: #{Rubik::Platform.safe_utf8(e.message)}"
          Rubik::Log.error(:repl, "[Rubik::Plan] generation failed: #{e.class}: #{message}")
          ctx.out.puts message
          record_pair&.call(message)
        rescue StandardError => e
          message = "Plan could not be generated: #{e.class}: #{Rubik::Platform.safe_utf8(e.message)}"
          Rubik::Log.error(:repl, "[Rubik::Plan] generation failed: #{e.class}: #{message}")
          ctx.out.puts message
          record_pair&.call(message)
        end

        # rubik://storage is the SSOT for long-horizon artifacts: a plan is
        # persisted as an entity, never as a file in the worktree. Persistence
        # is best-effort — a missing store or a failed put must not block
        # approval, but both are reported instead of swallowed.
        def persist_plan(ctx, task, plan_text)
          store = Rubik::Coeffects.get(ctx.runtime_manager&.context, Rubik::Coeffects::STORAGE_STORE)
          if store.nil?
            Rubik::Log.warn(:repl, "[Rubik::Plan] plan not saved: STORAGE_STORE coeffect is unavailable")
            ctx.out.puts "[Rubik::Plan] Plan not saved to rubik://storage (store unavailable); approval continues."
            return nil
          end

          record = store.put(type: "plan", title: task, body: plan_text, tags: ["plan"])
          { id: record["id"], project: record["project"] }
        rescue StandardError => e
          reason = Rubik::Platform.safe_utf8(e.message)
          Rubik::Log.warn(:repl, "[Rubik::Plan] plan not saved: #{e.class}: #{reason}")
          ctx.out.puts "[Rubik::Plan] Plan not saved to rubik://storage (#{e.class}: #{reason}); approval continues."
          nil
        end
        private_class_method :persist_plan

        # One canonical notice reused for both the terminal and the recorded
        # row so the abbreviated display never hides how to recover the full plan.
        def plan_abbreviation_notice(trunc, saved_plan)
          message = "[Rubik::Plan] Display abbreviated (#{trunc[:omitted_lines]} lines / #{trunc[:omitted_chars]} chars); the full plan will be executed."
          message += " Recovery: #{Rubik::Uris.storage_entity(project: saved_plan[:project], type: 'plan', id: saved_plan[:id])}" if saved_plan
          message
        end
        private_class_method :plan_abbreviation_notice

        # A plan turn can exhaust its budget on non-plan output. Offer the
        # same +20 continuation as the other channels; continue_loop keeps
        # the plan prompt and the tool-free request (issue #1073).
        def continue_on_budget_exhaustion(ctx, orchestrator, res)
          while !res[:ok] && res[:reason] == :budget_exhausted &&
                Rubik::Storage::Layout.config_get(ctx.config, "agent.ask_continue_on_limit", true)
            ctx.out.puts "\n[Rubik::Plan] #{res[:error]}"
            ans = ctx.ask_yes_no("[Rubik::Plan] Continue with +20 steps?", default: "n")
            break unless ["y", "yes", "evet"].include?(ans)

            ctx.out.puts " [Rubik::Plan] Increasing step budget by +20 and resuming the plan..."
            res = orchestrator.continue_loop(20)
          end
          res
        end
        private_class_method :continue_on_budget_exhaustion

        def build_record_pair(ctx, task)
          lambda do |assistant_content|
            ctx.conversation_history << { role: "user", content: "plan #{task}" }
            ctx.conversation_history << { role: "assistant", content: assistant_content }
            ctx.recorder&.record_assistant_response(assistant_content)
            ctx.trim_conversation_window!
          end
        end
        private_class_method :build_record_pair
      end
    end
  end
end
