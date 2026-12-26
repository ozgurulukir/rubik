# frozen_string_literal: true

require "time"

require_relative "../../config_reader"
require_relative "../goal_state"
require_relative "../goal_registry"
require_relative "../goal_ledger"

module Rubik
  module Orchestrator
    module GoalSession
      # Resume and suspended-goal registry collaborator for GoalSession
      # (issue #1244): in-process and cross-process resume paths, shared
      # resume tail, `!goal list` surface, and registry/stamp plumbing.
      module Resume
        module_function

        # !goal resume (issue #106). İki yol, dönüşüm sırasına göre:
        #   1) Oturum kaydında canlı girdi varsa süreç-içi resume — hayatta
        #      kalan Loop örneği canlandırılır (subagent konuşmaları gerçekten
        #      süreklidir; süpervizör sürecin yaşıyor).
        #   2) Yoksa çapraz-süreç Σ-only resume — storage'daki "suspended"
        #      satırından rehidrasyon. Alt ajan konuşmaları süreçle ölür;
        #      çıktı bunu tek cümleyle dürüstçe söyler.
        def resume_suspended_goal(ctx)
          registry = Rubik::Coeffects.get(ctx.runtime_manager&.context, Rubik::Coeffects::GOAL_REGISTRY)
          entry = registry.latest if registry.is_a?(Rubik::Orchestrator::GoalRegistry)
          entry ? resume_in_process(ctx, entry) : resume_cross_process(ctx)
        end

        def resume_in_process(ctx, entry)
          ctx.recorder&.record_user_turn("!goal resume")
          # Kaynaklama (issue #454): resume! geçişi (SUSPENDED → RUNNING) kaynaklamanın parçası.
          goal_state = entry.goal_state
          goal_ledger = entry.ledger
          goal_state.resume!
          ctx.out.puts "[Rubik::Goal] Resuming '#{entry.goal_text}' (attempt #{entry.attempt + 1}, " \
                       "suspended: #{entry.reason})"
          # Dürüst süreklilik: alt ajan konuşmaları süreç-içi resume'da yaşar — çapraz-süreç
          # yoldaki tek cümlelik uyarı burada YOKTUR; ortak kuyruk resume_drive'da.
          resume_drive(ctx, orchestrator: entry.loop, goal_state: goal_state, ledger: goal_ledger,
                            goal_text: entry.goal_text, goal_id: entry.goal_id,
                            start: lambda { |loop_inst|
                              loop_inst.resume!(reason: entry.reason,
                                                suspended_at: entry.suspended_at,
                                                attempt: entry.attempt)
                            })
        end

        def resume_cross_process(ctx)
          ctx.recorder&.record_user_turn("!goal resume")
          store = Rubik::Coeffects.get(ctx.runtime_manager&.context, Rubik::Coeffects::STORAGE_STORE)
          unless store
            ctx.out.puts "ℹ️ [Rubik::Goal] No suspended goal in this session; storage unavailable — " \
                         "cross-process resume honestly refused."
            return
          end

          row = suspended_rows(store).last
          unless row
            ctx.out.puts "ℹ️ [Rubik::Goal] No suspended goal found (session registry empty, no 'suspended' Σ rows)."
            return
          end

          dmesg = Rubik::Coeffects.get(ctx.runtime_manager&.context, Rubik::Coeffects::DMESG)
          ledger = Rubik::Orchestrator::GoalLedger::Ledger.load(store: store, storage_id: row.id,
                                                                config: ctx.config, dmesg: dmesg,
                                                                event_bus: ctx.event_bus)
          unless ledger
            ctx.out.puts "⚠️ [Rubik::Goal] Suspended goal row #{row.id} could not be rehydrated — " \
                         "cross-process resume refused (corrupt or non-suspended stamp)."
            return
          end

          meta = ledger.suspend_meta || {}
          goal_text = ledger.snapshot[:objective].to_s
          goal_steps = meta["max_steps"].to_i.positive? ? meta["max_steps"].to_i : Rubik::Config.get(ctx.config, "agent.goal_max_steps", 100).to_i
          goal_state = Rubik::Orchestrator::GoalState.new(event_bus: ctx.event_bus)
          goal_state.start!(goal_text, goal_steps)
          goal_state.restore_counters!(steps: meta["steps"], max_steps: goal_steps,
                                       extensions: meta["extensions"], tokens: meta["tokens"])
          goal_state.ledger_id = ledger.snapshot[:storage_id]

          routed = ctx.router.route(task_type: :goal, prompt: goal_text)
          ctx.runtime_manager.provide(:llm_client, routed[:provider]) if routed[:provider]
          # Kaynaklama (issue #454): döngü build_goal_orchestrator ile yeniden
          # kurulur — canlı Loop sürecle öldü (bilinçli asimetri; süreç-içi
          # yolda entry.loop kullanılır).
          orchestrator = Start.build_goal_orchestrator(ctx, goal_state: goal_state, routed: routed, steps: goal_steps)

          ctx.out.puts "[Rubik::Goal] Cross-process resume of '#{goal_text}' (attempt #{meta['attempt'].to_i})..."
          # Dürüst süreklilik cümlesi (tasarım sözleşmesi): alt ajan
          # konuşmaları süreçle öldü; disk etkileri ve session kaydı yaşar.
          ctx.out.puts "   Subagent conversations did not survive the process restart — their disk " \
                       "effects and the session record have."
          resume_drive(ctx, orchestrator: orchestrator, goal_state: goal_state, ledger: ledger,
                            goal_text: goal_text,
                            goal_id: meta["goal_id"].to_s.empty? ? row.id : meta["goal_id"],
                            start: lambda { |loop_inst|
                              loop_inst.resume_from(goal_text: goal_text, ledger: ledger,
                                                    reason: meta["reason"].to_s,
                                                    suspended_at: parse_suspended_at(meta["suspended_at"]),
                                                    attempt: meta["attempt"].to_i,
                                                    counters: { steps: meta["steps"], max_steps: goal_steps,
                                                                tokens: meta["tokens"] })
                            })
        end

        # Resume ortak kuyruğu (issue #454): suspend_stamp_meta'nın resume
        # tarafındaki aynası — coeffect sağlama disiplini (GOAL_STATE +
        # sağlanan GOAL_LEDGER), Σ unsuspend!, nötr kayıtçı çifti, pruner
        # apply sınırı, tek drive_goal_turn stanza'sı: "resume hangi
        # coeffect'leri sağlar?" sorusunun TEK cevabı. Bilinçli asimetri
        # arayan tarafta kalır (erken birleştirme yok): kaynaklama, dürüst
        # süreklilik cümleleri ve döngü — süreç-içi yolda canlı entry.loop,
        # çapraz-süreç yolda build_goal_orchestrator; start callable'ı yolu seçer.
        def resume_drive(ctx, orchestrator:, goal_state:, ledger:, goal_text:, goal_id:, start:)
          ctx.runtime_manager.provide(Rubik::Coeffects::GOAL_STATE, goal_state)
          ctx.runtime_manager.provide(Rubik::Coeffects::GOAL_LEDGER, ledger) if ledger
          ledger&.unsuspend!
          record_pair = Start.build_goal_record_pair(ctx, goal_text)
          # Pruner apply seam: hedef döngüsü de aynı sınırda tohumlanır —
          # aşamalı budama planı varsa goal promptundan ÖNCE uygulanır.
          ctx.apply_staged_prune_plan!
          Turn.drive_goal_turn(ctx, orchestrator: orchestrator, goal_state: goal_state,
                                    goal_ledger: ledger, goal_text: goal_text, goal_id: goal_id,
                                    record_pair: record_pair, start: start)
        end

        # !goal list (issue #106 Faz 2a): store'daki status == "suspended"
        # Σ satırları — özetler zaten status taşıyor (Store::Summary).
        def list_suspended_goals(ctx)
          ctx.recorder&.record_user_turn("!goal list")
          store = Rubik::Coeffects.get(ctx.runtime_manager&.context, Rubik::Coeffects::STORAGE_STORE)
          unless store
            ctx.out.puts "ℹ️ [Rubik::Goal] Storage unavailable — the suspended-goal list needs goal.ledger storage."
            return
          end

          rows = suspended_rows(store)
          if rows.empty?
            ctx.out.puts "ℹ️ [Rubik::Goal] No suspended goals."
            return
          end

          ctx.out.puts "=== Suspended goals ==="
          rows.each do |s|
            ctx.out.puts "  #{s.id}  #{s.updated_at}  #{s.title}"
          end
          ctx.out.puts "Resume the latest with: !goal resume"
        end

        # Askı satırları: en eski → en yeni sıralı (updated_at; kuiratör
        # list yüzeyiyle aynı alan). Sort anahtarı eşitse row sırası.
        def suspended_rows(store)
          store.list(type: "goal").select { |s| s.status == "suspended" }.sort_by(&:updated_at)
        end

        # Σ damgası meta'sı (issue #106): {goal_id, steps, max_steps,
        # extensions, tokens, reason, suspended_at, attempt}. Sembol
        # anahtarlar Ledger#suspend! içinde dizgeleştirilir.
        def suspend_stamp_meta(goal_state, goal_id, reason, attempt)
          { goal_id: goal_id, steps: goal_state.step_count, max_steps: goal_state.max_steps,
            extensions: goal_state.extensions, tokens: goal_state.tokens.dup,
            reason: reason.to_s.slice(0, 300), suspended_at: Time.now.utc.iso8601, attempt: attempt }
        end

        def suspended_attempt(ctx, goal_id)
          Rubik::Coeffects.get(ctx.runtime_manager&.context, Rubik::Coeffects::GOAL_REGISTRY)&.fetch(goal_id)&.attempt.to_i
        end

        # Oturum kaydı coeffect'i: ilk askıda provide edilir (provide-swap
        # semantiği — Context#provide anahtar başına TEK delete-inverse
        # tutar; tekrarlanan suspend/resume Ω'yı büyütmez).
        def goal_registry_for(ctx)
          registry = Rubik::Coeffects.get(ctx.runtime_manager&.context, Rubik::Coeffects::GOAL_REGISTRY)
          return registry if registry.is_a?(Rubik::Orchestrator::GoalRegistry)

          registry = Rubik::Orchestrator::GoalRegistry.new
          ctx.runtime_manager&.provide(Rubik::Coeffects::GOAL_REGISTRY, registry)
          registry
        end

        # Terminal yollarda girdi temizliği: kayıt SADECE sağlanmışsa —
        # askı hiç yaşanmamış bir koşunun terminali boş registry provide
        # ETMEMELİ (Ω disiplini).
        def forget_suspended_goal(ctx, goal_id)
          registry = Rubik::Coeffects.get(ctx.runtime_manager&.context, Rubik::Coeffects::GOAL_REGISTRY)
          registry.delete(goal_id) if registry.is_a?(Rubik::Orchestrator::GoalRegistry)
        end

        # suspended_at (iso8601) → Time; bozuk değer nil — marker "unknown" basar.
        def parse_suspended_at(value)
          Time.iso8601(value.to_s)
        rescue ArgumentError, TypeError
          nil
        end
      end
    end
  end
end
