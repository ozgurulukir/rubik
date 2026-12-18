# frozen_string_literal: true

require_relative "../log"
require_relative "../coeffects"
require_relative "../storage/layout"

module Rubik
  module REPL
    # Issue #1026: foreground task cancellation and spinner teardown. Self
    # stays the Shell; the cancellation token is a local handed in by the
    # turn orchestrator. Included by InputExecution.
    module TurnCancellation
      # Bounded grace period for foreground cancellation; invalid config falls
      # back to the default so owned work never gets a zero deadline (issue #1012).
      CANCEL_TIMEOUT_DEFAULT = 2.0
      CANCEL_TIMEOUT_MIN = 0.05
      CANCEL_TIMEOUT_MAX = 30.0

      # Distinct from "nothing to cancel": a failed request may leave work alive.
      CANCELLATION_FAILED = Object.new.freeze

      def normalize_cancel_timeout(value)
        seconds = Float(value)
        return seconds.clamp(CANCEL_TIMEOUT_MIN, CANCEL_TIMEOUT_MAX) if seconds.finite?

        default_cancel_timeout(value)
      rescue ArgumentError, TypeError
        default_cancel_timeout(value)
      end

      def default_cancel_timeout(value)
        Rubik::Log.warn_once(value.inspect, :repl, "[rubik] invalid subagents.cancel_timeout #{value.inspect}; using #{CANCEL_TIMEOUT_DEFAULT}s")
        CANCEL_TIMEOUT_DEFAULT
      end

      def cancel_foreground_task!(task)
        supervisor = Rubik::Coeffects.get(@runtime_manager&.context, Rubik::Coeffects::SUBAGENT_SUPERVISOR)
        return nil unless task && supervisor.respond_to?(:cancel_owned)

        configured = Rubik::Storage::Layout.config_get(@config, "subagents.cancel_timeout", CANCEL_TIMEOUT_DEFAULT)
        supervisor.cancel_owned(task, timeout: normalize_cancel_timeout(configured))
      rescue StandardError => e
        Rubik::Log.warn(:repl, "[rubik] task cancellation failed: #{e.class}: #{e.message}")
        CANCELLATION_FAILED
      end

      # The UI's two truths (issue #125): an interrupt with nothing owned is an
      # interrupted WAIT; one with owned work is a cancelled TASK TREE — and
      # remaining work is named, so an incomplete cleanup is never silent.
      def task_cancellation_lines(outcome)
        return ["⚠️ [Rubik] Task cancellation failed — owned tasks may still be running."] if outcome.equal?(CANCELLATION_FAILED)
        return ["⏸️  [Rubik] Wait interrupted (^C) — no linked subagents to cancel."] unless outcome&.any?

        line = "🛑 [Rubik] Task tree cancelled (^C): #{outcome.stopped.size} linked subagents stopped"
        line << ", #{outcome.queued_cancelled.size} queued jobs cancelled" unless outcome.queued_cancelled.empty?
        if outcome.complete?
          line << "; cleanup completed."
        else
          remaining = outcome.remaining.map { |r| "#{r[:id]}:#{r[:state]}" }.join(", ")
          line << "; cleanup INCOMPLETE — remaining: #{remaining}."
        end
        [line]
      end

      # Shared spinner teardown. Cleanup must never mask the in-flight
      # exception (AGENTS.md §5): a spinner whose tick thread died holding
      # the mutex raises ThreadError from synchronize — report it to stderr
      # and continue so the real failure surfaces.
      def kill_spinner!(spinner)
        spinner&.kill
      rescue StandardError => e
        Rubik::Log.warn(:repl, "[rubik] spinner cleanup failed: #{e.class}: #{e.message}")
      end

      # Command-dispatch spinner cleanup (both branches).
      def kill_command_spinner!
        kill_spinner!(@ui_renderer&.spinner)
      end
    end
  end
end
