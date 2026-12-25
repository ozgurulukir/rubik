# frozen_string_literal: true

require "fileutils"
require "find"
require "digest"
require "pathname"
require "monitor"
require_relative "apply_transaction"
require_relative "apply_intent_log"
require_relative "path_validator"
require_relative "../config_reader"
require_relative "diff"
require_relative "../errors"
require_relative "../log"
require_relative "../platform"
require_relative "../uris"
require_relative "../security/audit_log"
require_relative "../security/path_policy"

module Rubik
  module Buffer
    class InvalidPathError < Rubik::Error; end
    class FileTooLargeError < Rubik::Error; end

    # Mid-run apply failure with the partial-progress report (issue #146):
    # the buffer is NOT a multi-file transaction — entries already written
    # stay on disk, and this error says exactly which. `kind` names the
    # failure class (:write_failed or :containment_blocked); `cause` carries
    # the underlying error. `pending` lists this run's entries that are
    # still dirty (a retry writes only those).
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
      MAX_FILE_BYTES = 10 * 1024 * 1024

      attr_reader :root_dir, :dirty_files, :additional_roots, :rw_roots, :allowed_external_dirs, :rw_allowed_dirs,
                  :guard, :last_conflicts, :last_skipped, :last_scope_skipped
      attr_accessor :allow_external_writes, :config, :snapshot_store, :staging_scope

      # @param guard [#verify_path_write!, nil] path verifier; defaults to a
      #   narrow Security::PathPolicy + Security::AuditLog when omitted.
      def initialize(root_dir: Dir.pwd, additional_roots: [], allowed_external_dirs: [], allow_external_writes: false,
                     event_bus: nil, guard: nil, config: nil)
        @monitor = Monitor.new
        @root_dir = File.expand_path(root_dir)
        @additional_roots = (additional_roots || []).map { |r| File.expand_path(r.to_s, @root_dir) }.uniq
        @allowed_external_dirs = (allowed_external_dirs || []).map { |d| File.expand_path(d.to_s, @root_dir) }.uniq
        @allow_external_writes = allow_external_writes || false
        @rw_roots = Set.new
        # Only dirs explicitly persisted as read-write regain write access on
        # reload; the rest stay read-only (issue #688). Configs that predate
        # the mode key keep the legacy read-write default.
        persisted_rw = Rubik::Config.get(config, "workspace.rw_allowed_dirs", nil)
        @rw_allowed_dirs = if persisted_rw.nil?
                             Set.new(@allowed_external_dirs)
                           else
                             Set.new(Array(persisted_rw).map { |d| File.expand_path(d.to_s, @root_dir) })
                           end
        @event_bus = event_bus
        @guard = guard || Rubik::Security::PathPolicy.new(audit: Rubik::Security::AuditLog.new)
        @config = config
        @buffer = {}
        @dirty_files = {}
        @original_hashes = {}
        @last_conflicts = [].freeze
        @last_skipped = [].freeze
        # Ownership scoping (incident 2026-12-06): every dirty path records the
        # staging token of the agent that wrote it (nil = root/operator). A
        # scoped apply! flushes only its own token; an unscoped apply! still
        # flushes everything (the legitimate global flush for `!apply`).
        @dirty_owners = {}
        @staging_scope = nil
        @last_scope_skipped = [].freeze
        @last_applied = nil
        @apply_transaction = ApplyTransaction.new(
          overlay: ApplyTransaction::Overlay.new(@buffer, @dirty_files, @original_hashes),
          disk_policy: self,
          event_bus: event_bus
        )
      end

      def add_root(path, rw: false) # rubocop:disable Naming/MethodParameterName -- rw: bilinçli kisa kwarg
        @monitor.synchronize do
          expanded = File.expand_path(path.to_s, @root_dir)
          @additional_roots << expanded unless @additional_roots.include?(expanded)
          if rw
            @rw_roots << expanded
          else
            @rw_roots.delete(expanded)
          end
          expanded
        end
      end

      def remove_root(path)
        @monitor.synchronize do
          expanded = File.expand_path(path.to_s, @root_dir)
          @additional_roots.delete(expanded)
          @rw_roots.delete(expanded)
          expanded
        end
      end

      # `rw: nil` (config-wiring / injected-buffer reloads) preserves the
      # persisted mode instead of silently promoting a read-only grant.
      def add_allowed_dir(path, rw: nil) # rubocop:disable Naming/MethodParameterName -- rw: bilinçli kisa kwarg
        @monitor.synchronize do
          expanded = File.expand_path(path.to_s, @root_dir)
          @allowed_external_dirs << expanded unless @allowed_external_dirs.include?(expanded)
          rw = @rw_allowed_dirs.include?(expanded) if rw.nil?
          if rw
            @rw_allowed_dirs << expanded
          else
            @rw_allowed_dirs.delete(expanded)
          end
          expanded
        end
      end

      def remove_allowed_dir(path)
        @monitor.synchronize do
          expanded = File.expand_path(path.to_s, @root_dir)
          @allowed_external_dirs.delete(expanded)
          @rw_allowed_dirs.delete(expanded)
          expanded
        end
      end

      # Builds a child manager carrying this manager's complete workspace
      # policy — roots, external dirs, write modes, guard, config, plus the
      # LIVE read-write grant sets. The constructor seeds grant modes from
      # persisted config only, so policy copies that re-run it (branch
      # subagent spawns) silently dropped every `--rw` grant added after
      # boot via `!workspace add --rw` / `!allow-dir --rw`, and the branch
      # then blocked its writes on already-granted roots. Dirty-buffer
      # state, the staging scope, the event bus and the snapshot store are
      # deliberately not inherited: a derived manager starts clean and
      # scopes its own durability artifacts.
      def derive(snapshot_store: nil)
        # The grant sets are monitor-guarded live state (add_root /
        # add_allowed_dir mutate them under the lock); read them the same way.
        # Monitor is reentrant, so derived managers may derive further.
        @monitor.synchronize do
          child = Manager.new(
            root_dir: @root_dir,
            additional_roots: @additional_roots.dup,
            allowed_external_dirs: @allowed_external_dirs.dup,
            allow_external_writes: @allow_external_writes,
            guard: @guard,
            config: @config
          )
          child.inherit_runtime_grants(@rw_roots.dup, @rw_allowed_dirs.dup)
          child.snapshot_store = snapshot_store
          child
        end
      end

      protected

      # derive()'s graft seam: granting is an explicit add_root /
      # add_allowed_dir act, so the constructor takes no grant arguments —
      # the parent hands over its live sets here instead.
      def inherit_runtime_grants(rw_roots, rw_allowed_dirs)
        @rw_roots = rw_roots
        @rw_allowed_dirs = rw_allowed_dirs
      end

      public

      def sanitize_path(path, for_write: false)
        # A rubik:// URI (or its normalised rubik:/ form) is a virtual address,
        # not a path. Reject on the write seam before expand_path turns it
        # into a worktree-relative `rubik:` directory. Reads deliberately keep
        # the documented UriResolver fall-through for unknown schemes.
        if for_write && Rubik::Uris::VIRTUAL_PATH.match?(path.to_s.strip)
          raise InvalidPathError, "Cannot use '#{path}' as a file path: rubik:// addresses are virtual. " \
                                  "Write work artifacts with the `storage` tool and read them with read_file."
        end

        expanded = begin
          File.expand_path(path.to_s, @root_dir)
        rescue ArgumentError => e
          # A NUL byte (or another malformed name) is a path-policy
          # rejection, not an internal ArgumentError (issue #766).
          raise InvalidPathError, "Invalid path '#{path}': #{e.message}"
        end

        # Boundary containment (symlink escape): lexical prefix matching is
        # the floor; containment_root additionally resolves symlinks on BOTH
        # sides, so a link planted inside the root cannot redirect
        # reads/writes outside it. Stored buffer keys stay lexical.
        matched_kind, matched_dir = containment_root(expanded)

        unless matched_dir
          all_allowed = ([@root_dir] + @additional_roots + @allowed_external_dirs).uniq
          raise InvalidPathError,
                "Path traversal attempt blocked: '#{path}'. Not within primary root, allowed workspace roots, " \
                "or external allowed dirs: #{all_allowed.join(', ')}"
        end

        matched_root = matched_kind == :root ? matched_dir : nil
        matched_ext = matched_kind == :external ? matched_dir : nil

        rel_or_exp = if matched_root && Rubik::Platform.path_equal?(matched_root, @root_dir)
                       begin
                         rel = Pathname.new(expanded).relative_path_from(Pathname.new(@root_dir)).to_s.gsub("\\", "/")
                         rel == "." ? "." : rel
                       rescue ArgumentError
                         expanded
                       end
                     else
                       expanded
                     end

        if for_write
          # Critical path security check (@guard is always assigned in
          # initialize — the historical re-fallback here was unreachable).
          # Pass the ROOT-ANCHORED expanded path: the guard's lexical
          # candidates and its symlink resolution both anchor to the process
          # cwd, which diverges from the workspace root when the REPL is
          # launched from elsewhere — resolving relative keys there would
          # inspect the wrong tree.
          begin
            @guard.verify_path_write!(expanded)
          rescue Rubik::Security::BlockedWriteError => e
            raise InvalidPathError, e.message
          end

          if matched_root && !Rubik::Platform.path_equal?(matched_root, @root_dir)
            if !@allow_external_writes && @rw_roots.none? { |r| Rubik::Platform.path_equal?(r, matched_root) }
              raise InvalidPathError,
                    "Write blocked on external workspace root: '#{path}'. To fix, add it with `!workspace add #{path} --rw` " \
                    "(or `!allow-dir #{path} --rw`), or set 'workspace.allow_external_writes: true'."
            end
          elsif matched_ext
            if !@allow_external_writes && @rw_allowed_dirs.none? { |d| Rubik::Platform.path_equal?(d, matched_ext) }
              raise InvalidPathError,
                    "Write blocked on external allowed directory: '#{path}'. To fix, re-grant it with `!allow-dir #{path} --rw` " \
                    "or set 'workspace.allow_external_writes: true'."
            end
          end
        end

        rel_or_exp
      end

      # Reads a file from the buffer (if dirty) or from disk. Raw bytes —
      # including CRLF line endings and invalid UTF-8 sequences — are
      # preserved end-to-end: a read/edit/write cycle must not normalize
      # line endings (issue #544) or scrub binary content (issue #628).
      # Conflict-detection hashes are computed from those same raw bytes.
      #
      # @param path [String] file path relative to the root directory
      # @param reload [Boolean] force reload from disk, discarding in-memory buffer if present
      # @param from_disk [Boolean] read directly from disk without modifying buffer or original hashes
      # @return [String, nil] the file content, or nil if the file does not exist
      def read(path, reload: false, from_disk: false)
        @monitor.synchronize do
          rel_path = sanitize_path(path, for_write: false)
          if reload
            @buffer.delete(rel_path)
            @dirty_files.delete(rel_path)
            @dirty_owners.delete(rel_path)
            @original_hashes.delete(rel_path)
            @last_conflicts = @last_conflicts.reject { |c| c == rel_path }.freeze
          end

          if from_disk
            full_path = File.expand_path(rel_path, @root_dir)
            # A directory is not readable content — answer nil like a missing
            # file instead of raising Errno::EISDIR (issue #766).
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
          @buffer.delete(rel_path)
          @dirty_files.delete(rel_path)
          @dirty_owners.delete(rel_path)
          @original_hashes.delete(rel_path)
          @last_conflicts = @last_conflicts.reject { |c| c == rel_path }.freeze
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

        # Give the advertised !undo / !rollback commands a producer in
        # the live write path (issue #544). Snapshotting is auxiliary:
        # a storage failure must not turn a successful edit into a
        # failed write. The deflate+disk write runs OUTSIDE the monitor
        # (issue #589) so the whole-buffer snapshot no longer serializes
        # concurrent buffer operations behind its IO; the store reads
        # state through the monitor-protected snapshot_state, and its
        # debouncing coalesces bursts into one write per interval.
        begin
          @snapshot_store&.create_snapshot(self)
        rescue StandardError => e
          Rubik::Log.warn(:buffer, "snapshot recording failed: #{e.class}: #{e.message}")
        end
        content
      end

      # Attribute ONE write to an explicit owner (incident 2026-12-06).
      # Callers that act on behalf of another owner — the completion-time
      # branch merge writing into the ROOT manager — must not inherit
      # whatever `staging_scope` this manager happens to carry, or a scoped
      # flush will classify their write as foreign and never commit it.
      # The Monitor is reentrant (Thread::Monitor, not a plain Mutex), so
      # nesting the synchronized `write` is safe; a concurrent writer is
      # delayed, never mis-attributed.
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

      # Returns whether the buffer has any unapplied file modifications,
      # or whether a specific file path is dirty or unwritten to disk.
      #
      # @param path [String, nil] optional path to check
      # @return [Boolean] true if there are dirty files (or specified path is dirty)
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

      # Returns list of all known files in the buffer and on disk within root_dir.
      # The disk walk happens OUTSIDE the monitor (review 2026-09-17, Finding 4):
      # a full-tree Dir.glob under the lock used to block every concurrent
      # buffer operation on large repos. We snapshot the in-buffer keys under
      # the lock, glob without it, then merge — results may be a few ms stale
      # for callers that only need a fuzzy-match candidate list.
      def all_files
        buffer_keys = @monitor.synchronize { @buffer.keys }
        return buffer_keys unless File.directory?(@root_dir)

        disk_files = begin
          files = []
          root_size = @root_dir.bytesize
          Find.find(@root_dir) do |path|
            next if path.bytesize == root_size

            rel = path.byteslice((root_size + 1)..-1)
            rel = rel.tr("\\", "/") if File::ALT_SEPARATOR

            if rel == ".git" || rel.start_with?(".git/")
              Find.prune if File.directory?(path)
              next
            end

            next if File.directory?(path)

            files << rel
          end
          files
        rescue SystemCallError
          []
        end
        (buffer_keys + disk_files).uniq
      end

      def diff_all
        snapshot = @monitor.synchronize do
          @dirty_files.keys.map { |rel_path| [rel_path, @buffer[rel_path] || ""] }
        end

        diffs = snapshot.map do |rel_path, new_content|
          full_path = File.expand_path(rel_path, @root_dir)
          orig_content = File.exist?(full_path) ? read_file_content(full_path) : ""
          Diff.unified_diff(rel_path, orig_content, new_content)
        end

        diffs.join("\n")
      end

      # Applies dirty buffer entries to disk (per-file atomic writes — NOT a
      # multi-file transaction). Delegates the loop to the extracted
      # ApplyTransaction (issue #472); see that class for the failure and
      # conflict semantics. `on_finish` runs even on a mid-run failure, so
      # the run report (last_conflicts / last_skipped / last_applied) is
      # recorded exactly as before.
      #
      # Crash durability rides the attached snapshot_store (issues #811/#828):
      # a manager WITH a store takes a forced pre-apply snapshot and opens a
      # crash-recoverable ApplyIntentLog, so a hard crash mid-apply is replayed
      # by SnapshotStore#recover_interrupted_apply on the next boot. A manager
      # WITHOUT a store (a host that never attaches one) still applies safely —
      # it degrades to plain atomic per-file writes with no restore point and
      # no recovery log.
      # Ownership scoping (incident 2026-12-06): when `scope` is given only the
      # paths staged by that owner are flushed; paths staged by another live
      # agent are left dirty (never cleared, never reverted) and the skip is
      # LOGGED so the operator can see it instead of guessing. `scope: nil`
      # keeps the historical whole-buffer flush for `!apply` and the root
      # supervisor paths, byte-for-byte.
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

      def apply!(target_paths = nil, policy: nil, scope: nil)
        @monitor.synchronize do
          @last_scope_skipped = [].freeze
          keys_to_apply = if target_paths
                            Array(target_paths).map { |p| sanitize_path(p, for_write: true) }
                          else
                            keys_for_scope(scope)
                          end
          # A scoped apply that selects nothing must not force a pointless
          # synchronous snapshot (and intent log): no disk write follows.
          return [] if keys_to_apply.empty?

          # Issue #811 step 3: force a synchronous pre-apply snapshot, bypassing
          # the #589 debounce, so an interrupted apply always leaves a known-good
          # restore point. A snapshot failure must not abort the apply itself.
          pre_snapshot = begin
            @snapshot_store&.create_snapshot(self, force: true)
          rescue StandardError => e
            Rubik::Log.warn(:buffer, "pre-apply snapshot failed: #{e.class}: #{e.message}")
            nil
          end

          effective_policy = (policy || external_modification_policy).to_s.downcase

          # Issue #811 step 4: open a crash-recoverable intent log for this
          # apply. A hard crash leaves it incomplete so boot can recover; a
          # Ruby-level failure writes finish! in the ensure (no replay).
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
            # Any Ruby-level exit closes the log so the next boot cannot replay
            # an apply this process survived (only SIGKILL/power loss skips the
            # ensure and leaves the log recoverable).
            log_apply_intent(intent, :finish!)
          end
        end
      end

      # When and which files the most recent apply! actually wrote to disk —
      # lets apply_buffer distinguish "buffer was clean because the auto-apply
      # policy already flushed these edits" from "nothing ever happened"
      # (issue #97 finding 6). nil until the first successful apply.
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

      # -- Disk policy adapter for ApplyTransaction (issue #472) ------------
      # Manager serves as the transaction's `disk_policy`: these three are
      # the workspace path policy the apply loop consults. Public because
      # the transaction calls them across the object boundary; not part of
      # the dictionary-facing Manager API.

      # Single source of boundary containment for both the sanitize_path
      # entry check and the apply! re-verification. Returns [kind, dir] with
      # kind :root / :external (dir is the LEXICAL matched root/external
      # dir — downstream keying stays lexical), or nil when the path,
      # symlink-resolved on both sides, escapes every allowed root. The
      # predicate itself lives in PathValidator so the write and diagnostic
      # paths cannot drift (issue #730).
      def containment_root(path)
        root = Rubik::Buffer::PathValidator.containing_root(path, [@root_dir] + @additional_roots)
        return [:root, root] if root

        ext = Rubik::Buffer::PathValidator.containing_root(path, @allowed_external_dirs)
        ext && [:external, ext]
      end

      # Apply-time write authorization (issue #766): a workspace grant
      # revoked after content was buffered must still block the write.
      # Re-runs the for_write branch of sanitize_path (critical-path guard
      # plus external-root/external-dir grants) immediately before the
      # atomic write, so apply time no longer checks containment alone.
      def verify_write_authorization!(rel_path)
        sanitize_path(rel_path, for_write: true)
        true
      end

      def external_modification_policy
        # Config.get resolves the dotted key across Config instances, flat
        # and nested Hashes, and nil — the same contract the hand-rolled
        # triple-dialect block enforced, without the parallel vocabulary.
        Rubik::Config.get(@config, "buffer.on_external_modification", "skip").to_s.downcase
      end

      def disk_hash(rel_path)
        full_path = File.expand_path(rel_path, @root_dir)
        return nil unless File.file?(full_path)

        Digest::SHA256.hexdigest(read_file_content(full_path))
      rescue Errno::ENOENT, Errno::EACCES, Errno::EISDIR
        nil
      end

      # The hash of the content this buffer last read from disk for `rel_path`
      # (the common ancestor a branch forked from). nil when the file was
      # created in-buffer with no on-disk baseline. Issue #821: branch merge
      # consults this to tell "only the branch moved" from "both moved".
      def original_hash(rel_path)
        @monitor.synchronize { @original_hashes[rel_path] }
      end

      # The hash of the manager's CURRENT content for `rel_path`: the buffered
      # (unapplied) bytes if dirty, else the on-disk bytes. Issue #821: a branch
      # merge must compare against this, not disk alone, so a file another
      # branch already merged into the buffer is seen as "the manager moved".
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

      # Best-effort intent-log write: a durability artifact must never turn a
      # successful apply into a raw IOError, nor mask the real write failure.
      def log_apply_intent(intent, method_name, *, **)
        intent&.public_send(method_name, *, **)
      rescue StandardError => e
        Rubik::Log.warn(:buffer, "apply intent log #{method_name} failed: #{e.class}: #{e.message}")
        nil
      end

      # The id of the snapshot only when it actually reached disk; a failed
      # persist (e.g. a >8 MB buffer that cannot compress) leaves no restore
      # point, so recovery must not pretend it has one.
      def persisted_snapshot_id(snapshot)
        return nil unless snapshot && @snapshot_store

        path = File.join(@snapshot_store.storage_dir, "#{snapshot.id}.zdeflate")
        File.exist?(path) ? snapshot.id : nil
      end

      # File.binread keeps raw bytes (text-mode File.read would normalize
      # CRLF on Windows, issue #544). Valid UTF-8 bytes are re-tagged as
      # UTF-8 for the text pipeline; invalid sequences stay verbatim as
      # ASCII-8BIT instead of being scrubbed away, so distinct binary files
      # hash differently and apply byte-identically (issue #628).
      def read_file_content(full_path)
        size = File.size(full_path)
        raise FileTooLargeError, "Cannot read '#{full_path}': file exceeds the #{MAX_FILE_BYTES}-byte limit (#{size} bytes)." if size > MAX_FILE_BYTES

        raw = File.binread(full_path, MAX_FILE_BYTES) || +"".b
        text = raw.dup.force_encoding(Encoding::UTF_8)
        text.valid_encoding? ? text : raw
      end
    end
  end
end
