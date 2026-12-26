# frozen_string_literal: true

require "fileutils"
require "digest"
require "forwardable"
require "monitor"
require_relative "apply_transaction"
require_relative "apply_intent_log"
require_relative "disk_io"
require_relative "workspace_policy"
require_relative "working_tree"
require_relative "../errors"
require_relative "../log"

module Rubik
  module Buffer
    class InvalidPathError < Rubik::Error; end
    class FileTooLargeError < Rubik::Error; end

    # Mid-run apply failure with partial-progress report (issue #146).
    class ApplyFailedError < Rubik::Error
      attr_reader :kind, :applied, :failed, :pending, :conflicts, :skipped

      def initialize(message, kind:, applied: [], failed: nil, pending: [], conflicts: [], skipped: [])
        super(message)
        @kind = kind
        @applied = applied
        @failed = failed
        @pending = pending
        @conflicts = conflicts
        @skipped = skipped
      end
    end

    class Manager
      extend Forwardable

      MAX_FILE_BYTES = DiskIO::MAX_FILE_BYTES

      attr_reader :dirty_files, :last_conflicts, :last_skipped, :last_scope_skipped
      attr_accessor :snapshot_store, :staging_scope

      def_delegators :@policy,
                     :root_dir, :additional_roots, :rw_roots,
                     :allowed_external_dirs, :rw_allowed_dirs, :guard,
                     :allow_external_writes, :allow_external_writes=,
                     :config, :config=,
                     :sanitize_path, :containment_root,
                     :verify_write_authorization!, :external_modification_policy
      def_delegators :@working_tree, :all_files, :diff_all
      def_delegators :@disk, :disk_hash

      # @param guard [#verify_path_write!, nil] path verifier; defaults to a
      #   narrow Security::PathPolicy + Security::AuditLog when omitted.
      def initialize(root_dir: Dir.pwd, additional_roots: [], allowed_external_dirs: [], allow_external_writes: false,
                     event_bus: nil, guard: nil, config: nil)
        @monitor = Monitor.new
        @policy = WorkspacePolicy.new(
          root_dir: root_dir,
          additional_roots: additional_roots,
          allowed_external_dirs: allowed_external_dirs,
          allow_external_writes: allow_external_writes,
          guard: guard,
          config: config,
          invalid_path_error: InvalidPathError
        )
        @root_dir = @policy.root_dir
        @guard = @policy.guard
        @disk = DiskIO.new(root_dir: @root_dir, too_large_error: FileTooLargeError)
        @event_bus = event_bus
        @buffer = {}
        @dirty_files = {}
        @original_hashes = {}
        @last_conflicts = [].freeze
        @last_skipped = [].freeze
        @dirty_owners = {}
        @staging_scope = nil
        @last_scope_skipped = [].freeze
        @last_applied = nil
        @working_tree = WorkingTree.new(
          root_dir: @root_dir,
          buffer_keys: -> { @monitor.synchronize { @buffer.keys } },
          dirty_entries: -> { @monitor.synchronize { @dirty_files.keys.map { |rel_path| [rel_path, @buffer[rel_path] || ""] } } },
          disk: @disk
        )
        @apply_transaction = ApplyTransaction.new(
          overlay: ApplyTransaction::Overlay.new(@buffer, @dirty_files, @original_hashes),
          disk_policy: self,
          event_bus: event_bus
        )
      end

      def add_root(path, rw: false) # rubocop:disable Naming/MethodParameterName -- rw: bilinçli kisa kwarg
        @monitor.synchronize { @policy.add_root(path, rw: rw) }
      end

      def remove_root(path)
        @monitor.synchronize { @policy.remove_root(path) }
      end

      # `rw: nil` (config-wiring / injected-buffer reloads) preserves the
      # persisted mode instead of silently promoting a read-only grant.
      def add_allowed_dir(path, rw: nil) # rubocop:disable Naming/MethodParameterName -- rw: bilinçli kisa kwarg
        @monitor.synchronize { @policy.add_allowed_dir(path, rw: rw) }
      end

      def remove_allowed_dir(path)
        @monitor.synchronize { @policy.remove_allowed_dir(path) }
      end

      # Builds a child manager carrying this manager's workspace policy and
      # live read-write grant sets, with clean buffer state and no event bus.
      def derive(snapshot_store: nil)
        @monitor.synchronize do
          child = Manager.new(
            root_dir: @policy.root_dir,
            additional_roots: @policy.additional_roots.dup,
            allowed_external_dirs: @policy.allowed_external_dirs.dup,
            allow_external_writes: @policy.allow_external_writes,
            guard: @policy.guard,
            config: @policy.config
          )
          child.inherit_runtime_grants(@policy.rw_roots.dup, @policy.rw_allowed_dirs.dup)
          child.snapshot_store = snapshot_store
          child
        end
      end

      protected

      def inherit_runtime_grants(rw_roots, rw_allowed_dirs)
        @policy.inherit_runtime_grants(rw_roots, rw_allowed_dirs)
      end

      public

      # Reads a file from the buffer (if dirty) or from disk. Raw bytes —
      # including CRLF line endings and invalid UTF-8 sequences — are
      # preserved end-to-end: a read/edit/write cycle must not normalize
      # line endings (issue #544) or scrub binary content (issue #628).
      # Conflict-detection hashes are computed from those same raw bytes.
      #
      def read(path, reload: false, from_disk: false)
        @monitor.synchronize do
          rel_path = sanitize_path(path, for_write: false)
          clear_entry(rel_path) if reload

          if from_disk
            full_path = File.expand_path(rel_path, @root_dir)
            return nil unless File.file?(full_path)

            return read_file_content(full_path)
          elsif @buffer.key?(rel_path)
            return @buffer[rel_path].dup
          end

          full_path = File.expand_path(rel_path, @root_dir)
          return nil unless File.file?(full_path)

          content = read_file_content(full_path)
          @original_hashes[rel_path] = Digest::SHA256.hexdigest(content)
          content
        end
      end

      def discard(path)
        @monitor.synchronize do
          rel_path = sanitize_path(path, for_write: false)
          clear_entry(rel_path)
          @event_bus&.emit(:buffer_discarded, path: rel_path)
          rel_path
        end
      end

      def write(path, content, reset_baseline: false)
        raise ArgumentError, "Buffer content must be a String, got #{content.class}" unless content.is_a?(String)
        raise FileTooLargeError, "Cannot write '#{path}': content exceeds the #{MAX_FILE_BYTES}-byte limit (#{content.bytesize} bytes)." if content.bytesize > MAX_FILE_BYTES

        @monitor.synchronize do
          rel_path = sanitize_path(path, for_write: true)
          if reset_baseline || !@original_hashes.key?(rel_path)
            full_path = File.expand_path(rel_path, @root_dir)
            @original_hashes[rel_path] = (Digest::SHA256.hexdigest(read_file_content(full_path)) if File.file?(full_path))
          end

          @buffer[rel_path] = content.dup
          @dirty_files[rel_path] = true
          @dirty_owners[rel_path] = staging_scope
          @event_bus&.emit(:buffer_changed, path: rel_path)
          content
        end

        # Snapshot outside the monitor (issue #589); failure is auxiliary (issue #544).
        begin
          @snapshot_store&.create_snapshot(self)
        rescue StandardError => e
          Rubik::Log.warn(:buffer, "snapshot recording failed: #{e.class}: #{e.message}")
        end
        content
      end

      def write_for_scope(path, content, scope)
        @monitor.synchronize do
          previous = @staging_scope
          begin
            @staging_scope = scope
            write(path, content)
          ensure
            @staging_scope = previous
          end
        end
      end

      def dirty?(path = nil, scope: nil)
        @monitor.synchronize do
          if path
            rel_path = begin
              sanitize_path(path, for_write: false)
            rescue InvalidPathError
              path.to_s
            end

            return scope.nil? || @dirty_owners[rel_path] == scope if @dirty_files.key?(rel_path)
            return scope.nil? || @dirty_owners[path.to_s] == scope if @dirty_files.key?(path.to_s)
            return false unless scope.nil?

            target = if @buffer.key?(rel_path)
                       rel_path
                     elsif @buffer.key?(path.to_s)
                       path.to_s
                     end

            if target
              full_path = File.expand_path(target, @root_dir)
              return true unless File.exist?(full_path)
            end

            false
          elsif scope.nil?
            !@dirty_files.empty?
          else
            # Scoped predicate: another owner's dirt must not make this scope's
            # apply_and_sync think it has work to do (incident 2026-12-06).
            @dirty_files.keys.any? { |k| @dirty_owners[k] == scope }
          end
        end
      end

      # Ownership scoping (incident 2026-12-06): when `scope` is given only the
      # paths staged by that owner are flushed; paths staged by another live
      # agent are left dirty (never cleared, never reverted) and the skip is
      # LOGGED so the operator can see it instead of guessing.
      def keys_for_scope(scope)
        return @dirty_files.keys.dup if scope.nil?

        own, foreign = @dirty_files.keys.partition { |k| @dirty_owners[k] == scope }
        unless foreign.empty?
          Rubik::Log.info(:buffer,
                          "scoped apply(#{scope}) skipped #{foreign.size} path(s) staged by another owner: " \
                          "#{foreign.join(', ')}")
          @last_scope_skipped = foreign.dup.freeze
        end
        own
      end

      # Applies dirty buffer entries to disk (per-file atomic writes — NOT a
      # multi-file transaction). Crash durability rides the attached
      # snapshot_store (issues #811/#828): forced pre-apply snapshot ->
      # ApplyIntentLog -> ApplyTransaction -> finish! in ensure.
      def apply!(target_paths = nil, policy: nil, scope: nil)
        @monitor.synchronize do
          @last_scope_skipped = [].freeze
          keys_to_apply = if target_paths
                            Array(target_paths).map { |p| sanitize_path(p, for_write: true) }
                          else
                            keys_for_scope(scope)
                          end
          return [] if keys_to_apply.empty?

          pre_snapshot = begin
            @snapshot_store&.create_snapshot(self, force: true)
          rescue StandardError => e
            Rubik::Log.warn(:buffer, "pre-apply snapshot failed: #{e.class}: #{e.message}")
            nil
          end

          effective_policy = (policy || external_modification_policy).to_s.downcase

          intent = @snapshot_store && Rubik::Buffer::ApplyIntentLog.new(@snapshot_store.storage_dir)
          consistent_snapshot_id = persisted_snapshot_id(pre_snapshot)
          log_apply_intent(intent, :begin!, keys_to_apply, root_dir: @root_dir, snapshot_id: consistent_snapshot_id)

          begin
            result = @apply_transaction.run(keys_to_apply, effective_policy,
                                            on_commit: ->(path) { log_apply_intent(intent, :commit!, path) },
                                            on_skip: ->(path) { log_apply_intent(intent, :skip!, path) },
                                            on_conflict: ->(path) { log_apply_intent(intent, :conflict!, path) }) do |applied_paths, conflicts, skipped|
              @last_conflicts = conflicts.dup.freeze
              @last_skipped = skipped.dup.freeze
              applied_paths.each { |p| @dirty_owners.delete(p) }
              @last_applied = { at: Time.now.utc, paths: applied_paths.dup.freeze } unless applied_paths.empty?
            end

            @event_bus&.emit(:buffer_applied, paths: result.applied.dup.freeze) unless result.applied.empty?
            result.applied
          ensure
            log_apply_intent(intent, :finish!)
          end
        end
      end

      def last_applied
        @last_applied && { at: @last_applied[:at], paths: @last_applied[:paths] }
      end

      def reset!
        @monitor.synchronize do
          @buffer.clear
          @dirty_files.clear
          @dirty_owners.clear
          @original_hashes.clear
          @last_conflicts = [].freeze
          @last_skipped = [].freeze
          @last_applied = nil
        end
      end

      def snapshot_state
        @monitor.synchronize do
          state = {}
          @dirty_files.each_key do |rel_path|
            state[rel_path] = @buffer[rel_path].dup
          end
          state
        end
      end

      def restore_snapshot_state(state)
        @monitor.synchronize do
          @buffer.clear
          @dirty_files.clear
          state.each do |rel_path, content|
            @buffer[rel_path] = content.dup
            @dirty_files[rel_path] = true
            @dirty_owners[rel_path] = staging_scope
          end
        end
      end

      def original_hash(rel_path)
        @monitor.synchronize { @original_hashes[rel_path] }
      end

      def current_hash(rel_path)
        @monitor.synchronize do
          if @buffer.key?(rel_path)
            Digest::SHA256.hexdigest(@buffer[rel_path].to_s)
          else
            full_path = File.expand_path(rel_path, @root_dir)
            File.file?(full_path) ? Digest::SHA256.hexdigest(read_file_content(full_path)) : nil
          end
        end
      end

      private

      def clear_entry(rel_path)
        @buffer.delete(rel_path)
        @dirty_files.delete(rel_path)
        @dirty_owners.delete(rel_path)
        @original_hashes.delete(rel_path)
        @last_conflicts = @last_conflicts.reject { |c| c == rel_path }.freeze
      end

      def log_apply_intent(intent, method_name, *, **)
        intent&.public_send(method_name, *, **)
      rescue StandardError => e
        Rubik::Log.warn(:buffer, "apply intent log #{method_name} failed: #{e.class}: #{e.message}")
        nil
      end

      def persisted_snapshot_id(snapshot)
        return nil unless snapshot && @snapshot_store

        path = File.join(@snapshot_store.storage_dir, "#{snapshot.id}.zdeflate")
        File.exist?(path) ? snapshot.id : nil
      end

      def read_file_content(full_path)
        @disk.read_file_content(full_path)
      end
    end
  end
end
