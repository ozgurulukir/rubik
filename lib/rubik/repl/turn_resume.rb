# frozen_string_literal: true

require_relative "../log"
require_relative "../llm/provider_key"
require_relative "../storage/layout"

module Rubik
  module REPL
    # Issue #1026: the resume seam for failed free-text turns. Self stays the
    # Shell and the stashed loop lives on the shell (@resumable_turn); every
    # collaborator called below is a Shell method supplied by a sibling
    # included module. Included by InputExecution.
    module TurnResume
      # Resume koşusu: ölü turn'in Loop örneği @active_loop olarak
      # yayınlanır (reentrancy guard, run_free_text_loop ile aynı sözleşme)
      # ve taze display kanalı Loop#resume_turn! devam sözleşmesine
      # geçirilir. Sayaçlar ve @history bilinçli korunur.
      def resume_free_text_loop(orchestrator, renderer, md_stream)
        @active_loop = orchestrator
        res = orchestrator.resume_turn!(reason: RESUME_REASON, on_step: turn_step_handler(renderer, md_stream))
        drive_budget_continuations!(orchestrator, res)
      end

      # ── Hata-sonrası turn resume (2026-11-16) ──────────────────────────
      # LLM hatasıyla ölen serbest-metin turn'i, taze Loop kurulMADAN aynı
      # Loop örneği üzerinden sürdürülebilir: Loop örneği @resumable_turn'te
      # saklanır, kullanıcı resume-niyetinde bir satır yazdığında
      # Loop#resume_turn! devam sözleşmesi (continue_loop/resume! ile aynı
      # execute_steps yolu) işletilir — aynı @history, aynı adım bütçesi
      # (kullanıcının !steps extend'i dahil). Amaç-eşleşmesi BİREBİRDİR:
      # substring eşleşmesi yeni bir görevi yanlışlıkla resume sanabilir.
      RESUME_INTENTS = ["devam et", "devam", "continue", "sürdür", "resume"].freeze
      RESUME_PROMPT = "continue"
      RESUME_REASON = "llm_error_recovery"

      def resumable_turn? = !!@resumable_turn

      # Trailing punctuation allowed after a resume phrase ("devam!…"). Kept as
      # a plain string used with #include? — a /[…]+\z/ regex strip on
      # uncontrolled input is a polynomial-ReDoS hazard (CodeQL rb/polynomial-redos).
      RESUME_TRAILING_PUNCT = ".!?…"

      def resume_intent?(raw)
        return false unless @resumable_turn

        # Issue #985: Unicode trim + downcase — NBSP-padded intents match,
        # invalid UTF-8 counts as "" (no match) instead of raising.
        s = Rubik::LLM::ProviderKey.normalize(raw)
        idx = s.length - 1
        idx -= 1 while idx >= 0 && RESUME_TRAILING_PUNCT.include?(s[idx])
        # s[0, idx + 1] — NOT s[0..idx]: with idx == -1 a range slice returns
        # the WHOLE string ("!!!"[0..-1] == "!!!"); length-form never does.
        RESUME_INTENTS.include?(s[0, idx + 1])
      end

      # Most-recent-wins: yeni bir turn hatayla ölürse önceki resumable'ın
      # yerine geçer. execute_free_text, otonom notice turn'leri hariç,
      # stash'i temizler (kullanıcı yeni görev seçtiyse resume teklifi
      # bayatlaşır); bir turn başarısız olduktan sonra tekrar dolar.
      def stash_resumable_turn!(orchestrator)
        return false unless orchestrator.respond_to?(:resume_turn!) && orchestrator.respond_to?(:history)

        @resumable_turn = { loop: orchestrator }
        true
      end

      def stash_and_announce_resume!(orchestrator)
        return unless stash_resumable_turn!(orchestrator)

        @output.puts "[Rubik] Turn paused (step #{orchestrator.step_count}/#{orchestrator.max_steps}). " \
                     "Type 'continue' to resume with the same context and step budget; type anything else to run as a new task."
      end

      # Duraklatılmış turn'in yeniden koşusu: taze turn yaşam döngüsü
      # (arming → display → settle → rescue merdiveni → ensure teardown)
      # resume sözleşmesiyle birleştirir. Kullanıcının yazdığı satır
      # recorder'a ve konuşma hafızasına "continue" olarak düşer — dürüst
      # provenance; orijinal görev metni Loop'un kendi @history'sinde
      # yaşamaya devam eder ve modele tekrar gönderilmez.
      def execute_resumed_turn!
        rt = @resumable_turn
        @resumable_turn = nil
        return false unless rt

        interrupted = false
        orchestrator = rt[:loop]
        task = start_free_text_turn!(RESUME_PROMPT)
        renderer = md_stream = nil
        begin
          theme = self.theme
          renderer, md_stream, md_enabled = build_turn_display(theme, orchestrator.max_steps)
          # Issue #827 item 2: the resumed turn runs through the same bounded
          # auto-continue wrapper as a fresh turn (resume_first: — the first
          # attempt is already a Loop#resume_turn!), so a transient provider
          # error on an operator-resumed turn no longer ends the turn.
          res = run_free_text_loop_with_auto_continue!(orchestrator, RESUME_PROMPT, renderer, md_stream, resume_first: true)
          settle_free_text_result!(RESUME_PROMPT, res, orchestrator: orchestrator, theme: theme, md_enabled: md_enabled)
        rescue Interrupt
          interrupted = true
          handle_interrupted_free_text!(RESUME_PROMPT, task, orchestrator)
        rescue Rubik::LLM::ClientError => e
          handle_llm_client_error!(RESUME_PROMPT, e, orchestrator)
        rescue StandardError => e
          handle_unexpected_error!(RESUME_PROMPT, e, orchestrator)
        ensure
          teardown_free_text_turn!(interrupted, orchestrator, renderer, md_stream)
        end
        true
      end
    end
  end
end
