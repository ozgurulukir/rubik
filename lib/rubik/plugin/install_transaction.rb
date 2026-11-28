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
          store.save_manifest(dir, baseline)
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
        rescue StandardError
          FileUtils.rm_rf(staged)
          FileUtils.mv(backup, dest) if had_previous && File.exist?(backup) && !File.exist?(dest)
          store.save_manifest(dir, baseline)
          raise
        end
        FileUtils.rm_rf(backup) if had_previous
      end
    end
  end
end
