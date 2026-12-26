# frozen_string_literal: true

require "time"

require_relative "../../../llm"
require_relative "../base"
require_relative "../path_requests"
require_relative "support"

module Rubik
  module REPL
    module Commands
      module Workspace
        # Registration and thin command handlers for workspace roots, external
        # directory grants, and agent path-access requests.
        module DirectoryCommands
          def self.register_workspace_command(shell)
            workspace_handler = lambda do |args, ctx|
              scope, clean_args = Base.parse_scope(args)
              is_rw = clean_args.include?("--rw") || clean_args.include?("-w")
              is_ro = clean_args.include?("--ro") || clean_args.include?("-r")
              clean_args = clean_args.reject { |a| ["--rw", "-w", "--ro", "-r"].include?(a) }
              # Issue #984: same normalization as !allow-cmd above.
              sub = clean_args.first.nil? ? "list" : Rubik::LLM::ProviderKey.normalize(clean_args.first)

              effective_root = ctx.buffer_manager&.root_dir || Dir.pwd

              case sub
              when "list", "status"
                handle_workspace_list(ctx, effective_root)
              when "allow"
                handle_workspace_allow(clean_args[1], ctx, is_ro, scope)
              when "add"
                handle_workspace_add(clean_args[1], ctx, is_rw, scope)
              when "remove", "rm", "delete"
                handle_workspace_remove(clean_args[1], ctx, scope, effective_root)
              else
                ctx.out.puts Support::USAGE_WORKSPACE
              end
            end

            shell.register_command("workspace", description: "Manage multiple workspace roots (list|add <path> [--rw]|allow <path>|remove <path>)",
                                                usage: Support::USAGE_WORKSPACE, &workspace_handler)
            shell.register_command("roots", description: "Alias for !workspace", usage: Support::USAGE_WORKSPACE, &workspace_handler)
          end

          def self.register_allow_command(shell)
            allow_handler = lambda do |args, ctx, invoked_as: :allow_dir|
              scope, clean_args = Base.parse_scope(args)
              is_ro = clean_args.include?("--ro") || clean_args.include?("-r")
              is_rw = clean_args.include?("--rw") || clean_args.include?("-w")
              clean_args = clean_args.reject { |a| ["--rw", "-w", "--ro", "-r"].include?(a) }

              # Least privilege: a bare grant is read-only; write access must
              # be asked for explicitly with --rw (issue #688).
              mode_rw = is_rw && !is_ro
              # Issue #984: same normalization as !allow-cmd above. The
              # else branch below treats an unknown first token as a
              # target PATH, so a padded "remove"/"list" used to become
              # an add attempt for a literal NBSP-named directory.
              sub = clean_args.first.nil? ? "list" : Rubik::LLM::ProviderKey.normalize(clean_args.first)
              effective_root = ctx.buffer_manager&.root_dir || Dir.pwd

              case sub
              when "list", "status"
                handle_allow_list(ctx)
              when "remove", "rm", "delete"
                handle_allow_remove(clean_args[1], ctx, scope, effective_root)
              when "add"
                handle_allow_add(clean_args[1], ctx, scope, mode_rw)
              else
                # First argument is target path directly. Issue #984: a
                # present-but-blank/invalid token (normalized sub "") is
                # usage, not a path — handle_allow_add would otherwise
                # receive NBSP-only/invalid bytes as a directory name.
                target_path = clean_args.first
                if target_path && !target_path.empty? && !sub.empty?
                  handle_allow_add(target_path, ctx, scope, mode_rw)
                else
                  cmd_name = invoked_as == :allow ? "allow" : "allow-dir"
                  ctx.out.puts format(Support::USAGE_ALLOW, cmd: cmd_name)
                end
              end
            end

            # Plan (komut-allowlist): `!allow-dir` is the primary command name;
            # `!allow` survives as a one-line deprecation wrapper around the same
            # handler (no silent breakage — Plan 48 muscle memory keeps working).
            shell.register_command("allow-dir",
                                   description: "Allow external directory for Buffer I/O and Sandbox without AST indexing " \
                                                "(!allow-dir <path> [--rw|--ro]|list|remove)",
                                   usage: format(Support::USAGE_ALLOW, cmd: "allow-dir"), &allow_handler)
            deprecated_allow_wrapper = lambda do |args, ctx|
              ctx.out.puts "[Deprecation] '!allow' is an alias — use '!allow-dir' (folders) / '!allow-cmd' (commands)."
              allow_handler.call(args, ctx, invoked_as: :allow)
            end
            shell.register_command("allow", description: "Deprecated alias for !allow-dir",
                                            usage: format(Support::USAGE_ALLOW, cmd: "allow"), &deprecated_allow_wrapper)
          end

          # Agent-visible path-request verb (issue #806 defect 1). audience
          # :both publishes it in build_agent_commands_xml / exec_repl_command,
          # but the handler is asymmetric by caller: for ctx.agent_caller it
          # performs NO mutation whatsoever (no buffer-manager root set, no
          # config, no sandbox) — it files a structured entry in the session
          # PathRequestLog (ctx.pending_path_requests) for the operator to act
          # on via !requests / !allow-dir. The human operator gets a hint to
          # grant directly instead.
          def self.register_request_dir_command(shell)
            shell.register_command(
              "request-dir",
              description: "File an operator-approval request for a path outside the workspace " \
                           "(files a request only — grants NO access until an operator runs !allow-dir)",
              usage: Support::USAGE_REQUEST_DIR, audience: :both
            ) do |args, ctx|
              _scope, clean_args = Base.parse_scope(args)
              is_ro = clean_args.include?("--ro") || clean_args.include?("-r")
              is_rw = clean_args.include?("--rw") || clean_args.include?("-w")
              target = clean_args.reject { |a| ["--rw", "-w", "--ro", "-r"].include?(a) }.first

              if target.nil? || target.empty?
                ctx.out.puts Support::USAGE_REQUEST_DIR
              elsif ctx.agent_caller
                handle_request_dir_filing(target, ctx, write_mode: is_rw && !is_ro)
              else
                ctx.out.puts "[Rubik::RequestDir] Operator hint: no request needed — grant directly with " \
                             "'!allow-dir <path> [--rw|--ro]' (or '!workspace add <path> [--rw]')."
              end
            end
          end

          # Operator surface for the requests filed by !request-dir: list, then
          # grant with !allow-dir. Default audience (:human) — the agent sees
          # request-dir, the operator sees the queue.
          def self.register_requests_command(shell)
            shell.register_command(
              "requests",
              description: "List pending agent path-access requests filed via !request-dir",
              usage: "Usage: !requests"
            ) do |_args, ctx|
              pending = ctx.pending_path_requests.pending
              if pending.empty?
                ctx.out.puts "(No pending path access requests)"
              else
                ctx.out.puts "=== Pending Path Access Requests ==="
                pending.each_with_index do |entry, idx|
                  ctx.out.puts "  • [#{idx + 1}] #{entry.path} (scope: #{entry.scope}, requested by #{entry.requested_by} " \
                               "at #{entry.at}) — #{entry.status}"
                end
                ctx.out.puts "Grant with: !allow-dir <path> [--rw|--ro]"
              end
            end
          end

          private_class_method def self.handle_workspace_list(ctx, effective_root)
            extra = ctx.buffer_manager&.additional_roots || []
            rw_set = ctx.buffer_manager&.rw_roots || Set.new
            allowed_ext = ctx.buffer_manager&.allowed_external_dirs || []
            rw_allowed_set = ctx.buffer_manager&.rw_allowed_dirs || Set.new
            glob_rw = ctx.buffer_manager&.allow_external_writes || false
            allow_tmp = Rubik::Config.get(ctx.config, "workspace.allow_temp_dir", true)
            auto_idx = Rubik::Config.get(ctx.config, "workspace.auto_index_additional", true)

            ctx.out.puts "=== Configured Workspace Roots ==="
            ctx.out.puts "  • [PRIMARY] #{effective_root} (Read-Write)"
            if extra.empty?
              ctx.out.puts "  (No additional workspace roots configured)"
            else
              extra.each_with_index do |r, idx|
                mode_str = glob_rw || rw_set.include?(r) ? "Read-Write" : "Read-Only"
                ctx.out.puts "  • [EXTRA #{idx + 1}] #{r} (#{mode_str})"
              end
            end

            ctx.out.puts "=== Allowed External Dirs (Zero-AST) ==="
            if allowed_ext.empty?
              ctx.out.puts "  (No allowed external directories configured)"
            else
              allowed_ext.each_with_index do |d, idx|
                mode_str = glob_rw || rw_allowed_set.include?(d) ? "Read-Write" : "Read-Only"
                ctx.out.puts "  • [ALLOWED #{idx + 1}] #{d} (#{mode_str})"
              end
            end

            ctx.out.puts "External Writes Allowed Globally : #{glob_rw}"
            ctx.out.puts "OS Temp Dir Allowed (Read-Write) : #{allow_tmp}"
            ctx.out.puts "Auto-Index Additional Roots      : #{auto_idx}"
          end

          # Thin adapter: trust + mutation + persistence live in
          # WorkspaceApproval (allow external dir, mode flipped from --ro).
          private_class_method def self.handle_workspace_allow(target_path, ctx, is_ro, scope)
            if target_path.nil? || target_path.empty?
              ctx.out.puts "Usage: !workspace allow <path> [--rw|--ro] [--project|--global]"
              return
            end

            return if Support.agent_grant_veto?(ctx)

            approval = Support.build_workspace_approval(target_path, ctx, read_write: !is_ro, scope: scope)
            approval.allow_dir! if approval.trusted?
          end

          # Thin adapter: trust + mutation + persistence live in
          # WorkspaceApproval (additional root).
          private_class_method def self.handle_workspace_add(target_path, ctx, is_rw, scope)
            if target_path.nil? || target_path.empty?
              ctx.out.puts "Usage: !workspace add <path> [--rw] [--project|--global]"
              return
            end

            return if Support.agent_grant_veto?(ctx)

            approval = Support.build_workspace_approval(target_path, ctx, read_write: is_rw, scope: scope)
            approval.add_root! if approval.trusted?
          end

          # Thin adapter: mutation + persistence live in WorkspaceApproval.
          private_class_method def self.handle_workspace_remove(target_path, ctx, scope, effective_root)
            if target_path.nil? || target_path.empty?
              ctx.out.puts "Usage: !workspace remove <path> [--project|--global]"
              return
            end

            return if Support.agent_grant_veto?(ctx)

            approval = Support.build_workspace_approval(target_path, ctx, read_write: false, scope: scope, effective_root: effective_root)
            approval.remove_root!
          end

          private_class_method def self.handle_allow_list(ctx)
            allowed = ctx.buffer_manager&.allowed_external_dirs || []
            rw_set = ctx.buffer_manager&.rw_allowed_dirs || Set.new
            glob_rw = ctx.buffer_manager&.allow_external_writes || false

            ctx.out.puts "=== Allowed External Directories (Zero-AST / Zero-Scanner) ==="
            if allowed.empty?
              ctx.out.puts "  (No allowed external directories configured)"
            else
              allowed.each_with_index do |d, idx|
                mode_str = glob_rw || rw_set.include?(d) ? "Read-Write" : "Read-Only"
                ctx.out.puts "  • [ALLOWED #{idx + 1}] #{d} (#{mode_str})"
              end
            end
          end

          # Thin adapter: mutation + persistence live in WorkspaceApproval.
          private_class_method def self.handle_allow_remove(target_path, ctx, scope, effective_root)
            if target_path.nil? || target_path.empty?
              ctx.out.puts "Usage: !allow remove <path> [--project|--global]"
              return
            end

            return if Support.agent_grant_veto?(ctx)

            approval = Support.build_workspace_approval(target_path, ctx, read_write: false, scope: scope, effective_root: effective_root)
            approval.remove_allowed_dir!
          end

          # Thin adapter: trust + mutation + persistence live in
          # WorkspaceApproval (allow external dir).
          private_class_method def self.handle_allow_add(target_path, ctx, scope, mode_rw)
            if target_path.nil? || target_path.empty?
              ctx.out.puts "Usage: !allow add <path> [--rw|--ro] [--project|--global]"
              return
            end

            return if Support.agent_grant_veto?(ctx)

            approval = Support.build_workspace_approval(target_path, ctx, read_write: mode_rw, scope: scope)
            approval.allow_dir! if approval.trusted?
          end

          private_class_method def self.handle_request_dir_filing(target, ctx, write_mode:)
            expanded = File.expand_path(target, ctx.buffer_manager&.root_dir || Dir.pwd)
            scope = write_mode ? "rw" : "ro"
            entry = ctx.pending_path_requests.file!(path: expanded, scope: scope, requested_by: "agent", at: Time.now.utc.iso8601)
            Rubik::Log.info(:workspace, "path access request filed: #{entry.path} (scope: #{entry.scope}, requested_by: agent)")
            ctx.out.puts "[Rubik::RequestDir] Request filed: #{entry.path} (scope: #{entry.scope}) — status: #{entry.status}."
            ctx.out.puts "You have NO new access to this path until an operator grants it " \
                         "(the operator can run '!allow-dir #{entry.path} #{write_mode ? '--rw' : '--ro'}'). " \
                         "Continue your task without this path and do not retry it."
          end
        end
      end
    end
  end
end
