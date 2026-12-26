# frozen_string_literal: true

require_relative "../../log"
require_relative "../../config_reader"
require_relative "../../platform"
require_relative "../goal_registry"
require_relative "../goal_auto_resume"

module Rubik
  module Orchestrator
    module GoalSession
      # Turn driver and termination collaborator for GoalSession (issue #1244):
      # shared turn loop, budget extensions, single error channel, suspend/fail/
      # complete terminal mapping, ledger finalization, and active-subagent guard.
      module Turn
        module_function

        # !goal sürücüsü (issue #106): koşu girişi + bütçe-soru döngüsü +
        # Tek hata kanalı + terminal eşlemesi: start ve resume yollarının
        # ORTAK gövdesi. start callable'ı yolu seçer — başlangıç → loop.run,
        # süreç-içi → loop.resume! (prefix nesne-özdeş), çapraz-süreç → resume_from.
        # Askı dalı (#106): SADECE transient ClientError SUSPENDED'a gider;
        # kalıcı hatalar (moderasyon/401/read-timeout) fail_goal çıktısını korur.
        def drive_goal_turn(ctx, orchestrator:, goal_state:, goal_ledger:,
                            goal_text:, goal_id:, record_pair:, start:)
          ctx.active_loop = orchestrator
          begin
            res = start.call(orchestrator)
            res = handle_goal_budget_extensions(ctx, orchestrator: orchestrator, goal_state: goal_state, res: res)
            # Truncation is recoverable (issue #613): suspend instead of failing.
            if !res[:ok] && res[:reason] == :output_truncated
              return suspend_goal_turn(ctx, orchestrator: orchestrator, goal_state: goal_state,
                                            goal_ledger: goal_ledger, goal_text: goal_text, goal_id: goal_id,
                                            record_pair: record_pair, reason: res[:error], tokens: res[:tokens])
            end
          rescue Interrupt
            # ^C hedefi 'running' bırakmasın; eşlenmiş kayıt otursun. Interrupt
            # yeniden yükselir — kullanıcı mesajını execute_command basar.
            # Resume üstüne ^C = askıyı terk (terminal :stopped damgası).
            goal_state.stop!("Interrupted by user (^C)")
            finalize_goal_ledger(ctx, goal_ledger, goal_state, :stopped)
            Resume.forget_suspended_goal(ctx, goal_id)
            record_pair.call("[Goal attempt interrupted after #{goal_state.step_count} steps]")
            raise
          rescue Rubik::LLM::ClientError => e
            # Tek hata kanalı (#106 uzantısı): transient transport hatası
            # (RETRYABLE tükenmesi, tükenmiş 5xx, 429) goal'u SUSPENDED'a
            # götürür — loop/counters/Σ korunur, REPL yaşar. Kalıcı hata
            # (#105 çıktısı değişmeden) terminal fail. Yeniden yükseltmez —
            # spinner temizliği dispatch katmanına (execute_command) aittir.
            # next yerine return: rescue sonrası res'siz terminal
            # eşlemesine düşülmesin.
            if e.respond_to?(:transient?) && e.transient?
              suspend_goal_turn(ctx, orchestrator: orchestrator, goal_state: goal_state, goal_ledger: goal_ledger,
                                     goal_text: goal_text, goal_id: goal_id, record_pair: record_pair, reason: e.message,
                                     tokens: orchestrator.total_tokens, transient: true)
            else
              fail_goal_turn(ctx, goal_state: goal_state, goal_ledger: goal_ledger, goal_id: goal_id,
                                  record_pair: record_pair, reason: e.message)
            end
            return
          rescue StandardError => e
            fail_goal_turn(ctx, goal_state: goal_state, goal_ledger: goal_ledger, goal_id: goal_id,
                                record_pair: record_pair, reason: "#{e.class}: #{e.message}")
            return
          ensure
            ctx.active_loop = nil
          end

          handle_goal_completion(ctx, res: res, goal_state: goal_state, goal_ledger: goal_ledger,
                                      goal_id: goal_id, record_pair: record_pair)
        end

        def finalize_goal_ledger(ctx, goal_ledger, goal_state, status)
          return unless goal_ledger

          goal_ledger.finalize!(status)
          goal_state.ledger_id = goal_ledger.snapshot[:storage_id]
          # Terminal revocation (issue #749): suspension keeps GOAL_LEDGER; terminal paths drop it.
          ctx.runtime_manager&.unprovide(Rubik::Coeffects::GOAL_LEDGER)
        end

        def fail_goal_turn(ctx, goal_state:, goal_ledger:, goal_id:, record_pair:,
                           reason:, tokens: nil, steps: nil)
          sanitized = Rubik::Platform.safe_utf8(reason.to_s)
          steps_used = steps || goal_state.step_count
          goal_state.fail!(sanitized, tokens: tokens)
          finalize_goal_ledger(ctx, goal_ledger, goal_state, :failed)
          Resume.forget_suspended_goal(ctx, goal_id)
          ctx.out.puts "\n❌ Goal could not be completed: #{sanitized}"
          record_pair.call("[Goal attempt ended after #{steps_used} steps: #{sanitized}]", tokens: tokens)
        end

        def suspend_goal_turn(ctx, orchestrator:, goal_state:, goal_ledger:,
                              goal_text:, goal_id:, record_pair:, reason:, tokens: nil, transient: false)
          reason = Rubik::Platform.safe_utf8(reason.to_s)
          attempt = Resume.suspended_attempt(ctx, goal_id) + 1
          registry = Resume.goal_registry_for(ctx)
          # auto_attempt (not total attempt) gates the transient ceiling; ledger id BEFORE suspend! (suspend! changes storage_id).
          goal_state.ledger_id = goal_ledger.snapshot[:storage_id] if goal_ledger
          goal_state.suspend!(reason, tokens: tokens)
          goal_ledger&.suspend!(Resume.suspend_stamp_meta(goal_state, goal_id, reason, attempt))
          registry.register(Rubik::Orchestrator::GoalRegistry::Entry.new(
                              goal_id: goal_id, goal_text: goal_text, loop: orchestrator,
                              goal_state: goal_state, ledger: goal_ledger, reason: reason.to_s,
                              suspended_at: Time.now, attempt: attempt, auto_attempt: registry.fetch(goal_id)&.auto_attempt.to_i
                            ))
          ctx.out.puts "\n⏸️ [Rubik::Goal] Suspended after #{goal_state.step_count} steps: #{reason}"
          ctx.out.puts "   Loop, counters and Σ ledger are preserved — resume with `!goal resume`."
          record_pair.call("[Goal suspended after #{goal_state.step_count} steps: #{reason}]", tokens: tokens)
          GoalAutoResume.maybe_resume!(ctx, goal_id, transient: transient)
        end

        def handle_goal_budget_extensions(ctx, orchestrator:, goal_state:, res:)
          # Bütçe tükenince sor (execute_free_text simetrisi; aynı knob,
          # aynı +20). continue_loop boyunca active_loop DOLU kalmalı:
          # notice yönlendirmesi aktif döngüye bakar (lifecycle.rb
          # route_subagent_notice) — soruya beklerken gelen subagent
          # olayları loop inbox'a girer ve devam adımında boşaltılır.
          auto_extensions = 0
          max_auto = Rubik::Config.get(ctx.config, "agent.goal_auto_continue_limit", 0).to_i
          # Yapılandırılmış neden (loop.rb terminali): insan-okur string
          # yalnız gösterim içindir — otomasyon prozu parse etmesin.
          while !res[:ok] && res[:reason] == :budget_exhausted
            if auto_extensions < max_auto
              auto_extensions += 1
              ctx.out.puts "\n🤖 [Rubik::Goal] Step budget exhausted (#{res[:error]}). " \
                           "Using autonomous continue allowance (#{auto_extensions}/#{max_auto}), +20 steps are being added..."
              goal_state.extend!(goal_state.max_steps + 20)
              res = orchestrator.continue_loop(20, auto: true)
              next
            end

            break unless Rubik::Config.get(ctx.config, "agent.ask_continue_on_limit", true)

            ctx.out.puts "\n⚠️ [Rubik::Goal] #{res[:error]}"
            ans = ctx.ask_yes_no(" [Rubik::Goal] Continue with +20 steps?", default: "n")
            break unless ["y", "yes", "evet"].include?(ans)

            ctx.out.puts " [Rubik::Goal] Increasing step budget by +20 and resuming the goal..."
            goal_state.extend!(goal_state.max_steps + 20)
            res = orchestrator.continue_loop(20)
          end
          res
        end

        def handle_goal_completion(ctx, res:, goal_state:, goal_ledger:,
                                   goal_id:, record_pair:)
          if res[:ok]
            active = goal_active_subagent_count(ctx)
            if active.positive?
              # Behind the loop-level GoalWait guard: an honest stop beats a false "Goal Achieved".
              reason = "Goal loop concluded with #{active} active subagent(s) still running — not marked complete"
              goal_state.stop!(reason)
              finalize_goal_ledger(ctx, goal_ledger, goal_state, :stopped)
              Resume.forget_suspended_goal(ctx, goal_id) # terminal: never revive this as a no-op resume (issue #679)
              ctx.out.puts "\n⚠️ [Rubik::Goal] #{reason}."
              record_pair.call("[Goal attempt ended after #{goal_state.step_count} steps: #{reason}]", tokens: res[:tokens])
            else
              goal_state.complete!(res[:output].to_s, tokens: res[:tokens])
              finalize_goal_ledger(ctx, goal_ledger, goal_state, :completed)
              Resume.forget_suspended_goal(ctx, goal_id)
              ctx.out.puts "\n🎉 Goal Achieved in #{res[:steps]} steps!"
              ctx.out.puts res[:output]
              # Keep the bang syntax out of the LLM context (Plan 53 D-8): the
              # session recorder already stores the literal "!goal ..." for replay.
              record_pair.call(res[:output].to_s, streamed: res[:streamed] == true, tokens: res[:tokens])

              ctx.out.puts "\nTip: Use `!diff` to review changes and `!apply` to commit to disk." if ctx.buffer_manager.dirty?
            end
          else
            # Başarısızlık eşlemesi yukarıdaki tek hata kanalından akar:
            # GoalState → ledger finalize → kayıtçı çifti, istisna yoluyla
            # aynı sırayla.
            fail_goal_turn(ctx, goal_state: goal_state, goal_ledger: goal_ledger, goal_id: goal_id,
                                record_pair: record_pair, reason: res[:error], tokens: res[:tokens], steps: res[:steps])
          end
        end

        # Defense-in-depth behind the loop-level goal guard: a success terminal
        # that escapes GoalWait over live units must stop honestly, not celebrate.
        # Fails CONSERVATIVE: coeffect absence is nil-safe, so a raise is real
        # breakage — zero would launder it into the false "Goal Achieved".
        def goal_active_subagent_count(ctx)
          supervisor = Rubik::Coeffects.get(ctx.runtime_manager&.context, Rubik::Coeffects::SUBAGENT_SUPERVISOR)
          # Issue #594: dispatched_count covers :budget_exhausted units parked
          # mid-task; doubles predating it still answer through active_count.
          return supervisor.dispatched_count.to_i if supervisor.respond_to?(:dispatched_count)

          supervisor&.active_count.to_i
        rescue StandardError => e
          Rubik::Log.warn(:orchestrator, "goal completion defense could not inspect subagents " \
                                         "(#{e.class}: #{e.message}); refusing completion")
          1
        end
      end
    end
  end
end
