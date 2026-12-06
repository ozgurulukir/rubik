# frozen_string_literal: true

require_relative "notices"
require_relative "branch_merge"
require_relative "../auto_apply"

module Rubik
  module Orchestrator
    module Subagent
      # Supervisor'ın tamamlanma koreografisi — supervisor.rb'den çıkarıldı
      # (satır kapısı) ve bağımlılık motorunun bırakma kancası buraya
      # bağlandı: reap'ten SONRA release_ready! çalışır — kalkan slot
      # görünür, mezar taşlaşmış öncül get ile çözülebilir ve iptal
      # bildirimleri öncülün kendi tamamlanma bildiriminden önce gelir
      # (zararsız sıralama).
      module CompletionSupervisor
        def handle_subagent_completion(inst)
          guard_completion_step("branch buffer merge", inst) { merge_branch_buffer(inst) if inst.workspace == "branch" && inst.completed? }
          guard_completion_step("auto-apply", inst) { auto_apply_subagent_buffer(inst) if inst.completed? }
          guard_completion_step("result retention", inst) { retain_result(inst) }
          guard_completion_step("transcript indexing", inst) { Rubik::Storage::TranscriptIndexer.index(storage_store, inst) }
          guard_completion_step("orphan reaping", inst) { reap_orphans }
          guard_completion_step("ready release", inst) { release_ready! }
        ensure
          # The terminal contract (issue #619): never strand a waiter.
          guard_completion_step("completion notice", inst) { emit_completion_notice(inst) }
          guard_completion_step("waiter wake-up", inst) { notify_wait! }
        end

        private

        # One failing step degrades to a warning; the rest of the choreography still runs.
        def guard_completion_step(label, inst)
          yield
        rescue StandardError => e
          Rubik::Log.warn(:orchestrator, "completion #{label} failed for #{inst.id}: #{e.class}: #{e.message}")
          nil
        end

        # One terminal outcome per execution (issue #125): an operator kill
        # already announced the cancellation from the kill path — the settle
        # notice would be a duplicate. Natural settles announce here, with the
        # canonical result reference so a truncated preview keeps a working
        # continuation (result_ref, issue #122).
        def emit_completion_notice(inst)
          return if inst.respond_to?(:cancelled_by_operator?) && inst.cancelled_by_operator?

          # max_steps rides along so the budget-exhausted guidance can count.
          # storage_id: Vakanüvis kronikçisinin annal/transcript ref anahtarı
          # (plan 2026-10-04) — mevcut aboneler bu anahtarı yok sayar.
          Notices.emit(@event_bus, Notices::COMPLETED_EVENT,
                       { id: inst.id, role: inst.role, state: inst.state, max_steps: inst.max_steps,
                         storage_id: inst.storage_id, result_ref: (inst.result_ref if inst.settled?),
                         transcript_ref: inst.transcript_ref, conflicts: (@branch_merge_conflicts && @branch_merge_conflicts[inst.id]) || [] })
        end

        # The result archive's single write site (issue #122): a settled run
        # retains its redacted result under its execution-specific reference
        # (storage id + run sequence) so retrieval never needs a redeploy.
        # A retention failure degrades to a warning — the durable transcript
        # remains the fallback, and completion choreography must not stall.
        def retain_result(inst)
          return unless inst.settled? && @result_archive

          @result_archive.retain(storage_id: inst.storage_id, id: inst.id, run: inst.run_seq,
                                 state: inst.state, body: inst.result)
        rescue StandardError => e
          Rubik::Log.warn(:orchestrator, "result archive retain failed for #{inst.id}: #{e.class}: #{e.message}")
        end

        # Completion-time spelling of the shared auto-apply policy: the
        # subagents flag OR the buffer.auto_apply mode decides (previously
        # this site read the flag alone and ignored the mode), and a failed
        # apply surfaces as a notice instead of a silent rescue. The child
        # context is already disposed here, so :shell resolves from the root.
        def auto_apply_subagent_buffer(inst)
          return unless AutoApply.apply?(@config, trigger: :completion, subagent: true)

          begin
            buffer = @buffer_manager || inst.buffer_manager
            AutoApply.apply_and_sync(buffer, Rubik::Coeffects.get(@root_context, Rubik::Coeffects::SHELL))
            AutoApply.report_conflicts(@event_bus, buffer,
                                       id: inst.id, role: inst.role, state: inst.state, trigger: :completion)
          rescue StandardError => e
            AutoApply.report_failure(@event_bus, id: inst.id, role: inst.role, state: inst.state,
                                                 trigger: :completion, reason: "#{e.class}: #{e.message}")
          end
        end

        # Issue #821: conflict-aware merge; conflicts ride the completion notice (#146).
        def merge_branch_buffer(inst)
          return unless inst.buffer_manager && @buffer_manager && inst.buffer_manager != @buffer_manager

          result = BranchMerge.merge_and_report(inst.buffer_manager, @buffer_manager, event_bus: @event_bus, id: inst.id)
          (@branch_merge_conflicts ||= {})[inst.id] = result.conflicts unless result.conflicts.empty?
        end
      end
    end
  end
end
