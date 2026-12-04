# frozen_string_literal: true

module Rubik
  class Config
    # Issue #772 follow-up: save! left the PStore write transaction for a
    # read-merge-validate-atomic_write sequence. atomic_write is per-save
    # atomic, but two rubik processes saving the same config would read the
    # same on-disk base and silently lose one update — the PStore
    # transaction's cross-process file lock is gone with the transaction.
    # One home restores it: an flock on a sidecar lock file serializes the
    # whole save! sequence for both scopes, mirroring the storage store's
    # project lock (issue #692).
    module SaveLock
      # File::NOFOLLOW is POSIX-only; on Windows the advisory flock remains
      # and only the lock-path symlink refusal is unavailable.
      LOCK_NOFOLLOW = defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0

      # The sidecar lock file is created on demand and never deleted, so its
      # identity is stable across processes. flock is per open file
      # description, so a second fd contends exactly like a second process.
      # The block form of File.open closes (and thereby releases) the fd on
      # every path; the explicit unlock runs before that close.
      def with_config_file_lock(config_path)
        File.open("#{config_path}.lock", File::RDWR | File::CREAT | LOCK_NOFOLLOW, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          begin
            yield
          ensure
            lock.flock(File::LOCK_UN)
          end
        end
      end
    end
  end
end
