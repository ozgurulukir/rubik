# frozen_string_literal: true

require "yaml"
require "yaml/store"
require "fileutils"
require_relative "../log"
require_relative "pruner"
require_relative "save_lock"

module Rubik
  class Config
    module Store
      include SaveLock

      def global_config_path
        File.join(@home_dir, ".rubik", "config.yml")
      end

      def store_for(scope = :project)
        scope_sym = scope.to_s.downcase.to_sym
        path = case scope_sym
               when :project
                 project_config_path
               when :global
                 global_config_path
               else
                 scope.to_s
               end

        @stores ||= {}
        @stores[path] ||= begin
          begin
            FileUtils.mkdir_p(File.dirname(path))
          rescue SystemCallError => e
            Rubik::Log.warn(:config, "Failed to create config directory #{File.dirname(path)}: #{e.message}") if ENV["RUBIK_DEBUG"]
          end
          YAML::Store.new(path, true)
        end
      end

      # Compatibility/test seam only: since #772 production saves end in atomic_write (PStore's in-place save is not crash-durable; see #807).
      def transaction(scope = :project, read_only: false, &)
        store = store_for(scope)
        store.transaction(read_only, &)
      end

      # Persists configuration to the targeted scope (:global or :project) on disk.
      # Semantics of deep_merge: in-memory @data is deep_merged over disk YAML to keep
      # unmanaged keys, while provider sections ("models"/"model") are overwritten to
      # clear stale specs. Both source and merged data undergo schema validation.
      # `deletions` are dot-paths removed from the merged snapshot after the merge —
      # deep_merge deliberately keeps disk-only keys, so a nested delete must be
      # replayed here or the disk copy would resurrect it.
      #
      # The read-merge-validate-write sequence is serialized across processes
      # by a sidecar flock and ends in Platform.atomic_write (issue #772):
      # PStore's fast save strategy opens the target path directly, so a
      # symlinked config file would be written through; atomic_write's
      # temp+rename replaces a swapped-in symlink instead of following it.
      def save!(scope = :global, deletions: [])
        return self if scope.nil? || scope == false || scope.to_s.downcase == "session" || scope.to_s.downcase == "none"

        scope_sym = scope.to_s.downcase.to_sym == :project ? :project : :global
        if scope_sym == :project && project_config_path_refused?
          return { ok: false, error: "refusing to save the project config: every candidate under #{@root_dir} " \
                                     "is a symlink or resolves outside the workspace root" }
        end

        target_path = scope_sym == :project ? project_config_path : global_config_path
        begin
          FileUtils.mkdir_p(File.dirname(target_path))
        rescue SystemCallError
          nil
        end
        return { ok: false, error: "refusing to save: #{target_path} is a symlink" } if scope_sym == :project && File.symlink?(target_path)

        ensure_owner_only!(target_path)

        with_config_file_lock(target_path) do
          # Read existing data on disk (read-only) instead of opening a write
          # transaction, so the merge and validation happen before any bytes move.
          existing = load_yaml(target_path)
          scope_data = (scope_sym == :project ? @project_layer : @global_layer) || {}
          merged = deep_merge(existing, deep_stringify_keys(scope_data))

          # Explicitly overwrite model and role specs so stale keys from prior providers are not retained
          if scope_data["models"].is_a?(Hash)
            merged["models"] ||= {}
            scope_data["models"].each do |r_name, r_spec|
              merged["models"][r_name.to_s] = deep_dup(r_spec)
            end
          end
          merged["model"] = deep_dup(scope_data["model"]) if scope_data["model"].is_a?(Hash)

          # Issue #772: the untrusted filter runs at boot, but the disk file
          # still holds the stripped keys. A project-scope save merges them back
          # into @project_layer and the next delete resurrects them. Strip here
          # so both the on-disk file and the rebuilt layer stay clean.
          merged = filter_untrusted_project_config(merged) if scope_sym == :project && untrusted_project_workspace?

          # Replay nested deletions so validate_schema sees what will be written.
          # A blocked path means the deletion cannot reach disk and would
          # silently resurrect on the next load — fail the save like a
          # schema violation.
          unapplied = Array(deletions).select { |path| deep_delete(merged, path) == :blocked }
          validation_error = "could not apply deletion(s): #{unapplied.join(', ')}" if unapplied.any?

          # Prune redundant defaults against DEFAULT_CONFIG on save
          pruned = Pruner.prune(merged, DEFAULT_CONFIG)

          # Schema validation
          unless validation_error
            begin
              validate_schema(@data)
              validate_schema(pruned)
            rescue ArgumentError => e
              validation_error = e.message
            end
          end

          if validation_error
            { ok: false, error: validation_error }
          else
            Rubik::Platform.atomic_write(target_path, YAML.dump(pruned))
            if scope_sym == :project
              @project_layer = deep_dup(pruned)
            else
              @global_layer = deep_dup(pruned)
            end

            if File.exist?(target_path)
              begin
                File.chmod(0o600, target_path)
              rescue StandardError => e
                # The config file may hold secret references; a chmod failure
                # leaves it possibly world-readable with no other trace.
                Rubik::Log.warn(:config, "[Config] 0600 chmod failed on #{target_path}: #{e.class}: #{e.message}")
                nil
              end
            end
            { ok: true, path: target_path, scope: scope_sym }
          end
        end
      rescue StandardError => e
        { ok: false, error: e.message }
      end

      private

      # Issue #772: trust is resolved through the core trust store, not the
      # interactive CLI module, so the boot filter and project-save strip work
      # identically whether or not Rubik::CLI::WorkspaceTrust was loaded.
      def untrusted_project_workspace?
        !Rubik::Security::WorkspaceTrustStore.trusted?(@root_dir)
      end

      # Provider api_key values persist in these stores, so the file must be
      # owner-only from the first byte on disk: YAML::Store creates a missing
      # file with the process umask (typically 0644), and pre-creating at
      # 0600 closes that window. A chmod failure keeps best-effort saving.
      def ensure_owner_only!(path)
        FileUtils.touch(path) unless File.exist?(path)
        File.chmod(0o600, path)
      rescue SystemCallError => e
        # Same trace as the post-save chmod: the file may hold secret references.
        Rubik::Log.warn(:config, "[Config] 0600 chmod failed on #{path}: #{e.class}: #{e.message}")
      end

      def ensure_rubik_directories
        rubik_home = File.join(@home_dir, ".rubik")
        ["snapshots", "sessions", "commands", "tools"].each do |sub|
          FileUtils.mkdir_p(File.join(rubik_home, sub))
        end
      rescue SystemCallError => e
        @warnings << "Could not create ~/.rubik directory: #{e.message}"
      end

      def load_yaml(path)
        return {} unless File.exist?(path)

        store = store_for(path)
        data = store.transaction(true) do
          store.roots.to_h { |root| [root, store[root]] }
        end
        data.is_a?(Hash) ? deep_stringify_keys(data) : {}
      rescue Psych::Exception, PStore::Error, SystemCallError => e
        # Psych::Exception, not just SyntaxError: YAML::Store#load safe_loads
        # without aliases or Date, so a hand-edited "x: 2026-01-01" raises
        # Psych::DisallowedClass and must still boot with defaults + warning.
        # PStore::Error covers a non-Hash document (a YAML sequence or scalar)
        # whose roots cannot be enumerated — a hand-edit, not a boot crash.
        warn_msg = "Cannot load config because #{e.message}. To fix, verify valid YAML syntax in #{path}."
        @warnings << warn_msg
        {}
      end
    end
  end
end
