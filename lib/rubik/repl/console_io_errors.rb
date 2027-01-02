# frozen_string_literal: true

require "fileutils"
require "time"
require_relative "../log"
require_relative "../platform"
require_relative "../redactor"

module Rubik
  module REPL
    # Windows consoles raise Errno::EBADF when the console handle goes stale or
    # detached (io/console Win32 GetConsoleMode/SetConsoleMode, the line
    # editor's console gate); Linux surfaces EPIPE or EINVAL for the analogous
    # failure. These are transient console failures, never prompt-loop bugs, so
    # every prompt site guards them narrowly and logs once instead of escaping.
    module ConsoleIoErrors
      TRANSIENT = [Errno::EBADF, Errno::EPIPE, Errno::EINVAL].freeze

      # Distinct readline outcome: a broken console handle is never EOF.
      CONSOLE_FAILED = :console_failed
      # Issue #1372: distinct readline outcome for an async WakeSignal —
      # neither nil/EOF, a console failure, nor an empty user line.
      WAKE_RESULT = :reactive_wake
      MAX_READ_ATTEMPTS = 3 # first read + 2 retries
      CRASH_LOG_MAX_BYTES = 256 * 1024

      module_function

      def transient?(error)
        error.instance_of?(IOError) || TRANSIENT.any? { |klass| error.is_a?(klass) }
      end

      # Rate-limited: an operator must see the first occurrence, not a flood.
      def log_once(key, error)
        Rubik::Log.warn_once(key, :repl, "#{error.class}: #{error.message}")
        nil
      end

      # Notice/echo writes must never raise out of the prompt loop. Anything
      # that is not a transient console failure still propagates: a real bug
      # must stay visible instead of being swallowed here.
      def notice_write(key)
        yield
      rescue StandardError => e
        raise unless transient?(e)

        log_once(key, e)
      end

      # The prompt loop prints one opaque line for the operator; the log keeps
      # the first frames so the next occurrence is diagnosable.
      def describe(error, frames: 5)
        trace = Array(error.backtrace).first(frames).map { |line| "  #{line}" }
        message = error.message.to_s
        header = message.empty? ? error.class.to_s : "#{error.class}: #{message}"
        ([header] + trace).join("\n")
      end

      def default_crash_log_path
        File.join(Rubik::Platform.home_dir, ".rubik", "crash.log")
      end

      # Every failed readline attempt is logged at warn level AND persisted so
      # the backtrace survives a non-zero exit (in-memory !dmesg does not).
      # Diagnostics are best-effort: a broken logger, redactor or crash path
      # must never break the retry/give-up decision.
      def report_failure(error, attempt:, max_attempts: MAX_READ_ATTEMPTS, crash_path: nil)
        prefix = "console read attempt #{attempt}/#{max_attempts}"
        begin
          description = Rubik::Redactor.redact(describe(error))
          Rubik::Log.warn(:repl, "#{prefix}: #{description}")
          append_crash("#{prefix}: #{description}", crash_path: crash_path)
          description
        rescue StandardError
          # Even when describe/redact/log fails, try to persist the class name
          # so the failure is still visible in the crash log.
          begin
            append_crash("#{prefix}: #{error.class}", crash_path: crash_path)
          rescue StandardError
            nil
          end
        end
      end

      def report_giving_up(error, crash_path: nil, attempts: MAX_READ_ATTEMPTS)
        path = crash_path || default_crash_log_path
        label = attempts == 1 ? "attempt" : "attempts"
        append_crash("console read failed after #{attempts} #{label} (#{error.class}); diagnostics at #{path}",
                     crash_path: path)
        $stdout.puts "[Rubik] Console read failed (#{error.class}). Collect details from #{path} " \
                     "and attach this file when reporting the issue."
        $stdout.flush
        CONSOLE_FAILED
      rescue StandardError
        # A broken stdout must not mask the failure result or the persisted log.
        CONSOLE_FAILED
      end

      def append_crash(message, crash_path: nil, max_bytes: CRASH_LOG_MAX_BYTES)
        path = crash_path || default_crash_log_path
        FileUtils.mkdir_p(File.dirname(path))
        rotate_crash_log!(path, max_bytes: max_bytes)
        clean = Rubik::Redactor.redact(message.to_s)
        File.open(path, "a", 0o600) do |f|
          f.chmod(0o600)
          f.puts("#{Time.now.utc.iso8601} #{clean}")
        end
        path
      rescue StandardError => e
        Rubik::Log.warn(:repl, "[rubik] could not append crash diagnostics to #{path}: #{e.class}: #{e.message}")
        nil
      end

      def rotate_crash_log!(path, max_bytes: CRASH_LOG_MAX_BYTES)
        return unless File.exist?(path) && File.size(path) >= max_bytes

        backup = "#{path}.1"
        # Windows File.rename uses MoveFile, which raises Errno::EEXIST when
        # the backup already exists; clear it first so rotation keeps working.
        FileUtils.rm_f(backup)
        File.rename(path, backup)
        File.chmod(0o600, backup)
      rescue SystemCallError => e
        Rubik::Log.debug(:repl, "could not rotate crash log #{path}: #{e.class}: #{e.message}")
        nil
      end
    end
  end
end
