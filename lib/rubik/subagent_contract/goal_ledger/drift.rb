# frozen_string_literal: true

module Rubik
  module SubagentContract
    module GoalLedger
      # Drift işleme (goal-ledger planı B): failed-doğrulamaların iç mutasyona
      # eşlenmesi (flip + last_check annotation), sessiz :ledger_drift
      # emission'u ve reinjection taşıyıcısı DriftNote.
      #
      # Sessizlik sözleşmesi: :ledger_drift WAKE_KINDS DIŞINDADIR —
      # notice/wake üretmez, vakanüvis abone değildir (yalnız kronik
      # bus'da kaybolur); GoalState#notify_finish mold'ü: post fire-and-
      # forget, rescue → Log.warn. Bus yoksa tamamen sessiz atlanır.
      module Drift
        EVENT = :ledger_drift
        MAX_NOTE_ENTRIES = 8
        MAX_NOTE_CHARS = 300

        module_function

        def emit(trigger:, ledger:, flips:, unknowns:, rev:)
          bus = ledger.event_bus
          unless bus.respond_to?(:post)
            # Dürüst degradasyon (review 2026-10-10): bus yokken drift kaydı
            # tamamen kaybolmasın — Log'a tek satır düşer.
            Rubik::Log.warn(:orchestrator, "event bus unavailable — ledger drift dropped " \
                                           "(#{flips.size} flip(s), #{unknowns.size} unknown(s), rev #{rev})")
            return
          end

          bus.post(EVENT,
                   { trigger: trigger.to_s, rev: rev, flipped: flips.size,
                     unknowns: unknowns.map { |u| "unknown #{u[:collection]}[#{u[:index]}] #{u[:id]}: #{u[:reason]}" },
                     entries: flips.map { |f| "#{f[:collection]}[#{f[:index]}] #{f[:id]}: #{f[:reason]}" } },
                   subsystem: :orchestrator, level: :warn)
        rescue StandardError => e
          Rubik::Log.warn(:orchestrator, "ledger drift event post failed: #{e.class}: #{e.message}")
        end
      end

      # Reinjection taşıyıcısı: son doğrulamada FAILED olan (o an stale)
      # girdilerden en yeni MAX_NOTE_ENTRIES tanesi, girdi başına
      # MAX_NOTE_CHARS. Boşsa HİÇ render edilmez (OFF/drift'siz koşu
      # byte-özdeş). Tüm metin xml_escape'ten geçer.
      module DriftNote
        module_function

        def render(snap:)
          entries = []
          Array(snap["tasks"]).each do |task|
            check = task.is_a?(Hash) && task["verify"].is_a?(Hash) ? task["verify"]["last_check"] : nil
            next unless check.is_a?(Hash) && check["state"] == "failed"

            entries << "task #{task['id']} (was #{check['from']}) -> stale: #{check['reason']} at #{check['at']}"
          end
          Array(snap["environment_notes"]).each do |note|
            check = note.is_a?(Hash) && note["verify"].is_a?(Hash) ? note["verify"]["last_check"] : nil
            next unless check.is_a?(Hash) && check["state"] == "failed"

            entries << "environment_note #{note['id']} -> verify failed: #{check['reason']} at #{check['at']}"
          end
          return nil if entries.empty?

          esc = Rubik::Platform.method(:xml_escape)
          body = entries.last(Drift::MAX_NOTE_ENTRIES).map { |line| esc.call(line.to_s.slice(0, Drift::MAX_NOTE_CHARS)) }
          tag = Prompt::ContextCompactor::LEDGER_DRIFT_TAG
          %(<#{tag} rev="#{snap['rev']}" entries="#{body.size}">\n  #{body.join("\n  ")}\n</#{tag}>)
        end
      end

      # B (re-verification): iç mutasyon girişi — drift flip'leri MODEL
      # ΔΣ validasyonunu ATLAR (bu bir model patch'i değildir) ama rev BUMP
      # EDİLİR: :conflict, drift sinyalinin ta kendisidir (model bayat rev
      # ile patch gönderir → conflict → yeniden okur → stale bayraklarını
      # GÖRÜR — paper'ın zero-recovery mekanizması). Tek yazar disiplini:
      # persistence A'nın kendi put yolundan geçer. Ledger'a include edilir
      # (issue #749 extraction: keeps the coordinator under its line cap).
      module InternalDrift
        def apply_internal_drift!(flips)
          @monitor.synchronize do
            flips.each do |flip|
              item = @doc[flip[:collection]]&.[](flip[:index])
              next unless item.is_a?(Hash)

              item["status"] = "stale" if flip[:collection] == "tasks"
              applied_status = flip[:collection] == "tasks" ? "stale" : item["status"].to_s
              verify_h = item["verify"].is_a?(Hash) ? item["verify"].dup : {}
              verify_h["last_check"] = { "state" => "failed", "from" => flip[:from].to_s, "to" => applied_status,
                                         "reason" => flip[:reason].to_s, "at" => flip[:at].to_s, "spec" => flip[:spec] }
              item["verify"] = verify_h
            end
            return nil if flips.empty?

            @doc["rev"] += 1
            @updated_at = Time.now.utc
            if @store && @storage_id
              @store.put(type: "goal", id: @storage_id, title: row_title, body: canonical_json,
                         tags: ["goal-ledger"], links: @last_links, status: "active")
            end
            @last_drift_note = DriftNote.render(snap: deep_dup(@doc))
            log(:ledger_drift, "internal drift applied: #{flips.size} flip(s), rev #{@doc['rev']}")
            { rev: @doc["rev"], flipped: flips.size }
          end
        rescue StandardError => e
          degrade("drift persistence", e)
          nil
        end
      end
    end
  end
end
