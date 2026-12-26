# frozen_string_literal: true

require "securerandom"

require_relative "../../config_reader"
require_relative "../goal_state"
require_relative "../goal_ledger"

module Rubik
  module Orchestrator
    module GoalSession
      # Start and setup collaborator for GoalSession (issue #1244):
      # ledger creation/provide, goal start choreography, step/record-pair
      # callbacks, and goal-shaped orchestrator-loop construction.
      module Start
        module_function

        def initialize_goal_ledger(ctx, goal_text)
          return nil unless Rubik::Orchestrator::GoalLedger::Ledger.enabled?(ctx.config)

          store = Rubik::Coeffects.get(ctx.runtime_manager&.context, Rubik::Coeffects::STORAGE_STORE)
          dmesg = Rubik::Coeffects.get(ctx.runtime_manager&.context, Rubik::Coeffects::DMESG)
          goal_ledger = Rubik::Orchestrator::GoalLedger::Ledger.create!(
            goal_text: goal_text, config: ctx.config, store: store, dmesg: dmesg,
            event_bus: ctx.event_bus
          )
          ctx.runtime_manager.provide(Rubik::Coeffects::GOAL_LEDGER, goal_ledger)
          goal_ledger
        end

        def execute_goal(ctx, goal_text, custom_steps)
          ctx.recorder&.record_user_turn("!goal #{goal_text}")
          goal_steps = custom_steps || Rubik::Config.get(ctx.config, "agent.goal_max_steps", 100).to_i
          routed = ctx.router.route(task_type: :goal, prompt: goal_text)
          ctx.runtime_manager.provide(:llm_client, routed[:provider]) if routed[:provider]

          # Canlı hedef durumu: maestro ve alt ajanlar read_file
          # rubik://goal/state ile aynı anlık görüntüyü okur. Provide swap
          # semantiğine sahiptir — tekrarlanan !goal koşuları Ω'ya inverse
          # yığmaz; session dispose'u tek delete-inverse ile temizler.
          # event_bus: bitiş olayı (GoalState::FINISH_EVENT) Vakanüvis
          # kronikçisinin goal kancasına akar (K3) — notice/wake yok.
          goal_state = Rubik::Orchestrator::GoalState.new(event_bus: ctx.event_bus)
          goal_state.start!(goal_text, goal_steps)
          ctx.runtime_manager.provide(Rubik::Coeffects::GOAL_STATE, goal_state)

          # Yapılandırılmış Σ defteri (goal-ledger planı A): knob ON iken
          # koşuyla doğar, terminal dallarda finalize olur, provide swap
          # semantiğiyle tekrarlanan !goal koşuları Ω'ya inverse yığmaz.
          # OFF iken hiçbir yüz kurulmaz (araç/URI/prompt bayt-özdeş).
          goal_ledger = initialize_goal_ledger(ctx, goal_text)

          # Askı kimliği (issue #106): koşu boyunca SABİT — registry
          # girdisinin anahtarı ve Σ damgası meta'sının goal_id'si.
          # (Σ satır id'si her kabulde değişir; kimlik olarak kullanılamaz.)
          goal_id = "goal-#{Process.pid}-#{SecureRandom.hex(4)}"

          ctx.out.puts "[Rubik::Goal] Starting autonomous goal loop (Budget: #{goal_steps} steps) with #{routed[:role]} model (#{routed[:model]})..."
          ctx.out.puts "[Rubik::Goal] Target: #{goal_text}\n"

          orchestrator = build_goal_orchestrator(ctx, goal_state: goal_state, routed: routed, steps: goal_steps)

          # Plan 53 D-8 yardımcısı: nötr çift + kayıtçı eşlemesi tek yerde.
          # Session restore kayıtçı OLAYLARINDAN hidrate eder — eşlenmiş
          # restore için conversation_history VE record_assistant_response
          # birlikte yazılmalı (başarısızlıkta da).
          record_goal_pair = build_goal_record_pair(ctx, goal_text)

          # Pruner apply seam: hedef döngüsü de aynı sınırda tohumlanır —
          # aşamalı budama planı varsa goal promptundan ÖNCE uygulanır.
          ctx.apply_staged_prune_plan!

          Turn.drive_goal_turn(ctx, orchestrator: orchestrator, goal_state: goal_state,
                                    goal_ledger: goal_ledger, goal_text: goal_text, goal_id: goal_id,
                                    record_pair: record_goal_pair,
                                    start: ->(loop_inst) { loop_inst.run(goal_text, goal_mode: true, conversation_history: ctx.conversation_history) })
        end

        # Adım olayı lambda'sı (start + cross-process resume ortak): sayaç
        # akışı, kayıtçı tool çiftleri, render — start yolundaki satır içi
        # gövdenin birebir taşınması.
        def build_goal_on_step(ctx, goal_state)
          lambda { |step_info|
            # Adım sayacı rubik://goal/state'e aksın: olaylar bir adım
            # içinde tekrarlanabilir, GoalState monotoniktir (zararsız).
            goal_state.update_steps(step_info[:step], step_info[:max_steps]) if step_info[:step].is_a?(Integer)
            # Session teşhis edilebilirliği (field incident 2026-10-12):
            # saatler süren !goal koşuları session dosyasına tek satır
            # düşürüyordu — free-text turn simetrisinde tool adımları
            # kayıtçıya akar; render ve LLM geçmişi değişmez.
            case step_info[:type]&.to_sym
            when :tool_call
              ctx.recorder&.record_tool_call(step_info[:tool], step_info[:args], call_id: step_info[:call_id])
            when :tool_result
              ctx.recorder&.record_tool_result(step_info[:tool], step_info[:output], status: step_info[:status] || :ok, call_id: step_info[:call_id])
            end
            ctx.render_step_event(step_info)
          }
        end

        # Plan 53 D-8 yardımcısı: nötr çift + kayıtçı eşlemesi tek yerde.
        # Session restore kayıtçı OLAYLARINDAN hidrate eder — eşlenmiş
        # restore için conversation_history VE record_assistant_response
        # birlikte yazılmalı (başarısızlıkta da).
        def build_goal_record_pair(ctx, goal_text)
          lambda do |assistant_content, streamed: nil, tokens: nil|
            ctx.conversation_history << { role: "user", content: "Goal: #{goal_text}" }
            ctx.conversation_history << { role: "assistant", content: assistant_content }
            ctx.recorder&.record_assistant_response(assistant_content, tokens: tokens, streamed: streamed)
            ctx.trim_conversation_window!
          end
        end

        # The goal-shaped orchestrator-loop stanza's single home (issue #404).
        # execute_goal (fresh run) and resume_cross_process (Σ-window
        # rehydration) build the SAME shape — orchestrator_loop +
        # warn_at_ratio + the goal on_step lambda — so the construction is
        # folded here once. The plan command (render-only on_step, no
        # warn_at_ratio) and input_execution (streaming on_step) keep their
        # materially different stanzas inline at their own sites.
        def build_goal_orchestrator(ctx, goal_state:, routed:, steps:)
          warn_ratio = Rubik::Config.get(ctx.config, "agent.warn_at_ratio", 0.75).to_f
          ctx.orchestrator_loop(
            provider: routed[:provider],
            model: routed[:model],
            max_steps: steps,
            warn_at_ratio: warn_ratio,
            context_limit: routed[:context_limit],
            max_output_tokens: routed[:max_output_tokens],
            on_step: build_goal_on_step(ctx, goal_state)
          )
        end
      end
    end
  end
end
