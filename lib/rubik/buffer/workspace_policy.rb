# frozen_string_literal: true

require "pathname"
require_relative "path_validator"
require_relative "../config_reader"
require_relative "../platform"
require_relative "../uris"
require_relative "../security/audit_log"
require_relative "../security/path_policy"

module Rubik
  module Buffer
    # Workspace root/external-dir grants, path containment, and write
    # authorization policy for Buffer::Manager.
    #
    # Grant mutations are synchronized by the owning Manager's monitor; this
    # class intentionally introduces no second lock.
    class WorkspacePolicy
      attr_reader :root_dir, :additional_roots, :rw_roots, :allowed_external_dirs, :rw_allowed_dirs, :guard
      attr_accessor :allow_external_writes, :config

      def initialize(root_dir: Dir.pwd, additional_roots: [], allowed_external_dirs: [], allow_external_writes: false,
                     guard: nil, config: nil, invalid_path_error: nil)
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
        @guard = guard || Rubik::Security::PathPolicy.new(audit: Rubik::Security::AuditLog.new)
        @config = config
        @invalid_path_error = invalid_path_error || InvalidPathError
      end

      def add_root(path, rw: false) # rubocop:disable Naming/MethodParameterName -- rw: bilinçli kisa kwarg
        expanded = File.expand_path(path.to_s, @root_dir)
        @additional_roots << expanded unless @additional_roots.include?(expanded)
        if rw
          @rw_roots << expanded
        else
          @rw_roots.delete(expanded)
        end
        expanded
      end

      def remove_root(path)
        expanded = File.expand_path(path.to_s, @root_dir)
        @additional_roots.delete(expanded)
        @rw_roots.delete(expanded)
        expanded
      end

      # `rw: nil` (config-wiring / injected-buffer reloads) preserves the
      # persisted mode instead of silently promoting a read-only grant.
      def add_allowed_dir(path, rw: nil) # rubocop:disable Naming/MethodParameterName -- rw: bilinçli kisa kwarg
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

      def remove_allowed_dir(path)
        expanded = File.expand_path(path.to_s, @root_dir)
        @allowed_external_dirs.delete(expanded)
        @rw_allowed_dirs.delete(expanded)
        expanded
      end

      # derive()'s graft seam: granting is an explicit add_root /
      # add_allowed_dir act, so the constructor takes no grant arguments —
      # the parent hands over its live sets here instead.
      def inherit_runtime_grants(rw_roots, rw_allowed_dirs)
        @rw_roots = rw_roots
        @rw_allowed_dirs = rw_allowed_dirs
      end

      def sanitize_path(path, for_write: false)
        # A rubik:// URI (or its normalised rubik:/ form) is a virtual address,
        # not a path. Reject on the write seam before expand_path turns it
        # into a worktree-relative `rubik:` directory. Reads deliberately keep
        # the documented UriResolver fall-through for unknown schemes.
        if for_write && Rubik::Uris::VIRTUAL_PATH.match?(path.to_s.strip)
          raise @invalid_path_error, "Cannot use '#{path}' as a file path: rubik:// addresses are virtual. " \
                                     "Write work artifacts with the `storage` tool and read them with read_file."
        end

        expanded = begin
          File.expand_path(path.to_s, @root_dir)
        rescue ArgumentError => e
          # A NUL byte (or another malformed name) is a path-policy
          # rejection, not an internal ArgumentError (issue #766).
          raise @invalid_path_error, "Invalid path '#{path}': #{e.message}"
        end

        # Boundary containment (symlink escape): lexical prefix matching is
        # the floor; containment_root additionally resolves symlinks on BOTH
        # sides, so a link planted inside the root cannot redirect
        # reads/writes outside it. Stored buffer keys stay lexical.
        matched_kind, matched_dir = containment_root(expanded)

        unless matched_dir
          all_allowed = ([@root_dir] + @additional_roots + @allowed_external_dirs).uniq
          raise @invalid_path_error,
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

        verify_write_policy!(path, expanded, matched_root, matched_ext) if for_write

        rel_or_exp
      end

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

      private

      def verify_write_policy!(path, expanded, matched_root, matched_ext)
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
          raise @invalid_path_error, e.message
        end

        if matched_root && !Rubik::Platform.path_equal?(matched_root, @root_dir)
          return unless !@allow_external_writes && @rw_roots.none? { |r| Rubik::Platform.path_equal?(r, matched_root) }

          raise @invalid_path_error,
                "Write blocked on external workspace root: '#{path}'. To fix, add it with `!workspace add #{path} --rw` " \
                "(or `!allow-dir #{path} --rw`), or set 'workspace.allow_external_writes: true'."
        elsif matched_ext
          return unless !@allow_external_writes && @rw_allowed_dirs.none? { |d| Rubik::Platform.path_equal?(d, matched_ext) }

          raise @invalid_path_error,
                "Write blocked on external allowed directory: '#{path}'. To fix, re-grant it with `!allow-dir #{path} --rw` " \
                "or set 'workspace.allow_external_writes: true'."
        end
      end
    end
  end
end
