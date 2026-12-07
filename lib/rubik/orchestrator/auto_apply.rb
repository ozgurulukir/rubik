# frozen_string_literal: true

require_relative "../errors"
require_relative "../log"
require_relative "subagent/notices"
require_relative "../storage/layout"

module Rubik
  module Orchestrator
    # Deep module (2026-09-22 review card 2): the ONE home for the buffer
    # auto-apply policy. Eight call sites carried private spellings of the
    # same decision (StepExecutor x3, subagent StepRunner x2, Supervisor
    # completion, REPL !test/!sh) and drifted: the supervisor ignored
    # buffer.auto_apply, subagent finish ignored on_finish, both subagent
    # sites swallowed apply failures (tests could silently run on stale
    # disk), the subagent steps skipped the AST sync, and the copy
    # diverged ("file(s)" vs "modified file(s)").
    #
    #   owns   : the trigger vocabulary and decision table (mode x subagent
    #            flag x tool class), the canonical apply+sync effect, the
    #            failure-notice channel, config keys/defaults, and the REPL
    #            copy vocabulary
    #   leaves : the transport at each site (on_step event, event bus, IO),
    #            which buffer instance is applied, the branch-workspace
    #            fact, and branch merge semantics (Supervisor)
    #
    # Subagent state never enters this module (stateless-over-owner,
    # docs/explanation/architecture.md §2): config and trigger symbols in, booleans and
    # strings out.
    module AutoApply
      MODE_KEY = "buffer.auto_apply"           # config/defaults.rb: "manual"
      FLAG_KEY = "subagents.auto_apply_buffer" # config/defaults.rb: true

      # Defensive defaults for config-less hosts (tests, embedded). The
      # flag default deliberately diverges from defaults.rb's true: a nil
      # config reads as OFF so a config-less Supervisor never writes disk
      # (the merge-without-apply pin, test_subagent_orchestration.rb).
      # Pinned by name in test_auto_apply_policy.rb — do not "unify".
      DEFAULT_MODE = "manual"
      DEFAULT_FLAG = false

      TEST_CLASS_TOOLS = ["run_command", "run_tests", "test", "lint"].freeze

      # Trigger -> modes that fire it. on_test fires at finish on purpose:
      # the mode ladder ends every turn flushed (historical StepExecutor
      # semantics, preserved by the 2026-09-22 reconciliation). completion
      # mirrors finish for the supervisor's post-merge moment.
      TRIGGER_MODES = {
        pre_execution: ["on_test", "always"],
        finish: ["on_finish", "on_test", "always"],
        completion: ["on_finish", "on_test", "always"],
        post_tool: ["always"]
      }.freeze

      module_function

      # THE decision. subagent: true composes the subagents flag: flag on
      # enables every trigger; otherwise the mode decides per trigger.
      # tool classifies :pre_execution (nil = the caller already
      # established the test-class context, e.g. REPL !test/!sh). mode:
      # overrides config resolution entirely — the StepExecutor injection
      # seam (its tests pass explicit modes positionally).
      def apply?(config, trigger:, subagent: false, tool: nil, mode: nil)
        return false if Rubik::Storage::Layout.config_get(config, "buffer.model_can_apply", true) == false

        return false if trigger == :pre_execution && !tool.nil? && !test_class_tool?(tool)

        resolved = mode || (subagent && subagent_flag_on?(config) ? "always" : self.mode(config))
        fires?(resolved, trigger)
      end

      # Pure predicate on a resolved mode string.
      def fires?(mode, trigger)
        TRIGGER_MODES.fetch(trigger).include?(mode.to_s.downcase)
      end

      # Raised when the disk apply succeeded but the context/AST index sync
      # failed — the message says the changes ARE on disk so nobody
      # "recovers" by re-applying a clean buffer.
      class SyncFailedError < Rubik::Error; end

      # Canonical effect: apply the dirty buffer, then sync context/AST
      # unless nothing was applied. Errors PROPAGATE (the main path
      # contract); subagent callers rescue-and-report via report_failure.
      # `scope:` (incident 2026-12-06) restricts the flush to the paths one
      # owner staged, so a subagent's auto-apply cannot commit a sibling's
      # half-finished work. The positional 2-arity contract is unchanged:
      # `scope: nil` is the historical whole-buffer flush.
      def apply_and_sync(buffer_manager, shell, scope: nil)
        # Unscoped callers keep the exact historical 2-arity protocol — plain
        # `dirty?` / `apply!` with no keywords — so existing doubles and the
        # operator paths stay byte-for-byte unchanged.
        return [] unless scope ? buffer_manager&.dirty?(scope: scope) : buffer_manager&.dirty?

        applied = scope ? buffer_manager.apply!(scope: scope) : buffer_manager.apply!
        begin
          shell&.sync_context_and_ast(applied) unless applied.empty?
        rescue StandardError => e
          raise SyncFailedError, "index sync failed (changes ARE on disk): #{e.class}: #{e.message}"
        end
        applied
      end

      # Report-don't-swallow channel for the subagent paths. The trigger
      # folds into reason; the cap keeps diagnostic color while preserving
      # the TAIL — OS error messages carry the file path at the end, and a
      # head-cut amputates exactly the actionable part. A failure channel
      # must be the most defensive code on the path it protects: an emit
      # that itself raises degrades to warn — raising here (from inside a
      # caller's rescue) would mask the original apply error and, on the
      # supervisor completion path, kill the COMPLETED_EVENT protocol.
      REASON_CAP = 120

      def report_failure(event_bus, id:, role:, state:, trigger:, reason:)
        reason = capped_reason("#{trigger}: #{reason}")
        begin
          if event_bus.respond_to?(:emit)
            Subagent::Notices.emit(event_bus, Subagent::Notices::AUTO_APPLY_FAILED_EVENT,
                                   { id: id, role: role, state: state.to_s, reason: reason })
          else
            Rubik::Log.warn(:orchestrator, "[AutoApply] subagent '#{id}' auto-apply (#{trigger}) failed: #{reason}")
          end
        rescue StandardError => e
          Rubik::Log.warn(:orchestrator, "[AutoApply] subagent '#{id}' auto-apply (#{trigger}) failed: #{reason} " \
                                         "(notice emit also failed: #{e.class}: #{e.message})")
        end
      end

      # apply! does not raise on an external-modification conflict — it
      # skips the file and records it — but a skip means the next run_tests
      # executes against disk that lacks the buffered edit: the same
      # stale-disk failure report_failure exists for. Call immediately
      # after apply_and_sync; the post-apply dirty? check distinguishes "a
      # skip just happened" from "buffer was already clean" (apply! rewrites
      # last_conflicts on every run).
      def report_conflicts(event_bus, buffer_manager, id:, role:, state:, trigger:)
        return unless buffer_manager&.dirty?

        conflicts = buffer_manager.respond_to?(:last_conflicts) ? Array(buffer_manager.last_conflicts) : []
        return if conflicts.empty?

        report_failure(event_bus, id: id, role: role, state: state, trigger: trigger,
                                  reason: "conflict skipped: #{conflicts.join(', ')}")
      end

      # -- copy vocabulary (the one home for auto-apply words) ------------

      def applied_line(count, phase)
        "[Rubik::Buffer] Auto-applied #{count} modified file(s) before #{phase}."
      end

      def unapplied_warning(subject)
        "⚠️ [Rubik::Buffer] Notice: Unapplied buffer changes exist. #{subject} run against files on disk."
      end

      # -- one defensive spelling each (replaced eight) -------------------

      def mode(config)
        Rubik::Storage::Layout.config_get(config, MODE_KEY, DEFAULT_MODE).to_s.downcase
      end

      def subagent_flag_on?(config)
        Rubik::Storage::Layout.config_get(config, FLAG_KEY, DEFAULT_FLAG) == true
      end

      def test_class_tool?(canonical_name)
        TEST_CLASS_TOOLS.include?(canonical_name.to_s)
      end

      def capped_reason(reason)
        reason = reason.to_s
        reason.length > REASON_CAP ? reason[-REASON_CAP..] : reason
      end

      private_class_method :capped_reason
    end
  end
end
