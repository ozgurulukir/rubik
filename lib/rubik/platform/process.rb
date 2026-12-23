# frozen_string_literal: true

require "open3"
require "timeout"
require_relative "../log"

module Rubik
  module Platform
    # Process and environment management (e.g. kill_tree, popen_capture).
    # Extracted from lib/rubik/platform.rb (Plan 86 D-4).
    module Process
      def self.included(base)
        base.extend self
      end

      # Default swallowed-IO-error observer for the popen3 drain core
      # (issue #444): reader-thread deaths are now visible via Log.debug
      # (adopting the adapter variant's log-on-swallow behavior) instead of
      # being swallowed silently, while stdin-close and reader-thread kill
      # failures stay silent teardown noise, as before. Log is error-isolated,
      # so the observer itself can never raise.
      DEFAULT_ON_IO_ERROR = lambda do |event, error|
        case event
        when :stdout_read
          Rubik::Log.debug(:platform, "stdout read failed during process execution: #{error.class}: #{error.message}")
        when :stderr_read
          Rubik::Log.debug(:platform, "stderr read failed during process execution: #{error.class}: #{error.message}")
        end
      end

      # Single-homed popen3 + dual reader-thread drain core (issue #444):
      # executes a command via Open3.popen3 with timeout, concurrent
      # stdout/stderr drain (prevents the OS pipe buffer from filling and
      # deadlocking the child), signal exit status mapping, and automatic
      # process-tree termination on timeout. Consumers: sandbox drivers and
      # Rubik::Adapter::ProcessRunner, which overrides on_io_error to keep
      # its legacy Log.debug(:adapter) trace of every swallowed IO error.
      #
      # on_io_error is invoked as (event, exception) for each IO error the
      # core must swallow to keep draining: :stdin_close, :stdout_read,
      # :stderr_read, :stdout_kill, :stderr_kill. For long-lived
      # line-oriented drains (LSP stderr) use Platform::IoDrain instead;
      # this core is the synchronous capture-to-string variant.
      def popen_capture(*, timeout: 15, chdir: Dir.pwd, timeout_message: nil, error_message: nil, on_io_error: nil)
        on_io_error ||= DEFAULT_ON_IO_ERROR
        start_time = Time.now
        deadline = monotonic_now + timeout.to_f
        stdout_str = ""
        stderr_str = ""
        exit_code = 127
        pid = nil
        child_identity = nil
        deadline_hit = [false]
        timed_out = false

        begin
          # pgroup: true puts the child (and every descendant that does not
          # detach) in its own process group, so a descendant that outlives
          # the direct child can still be killed at the deadline. Windows has
          # no process groups; there the deadline path only closes the pipes.
          spawn_opts = { chdir: chdir }
          spawn_opts[:pgroup] = true unless windows?
          Open3.popen3(*, **spawn_opts) do |stdin, stdout, stderr, wait_thr|
            pid = wait_thr.pid if wait_thr.respond_to?(:pid)
            # Snapshot identity on the spawning thread, before either kill
            # path can run. The watchdog used to snapshot it itself, but the
            # outer Timeout rescue called kill_tree(pid) without identity —
            # which re-snapshotted the CURRENT occupant and signaled an
            # unrelated process after a PID reuse.
            child_identity = process_identity(pid)
            watchdog = spawn_deadline_watchdog(pid, timeout, child_identity, deadline_hit)
            t_out, t_err = start_drain_threads(stdin, stdout, stderr, on_io_error)
            stdout_str, stderr_str, exit_code, drain_truncated =
              collect_drained_output(t_out, t_err, wait_thr, watchdog, on_io_error,
                                     stdout: stdout, stderr: stderr, deadline: deadline, pid: pid)
            # A drain that outlived the deadline means an orphan held the
            # write end after the child exited (issue #773): treat the run as
            # a timeout so the caller gets a bounded result, not the orphan's
            # lifetime.
            deadline_hit[0] ||= drain_truncated
          end
          raise Timeout::Error, "execution expired" if deadline_hit[0]
        rescue Timeout::Error
          timed_out = true
          kill_tree(pid, identity: child_identity) if pid
          stderr_str = timeout_message || "Execution timed out after #{timeout} seconds"
          exit_code = 124
        rescue Errno::ENOENT => e
          stderr_str = "Binary not found: #{e.message}"
          exit_code = 127
        rescue StandardError => e
          msg_prefix = error_message ? "#{error_message}: " : "Execution error: "
          stderr_str = "#{msg_prefix}#{e.message}"
          exit_code = 1
        end

        duration = Time.now - start_time
        {
          ok: exit_code.zero?,
          exit_code: exit_code,
          stdout: stdout_str,
          stderr: stderr_str,
          output: [stdout_str, stderr_str].reject(&:empty?).join("\n"),
          duration: duration.round(4),
          pid: pid,
          # Explicit timeout flag (issue #597): exit code 124 is also a
          # legitimate exit code of timeout(1) and other workloads, so the
          # tool layer must not re-derive `timed_out` from the exit code.
          timed_out: timed_out || deadline_hit[0]
        }
      end

      def kill_tree(pid, identity: nil)
        return unless pid&.positive?

        if windows?
          begin
            # Plan 55 D-1 ile tutarlı dizi-form çağrı: cmd.exe ara katmanı ve kabuk
            # yönlendirmesi ("> NUL 2>&1") yerine out:/err: seçenekleri kullanılır.
            system("taskkill", "/F", "/T", "/PID", pid.to_s, out: File::NULL, err: File::NULL)
          rescue StandardError
            nil
          end
        else
          # PID reuse guard: the deadline watchdog snapshots this identity
          # before sleeping. A mismatch means the PID now names a different
          # process — signal nothing rather than kill an unrelated process.
          expected = identity || process_identity(pid)
          return unless identity_unchanged?(pid, expected)

          # On Unix/Linux, collect descendant PIDs so child processes are not
          # orphaned when the parent process is killed. TERM gets a short
          # grace window before KILL escalates: back-to-back TERM→KILL gave
          # graceful shutdown no scheduling window, so lock/file/socket
          # holders were always hard-killed.
          targets = (descendant_pids(pid) + [pid]).uniq
          identities = targets.to_h { |tpid| [tpid, process_identity(tpid)] }
          signal_all(targets, "TERM", identities)

          # Escalate to KILL for whatever is still alive once the grace
          # window lapses (or the loop observes all targets gone early).
          # ::Process, not Process: this file defines Rubik::Platform::Process,
          # which would otherwise shadow the top-level constant.
          deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + KILL_TREE_GRACE_SECONDS
          still_alive = targets
          until ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) >= deadline
            still_alive = targets.select { |tpid| process_alive?(tpid) && identity_unchanged?(tpid, identities[tpid]) }
            break if still_alive.empty?

            sleep 0.01
          end
          signal_all(still_alive, "KILL", identities)
        end
      end

      KILL_TREE_GRACE_SECONDS = 0.2

      # Grace window after closing a truncated pipe's read end; the blocked
      # reader normally dies immediately on the IOError, this bounds the wait
      # before the reader thread is force-killed (issue #773).
      DRAIN_REAP_SECONDS = 0.2

      # PATH-resolved process helpers are a trust boundary: a poisoned PATH
      # could make `pgrep`/`ps` print attacker-chosen PIDs into the kill list.
      # The /proc path below is primary; these absolute locations are the only
      # fallback, and every capture is deadline-bounded.
      HELPER_LOCATIONS = {
        "pgrep" => ["/usr/bin/pgrep", "/bin/pgrep", "/usr/sbin/pgrep", "/sbin/pgrep"],
        "ps" => ["/usr/bin/ps", "/bin/ps", "/usr/sbin/ps", "/sbin/ps"]
      }.freeze
      HELPER_CAPTURE_TIMEOUT_SECONDS = 0.5

      # Collect all descendant process IDs recursively (leaves first).
      def descendant_pids(pid)
        return [] unless pid&.positive?

        collected = []
        queue = [pid]
        until queue.empty?
          curr = queue.shift
          children = direct_child_pids(curr)
          children.each do |cpid|
            next if collected.include?(cpid) || cpid == pid

            collected << cpid
            queue << cpid
          end
        end
        collected.reverse
      rescue StandardError
        []
      end

      # Deadline-bounded write to a (possibly blocking) pipe: converts a
      # never-draining reader — a child that stopped reading stdin — into an
      # Errno::EPIPE raise after `timeout` seconds instead of parking the
      # caller forever on a full OS pipe buffer. Uses write_nonblock + wait,
      # so the fd's blocking flag is irrelevant. Exposed via Rubik::Platform.
      def write_until(io, text, timeout: 5.0)
        deadline = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC) + timeout.to_f
        text = text.to_s
        until text.empty?
          written = io.write_nonblock(text, exception: false)
          case written
          when :wait_writable
            remaining = deadline - ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
            raise Errno::EPIPE, "pipe write exceeded #{timeout}s deadline" if remaining <= 0

            io.wait_writable(remaining) or raise Errno::EPIPE, "pipe write exceeded #{timeout}s deadline"
          when Integer
            text = text.byteslice(written..)
          end
        end
        nil
      end

      TASKLIST_TIMEOUT_SECONDS = 2.0

      # Three-valued liveness probe: :alive, :dead, or :unknown when the
      # platform cannot answer (e.g. Ruby builds without signal 0). Callers
      # decide how to treat :unknown; none should invent their own probe.
      def process_liveness(pid)
        return :dead unless pid.is_a?(Integer) && pid.positive?
        return windows_process_liveness(pid) if windows?

        ::Process.kill(0, pid)
        :alive
      rescue Errno::ESRCH
        :dead
      rescue Errno::EPERM
        :alive
      rescue StandardError, NotImplementedError
        :unknown
      end

      # /proc/<pid>/stat field 22 (starttime) is fixed for a process's whole
      # lifetime, so it distinguishes the original child from a recycled PID.
      # nil (no /proc, or an already-reaped pid) means there is no identity to
      # compare — the liveness check remains the best available guard.
      def process_identity(pid)
        return nil unless pid&.positive?

        stat = File.read("/proc/#{pid}/stat")
        stat.rpartition(")")[2].to_s.split[19]
      rescue StandardError
        nil
      end

      private

      # Deadline watchdog (issue #479): kill the tree from a separate thread
      # the moment the deadline fires, so a hung child never outlives
      # `timeout`. The kill must NOT ride Timeout.timeout's timer thread: its
      # unwind races the kill, and if the unwind wins, popen3's ensure joins
      # the still-running child and the timeout merely relabels the result
      # instead of bounding the wall clock. Instead the watchdog kills first
      # and flags `deadline_hit` (a one-element cell so the flag is visible to
      # the caller), and the Timeout::Error is raised only after the popen3
      # block has returned. Cancelled in the inner ensure (see
      # collect_drained_output) to keep the watchdog from firing into a
      # recycled pid after normal exit.
      def spawn_deadline_watchdog(pid, timeout, child_identity, deadline_hit)
        Thread.new(pid, timeout.to_f, child_identity) do |w_pid, w_deadline, w_identity|
          slept = false
          begin
            sleep w_deadline
            slept = true
            # Race guard (issue #597): only flag a timeout when the kill
            # actually targets a still-live process — a child that completes
            # exactly as the deadline fires keeps its real exit status
            # instead of being relabeled exit 124.
            # A recycled PID is "alive" but is not our child: do not
            # relabel its success as a timeout and do not signal it.
            deadline_hit[0] = true if identity_unchanged?(w_pid, w_identity) && process_alive?(w_pid)
            kill_tree(w_pid, identity: w_identity)
          rescue StandardError => e
            # Issue #597-2 follow-up: a kill-path failure at the deadline
            # must never silently drop the timeout — the deadline has
            # fired, so mark it (the caller below raises Timeout::Error
            # and still attempts its own kill) and log the failure.
            # `slept` guards against a spurious mark if the thread itself
            # dies before the deadline. Thread#kill lands as an
            # uncatchable KillError, so a normal-exit cancellation never
            # reaches this rescue.
            if slept
              deadline_hit[0] = true
              Rubik::Log.warn(:platform, "popen_capture deadline kill failed for pid #{w_pid}: " \
                                         "#{e.class}: #{e.message}")
            end
          end
        end
      end

      # Close the child's stdin (the child sees EOF), then spawn one reader
      # thread per output pipe so the OS pipe buffer never fills and
      # deadlocks the child. IO errors during the drain are swallowed via
      # on_io_error so a dying reader cannot crash the capture.
      def start_drain_threads(stdin, stdout, stderr, on_io_error)
        begin
          stdin.close
        rescue StandardError => e
          on_io_error.call(:stdin_close, e)
        end
        t_out = Thread.new do
          stdout.read
        rescue StandardError => e
          on_io_error.call(:stdout_read, e)
          ""
        end
        t_err = Thread.new do
          stderr.read
        rescue StandardError => e
          on_io_error.call(:stderr_read, e)
          ""
        end
        [t_out, t_err]
      end

      # Wait for the child, then drain each pipe with the deadline as an
      # upper bound (issue #773): a descendant that outlives the direct child
      # can hold the write end forever, so joining the reader unconditionally
      # would hang past the timeout. When a drain is truncated its read end is
      # closed and the child's process group is killed. The watchdog and the
      # readers are torn down last in the ensure (watchdog first, so it cannot
      # fire into a recycled pid).
      def collect_drained_output(t_out, t_err, wait_thr, watchdog, on_io_error,
                                 stdout: nil, stderr: nil, deadline: nil, pid: nil)
        truncated = false
        begin
          status = wait_thr.value
          code = status.exitstatus || (status.signaled? ? (128 + (status.termsig || 1)) : 1)
          out, out_truncated = drain_value(t_out, stdout, deadline)
          err, err_truncated = drain_value(t_err, stderr, deadline)
          truncated = out_truncated || err_truncated
          kill_process_group(pid) if truncated
        ensure
          cancel_watchdog(watchdog)
          stop_drain_thread(t_out, :stdout_kill, on_io_error)
          stop_drain_thread(t_err, :stderr_kill, on_io_error)
        end
        [out, err, code, truncated]
      end

      # Join a reader thread until `deadline`, then hand back its output. A
      # join timeout means an orphan still holds the write end after the
      # direct child exited: close the read end to make the blocked `read`
      # raise, so this call returns at the deadline rather than the orphan's
      # lifetime. Output captured before the close is discarded, matching the
      # killed-child timeout path where the caller reports a timeout instead.
      def drain_value(thread, io, deadline)
        return [thread.value.to_s, false] if deadline.nil?

        return [thread.value.to_s, false] if thread.join([deadline - monotonic_now, 0.0].max)

        close_quietly(io)
        thread.join(DRAIN_REAP_SECONDS)
        thread.kill if thread.alive?
        [String.new, true]
      end

      def close_quietly(io)
        io&.close
      rescue StandardError
        nil
      end

      # Kill the child's dedicated process group (spawned with pgroup: true).
      # Only called when a drain was truncated, which proves at least one
      # descendant in the group is alive holding our pipe — so the group id
      # cannot have been recycled. Never signal our own group.
      def kill_process_group(pid)
        return unless pid&.positive?
        return if windows?
        return if pid == ::Process.getpgrp

        ::Process.kill("KILL", -pid)
      rescue StandardError
        nil
      end

      def monotonic_now
        ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
      end

      def cancel_watchdog(watchdog)
        watchdog&.kill
      rescue StandardError
        nil
      end

      def stop_drain_thread(thread, event, on_io_error)
        thread.kill
      rescue StandardError => e
        on_io_error.call(event, e)
      end

      def signal_all(pids, sig, identities = {})
        pids.each do |tpid|
          # Last-moment re-check: a PID recycled after the grace window must
          # never receive a signal meant for the original child.
          next unless identity_unchanged?(tpid, identities[tpid])

          ::Process.kill(sig, tpid)
        rescue StandardError
          nil
        end
      end

      # tasklist ships with every Windows install; resolve it under
      # SystemRoot rather than PATH (same trust rule as capture_helper).
      def windows_process_liveness(pid)
        exe = File.join(ENV.fetch("SystemRoot", "C:\\Windows"), "System32", "tasklist.exe")
        return :unknown unless File.executable?(exe)

        out = Timeout.timeout(TASKLIST_TIMEOUT_SECONDS) do
          Open3.capture2(exe, "/FI", "PID eq #{pid}", "/NH", "/FO", "CSV", err: File::NULL).first
        end
        out.to_s.match?(/"#{pid}"/) ? :alive : :dead
      rescue StandardError
        :unknown
      end

      def process_alive?(pid)
        ::Process.kill(0, pid)
        true
      rescue StandardError
        false
      end

      def identity_unchanged?(pid, identity)
        identity.nil? || process_identity(pid) == identity
      end

      # Never resolve a process helper through PATH: a poisoned PATH would let
      # a fake `pgrep` inject arbitrary PIDs into the kill list. Only known
      # absolute locations are eligible, and each capture is bounded so a
      # hung helper cannot stall teardown.
      def capture_helper(name, *)
        helper = HELPER_LOCATIONS.fetch(name, []).find { |path| File.executable?(path) }
        return nil unless helper

        Timeout.timeout(HELPER_CAPTURE_TIMEOUT_SECONDS) do
          out, = Open3.capture2(helper, *, err: File::NULL)
          out
        end
      rescue StandardError
        nil
      end

      def direct_child_pids(pid)
        task_dir = "/proc/#{pid}/task"
        if File.directory?(task_dir)
          pids = []
          Dir.glob("#{task_dir}/*/children").each do |path|
            content = begin
              File.read(path)
            rescue StandardError
              nil
            end
            pids.concat(content.split.map(&:to_i)) if content
          end
          return pids.reject(&:zero?) unless pids.empty?
        end

        out = capture_helper("pgrep", "-P", pid.to_s)
        return out.lines.map(&:to_i).reject(&:zero?) if out && !out.empty?

        out = capture_helper("ps", "--ppid", pid.to_s, "-o", "pid=")
        return out.lines.map(&:to_i).reject(&:zero?) if out && !out.empty?

        []
      rescue StandardError
        []
      end

      # Public so callers that spawn a dedicated process group (e.g. the
      # repair probe) can signal the whole group through one SSOT helper
      # instead of duplicating a raw `Process.kill("KILL", -pid)`.
      public :kill_process_group

      extend self
    end
  end
end
