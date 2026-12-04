# frozen_string_literal: true

require "open3"
require "monitor"
require "time"
require_relative "../log"
require_relative "../platform"
require_relative "task_retention"
require_relative "../security/guard" unless defined?(Rubik::Security::Guard)
require_relative "../security/redactor" unless defined?(Rubik::Security::Redactor)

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
        clean = Rubik::Security::Redactor.redact(text)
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
      :ring_buffer, :stdin_io, :wait_thread, :collector_threads,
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
      attr_reader :guard, :context, :root_dir, :max_buffer_lines
      attr_accessor :init

      @instances = ObjectSpace::WeakMap.new
      @at_exit_installed = false

      def self.register_instance(mgr)
        @instances[mgr] = true
        return if @at_exit_installed

        @at_exit_installed = true
        at_exit do
          # Error-isolated sweep keeps one failure from skipping the rest.
          @instances.each_key do |mgr|
            mgr.kill_all
          rescue StandardError => e
            Rubik::Log.warn(:runtime, "[TaskManager] at_exit kill_all failed: #{e.class}: #{e.message}")
          end
        end
      end

      def initialize(guard: nil, context: nil, root_dir: Dir.pwd, max_buffer_lines: 500, init: nil)
        @tasks = {}
        @task_counter = 0
        @monitor = Monitor.new
        # Fail-closed fallback (house pattern): a bare construction must never
        # leave the popen3 sink unguarded — a fresh Guard still blocks
        # dangerous/unclassifiable commands, it only lacks the operator
        # allowlist of the injected session guard.
        @guard = guard || Rubik::Security::Guard.new
        @context = context
        @root_dir = File.expand_path(root_dir)
        @max_buffer_lines = max_buffer_lines
        @init = init
        self.class.register_instance(self)
        bind_context(@context)
      end

      def context=(ctx)
        @context = ctx
        bind_context(@context)
      end

      def start(command, chdir: @root_dir, ctx: nil)
        cmd_str = command.to_s.strip
        raise ArgumentError, "Command cannot be empty" if cmd_str.empty?

        @guard.verify_command_safety!(cmd_str)

        # Each task carries its OWN child context, never the shared runtime
        # root: Kernel::Init#reap_dead_units! disposes a dead unit's context
        # by contract, so a root-carried ProcessUnit tears the whole runtime
        # down when the task terminates (services wiped, every subagent
        # cascade-killed) and the REPL then fails every turn with
        # ContextDisposedError on the next root extend. Non-Rubik duck-typed
        # hosts pass through unchanged (their #extend is Module#extend).
        # A scope created by this extend is manager-owned (issue #763): once
        # the task is terminal and no Init unit owns it, the completion
        # watcher disposes it so the parent's child bookkeeping returns to
        # baseline instead of leaking one undisposed child per task.
        parent_ctx = ctx || @context
        owned_scope = parent_ctx.is_a?(Rubik::Runtime::Context)
        target_ctx = owned_scope ? parent_ctx.extend : parent_ctx

        task_id = next_task_id
        ring_buf = RingBuffer.new(@max_buffer_lines)
        # Deliberately not single-homed on Platform.popen_capture (issue
        # #444): that core is the synchronous drain-to-string capture shape
        # (Timeout-wrapped, stdin closed immediately, whole-output strings).
        # This spawn is the async/interactive shape — stdin stays open for
        # send_input, readers stream chomped lines into the per-task
        # RingBuffer, completion is watched by a dedicated thread.
        stdin, stdout, stderr, wait_thr = open_task_pipes(cmd_str, chdir, target_ctx)
        task = build_running_task(task_id, cmd_str, stdin, wait_thr, ring_buf, target_ctx)

        # Register before wiring: kill/kill_all/at_exit and the on_dispose
        # inverse need the handle. Ids are monotonic, so the inverse is exact.
        @monitor.synchronize { @tasks[task.id] = task }

        begin
          task.collector_threads = spawn_collector_threads(stdout, stderr, ring_buf)
          spawn_completion_watcher(task, stdin, wait_thr, target_ctx, owned_scope: owned_scope)
          target_ctx.on_dispose { kill(task.id) } if target_ctx.respond_to?(:on_dispose)
          effective_init = resolve_init(target_ctx)
          effective_init&.register(Rubik::Kernel::ProcessUnit.new(task, task_manager: self, context: target_ctx))
        rescue StandardError => e
          rollback_failed_start(target_ctx, task.id, e)
          raise e
        end

        task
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
            begin
              task.stdin_io&.close unless task.stdin_io&.closed?
            rescue IOError
              nil
            end
            Rubik::Platform.kill_tree(task.pid) if task.pid
          end
          TaskRetention.prune!(@tasks)
          true
        end
      end

      def kill_all
        @monitor.synchronize do
          @tasks.dup.each_key { |id| kill(id) }
        end
      end
      alias dispose kill_all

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
      def open_task_pipes(cmd_str, chdir, target_ctx)
        stdin, stdout, stderr, wait_thr = Open3.popen3(Rubik::Platform.credential_free_env, cmd_str, chdir: chdir)
        [stdin, stdout, stderr, wait_thr]
      rescue StandardError => e
        rollback_failed_start(target_ctx, nil, e)
        raise e
      end

      # The spawn succeeded but the task is NOT yet registered, so nothing
      # (kill, kill_all, at_exit) can reach the child yet. Any failure in
      # this window must kill the spawned process directly before rolling
      # back the context, or the child leaks as an unmanaged orphan.
      def build_running_task(task_id, cmd_str, stdin, wait_thr, ring_buf, target_ctx)
        stdin.binmode if stdin.respond_to?(:binmode)
        stdin.sync = true if stdin.respond_to?(:sync=)
        Task.new(
          id: task_id, command: cmd_str, pid: wait_thr.pid, started_at: Time.now,
          ended_at: nil, status: :running, exit_code: nil, ring_buffer: ring_buf,
          stdin_io: stdin, wait_thread: wait_thr, collector_threads: []
        )
      rescue StandardError => e
        begin; Process.kill("KILL", wait_thr.pid); rescue StandardError; nil; end
        rollback_failed_start(target_ctx, nil, e)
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
          @monitor.synchronize do
            if task.status == :running
              task.exit_code = status.exitstatus
              task.status = status.success? ? :completed : :failed
              task.ended_at = Time.now
            end
            TaskRetention.prune!(@tasks)
          end
          resolve_init(target_ctx)&.get(task.id)&.sync_state!
          # Issue #763: with no Init configured (the bare-construction path)
          # nothing ever reaps the per-task scope — every completed task used
          # to leave one undisposed child context and its dead kill inverse
          # on the parent for the session's lifetime. When an Init unit owns
          # the task, Kernel::Init#reap_dead_units! disposes the scope by
          # contract and the watcher stays hands-off.
          dispose_completed_scope(task, target_ctx) if owned_scope && resolve_init(target_ctx).nil?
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

      def resolve_init(target_ctx)
        @init || (target_ctx.respond_to?(:get) && Rubik::Coeffects.get(target_ctx, Rubik::Coeffects::INIT))
      end

      # Atomic rollback of a failed start (AGENTS.md §6): stop any process
      # already spawned, dispose the per-task scope, and re-raise the
      # ORIGINAL error — a rollback failure is reported (Log.warn), never
      # allowed to mask what the caller should actually debug.
      def rollback_failed_start(target_ctx, task_id, original)
        kill(task_id) if task_id
        begin
          target_ctx.dispose if target_ctx.respond_to?(:dispose)
        rescue StandardError => e
          Rubik::Log.warn(:runtime, "task spawn rollback failed: #{e.class}: #{e.message} (original error: #{original.class}: #{original.message})")
        end
      end

      def bind_context(ctx)
        return unless ctx.respond_to?(:on_dispose)

        ctx.on_dispose { kill_all }
      end
    end
  end
end
