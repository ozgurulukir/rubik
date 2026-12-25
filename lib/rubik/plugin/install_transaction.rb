# frozen_string_literal: true

require "fileutils"
require "securerandom"
require_relative "../platform"
require_relative "../runtime/package_inventory"

module Rubik
  module Plugin
    # Staged installs for plugin adds (issue #691): consent is recorded before
    # the new copy becomes visible, and every failure restores the old copy.
    module InstallTransaction
      UNKNOWN_OWNER_MAX_AGE_SECONDS = 24 * 60 * 60
      # A directory stamped within this window belongs to a live install and
      # is off-limits to the stale sweep (#1009).
      HEARTBEAT_FRESH_SECONDS = 24 * 60 * 60
      STALE_DIR_PATTERN = /\.(?:old\.)?tmp\.\d+\.[0-9a-f]{16}\z/
      BACKUP_SUFFIX_PATTERN = /\.old\.tmp\.\d+\.[0-9a-f]{16}\z/
      PRESERVED_SUFFIX = ".preserved"

      module_function

      def file(source, dest, store, baseline, name, scope)
        dir = File.dirname(dest)
        previous = File.file?(dest) ? File.binread(dest) : nil
        staged = "#{dest}.tmp.#{::Process.pid}.#{SecureRandom.hex(8)}"
        begin
          FileUtils.cp(source, staged)
          store.manifest_store.record_hash(dir, name, Rubik::Runtime::PackageInventory.file_hash(staged), scope: scope)
          FileUtils.mv(staged, dest)
        rescue StandardError
          FileUtils.rm_f(staged)
          previous ? Rubik::Platform.atomic_write(dest, previous) : FileUtils.rm_f(dest)
          restore_manifest_entry(store, dir, baseline, name)
          raise
        end
      end

      def directory(source, dest, store, baseline, name, &consent)
        suffix = ".tmp.#{::Process.pid}.#{SecureRandom.hex(8)}"
        staged = "#{dest}#{suffix}"
        backup = "#{dest}.old#{suffix}"
        conflict = "#{dest}.conflict#{suffix}"
        had_previous = Dir.exist?(dest)
        dir = File.dirname(dest)
        begin
          FileUtils.rm_rf(staged)
          FileUtils.cp_r(source, staged)
          entry = File.join(staged, "#{name}.rb")
          entry = File.join(staged, "lib", "#{name}.rb") unless File.exist?(entry)
          raise ArgumentError, "Plugin package '#{name}' has no entry file (#{name}.rb)." unless File.exist?(entry)

          touch_heartbeat(staged)
          consent.call(staged)
          FileUtils.mv(dest, backup) if had_previous
          touch_heartbeat(backup) if had_previous
          touch_heartbeat(staged)
          FileUtils.mv(staged, dest)
        rescue Exception # rubocop:disable Lint/RescueException -- Interrupt/SystemExit between the renames must roll back too (issue #748)
          # Staging is the evidence for a failed mv: it goes only once the
          # rollback has put the previous package back (#1009).
          FileUtils.rm_rf(staged) if rollback_directory(dest, backup, conflict, had_previous)
          restore_manifest_entry(store, dir, baseline, name)
          raise
        end
        FileUtils.rm_rf(backup) if had_previous
      end

      def touch_heartbeat(path)
        File.utime(Time.now, Time.now, path)
      rescue SystemCallError => e
        Rubik::Log.warn(:plugin, "could not stamp the install heartbeat on #{path} (#{e.class})")
      end

      # An unreadable timestamp counts as live: the sweep must err toward
      # keeping a directory it cannot date.
      def heartbeat_fresh?(path)
        Time.now - File.mtime(path) < HEARTBEAT_FRESH_SECONDS
      rescue SystemCallError
        true
      end

      # Restore the previous package even when the failed mv left a partial
      # (or concurrently created) dest behind: that copy is moved aside first.
      def rollback_directory(dest, backup, conflict, had_previous)
        return true unless had_previous && File.exist?(backup)

        move_dest_aside(dest, conflict)
        raise Errno::EEXIST, "destination reappeared during rollback" if File.exist?(dest)

        expected = Dir.children(backup).sort
        FileUtils.mv(backup, dest)
        return true if Dir.children(dest).sort == expected

        # A concurrent writer recreated dest during the rename, so mv nested
        # the backup inside it. Pull the intact copy back out and fail closed.
        nested = File.join(dest, File.basename(backup))
        FileUtils.mv(nested, backup) if File.directory?(nested)
        raise Errno::EEXIST, "destination reappeared during backup rename"
      rescue Exception # rubocop:disable Lint/RescueException -- rollback must survive Interrupt/SystemExit raised by a fault-injected mv too
        restore_by_copy(dest, backup, conflict)
      end

      # Last resort: copy the intact backup back without a second rename. The
      # backup is deleted only after the restored copy is verified.
      def restore_by_copy(dest, backup, conflict)
        raise Errno::ENOENT, "backup is gone" unless File.directory?(backup)

        move_dest_aside(dest, conflict)
        raise Errno::EEXIST, "destination reappeared during restore" if File.exist?(dest)

        expected = Dir.children(backup).sort
        FileUtils.cp_r(backup, dest)
        raise Errno::EIO, "restored copy does not match the backup" unless Dir.children(dest).sort == expected

        FileUtils.rm_rf(backup)
        true
      rescue Exception => e # rubocop:disable Lint/RescueException -- preserve the original install failure above all else
        preserve_failed_restore(dest, backup, e)
        false
      end

      # A backup that could not be restored is the last copy of the old
      # package: move it out of the sweep's reach and say where it is.
      def preserve_failed_restore(dest, backup, error)
        kept = "no backup remains at #{backup}"
        if File.directory?(backup)
          touch_heartbeat(backup)
          preserved = "#{backup}#{PRESERVED_SUFFIX}"
          FileUtils.mv(backup, preserved) unless File.exist?(preserved)
          kept = "the previous package is preserved at #{preserved}"
        end
        Rubik::Log.error(:plugin, "install rollback could not restore #{dest} " \
                                  "(#{error.class}: #{error.message}); #{kept}")
      rescue StandardError => e
        Rubik::Log.error(:plugin, "install rollback could not restore #{dest} " \
                                  "(#{error.class}: #{e.class}: #{e.message}); the backup stays at #{backup}")
      end

      def move_dest_aside(dest, conflict)
        return unless File.exist?(dest)

        FileUtils.mv(dest, conflict)
        Rubik::Log.warn(:plugin, "install rollback moved a conflicting destination aside to #{conflict}")
      end

      # Reclaim staging/backup directories left behind by an interrupted
      # install (issue #748). A different live PID's directory is kept.
      def sweep_stale_dirs(dir)
        return unless Dir.exist?(dir)

        Dir.children(dir).each do |entry|
          path = File.join(dir, entry)
          # Invalid-byte filenames make the regex match raise ArgumentError;
          # they cannot be one of our ASCII staging names anyway.
          next unless entry.valid_encoding? && entry.match?(STALE_DIR_PATTERN)
          next unless File.directory?(path)

          owner = entry[/\.(?:old\.)?tmp\.(\d+)\./, 1].to_i
          next unless reclaimable?(owner, path)
          next if last_copy_backup?(entry, path)

          FileUtils.rm_rf(path)
        rescue SystemCallError, ArgumentError => e
          Rubik::Log.warn(:plugin, "could not sweep stale install directory #{path} (#{e.class}: #{e.message})")
        end
      end

      # A backup is stale only once the new package is in place. Without its
      # destination it is the last copy of the old package.
      def last_copy_backup?(entry, path)
        suffix = entry[BACKUP_SUFFIX_PATTERN]
        return false if suffix.nil? || File.exist?(path.delete_suffix(suffix))

        Rubik::Log.warn_once(path, :plugin, "keeping #{path}: its plugin is not installed, so this backup is the last copy")
        true
      end

      # A live foreign owner keeps its directory. When the platform cannot
      # report liveness (:unknown), only a directory older than
      # UNKNOWN_OWNER_MAX_AGE_SECONDS is reclaimed.
      def reclaimable?(owner, path)
        # A recent heartbeat outranks every other signal (#1009).
        return false if heartbeat_fresh?(path)
        return true if owner == ::Process.pid

        case Rubik::Platform.process_liveness(owner)
        when :dead then true
        when :alive then false
        else Time.now - File.mtime(path) > UNKNOWN_OWNER_MAX_AGE_SECONDS
        end
      end

      # Roll back only the entry this install touched, so consent entries
      # another process wrote meanwhile survive.
      def restore_manifest_entry(store, dir, baseline, name)
        manifests = store.manifest_store
        manifests.with_manifest_lock(dir) do
          current = store.load_manifest(dir)
          before = current.dup
          if baseline.is_a?(Hash) && baseline.key?(name)
            current[name] = baseline[name]
          else
            current.delete(name)
          end
          store.save_manifest(dir, current) unless current == before
        end
      rescue StandardError => e
        # Never mask the install failure that brought us here.
        Rubik::Log.warn(:plugin,
                        "rollback could not restore manifest entry '#{name}' in #{dir} (#{e.class}: #{e.message})")
      end
    end
  end
end
