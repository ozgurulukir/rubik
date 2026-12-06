# frozen_string_literal: true

require "securerandom"

require_relative "../errors"
require_relative "../log"

module Rubik
  module Platform
    # Issue #811 (fail-closed durability): a data fsync that fails means the
    # write's durability cannot be established, so atomic_write must report
    # failure instead of returning success. `path` names the file that was
    # being written; the original fsync failure rides Exception#cause (the
    # error is raised from inside the fsync rescue, like Buffer's
    # ApplyFailedError convention).
    class DurabilityError < Rubik::Error
      attr_reader :path

      def initialize(path, cause)
        @path = path
        super("durability could not be established for #{path} (fsync failed: #{cause.class}: #{cause.message})")
      end
    end

    # File system operations (atomic writes, newline normalization).
    # Extracted from lib/rubik/platform.rb (Plan 86 D-4).
    module FileSystem
      def self.included(base)
        base.extend self
      end

      def atomic_write(target_path, content)
        dir = File.dirname(target_path)
        FileUtils.mkdir_p(dir) unless File.directory?(dir)

        # Preserve the target's permission bits (issue #543): File.open creates
        # a 0644 temp file and rename keeps the temp's mode, so overwriting a
        # 0600 secret would expose it and a 0755 script would lose +x. Capture
        # the mode before writing and carry it onto the temp file before rename.
        existing_mode = begin
          stat = File.stat(target_path)
          stat.mode & 0o7777 if stat.file?
        rescue Errno::ENOENT
          nil
        end

        # O_EXCL refuses a pre-placed path (including a symlink) instead of
        # following it, and the random suffix makes the temp name unpredictable.
        # Together they close the TOCTOU/symlink redirection of issue #543.
        tmp_file = "#{target_path}.tmp.#{::Process.pid}.#{SecureRandom.hex(12)}"
        created = false

        begin
          # Mode 0o600 keeps the in-flight temp private until the final chmod.
          File.open(tmp_file, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o600) do |f|
            created = true
            f.write(content)
            f.flush
            begin
              f.fsync
            rescue StandardError, ScriptError => e
              # Issue #811 step 2 (fail-closed): the old swallow reported a
              # successful atomic write on filesystems that cannot fsync.
              # The target is untouched here (the rename has not run) and
              # the ensure block below still removes our temp file; callers
              # now see DurabilityError and choose to abort or to log and
              # continue.
              raise DurabilityError.new(target_path, e)
            end
          end

          File.chmod(existing_mode, tmp_file) if existing_mode

          # Atomic replace: rename tmp_file -> target_path without unlinking first
          # (closing TOCTOU). Retry for Windows transient locks.
          retries = 3
          begin
            File.rename(tmp_file, target_path)
          rescue SystemCallError => e
            if retries.positive?
              retries -= 1
              sleep 0.02
              retry
            end
            debug_warn("atomic_write failed for #{target_path}: #{e.class}: #{e.message}")
            raise
          end

          # Issue #811 step 1: a rename is atomic but not durable — ext4/btrfs
          # reorder can roll the directory entry back after this call returned
          # successfully. Force the containing directory to disk BEFORE the
          # ensure below unlinks the temp file. Best-effort by design (see
          # fsync_parent_directory): only the data fsync above carries the
          # fail-closed contract.
          fsync_parent_directory(target_path)
        ensure
          # Only remove the temp file we created; never delete a pre-placed
          # path (e.g. an attacker's symlink) that made O_EXCL fail.
          if created
            begin
              FileUtils.rm_f(tmp_file)
            rescue StandardError, ScriptError
              nil
            end
          end
        end
      end

      # Best-effort parent-directory fsync for atomic_write (issue #811).
      # POSIX: a directory opened read-only can be fsynced to make the
      # rename's directory entry durable. Windows cannot File.open a
      # directory, so the platform guard skips it there; unsupported
      # answers (EINVAL/ENOSYS/EBADF/ENOENT, NotImplementedError) and any
      # other failure are tolerated quietly with a debug log — never a
      # raise, never Kernel#warn. Unlike the data fsync this is explicitly
      # NOT fail-closed: the issue licenses best-effort for the directory
      # fsync only.
      def fsync_parent_directory(target_path)
        return if windows?

        File.open(File.dirname(target_path), File::RDONLY, &:fsync)
      rescue Errno::EINVAL, Errno::ENOSYS, Errno::EBADF, Errno::ENOENT, NotImplementedError => e
        Rubik::Log.debug(:platform,
                         "atomic_write: parent-directory fsync unsupported for #{target_path} (#{e.class}); " \
                         "rename entry not forced durable")
      rescue StandardError, ScriptError => e
        Rubik::Log.debug(:platform,
                         "atomic_write: parent-directory fsync failed for #{target_path} " \
                         "(#{e.class}: #{e.message}); rename entry not forced durable")
      end

      def normalize_newlines(content)
        content.to_s.gsub("\r\n", "\n")
      end

      # UTF-8 read path for project files: tags the bytes as UTF-8 regardless
      # of the OS default external encoding (Windows codepages must not leak
      # into Rubik's pipeline) and scrubs invalid sequences so the model,
      # history, and regex consumers never receive broken encoding. All
      # buffer hash computations share this path, so a broken-encoding file
      # shifts its digest once and then stays stable.
      def read_text(path)
        Rubik::Platform.safe_utf8(File.read(path, encoding: "UTF-8"))
      end
    end
  end
end
