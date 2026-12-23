# frozen_string_literal: true

require_relative "../../config"

module Rubik
  module Orchestrator
    module Subagent
      # The park-and-wait plane (issue #800 extraction): the two condvar parks
      # a worker can block on (error pause, budget pause), their TTL
      # arithmetic, and the auto-resume coordination vocabulary (parked-since
      # timestamp, per-instance auto-resume counter, sweep eligibility,
      # diagnosable expiry reasons). Extracted from Instance so instance.rb
      # keeps its hygiene cap; the lifecycle facts themselves (transitions,
      # grants, broadcasts) stay exactly where they were.
      module ErrorPause
        # Extra window on top of parked_at + auto_resume_after when a sweep
        # grant is pending: the reaper ticks at
        # AutoResumeSupervisor::SWEEP_TICK_SECONDS, so this only has to cover
        # scheduler slack and a missed tick.
        AUTO_RESUME_GRACE_SECONDS = 5.0

        # Sweep-gate vocabulary (read by Supervisor's auto-resume sweep).

        # Seconds parked in :paused_error; nil when not parked on error.
        def parked_seconds(now = mono_now)
          @monitor.synchronize do
            error_paused? && @parked_at ? now - @parked_at : nil
          end
        end

        # A unit is an auto-resume candidate only while parked on error, due
        # (parked-since >= after), under the per-instance cap, and with budget
        # left to fund the step the resumed loop consumes first (step_runner
        # re-entry starts with @budget.consume).
        def auto_resume_candidate?(after:, max_resumes:, now: mono_now)
          @monitor.synchronize do
            return false unless error_paused? && @parked_at

            (now - @parked_at) >= after && @auto_resumes < max_resumes && !@budget.exhausted?
          end
        end

        private

        def pause_on_error!(error, wait_timeout = nil)
          timeout = coerce_positive_timeout(wait_timeout) ||
                    coerce_positive_timeout(Rubik::Config.get(@config, "subagents.error_wait_timeout", nil)) ||
                    Resilience::DEFAULT_ERROR_WAIT_TIMEOUT
          payload = nil
          @monitor.synchronize do
            return false unless executing?

            transition!(:paused_error)
            @last_error = "#{error.class}: #{error.message}"
            @pause_facts = { timeout: timeout }.freeze
            payload = { id: @id, role: @role, state: @state, error: @last_error }
            @unit&.sync_state!
          end

          # The pause IS the recovery: a raising emit degrades to warn (door fallback), never to a terminal failure.
          Notices.emit(@event_bus, Notices::ERROR_PAUSED_EVENT, payload,
                       fallback: "[Subagent] '#{@id}' error-paused notice emit failed (#{@last_error})")

          @monitor.synchronize do
            deadline = resume_deadline(timeout)
            while error_paused? && (remaining = deadline - mono_now).positive?
              @error_cond.wait(remaining)
            end
            if error_paused?
              expire_error_pause!(timeout)
              false
            else
              # Symmetric with the budget wake: a kill that flipped us to
              # :canceling while parked wins — the worker must not resurrect.
              return false if terminal?

              transition!(:running)
              @unit&.sync_state!
              true
            end
          end
        end

        def pause_and_await_budget_expansion!(wait_timeout = nil)
          timeout = coerce_positive_timeout(wait_timeout) ||
                    coerce_positive_timeout(Rubik::Config.get(@config, "subagents.budget_wait_timeout", 180)) ||
                    180
          payload = nil
          @monitor.synchronize do
            return false unless executing?

            transition!(:waiting_budget)
            @pause_facts = { timeout: timeout }.freeze
            payload = { id: @id, role: @role, state: @state, max_steps: @budget.max_steps,
                        grants: @grants_received, step: @budget.current_step }
            @unit&.sync_state!
          end

          # The object that owns the fact emits it (outside the monitor, so
          # subscribers never run under the instance lock).
          Notices.emit(@event_bus, Notices::BUDGET_EXHAUSTED_EVENT, payload)

          exhausted_payload = nil
          @monitor.synchronize do
            @budget_cond.wait(timeout) if @state == :waiting_budget
            if @state == :waiting_budget
              transition!(:budget_exhausted)
              exhausted_payload = { id: @id, role: @role, state: @state, max_steps: @budget.max_steps,
                                    grants: @grants_received, step: @budget.current_step }
              @unit&.sync_state!
            end
          end

          Notices.emit(@event_bus, Notices::COMPLETED_EVENT, exhausted_payload) if exhausted_payload

          @monitor.synchronize do
            # Bounded parked pool (#553): an exhausted worker used to wait with
            # NO deadline. While parked, active? excluded it from concurrency
            # accounting and terminal_and_settled? excluded it from reaping, so
            # an unanswered grant request leaked a live thread forever. Mirror
            # the error-pause expiry: after error_wait_timeout with no grant,
            # fail the run so it becomes terminal and reapable.
            exhausted_ttl = budget_exhausted_ttl
            @budget_cond.wait(exhausted_ttl) if @state == :budget_exhausted
            if @state == :budget_exhausted
              transition!(:failed)
              # The wait fact retires with its pause (issue #751): leaving it
              # set made state_note(:failed) borrow the paused_error halt
              # wording for a budget death. A plain :failed narrates through
              # last_error — nothing is invented.
              @pause_facts = nil
              @last_error ||= "Budget exhausted and no grant arrived within #{exhausted_ttl}s"
              @unit&.sync_state!
              return false
            end
            return false if terminal?

            transition!(:running)
            @unit&.sync_state!
            true
          end
        end

        # Deadline for the budget-exhausted park, mirroring error_wait_timeout
        # (issue #553). A non-positive configured value falls back to the
        # resilience default so a parked worker can never wait unbounded.
        def budget_exhausted_ttl
          raw = Rubik::Config.get(@config, "subagents.error_wait_timeout", nil)
          coerce_positive_timeout(raw) || Resilience::DEFAULT_ERROR_WAIT_TIMEOUT
        end

        # Condvar deadline (#800): the bare error_wait_timeout may only expire
        # the park when NO auto-resume can still save the unit. While a sweep
        # grant is pending, the deadline extends to parked + auto_resume_after
        # + one grace window — the sweep's resume broadcast wakes this wait
        # the moment it fires, so the extension only matters if the sweep
        # never comes (reaper dead / supervisor disposed).
        def resume_deadline(timeout)
          base = mono_now + timeout
          return base unless auto_resume_pending?

          [base, @parked_at.to_f + auto_resume_after_seconds + AUTO_RESUME_GRACE_SECONDS].max
        end

        # Eligibility as the pause holder sees it: enabled (positive delay and
        # cap), the per-instance cap not yet spent, and budget to fund another
        # step. Frozen while the unit stays parked — anything that would move
        # these (resume!, grant_budget!) also leaves :paused_error.
        def auto_resume_pending?
          after = auto_resume_after_seconds
          max_resumes = max_auto_resumes
          after.positive? && max_resumes.positive? && @auto_resumes < max_resumes && !@budget.exhausted?
        end

        # Diagnosable expiry (issue #800): the halt narrates through
        # last_error (Narration.state_note "halted after Ns"), so the verdict
        # rides there — "no auto-resume configured", "auto-resume exhausted",
        # or withheld-for-budget are distinguishable after the fact.
        def expire_error_pause!(timeout)
          transition!(:failed)
          @last_error = "#{@last_error} (error-pause expired after #{timeout}s: #{pause_expiry_reason})"
          @unit&.sync_state!
        end

        def pause_expiry_reason
          if auto_resume_after_seconds <= 0 || max_auto_resumes <= 0
            "no auto-resume configured (subagents.auto_resume_after = #{auto_resume_after_seconds})"
          elsif @auto_resumes >= max_auto_resumes
            "auto-resume exhausted (#{@auto_resumes} of #{max_auto_resumes} automatic resumes)"
          elsif @budget.exhausted?
            "auto-resume withheld (budget cannot fund another step)"
          else
            "auto-resume configured but the sweep did not resume the unit within the grace window"
          end
        end

        def coerce_positive_timeout(raw)
          return nil if raw.nil? || raw == true || raw == false

          val = Float(raw)
          val.finite? && val.positive? ? val : nil
        rescue ArgumentError, TypeError
          nil
        end

        def auto_resume_after_seconds
          raw = Rubik::Config.get(@config, "subagents.auto_resume_after", 0)
          return 0.0 if raw.nil? || raw == true || raw == false

          val = Float(raw)
          val.finite? && val >= 0.0 ? val : 0.0
        rescue ArgumentError, TypeError
          0.0
        end

        def max_auto_resumes
          raw = Rubik::Config.get(@config, "subagents.max_auto_resumes", 3)
          return 3 if raw.nil? || raw == true || raw == false

          val = Integer(raw)
          val >= 0 ? val : 3
        rescue ArgumentError, TypeError
          3
        end

        def mono_now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      end
    end
  end
end
