# frozen_string_literal: true

require_relative "../../../config_reader"
require_relative "../base"

module Rubik
  module REPL
    module Commands
      # Value object resolving one workspace/directory approval request:
      # (path, read-write mode, persistence scope, trust). All collaborators
      # (config, buffer manager, sandbox runner, security guard, output
      # stream) are injected explicitly — no ambient globals (AGENTS.md §5).
      #
      # The REPL command handlers stay thin adapters: they parse the raw
      # argv into these attributes, print usage lines, and delegate the
      # trust check, the runtime mutation and the config persistence here.
      # Every message spelling is pinned to what the handlers used to emit.
      class WorkspaceApproval
        attr_reader :path, :rw, :scope

        def initialize(path:, read_write:, scope:, config:, buffer_manager:, out:, guard:, sandbox_runner: nil,
                       index_sync: nil, effective_root: nil)
          @path = path
          @rw = read_write
          @scope = scope
          @config = config
          @buffer_manager = buffer_manager
          @out = out
          @guard = guard
          @sandbox_runner = sandbox_runner
          @index_sync = index_sync
          @effective_root = effective_root
        end

        # Trust resolution (fail-closed): a dangerous system root is refused
        # with the pinned "Security Error:" line before any mutation runs.
        def trusted?
          @guard.verify_root_safety!(@path)
          true
        rescue Rubik::Security::BlockedWriteError => e
          @out.puts "Security Error: #{e.message}"
          false
        end

        # !workspace add <path> [--rw]: register an additional workspace root
        # on the buffer manager, optionally re-index coeffects, and persist.
        def add_root!
          expanded = @buffer_manager.add_root(@path, rw: @rw)

          sync_index_if_enabled!

          current_roots = Array(Rubik::Config.get(@config, "workspace.additional_roots", [])).dup
          # Persist the expanded path so `~/x` and its absolute form cannot
          # both accumulate as separate entries (issue #689).
          current_roots << expanded unless current_roots.include?(expanded)
          res = @config.set("workspace.additional_roots", current_roots, persist: @scope)
          return if Base.report_persist_failure(@out, res, @scope)

          mode_str = @rw ? "Read-Write" : "Read-Only"
          @out.puts "[Rubik::Workspace] Added additional root: #{expanded} (Mode: #{mode_str}) " \
                    "[#{Base.scope_label(@scope)}]."
        end

        # !workspace allow / !allow-dir add <path> [--rw|--ro]: allow an
        # external directory for Buffer I/O and Sandbox (Zero-AST: no index
        # sync) and persist.
        def allow_dir!
          expanded = @buffer_manager.add_allowed_dir(@path, rw: @rw)
          @sandbox_runner&.add_allowed_dir(@path, rw: @rw)
          @sandbox_runner&.reconfigure!

          current_dirs = Array(Rubik::Config.get(@config, "workspace.allowed_external_dirs", [])).dup
          current_dirs << expanded unless current_dirs.include?(expanded)
          res = @config.set("workspace.allowed_external_dirs", current_dirs, persist: @scope)
          return if Base.report_persist_failure(@out, res, @scope)

          rw_dirs = Array(Rubik::Config.get(@config, "workspace.rw_allowed_dirs", [])).dup
          if @rw
            rw_dirs << expanded unless rw_dirs.include?(expanded)
          else
            rw_dirs.reject! { |d| File.expand_path(d.to_s, @effective_root) == expanded }
          end
          rw_res = @config.set("workspace.rw_allowed_dirs", rw_dirs, persist: @scope)
          return if Base.report_persist_failure(@out, rw_res, @scope)

          mode_str = @rw ? "Read-Write" : "Read-Only"
          @out.puts "[Rubik::Allow] Added allowed external directory: #{expanded} (Mode: #{mode_str}) " \
                    "[#{Base.scope_label(@scope)}]."
        end

        # !workspace remove <path>: unregister an additional root, re-index,
        # and prune persisted entries (matched by resolved path or raw arg).
        def remove_root!
          current_roots = Array(Rubik::Config.get(@config, "workspace.additional_roots", [])).dup
          expanded = File.expand_path(@path.to_s, @effective_root)
          unless current_roots.any? { |r| File.expand_path(r.to_s, @effective_root) == expanded || r == @path }
            @out.puts "[Rubik::Workspace] '#{@path}' is not a configured additional root."
            return
          end

          expanded = @buffer_manager.remove_root(@path)

          sync_index_if_enabled!

          current_roots.reject! { |r| File.expand_path(r, @effective_root) == expanded || r == @path }
          res = @config.set("workspace.additional_roots", current_roots, persist: @scope)
          return if Base.report_persist_failure(@out, res, @scope)

          @out.puts "[Rubik::Workspace] Removed additional root: #{expanded} [#{Base.scope_label(@scope)}]."
        end

        # !allow-dir remove <path>: retract an allowed external directory
        # from Buffer and Sandbox, then prune persisted entries.
        def remove_allowed_dir!
          current_dirs = Array(Rubik::Config.get(@config, "workspace.allowed_external_dirs", [])).dup
          expanded = File.expand_path(@path.to_s, @effective_root)
          unless current_dirs.any? { |d| File.expand_path(d.to_s, @effective_root) == expanded || d == @path }
            @out.puts "[Rubik::Allow] '#{@path}' is not a configured allowed external directory."
            return
          end

          expanded = @buffer_manager&.remove_allowed_dir(@path)
          @sandbox_runner&.remove_allowed_dir(@path)

          current_dirs.reject! { |d| File.expand_path(d.to_s, @effective_root) == expanded || d == @path }
          res = @config.set("workspace.allowed_external_dirs", current_dirs, persist: @scope)
          return if Base.report_persist_failure(@out, res, @scope)

          rw_dirs = Array(Rubik::Config.get(@config, "workspace.rw_allowed_dirs", [])).dup
          rw_dirs.reject! { |d| File.expand_path(d.to_s, @effective_root) == expanded }
          rw_res = @config.set("workspace.rw_allowed_dirs", rw_dirs, persist: @scope)
          return if Base.report_persist_failure(@out, rw_res, @scope)

          @out.puts "[Rubik::Allow] Removed allowed external directory: #{expanded} [#{Base.scope_label(@scope)}]."
        end

        private

        # Sync context index & AST coeffects when auto-indexing is on
        # (workspace.auto_index_additional, default true).
        def sync_index_if_enabled!
          auto_idx = Rubik::Config.get(@config, "workspace.auto_index_additional", true)
          @index_sync&.call if auto_idx
        end
      end
    end
  end
end
