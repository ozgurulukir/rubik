# frozen_string_literal: true

require "fileutils"
require "securerandom"
require_relative "../platform"
require_relative "package_inventory"

module Rubik
  module Plugin
    # Staged installs for plugin adds (issue #691): consent is recorded before
    # the new copy becomes visible, and every failure restores the old copy.
    module InstallTransaction
      UNKNOWN_OWNER_MAX_AGE_SECONDS = 24 * 60 * 60
      # A heartbeat is a live install's proof of progress. While its mtime is
      # younger than this, even a same-PID or unknowable-owner directory is
      # off-limits to the stale sweep (issue #1009 finding 4): a slow install
      # must never be reclaimed just because its owner cannot be classified.
      HEARTBEAT_FRESH_SECONDS = 24 * 60 * 60

      module_function

      def file(source, dest, store, baseline, name, scope)
        dir = File.dirname(dest)
        previous = File.file?(dest) ? File.binread(dest) : nil
        staged = "#{dest}.tmp.#{::Process.pid}.#{SecureRandom.hex(8)}"
        begin
          FileUtils.cp(source, staged)
          store.manifest_store.record_hash(dir, name, PackageInventory.file_hash(staged), scope: scope)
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
          # Keep staging untouched until rollback succeeds: the staged copy is
          # the evidence for diagnosing a failed mv (issue #1009 finding 1).
          rolled_back = rollback_directory(dest, backup, conflict, had_previous)
          FileUtils.rm_rf(staged) if rolled_back
          restore_manifest_entry(store, dir, baseline, name)
          raise
        end
        FileUtils.rm_rf(backup) if had_previous
      end

      # A fresh heartbeat marks an in-flight install regardless of PID
      # liveness: a slow install must not be swept just because its owner is
      # a different process (or cannot be classified at all).
      def touch_heartbeat(staged)
        File.utime(Time.now, Time.now, staged)
      rescue SystemCallError
        nil
      end

      def heartbeat_fresh?(path)
        Time.now - File.mtime(path) < HEARTBEAT_FRESH_SECONDS
      rescue SystemCallError
        false
      end

      # Restore the previous package even when the failed mv left a partial
      # (or concurrently created) dest behind: move that copy aside to a
      # unique conflict path first, then put the backup back. Staging is
      # deliberately left in place on a rollback failure so the original
      # evidence survives for diagnosis (issue #1009 finding 1).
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
        begin
          # Last resort: a backup that is still intact can be copied back
          # without relying on a second rename. A partial destination from
          # the failed rename must be moved aside first; deleting the backup
          # before a verified copy would lose the old plugin permanently.
          return false unless File.exist?(backup)

          move_dest_aside(dest, conflict)
          raise Errno::EEXIST, "destination reappeared during restore" if File.exist?(dest)

          expected = Dir.children(backup).sort
          FileUtils.cp_r(backup, dest)
          return false unless Dir.children(dest).sort == expected

          FileUtils.rm_rf(backup)
          true
        rescue Exception => e # rubocop:disable Lint/RescueException -- preserve the original install failure above all else
          touch_heartbeat(backup) if File.exist?(backup)
          Rubik::Log.error(:plugin, "install rollback could not restore #{dest} from #{backup} " \
                                    "(#{e.class}: #{e.message}); staging and backup were preserved")
          false
        end
      end

      def move_dest_aside(dest, conflict)
        return unless File.exist?(dest)

        FileUtils.mv(dest, conflict)
        Rubik::Log.warn(:plugin, "install rollback moved a conflicting destination aside to #{conflict}")
      end

      # Reclaim staging/backup directories left behind by an interrupted
      # install (issue #748). Only directories named by this module's suffix
      # are touched; a different live PID's in-flight staging dir is kept.
      def sweep_stale_dirs(dir)
        return unless Dir.exist?(dir)

        Dir.children(dir).each do |entry|
          path = File.join(dir, entry)
          # Invalid-byte filenames make the regex match raise ArgumentError;
          # they cannot be one of our ASCII staging names anyway.
          next unless entry.valid_encoding? && entry.match?(/\.(?:old\.)?tmp\.\d+\.[0-9a-f]{16}\z/)
          next unless File.directory?(path)

          owner = entry[/\.(?:old\.)?tmp\.(\d+)\./, 1].to_i
          next unless reclaimable?(owner, path)

          FileUtils.rm_rf(path)
        rescue SystemCallError, ArgumentError => e
          Rubik::Log.warn(:plugin, "could not sweep stale install directory #{path} (#{e.class}: #{e.message})")
        end
      end

      # A live foreign owner keeps its directory. When the platform cannot
      # report liveness (:unknown), only a directory older than
      # UNKNOWN_OWNER_MAX_AGE_SECONDS is reclaimed, so a concurrent install
      # is never swept from under it.
      def reclaimable?(owner, path)
        # A recent heartbeat wins over every other signal: this install may
        # still be progressing even when its owner is dead/unknowable (the
        # owner may have forked, or liveness probing may be unreliable).
        return false if heartbeat_fresh?(path)
        return true if owner == ::Process.pid

        case Rubik::Platform.process_liveness(owner)
        when :dead then true
        when :alive then false
        else Time.now - File.mtime(path) > UNKNOWN_OWNER_MAX_AGE_SECONDS
        end
      end

      # Roll back only the entry this install touched. Re-saving the whole
      # baseline snapshot would clobber consent entries another process wrote
      # between the snapshot and the failed install.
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
        # Never mask the install failure that brought us here; surface the
        # rollback gap for the operator instead.
        Rubik::Log.warn(:plugin,
                        "rollback could not restore manifest entry '#{name}' in #{dir} (#{e.class}: #{e.message})")
      end
    end
  end
end
