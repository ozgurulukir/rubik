# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
# save_manifest atomik yazımı Platform.atomic_write kullanır; dosyanın tek başına
# require edilmesi durumunda da çözümlenebilsin diye açık yüklenir.
require_relative "../platform"
require_relative "../log"
require_relative "../runtime/manifest_store"
require_relative "../config/workspace_trust_store"
require_relative "install_transaction"
require_relative "../runtime/package_inventory"

module Rubik
  module Plugin
    class Storage
      attr_reader :root_dir, :home_dir

      def initialize(root_dir: Dir.pwd, home_dir: ENV.fetch("HOME", nil))
        @root_dir = File.expand_path(root_dir)
        @home_dir = File.expand_path(home_dir || ENV["HOME"] || ".")
        ensure_directories
      end

      def project_plugins_dir = File.join(@root_dir, ".rubik", "plugins")
      def global_plugins_dir = File.join(@home_dir, ".rubik", "plugins")

      def ensure_directories
        [project_plugins_dir, global_plugins_dir].each do |dir|
          FileUtils.mkdir_p(dir)
        rescue SystemCallError => e
          Rubik::Log.warn(:plugin, "Failed to create plugin directory #{dir}: #{e.class}: #{e.message}")
        end
      end

      # Shared manifest primitives (issue #426) live on Runtime::ManifestStore;
      # the plugin plane delegates path resolution, load/save, hash recording,
      # hash verification (constant-time, one policy) and the trust-mode seam.
      def manifest_store
        @manifest_store ||= Runtime::ManifestStore.new
      end

      def manifest_path(dir) = manifest_store.manifest_path(dir)
      def load_manifest(dir) = manifest_store.load_manifest(dir)
      def save_manifest(dir, manifest) = manifest_store.save_manifest(dir, manifest)

      def record_hash(path, scope: :project)
        dir = scope.to_sym == :global ? global_plugins_dir : project_plugins_dir
        manifest_store.record_hash(dir, File.basename(path), Rubik::Runtime::PackageInventory.file_hash(path), scope: scope)
      end

      def project_plugins_trusted? = Rubik::Config::WorkspaceTrustStore.trusted?(@root_dir)

      def verify_integrity(path, scope: :project, content: nil)
        if scope.to_sym == :project && !project_plugins_trusted?
          Rubik::Log.warn(:plugin, "[SECURITY] Refusing project plugin '#{File.basename(path)}': workspace '#{@root_dir}' is not trusted.")
          return :rejected
        end

        return :trusted if manifest_store.trust_mode?

        dir = scope.to_sym == :global ? global_plugins_dir : project_plugins_dir

        package_dir = package_root_for(path, dir)
        return verify_package_integrity(package_dir, scope: scope) if package_dir

        basename = File.basename(path)
        manifest = load_manifest(dir)

        current_content = content || (File.exist?(path) ? File.binread(path) : "")
        current_hash = Rubik::Runtime::PackageInventory.content_hash(current_content)

        case manifest_store.verify_entry(manifest, basename, current_hash)
        when :verified
          :verified
        when :drift
          Rubik::Log.warn(:plugin, "[SECURITY] Integrity check failed for plugin '#{basename}': file modified since adding.")
          :rejected
        when :unknown
          Rubik::Log.warn(:plugin, "[SECURITY] Unknown plugin file '#{basename}' not in manifest. Skipping.")
          :rejected
        end
      end

      # Records the operator's consent for a whole package: the inventory is
      # the consent snapshot that verify_package_integrity later compares
      # against. Keyed by plugin name (the package root's basename).
      def record_package(plugin_dir, name, scope: :project)
        target_dir = scope.to_sym == :global ? global_plugins_dir : project_plugins_dir
        # Inventory the staged package before taking the manifest lock: hashing
        # every file can be slow and must not serialise unrelated installs.
        files = Rubik::Runtime::PackageInventory.inventory(plugin_dir)
        # Fail-closed on a corrupt manifest (issue #596, cf. record_hash).
        manifest_store.with_manifest_lock(target_dir) do
          manifest_store.refuse_corrupt_manifest!(target_dir, :record, name.to_s)
          manifest = load_manifest(target_dir)
          entry = { "type" => "directory", "scope" => scope.to_s,
                    "created_at" => Time.now.iso8601, "files" => files }
          save_manifest(target_dir, manifest.merge(name.to_s => entry))
        end
      end

      def discover_plugins(scope: nil)
        plugins = []

        dirs_to_scan = []
        dirs_to_scan << { dir: global_plugins_dir, scope: :global } if scope.nil? || scope == :global
        dirs_to_scan << { dir: project_plugins_dir, scope: :project } if scope.nil? || scope == :project

        dirs_to_scan.each do |target|
          dir = target[:dir]
          next unless Dir.exist?(dir)

          # Reclaim staging/backup directories an interrupted install left
          # behind before enumerating plugins (issue #748).
          InstallTransaction.sweep_stale_dirs(dir)

          Dir.foreach(dir) do |entry|
            next if entry.start_with?(".")

            full_path = File.join(dir, entry)
            if File.directory?(full_path)
              name = entry
              load_path = File.join(full_path, "lib")
              load_path = full_path unless Dir.exist?(load_path)

              entry_file = File.join(full_path, "#{name}.rb")
              entry_file = File.join(full_path, "lib", "#{name}.rb") unless File.exist?(entry_file)

              plugins << { name: name, path: entry_file, dir: full_path, load_path: load_path, scope: target[:scope], type: :directory } if File.exist?(entry_file)
            elsif File.file?(full_path) && entry.end_with?(".rb")
              name = File.basename(entry, ".rb")
              plugins << { name: name, path: full_path, dir: dir, load_path: dir, scope: target[:scope], type: :file }
            end
          end
        end

        plugins
      end

      def add_plugin(source_path, scope: :project)
        target_dir = scope.to_sym == :global ? global_plugins_dir : project_plugins_dir

        return { ok: false, error: "Source path does not exist: #{source_path}" } unless File.exist?(source_path)

        if File.directory?(source_path)
          plugin_name = File.basename(source_path)
          # Same guard as remove_plugin (issues #554/#596).
          return { ok: false, error: "Invalid plugin name: #{plugin_name.inspect}." } unless safe_plugin_name?(plugin_name, target_dir)

          dest_path = File.join(target_dir, plugin_name)

          if (violation = Rubik::Runtime::PackageInventory.violation(source_path))
            return { ok: false, error: "Plugin package rejected: #{violation}" }
          end

          source_entry = File.join(source_path, "#{plugin_name}.rb")
          source_entry = File.join(source_path, "lib", "#{plugin_name}.rb") unless File.file?(source_entry)
          return { ok: false, error: "Plugin package '#{plugin_name}' has no entry file (#{plugin_name}.rb)." } unless File.file?(source_entry)

          # Re-consenting the installed package must not delete its source.
          if File.identical?(source_path, dest_path)
            record_package(dest_path, plugin_name, scope: scope)
            return { ok: true, name: plugin_name, path: dest_path, type: :directory }
          end

          manifest_store.refuse_corrupt_manifest!(target_dir, :record, plugin_name)
          InstallTransaction.directory(source_path, dest_path, self, load_manifest(target_dir), plugin_name) do |staged|
            record_package(staged, plugin_name, scope: scope)
          end

          { ok: true, name: plugin_name, path: dest_path, type: :directory }
        else
          source_name = File.basename(source_path)
          plugin_name = File.basename(source_path, ".rb")
          # Same guard as remove_plugin (issue #554) before the cp (issue #596).
          return { ok: false, error: "Invalid plugin name: #{plugin_name.inspect}." } unless safe_plugin_name?(source_name, target_dir)

          dest_path = File.join(target_dir, source_name)
          manifest_store.refuse_corrupt_manifest!(target_dir, :record, source_name)
          InstallTransaction.file(source_path, dest_path, self, load_manifest(target_dir), source_name, scope)

          { ok: true, name: plugin_name, path: dest_path, type: :file }
        end
      rescue StandardError => e
        { ok: false, error: e.message }
      end

      def remove_plugin(name, scope: :project)
        target_dir = scope.to_sym == :global ? global_plugins_dir : project_plugins_dir

        return { ok: false, error: "Invalid plugin name: #{name.to_s.inspect}." } unless safe_plugin_name?(name, target_dir)

        file_path = File.join(target_dir, "#{name}.rb")
        dir_path = File.join(target_dir, name.to_s)

        # Re-load and save under the manifest lock: an unlocked cycle drops a
        # concurrent install, which boot then rejects (issues #691/#748).
        removed = false
        manifest_store.with_manifest_lock(target_dir) do
          manifest_store.refuse_corrupt_manifest!(target_dir, :delete, name.to_s)
          manifest = load_manifest(target_dir)
          if File.exist?(file_path)
            manifest.delete("#{name}.rb")
            removed = true
          elsif Dir.exist?(dir_path)
            manifest.delete(name.to_s)         # package inventory (current format)
            manifest.delete("#{name}.rb")      # legacy entry-file-only key
            removed = true
          end
          next unless removed

          save_manifest(target_dir, manifest)
          File.exist?(file_path) ? FileUtils.rm_f(file_path) : FileUtils.rm_rf(dir_path)
        end

        removed ? { ok: true } : { ok: false, error: "Plugin '#{name}' not found in #{scope} scope." }
      rescue StandardError => e
        { ok: false, error: e.message }
      end

      private

      # A plugin name must resolve to a single path component directly under
      # target_dir. Reject separators, traversal components (`.`/`..`),
      # absolute paths and NUL bytes before any rm_f/rm_rf (issue #554).
      # Any ordinary single-component name is allowed, so plugins keep working.
      def safe_plugin_name?(name, target_dir)
        component = name.to_s
        return false if component.empty? || component == "." || component == ".."
        return false if component.match?(%r{[/\\\0]})

        base = File.expand_path(target_dir)
        candidate = File.expand_path(component, base)
        candidate.start_with?("#{base}#{File::SEPARATOR}") && File.dirname(candidate) == base
      rescue ArgumentError
        false
      end

      # The package root for a path inside the plugins dir: plugins/<first
      # segment> when that segment is a DIRECTORY; nil for a single-file
      # plugin or a path outside the plugins dir.
      def package_root_for(path, plugins_dir)
        base = File.expand_path(plugins_dir)
        prefix = "#{base}#{File::SEPARATOR}"
        expanded = File.expand_path(path)
        return nil unless expanded.start_with?(prefix)

        first = expanded.delete_prefix(prefix).split(File::SEPARATOR, 2).first
        return nil if first.nil? || first.empty? || first == ".."

        candidate = "#{base}#{File::SEPARATOR}#{first}"
        File.directory?(candidate) ? candidate : nil
      rescue ArgumentError
        nil
      end

      # Whole-package verification. A legacy (entry-file-only) manifest cannot
      # vouch for helpers that were never consented to, so it is rejected with
      # an explicit re-consent path (re-add, or RUBIK_TRUST_OVERLAYS=1).
      def verify_package_integrity(package_dir, scope: :project)
        dir = scope.to_sym == :global ? global_plugins_dir : project_plugins_dir
        name = File.basename(package_dir)
        entry = load_manifest(dir)[name]

        unless entry.is_a?(Hash) && entry["type"] == "directory" && entry["files"].is_a?(Hash)
          Rubik::Log.warn(:plugin, "[SECURITY] Directory plugin '#{name}' has no package inventory in the manifest " \
                                   "(legacy manifest). Skipping; re-add it with '!plugin add' or set RUBIK_TRUST_OVERLAYS=1 to trust it.")
          return :rejected
        end

        current = nil
        begin
          current = Rubik::Runtime::PackageInventory.inventory(package_dir)
        rescue Rubik::Runtime::PackageInventory::Violation => e
          Rubik::Log.warn(:plugin, "[SECURITY] Integrity check failed for plugin package '#{name}': #{e.message}. " \
                                   "Re-add it with '!plugin add' or set RUBIK_TRUST_OVERLAYS=1 to trust it.")
          return :rejected
        end

        drift = Rubik::Runtime::PackageInventory.drift(entry["files"], current)
        return :verified if drift.empty?

        Rubik::Log.warn(:plugin, "[SECURITY] Integrity check failed for plugin package '#{name}': #{drift}. " \
                                 "Re-add it with '!plugin add' or set RUBIK_TRUST_OVERLAYS=1 to trust it.")
        :rejected
      end
    end
  end
end
