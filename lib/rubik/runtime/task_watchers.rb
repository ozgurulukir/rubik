# frozen_string_literal: true

require_relative "../errors" unless defined?(Rubik::Error)
require_relative "../config_reader" unless defined?(Rubik::Config) && Rubik::Config.respond_to?(:get_int)
require_relative "../coeffects" unless defined?(Rubik::Coeffects)

module Rubik
  module Runtime
    # Refusal raised by TaskManager#start when the running-task cap
    # (tasks.max_running, issue #1385) is already reached.
    class TaskLimitExceededError < Rubik::Error; end

    # Completion watching and per-task scope close-out for TaskManager
    # (issue #763 extraction). Mixed into TaskManager; the mixin reads the
    # manager's own @monitor / @tasks state and its resolve_init.
    #
    #   owns   : post-spawn wiring (collector threads, completion watcher,
    #            kill inverse, Init registration, rollback on failure) and
    #            the completion watcher thread policy — finalize status under
    #            the monitor, prune the retention ring, sync the Init unit,
    #            and dispose the manager-created per-task scope when no Init
    #            unit owns it
    #   leaves : spawn/kill/retention policy owned by TaskManager (the
    #            resilient kill_all loop lives here beside the shutdown
    #            signal), and the reap-driven scope disposal owned by
    #            Kernel::Init#reap_dead_units!
    module TaskWatchers
      # Issue #1385: fallback cap when no config is reachable from the
      # manager (bare construction, tests without a provided CONFIG). The
      # injected @config and the CONFIG coeffect win when present.
      DEFAULT_MAX_RUNNING = 8

      # Issue #1383: completion-signal wait bounds (seconds).
      DEFAULT_WAIT_TIMEOUT = 60.0
      MAX_WAIT_TIMEOUT = 600.0

      private

      # Atomically reserve a running slot under @monitor (issue #1385 race
      # fix). Counting registered tasks alone is not enough: a start that
      # passed the check but had not spawned/registered yet was invisible to
      # concurrent starts, which could race past the cap. The reservation
      # is counted alongside running tasks until TaskManager converts it on
      # registration (convert_reserved_slot_locked) or releases it from its
      # ensure block when any pre-registration step (scope extend, spawn,
      # assembly) fails and rolls back. A refusal raises before any spawn
      # or per-task scope creation, so it leaves nothing behind.
      def reserve_running_slot!(ctx)
        cap = max_running_cap(ctx)
        @monitor.synchronize do
          running = running_task_count_locked
          next @reserved_slots = (@reserved_slots || 0) + 1 if running < cap

          raise TaskLimitExceededError,
                "Cannot start task because #{running} tasks are already running (limit #{cap}). To fix, kill or wait for one."
        end
      end

      # Back-compat name for reserve_running_slot! (in-flight slot, not a
      # momentary check): kept so any caller from the first #1385 cut that
      # still calls enforce_running_cap! gets the atomic reservation.
      alias enforce_running_cap! reserve_running_slot!

      # Release a reservation that was never converted by registration.
      # Idempotent for a zero counter so a stray double-release (e.g. a
      # rollback path that already converted the slot) cannot go negative.
      def release_running_slot
        @monitor.synchronize { decrement_reserved_slots_locked }
      end

      # Running tasks plus in-flight reservations. Caller must hold @monitor.
      def running_task_count_locked
        @tasks.count { |_id, task| task.running? } + (@reserved_slots || 0)
      end

      # Convert a reservation into the registered task it paid for. Caller
      # must hold @monitor and register the task in the same block, so the
      # slot is never double-counted or momentarily lost.
      def convert_reserved_slot_locked
        decrement_reserved_slots_locked
      end

      def decrement_reserved_slots_locked
        @reserved_slots = (@reserved_slots || 0) - 1 if (@reserved_slots || 0).positive?
      end

      # Cap resolution mirrors resolve_init: an explicitly injected config
      # wins, then the CONFIG coeffect on the start's context chain, then
      # the issue-default. A non-positive cap (schema validation forbids
      # < 1, but duck-typed/injected configs can still supply one) falls
      # back to the default rather than disabling enforcement.
      def max_running_cap(ctx)
        cfg = @config || (ctx.respond_to?(:get) ? Rubik::Coeffects.get(ctx, Rubik::Coeffects::CONFIG) : nil)
        cap = Rubik::Config.get_int(cfg, "tasks.max_running", DEFAULT_MAX_RUNNING)
        cap.positive? ? cap : DEFAULT_MAX_RUNNING
      end

      # Issue #1383: park on the completion cond until the task turns terminal
      # (watcher finalize, kill, or dispose broadcast under @monitor), until
      # shutdown, or until the deadline expires — a timeout returns the
      # still-running task and never raises. The shutdown predicate guarantees
      # no caller re-parks up to its 600s deadline after dispose (e.g. when a
      # sibling's kill_tree raised and left this task :running), while a task
      # already terminal after shutdown still returns via the normal path.
      # The Task object is captured under the monitor so retention pruning
      # cannot hide a task that completed while its waiter was parked.
      # Callers must not hold @monitor; wait synchronizes internally.
      def await_task_completion(task_id, timeout)
        seconds = validate_wait_timeout(timeout)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
        @monitor.synchronize do
          task = @tasks[task_id.to_s]
          unless task
            raise Rubik::Error,
                  "Cannot wait for task '#{task_id}' because it is not registered. To fix, check the id or call list to see tracked tasks."
          end

          cond = completion_cond
          while task.running? && !@shutdown
            remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            break if remaining <= 0

            cond.wait(remaining)
          end
          task
        end
      end

      # Issue #1383: called from dispose's ensure so every parked or
      # subsequent waiter exits without waiting for its timeout. Operational
      # kill_all never sets @shutdown.
      def signal_shutdown
        @monitor.synchronize do
          @shutdown = true
          completion_cond.broadcast
        end
      end

      # Issue #1383: attempt every sibling kill even when one raises (so a
      # single kill_tree failure cannot strand the rest), log each failure,
      # and re-raise the first error to preserve dispose's raise contract.
      # Lives beside signal_shutdown so teardown failure isolation and wakeup
      # stay coupled.
      def terminate_all_tasks
        first_error = nil
        @monitor.synchronize do
          @tasks.dup.each_key do |id|
            kill(id)
          rescue StandardError => e
            Rubik::Log.warn(:runtime, "task #{id} kill failed: #{e.class}: #{e.message}")
            first_error ||= e
          end
        end
        raise first_error if first_error

        self
      end

      # Lazily created under @monitor on first use; all broadcast sites run
      # under @monitor so waiters cannot miss a transition (lost-wakeup free).
      def completion_cond
        @completion_cond ||= @monitor.new_cond
      end

      def validate_wait_timeout(timeout)
        seconds = coerce_wait_timeout(timeout)
        unless seconds
          raise ArgumentError,
                "Cannot wait for task because timeout #{timeout.inspect} is invalid. To fix, pass a finite number of seconds >= 0 (default 60, max 600)."
        end

        [seconds, MAX_WAIT_TIMEOUT].min
      end

      def coerce_wait_timeout(timeout)
        value = timeout.nil? ? DEFAULT_WAIT_TIMEOUT : Float(timeout)
        value.finite? && value >= 0 ? value : nil
      rescue ArgumentError, TypeError
        nil
      end

      # Wire a registered task's collectors, completion watcher, context
      # dispose inverse, and Init unit (issue #1387 extraction from
      # TaskManager#start). A wiring failure rolls back the task and its
      # per-task scope, then re-raises the ORIGINAL error.
      def wire_task_watchers(task, stdout, stderr, ring_buf, stdin, wait_thr, target_ctx, owned_scope: false)
        task.collector_threads = spawn_collector_threads(stdout, stderr, ring_buf)
        spawn_completion_watcher(task, stdin, wait_thr, target_ctx, owned_scope: owned_scope)
        target_ctx.on_dispose { kill(task.id) } if target_ctx.respond_to?(:on_dispose)
        effective_init = resolve_init(target_ctx)
        effective_init&.register(Rubik::Kernel::ProcessUnit.new(task, task_manager: self, context: target_ctx))
      rescue StandardError => e
        rollback_failed_start(target_ctx, task.id, e, owned_scope: owned_scope)
        raise e
      end

      def spawn_collector_threads(stdout, stderr, ring_buf)
        [collector_thread(stdout, ring_buf), collector_thread(stderr, ring_buf)]
      end

      def collector_thread(io, ring_buf)
        Thread.new do
          io.each_line do |line|
            ring_buf.push(line.chomp)
          end
        rescue IOError
          nil
        ensure
          begin; io.close unless io.closed?; rescue IOError; nil; end
        end
      end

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
              completion_cond.broadcast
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
