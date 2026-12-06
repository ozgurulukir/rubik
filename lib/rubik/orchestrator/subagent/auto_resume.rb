# frozen_string_literal: true

require_relative "../../storage/layout"

module Rubik
  module Orchestrator
    module Subagent
      # Supervisor-plane auto-resume (issue #800): a unit parked in
      # :paused_error is resumed by a bounded, configurable sweep instead of
      # expiring to :failed on the bare error_wait_timeout sleep. Off by
      # default — subagents.auto_resume_after = 0 keeps today's explicit-only
      # resume contract and arms NO thread. When enabled, a single reaper
      # thread owned by the supervisor ticks the sweep; shutdown_all stops it
      # (bounded join + kill — Ruby has no public daemonize for a live
      # thread, so the reaper rides the same ownership contract as the
      # instance worker threads: it lives and dies with the supervisor's
      # shutdown/dispose path).
      module AutoResumeSupervisor
        # Reaper cadence: coarse enough to be noise at rest, short enough
        # that a parked unit is picked up near its auto_resume_after
        # deadline (Instance extends its wait by AUTO_RESUME_GRACE_SECONDS
        # to absorb tick slack).
        SWEEP_TICK_SECONDS = 1.0

        # One bounded sweep pass: select parked-on-error units that are due
        # (Instance#auto_resume_candidate? owns parked-since, the
        # per-instance max_auto_resumes cap and the budget gate), resume
        # them, and wake the wait plane. Returns the resumed ids. Safe to
        # call directly (tests, future seams) as well as from the reaper.
        def auto_resume_sweep
          after = Rubik::Storage::Layout.config_get(@config, "subagents.auto_resume_after", 0).to_f
          max_resumes = Rubik::Storage::Layout.config_get(@config, "subagents.max_auto_resumes", 3).to_i
          return [] unless after.positive? && max_resumes.positive?

          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          due = @monitor.synchronize do
            @instances.values.select do |inst|
              inst.respond_to?(:auto_resume_candidate?) &&
                inst.auto_resume_candidate?(after: after, max_resumes: max_resumes, now: now)
            end
          end
          resumed = due.filter_map { |inst| inst.resume!(auto: true) ? inst.id : nil }
          notify_wait! unless resumed.empty?
          resumed
        end

        # Explicit resume entry point (operator tool / REPL / kernel): report
        # the units that could NOT be resumed honestly (#810 item 3) — a park
        # that expired to :failed (or died) between the parked? select and
        # its resume! lands in :expired instead of being silently dropped,
        # and the resumed count never includes a silent no-op.
        def resume_all
          report = { resumed: [], expired: [] }
          @monitor.synchronize do
            @instances.values.select(&:parked?).each do |inst|
              if inst.resume!
                report[:resumed] << inst.id
              elsif inst.terminal?
                report[:expired] << inst.id
              end
            end
          end
          notify_wait! unless report[:resumed].empty?
          report
        end

        private

        # Single reaper thread owned by the supervisor. Armed at construction
        # only when auto-resume is configured on (default 0 = no thread at
        # all, so a runtime config flip needs the next supervisor). Sleep
        # runs in small increments against a stop flag so shutdown_all never
        # waits more than one increment.
        def start_auto_resume_reaper!
          @sweep_stop = false
          after = Rubik::Storage::Layout.config_get(@config, "subagents.auto_resume_after", 0).to_f
          max_resumes = Rubik::Storage::Layout.config_get(@config, "subagents.max_auto_resumes", 3).to_i
          return unless after.positive? && max_resumes.positive?

          @auto_resume_thread = Thread.new do
            until @sweep_stop
              sleep_reaper_tick
              auto_resume_sweep unless @sweep_stop
            end
          end
          @auto_resume_thread.name = "rubik-subagent-auto-resume"
        end

        def stop_auto_resume_reaper!
          thread = @monitor.synchronize do
            @sweep_stop = true
            @auto_resume_thread
          end
          return unless thread

          thread.join(SWEEP_TICK_SECONDS * 2)
          thread.kill if thread.alive?
          @auto_resume_thread = nil
        end

        def sleep_reaper_tick
          increment = 0.2
          elapsed = 0.0
          while elapsed < SWEEP_TICK_SECONDS && !@sweep_stop
            sleep(increment)
            elapsed += increment
          end
        end
      end
    end
  end
end
