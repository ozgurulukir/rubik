# frozen_string_literal: true

module Rubik
  module Runtime
    # Completion watching and per-task scope close-out for TaskManager
    # (issue #763 extraction). Mixed into TaskManager; the mixin reads the
    # manager's own @monitor / @tasks state and its resolve_init.
    #
    #   owns   : the completion watcher thread policy — finalize status under
    #            the monitor, prune the retention ring, sync the Init unit,
    #            and dispose the manager-created per-task scope when no Init
    #            unit owns it
    #   leaves : spawn/kill/retention policy owned by TaskManager, and the
    #            reap-driven scope disposal owned by Kernel::Init#reap_dead_units!
    module TaskWatchers
      private

      # Watch to completion, finalize status, sync state, dispose the
      # manager-owned scope when no Init unit owns it, and close stdin.
      def spawn_completion_watcher(task, stdin, wait_thr, target_ctx, owned_scope: false)
        Thread.new do
          status = wait_thr.value
          # Issue #785: resolve the owning Init once; the second lookup could
          # disagree with the first and disposed a scope Init still owns.
          init = resolve_init(target_ctx)
          @monitor.synchronize do
            if task.status == :running
              task.exit_code = status.exitstatus
              task.status = status.success? ? :completed : :failed
              task.ended_at = Time.now
            end
            TaskRetention.prune!(@tasks)
          end
          init&.get(task.id)&.sync_state!
          # Issue #763: with no Init configured (the bare-construction path)
          # nothing ever reaps the per-task scope — every completed task used
          # to leave one undisposed child context and its dead kill inverse
          # on the parent for the session's lifetime. When an Init unit owns
          # the task, Kernel::Init#reap_dead_units! disposes the scope by
          # contract and the watcher stays hands-off.
          dispose_completed_scope(task, target_ctx) if owned_scope && init.nil?
        rescue StandardError => e
          Rubik::Log.warn(:runtime, "Task #{task.id} completion watcher failed: #{e.class}: #{e.message}")
        ensure
          begin; stdin.close unless stdin.closed?; rescue IOError; nil; end
        end
      end

      # Terminal task, manager-created scope: run the LIFO inverses (the kill
      # inverse is a no-op by then) and prune the child from its parent.
      def dispose_completed_scope(task, target_ctx)
        return unless target_ctx.respond_to?(:dispose) && !target_ctx.disposed?

        target_ctx.dispose
      rescue StandardError => e
        Rubik::Log.warn(:runtime, "task #{task.id} scope dispose failed: #{e.class}: #{e.message}")
      end
    end
  end
end
