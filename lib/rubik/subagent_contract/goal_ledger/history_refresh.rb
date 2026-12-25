# frozen_string_literal: true

module Rubik
  module SubagentContract
    module GoalLedger
      # Step-level Σ pinning (issue #749 extraction): keeps the single
      # current ledger row beside the <user_task> anchor. Ledger includes it
      # so the coordinator stays under its line cap; render stays in
      # XmlRender.
      module HistoryRefresh
        # Adım başı yenileme: mevcut Σ satırlarını düşürüp TEK güncel satırı
        # <user_task> hedef satırının peşine yerleştirir (tek-Σ-satırı
        # invaryantı — pinli satırlar compaction'ı baypas ederek şişemez).
        # Ledger satırı role "user" zorunludur: EmergencyCompactor hard
        # tier'ı user satırlarına dokunmaz (emergency_compactor.rb:59-77).
        def refresh_in_history!(history)
          return if history.nil? || !history.respond_to?(:reject!)

          @monitor.synchronize do
            # Σ satırı tanıması gramer tek evinden (ContextCompactor):
            # render ve tanıma aynı sabitleri tüketir.
            history.reject! { |msg| Prompt::ContextCompactor.ledger_message?(msg) || Prompt::ContextCompactor.drift_message?(msg) }
            anchor = history.rindex { |msg| Prompt::ContextCompactor.goal_message?(msg) }
            if anchor
              history.insert(anchor + 1, { role: "user", content: render_xml })
              history.insert(anchor + 2, { role: "user", content: @last_drift_note }) if @last_drift_note
            else
              history << { role: "user", content: render_xml }
              history << { role: "user", content: @last_drift_note } if @last_drift_note
            end
          end
        end
      end
    end
  end
end
