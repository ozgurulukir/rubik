# frozen_string_literal: true

require "open3"
require "monitor"
require "time"
require_relative "../log"
require_relative "../platform"
require_relative "task_registry"
require_relative "task_retention"
require_relative "task_watchers"
require_relative "../security/guard" unless defined?(Rubik::Security::Guard)
require_relative "../redactor" unless defined?(Rubik::Redactor)

module Rubik
  module Runtime
    # Bounded ring buffer for child stdout/stderr (Plan 93), redacted at push (#586).
    class RingBuffer
      MAX_LINE_BYTES = 64 * 1024 # byte cap per line (scrub re-validates cut chars)
      attr_reader :capacity

      def initialize(capacity = 500)
        @capacity = [capacity.to_i, 1].max
        @buffer = []
        @monitor = Monitor.new
      end

      def push(line)
        text = line.to_s
        text = text.byteslice(0, MAX_LINE_BYTES).scrub if text.bytesize > MAX_LINE_BYTES
        clean = Rubik::Redactor.redact(text)
        @monitor.synchronize do
          @buffer << clean
          @buffer.shift while @buffer.size > @capacity
        end
        self
      end
      alias << push

      def tail(count = 50)
        @monitor.synchronize do
          limit = [count.to_i, 0].max
          @buffer.last(limit)
        end
      end

      def lines
        @monitor.synchronize { @buffer.dup }
      end

      def size
        @monitor.synchronize { @buffer.size }
      end

      def empty?
        @monitor.synchronize { @buffer.empty? }
      end

      def clear
        @monitor.synchronize { @buffer.clear }
      end
    end

    # Managed child process representation with lifecycle status and buffers.
    Task = Struct.new(
      :id, :command, :pid, :started_at, :ended_at, :status, :exit_code,
      :ring_buffer, :stdin_io, :wait_thread, :collector_threads, :pid_identity,
      keyword_init: true
    ) do
      def running?
        status == :running
      end

      def uptime
        ((ended_at || Time.now) - started_at).to_f
      end

      def to_h
        {
          id: id, command: command, pid: pid, started_at: started_at,
          ended_at: ended_at, status: status, exit_code: exit_code,
          uptime_seconds: uptime.round(2)
        }
      end
    end

    # Manages async background processes with deadlock-immune streaming.
    class TaskManager
      include TaskWatchers

      attr_reader :guard, :context, :root_dir, :max_buffer_lines, :config
      attr_accessor :init

      def self.register_instance(mgr)
        TaskRegistry.register(mgr)
      end

      def self.unregister_instance(mgr)
        TaskRegistry.unregister(mgr)
      end

      def initialize(guard: nil, context: nil, root_dir: Dir.pwd, max_buffer_lines: 500, init: nil, config: nil)
        @tasks = {}
        @task_counter = 0
        @monitor = Monitor.new
        @shutdown = false # issue #1383: set under @monitor in dispose's ensure
        # Fail-closed fallback (house pattern): a bare construction must never
        # leave the popen3 sink unguarded — a fresh Guard still blocks
        # dangerous/unclassifiable commands, it only lacks the operator
        # allowlist of the injected session guard.
        @guard = guard || Rubik::Security::Guard.new
        @context = context
        @context_dispose_handle = nil
        @root_dir = File.expand_path(root_dir)
        @max_buffer_lines = max_buffer_lines
        @init = init
        @config = config # issue #1385: tasks.max_running source; nil = coeffect chain, then default
        self.class.register_instance(self)
        bind_context(@context)
      end

      def context=(ctx)
        unbind_context
        @context = ctx
        bind_context(@context)
      end

      def start(command, chdir: @root_dir, ctx: nil)
        cmd_str = command.to_s.strip
        raise ArgumentError, "Command cannot be empty" if cmd_str.empty?

        @guard.verify_command_safety!(cmd_str, chdir: chdir)

        # Each task gets its own child context (never the shared root, which
        # reap_dead_units! would tear down). Watcher disposes it (#763).
        parent_ctx = ctx || @context
        # Issue #1385: atomically reserve a running slot before any spawn or
        # per-task scope creation. The reservation is converted when the
        # task registers below and released by the ensure if any step in
        # between (scope extend, spawn, assembly, wiring, rollback) fails,
        # so concurrent starts cannot race past the cap and a failed start
        # cannot leak a slot.
        reserve_running_slot!(parent_ctx)
        slot_reserved = true
        begin
          owned_scope = parent_ctx.is_a?(Rubik::Runtime::Context)
          target_ctx = owned_scope ? parent_ctx.extend : parent_ctx

          task_id = next_task_id
          ring_buf = RingBuffer.new(@max_buffer_lines)
          # Deliberately not Platform.popen_capture (#444): that core is sync
          # drain-to-string; this spawn is async — stdin open for send_input,
          # readers stream into the RingBuffer, completion watched by a thread.
          stdin, stdout, stderr, wait_thr = open_task_pipes(cmd_str, chdir, target_ctx, owned_scope: owned_scope)
          task = build_running_task(task_id, cmd_str, stdin, wait_thr, ring_buf, target_ctx, owned_scope: owned_scope)

          # Register before wiring: kill/kill_all/at_exit and the on_dispose
          # inverse need the handle. Ids are monotonic, so the inverse is exact.
          # Convert the reservation in the same critical section so the slot
          # is neither double-counted nor momentarily free.
          @monitor.synchronize do
            @tasks[task.id] = task
            slot_reserved = false
            convert_reserved_slot_locked
          end

          wire_task_watchers(task, stdout, stderr, ring_buf, stdin, wait_thr, target_ctx, owned_scope: owned_scope)

          task
        ensure
          # Pre-registration failures (extend / spawn / assembly) reach here
          # with slot_reserved still true and no registered task to count;
          # post-registration wiring failures already converted the slot and
          # the task is killed by rollback, so its terminal status frees it.
          release_running_slot if slot_reserved
        end
      end

      def list
        @monitor.synchronize { @tasks.values.dup }
      end

      def get(task_id)
        @monitor.synchronize { @tasks[task_id.to_s] }
      end
      alias [] get

      def status(task_id)
        task = get(task_id)
        task&.to_h
      end

      # Issue #1383: wait for a task to reach a terminal state without polling.
      # Returns the task on terminal state, or the still-running task on timeout
      # or after shutdown. Callers must not hold @monitor themselves: wait
      # synchronizes internally and parks on its condition variable.
      def wait(task_id, timeout: DEFAULT_WAIT_TIMEOUT)
        await_task_completion(task_id, timeout)
      end

      def logs(task_id, tail: 50)
        task = get(task_id)
        task&.ring_buffer&.tail(tail)
      end

      # Resolve stdin under the monitor but write OUTSIDE it: a full pipe
      # buffer would otherwise deadlock kill/status/logs and the at_exit sweep.
      # Platform.write_until turns a never-reading child into a false return.
      SEND_INPUT_TIMEOUT = 5.0

      def send_input(task_id, input)
        io = @monitor.synchronize do
          task = @tasks[task_id.to_s]
          return false unless task && task.status == :running && task.stdin_io && !task.stdin_io.closed?

          task.stdin_io
        end

        text = input.to_s
        text += "\n" unless text.end_with?("\n")
        Rubik::Platform.write_until(io, text, timeout: SEND_INPUT_TIMEOUT)
        io.flush
        true
      rescue IOError, Errno::EPIPE, Errno::EINTR
        false
      end

      def kill(task_id)
        @monitor.synchronize do
          task = @tasks[task_id.to_s]
          return false unless task

          if task.status == :running
            task.status = :killed
            task.ended_at = Time.now
            completion_cond.broadcast
            begin
              task.stdin_io&.close unless task.stdin_io&.closed?
            rescue IOError
              nil
            end
            Rubik::Platform.kill_tree(task.pid, identity: task.pid_identity) if task.pid
          end
          TaskRetention.prune!(@tasks)
          true
        end
      end

      # kill_all is operational: the manager stays registered for children it
      # may still start. Only dispose releases it from the exit sweep (#1010).
      def kill_all
        terminate_all_tasks
      end

      def dispose
        kill_all
      ensure
        signal_shutdown
        unbind_context
        self.class.unregister_instance(self)
      end

      private

      def next_task_id
        id = nil
        @monitor.synchronize do
          @task_counter += 1
          id = "task-#{@task_counter}"
        end
        id
      end

      # Open the child's stdio pipes; a spawn failure rolls back the fresh
      # per-task context (nothing was spawned, so there is no process to
      # kill) and re-raises the original error.
      def open_task_pipes(cmd_str, chdir, target_ctx, owned_scope: false)
        Rubik::Platform::Spawn.validate_chdir!(chdir, context: "background task")
        stdin, stdout, stderr, wait_thr = Open3.popen3(Rubik::Platform.credential_free_env, cmd_str, chdir: chdir)
        [stdin, stdout, stderr, wait_thr]
      rescue StandardError => e
        rollback_failed_start(target_ctx, nil, e, owned_scope: owned_scope)
        raise e
      end

      # The spawn succeeded but the task is NOT yet registered, so nothing
      # (kill, kill_all, at_exit) can reach the child yet. Any failure in
      # this window must kill the spawned process directly before rolling
      # back the context, or the child leaks as an unmanaged orphan.
      def build_running_task(task_id, cmd_str, stdin, wait_thr, ring_buf, target_ctx, owned_scope: false)
        pid_identity = Rubik::Platform.process_identity(wait_thr.pid)
        stdin.binmode if stdin.respond_to?(:binmode)
        stdin.sync = true if stdin.respond_to?(:sync=)
        Task.new(
          id: task_id, command: cmd_str, pid: wait_thr.pid, pid_identity: pid_identity,
          started_at: Time.now, ended_at: nil, status: :running, exit_code: nil,
          ring_buffer: ring_buf, stdin_io: stdin, wait_thread: wait_thr, collector_threads: []
        )
      rescue StandardError => e
        begin
          Rubik::Platform.kill_tree(wait_thr.pid, identity: pid_identity)
        rescue StandardError => kill_error
          Rubik::Log.warn(:runtime, "failed to kill orphaned task child #{wait_thr.pid}: " \
                                    "#{kill_error.class}: #{kill_error.message}")
        end
        rollback_failed_start(target_ctx, nil, e, owned_scope: owned_scope)
        raise e
      end

      # Collector threads, completion watching, and post-spawn wiring live in
      # TaskWatchers (issues #763, #1387).

      def resolve_init(target_ctx)
        return @init if @init
        return nil unless target_ctx.respond_to?(:get)

        Rubik::Coeffects.get(target_ctx, Rubik::Coeffects::INIT)
      end

      # Atomic rollback of a failed start (AGENTS.md §6): stop any process
      # already spawned, dispose the per-task scope, and re-raise the
      # ORIGINAL error — a rollback failure is reported (Log.warn), never
      # allowed to mask what the caller should actually debug.
      def rollback_failed_start(target_ctx, task_id, original, owned_scope: false)
        kill(task_id) if task_id
        return unless owned_scope

        begin
          target_ctx.dispose if target_ctx.respond_to?(:dispose)
        rescue StandardError => e
          Rubik::Log.warn(:runtime, "task spawn rollback failed: #{e.class}: #{e.message} (original error: #{original.class}: #{original.message})")
        end
      end

      def unbind_context
        return unless @context_dispose_handle && @context.respond_to?(:unregister_disposable)

        @context.unregister_disposable(@context_dispose_handle)
        @context_dispose_handle = nil
      end

      def bind_context(ctx)
        return unless ctx.respond_to?(:on_dispose)

        @context_dispose_handle = ctx.on_dispose { dispose }
      end
    end
  end
end
