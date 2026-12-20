# frozen_string_literal: true

require_relative "base"
require_relative "../../storage/layout"
require_relative "../../buffer/apply_contract"

module Rubik
  module REPL
    module Commands
      module Buffer
        extend Base

        # Whole-command synopses: shared by the spine registration (usage:)
        # and the empty-args / fallback branches that print them, so the two
        # cannot drift.
        USAGE_ROLLBACK = "Usage: !rollback <snapshot_id>"
        USAGE_AUTOAPPLY = "Usage: !autoapply <manual | on_test | on_finish | always | status> [--project|--global]"

        def self.register(shell)
          register_snapshot_recording(shell)
          register_diff_command(shell)
          register_apply_command(shell)
          register_undo_command(shell)
          register_rollback_command(shell)
          register_autoapply_command(shell)
        end

        private_class_method def self.register_snapshot_recording(shell)
          return unless shell.respond_to?(:buffer_manager) && shell.respond_to?(:snapshot_store)

          manager = shell.buffer_manager
          store = shell.snapshot_store
          return unless manager.respond_to?(:snapshot_store=) && store

          # The manager snapshots the post-write buffer state, so the
          # !undo / !rollback commands registered below always have a
          # producer (issue #544). Kept here so the dependency lives with
          # the command module that advertises them.
          manager.snapshot_store = store
        end

        private_class_method def self.register_diff_command(shell)
          shell.register_command(
            "diff",
            description: "Preview unapplied buffer changes (staged edits that are NOT yet on disk). " \
                         "Scope: buffer only — never shows committed/git history. " \
                         "For ground-truth file content, use read_file; for git history, use run_command with git. " \
                         "(colorized viewer on terminals)",
            audience: :both
          ) { |args, ctx| handle_diff(args, ctx) }
        end

        private_class_method def self.register_apply_command(shell)
          shell.register_command("apply", description: "Apply dirty buffer changes to disk") do |args, ctx|
            handle_apply(args, ctx)
          end
        end

        private_class_method def self.register_undo_command(shell)
          shell.register_command("undo", description: "Revert the last snapshot", audience: :both) do |_args, ctx|
            handle_undo(ctx)
          end
        end

        private_class_method def self.register_rollback_command(shell)
          shell.register_command("rollback", description: "Rollback to a specific snapshot ID", usage: USAGE_ROLLBACK, audience: :both) do |args, ctx|
            handle_rollback(args, ctx)
          end
        end

        private_class_method def self.register_autoapply_command(shell)
          shell.register_command("autoapply",
                                 description: "Get or set buffer auto-apply policy (manual|on_test|on_finish|always)",
                                 usage: USAGE_AUTOAPPLY, audience: :both) do |args, ctx|
            handle_autoapply(args, ctx)
          end
        end

        private_class_method def self.handle_diff(args, ctx)
          theme = ctx.theme
          target_path = args.first
          if target_path && !target_path.empty?
            rel = begin
              ctx.buffer_manager.sanitize_path(target_path)
            rescue Rubik::Buffer::InvalidPathError
              target_path
            end
            if ctx.buffer_manager.dirty_files.key?(rel)
              # Route through Manager.read(from_disk: true) so the disk side
              # gets the same read_bytes_as_utf8 encoding as the buffer side
              # (issue #589) — a plain File.read can raise
              # Encoding::CompatibilityError in unified_diff for files with
              # invalid-UTF-8 bytes.
              orig_content = ctx.buffer_manager.read(rel, from_disk: true) || ""
              new_content = ctx.buffer_manager.read(rel) || ""
              Rubik::UI::DiffViewer.render(ctx, theme, Rubik::Buffer::Diff.unified_diff(rel, orig_content, new_content))
            else
              ctx.out.puts "No unapplied buffer changes for '#{target_path}'."
            end
          else
            diff_text = ctx.buffer_manager.diff_all
            if diff_text.empty?
              ctx.out.puts "No unapplied buffer changes."
            else
              Rubik::UI::DiffViewer.render(ctx, theme, diff_text)
            end
          end
        end

        private_class_method def self.handle_apply(args, ctx)
          target_path = args.first
          begin
            if target_path && !target_path.empty?
              applied = ctx.buffer_manager.apply!(target_path)
              conflicts = ctx.buffer_manager.last_conflicts || []
              if applied.empty? && conflicts.empty?
                ctx.out.puts "No unapplied buffer changes for '#{target_path}'."
              else
                ctx.sync_context_and_ast(applied) unless applied.empty?
                ctx.out.puts "Applied changes to file: #{applied.first}" unless applied.empty?
              end
            else
              applied = ctx.buffer_manager.apply!
              conflicts = ctx.buffer_manager.last_conflicts || []
              if applied.empty? && conflicts.empty?
                ctx.out.puts "No unapplied buffer changes."
              else
                ctx.sync_context_and_ast(applied) unless applied.empty?
                ctx.out.puts "Applied changes to #{applied.size} file(s): #{applied.join(', ')}" unless applied.empty?
              end
            end
            conflicts.each do |c|
              ctx.out.puts "[CONFLICT] #{c}: disk content changed since last read — skipped to prevent data loss. Re-read the file to resolve."
            end
          rescue Rubik::Buffer::ApplyFailedError => e
            # Partial apply (issue #146): the report names what DID reach
            # disk before the failure — a mixed outcome must not be
            # presented as a plain success or a plain failure.
            lines = Rubik::Buffer::ApplyContract.failure_lines(e, sync: ->(paths) { ctx.sync_context_and_ast(paths) })
            ctx.out.puts "❌ #{lines.first}"
            lines[1..].each { |line| ctx.out.puts line }
          rescue Rubik::Buffer::InvalidPathError => e
            # Sibling of !diff's rescue: a rejected target (virtual rubik://
            # URI, traversal) is an operator-facing result, not a REPL crash.
            ctx.out.puts "❌ #{e.message}"
          end
        end

        private_class_method def self.handle_undo(ctx)
          if ctx.snapshot_store.undo(ctx.buffer_manager)
            ctx.out.puts "Undo successful."
          else
            ctx.out.puts "No snapshots to undo."
          end
        end

        private_class_method def self.handle_rollback(args, ctx)
          sid = args.first
          if sid.nil? || sid.empty?
            ctx.out.puts USAGE_ROLLBACK
          elsif ctx.snapshot_store.rollback(sid, ctx.buffer_manager)
            ctx.out.puts "Rollback to snapshot #{sid} successful."
          else
            ctx.out.puts "Snapshot #{sid} not found."
          end
        end

        private_class_method def self.handle_autoapply(args, ctx)
          scope, clean_args = Base.parse_scope(args)
          # Issue #985: subcommand through ProviderKey.normalize —
          # absent stays nil (status), padded matches, blank -> usage.
          sub = clean_args.first.nil? ? nil : Rubik::LLM::ProviderKey.normalize(clean_args.first)

          if sub.nil? || sub == "status"
            cur = Rubik::Storage::Layout.config_get(ctx.config, "buffer.auto_apply", "manual")
            can_m = Rubik::Storage::Layout.config_get(ctx.config, "buffer.model_can_apply", true)
            ctx.out.puts "Buffer Auto-Apply Policy:"
            ctx.out.puts "  • Mode             : #{cur} (manual | on_test | on_finish | always)"
            ctx.out.puts "  • Model Can Apply  : #{can_m}"
            ctx.out.puts "  • Prompt Indicator : #{Rubik::Storage::Layout.config_get(ctx.config, 'buffer.prompt_indicator', true)}"
            ctx.out.puts "  • Reminder Interval: #{Rubik::Storage::Layout.config_get(ctx.config, 'buffer.reminder_interval', 3)} turns"
          elsif ["manual", "on_test", "on_finish", "always"].include?(sub)
            if ctx.agent_caller
              ctx.out.puts "Security Error: buffer autoapply policy is operator-only and cannot be altered by autonomous agents."
              return
            end
            res = ctx.config.set("buffer.auto_apply", sub, persist: scope)
            return if Base.report_persist_failure(ctx, res, scope)

            ctx.out.puts "Buffer auto-apply policy set to '#{sub}' [#{Base.scope_label(scope)}]."
          else
            ctx.out.puts USAGE_AUTOAPPLY
          end
        end
      end
    end
  end
end
