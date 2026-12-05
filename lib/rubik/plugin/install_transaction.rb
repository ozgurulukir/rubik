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
        had_previous = Dir.exist?(dest)
        dir = File.dirname(dest)
        begin
          FileUtils.rm_rf(staged)
          FileUtils.cp_r(source, staged)
          entry = File.join(staged, "#{name}.rb")
          entry = File.join(staged, "lib", "#{name}.rb") unless File.exist?(entry)
          raise ArgumentError, "Plugin package '#{name}' has no entry file (#{name}.rb)." unless File.exist?(entry)

          consent.call(staged)
          FileUtils.mv(dest, backup) if had_previous
          FileUtils.mv(staged, dest)
        rescue Exception # rubocop:disable Lint/RescueException -- Interrupt/SystemExit between the renames must roll back too (issue #748)
          FileUtils.rm_rf(staged)
          FileUtils.mv(backup, dest) if had_previous && File.exist?(backup) && !File.exist?(dest)
          restore_manifest_entry(store, dir, baseline, name)
          raise
        end
        FileUtils.rm_rf(backup) if had_previous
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
