# frozen_string_literal: true

require "time"

require_relative "base"
require_relative "../../llm"
require_relative "../../security/approval_broker"
require_relative "../../storage/layout"
require_relative "path_requests"
require_relative "workspace_approval"

module Rubik
  module REPL
    module Commands
      module Workspace
        extend Base

        # Top-level command synopses: one constant per command, referenced by
        # both the spine registration (usage:) and the fallback branch that
        # prints it, so the two cannot drift.
        USAGE_WORKSPACE = "Usage: !workspace <list | add <path> [--rw] | remove <path>> [--project|--global]"
        USAGE_ALLOW = "Usage: !%<cmd>s <path> [--rw|--ro] | !%<cmd>s <list|remove <path>> [--project|--global]"
        USAGE_ALLOW_CMD = "Usage: !allow-cmd <add \"<prefix>\" [--force]|list|remove \"<prefix>\"> [--project|--global]"
        USAGE_BROKER = 'Usage: !broker <show|allow "<capability>"|remove "<capability>"|explain "<command>"> [--project|--global]'
        USAGE_CONFIG = "Usage: !config <get <key> | set <key> <val> | list [filter] | path> [--project|--global]"
        USAGE_REQUEST_DIR = "Usage: !request-dir <path> [--ro|--rw]"

        # Caller veto message (issue #806 AC): printed INSTEAD of mutating
        # when the caller is the agent, steering to the request verb.
        AGENT_GRANT_VETO = "Security Error: workspace and directory grants are operator-only. " \
                           "Use '!request-dir <path> [--ro|--rw]' to file an approval request — " \
                           "no access is granted until an operator runs '!allow-dir'."

        # Same veto for the command-allowlist surface (!allow-cmd add/remove,
        # issue #806 review): unlike path grants there is NO agent-visible
        # request door — only the operator may admit a command prefix, so the
        # agent can only report the request in its response.
        AGENT_CMD_ALLOW_VETO = "Security Error: command allowlist changes are operator-only. " \
                               "Report the command to the operator — only an operator-run " \
                               "'!allow-cmd add \"<prefix>\"' can admit it. Stop retrying."

        # Same veto for the approval-envelope surface (!broker allow/remove,
        # issue #853c): the envelope governs the brokered denial phases, so
        # an agent widening it widens its own approval surface. security.*
        # writes are already categorically non-brokerable for agents; this
        # command is operator-only (:human audience) and vetoed again here.
        AGENT_BROKER_VETO = "Security Error: approval-envelope changes are operator-only. " \
                            "Report the command to the operator — only an operator-run " \
                            "'!broker allow \"<capability>\"' can admit it. Stop retrying."

        def self.register(shell)
          register_workspace_command(shell)
          register_allow_command(shell)
          register_allow_cmd_command(shell)
          register_broker_command(shell)
          register_request_dir_command(shell)
          register_requests_command(shell)
          register_config_command(shell)
        end

        # Operator-only command allowlist gate (Plan: komut-allowlist).
        # audience defaults to :human in Shell#register_command, so the agent
        # can never invoke this via exec_repl_command (fail-closed).
        private_class_method def self.register_allow_cmd_command(shell)
          shell.register_command("allow-cmd",
                                 description: "Operator-only command allowlist: add|list|remove token-prefix entries " \
                                              '(e.g. add "node .gitnexus/run.cjs" --project)',
                                 usage: USAGE_ALLOW_CMD) do |args, ctx|
            scope, clean_args = Base.parse_scope(args)
            # Issue #984: subcommand through ProviderKey.normalize —
            # NBSP-padded spellings match their branch (and the agent
            # veto below), invalid counts as missing ("" -> unknown
            # subcommand) instead of raising before dispatch. Absent
            # defaults to list; normalize never returns nil.
            sub = clean_args.first.nil? ? "list" : Rubik::LLM::ProviderKey.normalize(clean_args.first)

            case sub
            when "list", "status"
              handle_allow_cmd_list(ctx)
            when "add"
              next if agent_grant_veto?(ctx, AGENT_CMD_ALLOW_VETO)

              handle_allow_cmd_add(ctx, clean_args[1..], scope)
            when "remove", "rm", "delete"
              next if agent_grant_veto?(ctx, AGENT_CMD_ALLOW_VETO)

              handle_allow_cmd_remove(ctx, clean_args, scope)
            when "help", "-h", "--help"
              ctx.out.puts USAGE_ALLOW_CMD
            else
              # Keep the fail-closed refusal for dangerous shorthand, but a
              # typo like `ad` must never become an implicit `add` mutation.
              approval = CommandPrefixApproval.new(config: ctx.config, out: ctx.out, guard: ctx.guard)
              ctx.out.puts "Unknown !allow-cmd subcommand '#{sub}'. #{USAGE_ALLOW_CMD}" unless approval.blocked_shorthand?(clean_args)
            end
          end
        end

        private_class_method def self.handle_allow_cmd_list(ctx)
          entries = Array(Rubik::Storage::Layout.config_get(ctx.config, "security.command_allowlist", []))
          ctx.out.puts "=== Allowed Command Prefixes (operator allowlist) ==="
          if entries.empty?
            ctx.out.puts "  (No command prefixes allowlisted — unknown/dangerous commands stay blocked)"
          else
            entries.each_with_index { |e, idx| ctx.out.puts "  • [#{idx + 1}] #{e}" }
          end
        end

        # Thin adapter: approval/trust logic lives in CommandPrefixApproval.
        private_class_method def self.handle_allow_cmd_add(ctx, tokens_to_add, scope)
          approval = CommandPrefixApproval.new(config: ctx.config, out: ctx.out, guard: ctx.guard)
          approval.add(tokens_to_add, scope)
        end

        # Thin adapter: allowlist mutation lives in CommandPrefixApproval.
        private_class_method def self.handle_allow_cmd_remove(ctx, clean_args, scope)
          # Issue #984: Unicode trim — ASCII strip raises
          # Encoding::CompatibilityError on invalid UTF-8.
          entry = Rubik::LLM::ToolCallId.trim_unicode_whitespace(clean_args[1..].join(" ")).to_s
          if entry.empty?
            ctx.out.puts "Usage: !allow-cmd remove \"<command prefix>\" [--project|--global]"
            return
          end

          approval = CommandPrefixApproval.new(config: ctx.config, out: ctx.out, guard: ctx.guard)
          approval.remove(entry, scope)
        end

        # Operator-only approval-envelope editor (issue #853c): inspects and
        # edits security.auto_approve, and shows both brokered keys together
        # so the operator sees which valve governs which phase. audience
        # defaults to :human in Shell#register_command, so the agent can
        # never invoke this via exec_repl_command (fail-closed), same as
        # !allow-cmd. `show` is read-only (unvetoed, like !allow-cmd list);
        # allow/remove additionally pass the agent veto below.
        private_class_method def self.register_broker_command(shell)
          shell.register_command("broker",
                                 description: "Operator-only approval-broker envelope editor: show|allow|remove|explain " \
                                              "security.auto_approve entries (mode: security.approval_mode; dangerous " \
                                              "valve: security.command_allowlist via !allow-cmd)",
                                 usage: USAGE_BROKER) do |args, ctx|
            scope, clean_args = Base.parse_scope(args)
            # Issue #984: same normalization as !allow-cmd above.
            sub = clean_args.first.nil? ? "show" : Rubik::LLM::ProviderKey.normalize(clean_args.first)

            case sub
            when "show", "list", "status"
              handle_broker_show(ctx)
            when "allow"
              next if agent_grant_veto?(ctx, AGENT_BROKER_VETO)

              handle_broker_allow(ctx, clean_args[1..], scope)
            when "remove", "rm", "delete"
              next if agent_grant_veto?(ctx, AGENT_BROKER_VETO)

              handle_broker_remove(ctx, clean_args, scope)
            when "explain"
              handle_broker_explain(ctx, clean_args[1..])
            when "help", "-h", "--help"
              ctx.out.puts USAGE_BROKER
            else
              ctx.out.puts "Unknown !broker subcommand '#{sub}'. #{USAGE_BROKER}"
            end
          end
        end

        # Thin adapter: presentation lives in BrokerEnvelopeApproval.
        private_class_method def self.handle_broker_show(ctx)
          approval = BrokerEnvelopeApproval.new(config: ctx.config, out: ctx.out, guard: ctx.guard)
          approval.show
        end

        # Thin adapter: the pure dry run lives in BrokerEnvelopeApproval /
        # AdjudicationTrace. Read-only like `show`, and the whole !broker
        # command keeps its :human audience so agent calls are denied at
        # dispatch — no config, audit or execution happens here.
        private_class_method def self.handle_broker_explain(ctx, tokens)
          command = Rubik::LLM::ToolCallId.trim_unicode_whitespace(tokens.join(" ")).to_s
          if command.empty?
            ctx.out.puts 'Usage: !broker explain "<command>"'
            return
          end

          approval = BrokerEnvelopeApproval.new(config: ctx.config, out: ctx.out, guard: ctx.guard)
          approval.explain(command)
        end

        # Thin adapter: warnings/veto/persistence live in BrokerEnvelopeApproval.
        private_class_method def self.handle_broker_allow(ctx, tokens_to_add, scope)
          approval = BrokerEnvelopeApproval.new(config: ctx.config, out: ctx.out, guard: ctx.guard)
          approval.add(tokens_to_add, scope)
        end

        # Thin adapter: envelope mutation lives in BrokerEnvelopeApproval.
        private_class_method def self.handle_broker_remove(ctx, clean_args, scope)
          # Issue #984: same Unicode trim as handle_allow_cmd_remove.
          entry = Rubik::LLM::ToolCallId.trim_unicode_whitespace(clean_args[1..].join(" ")).to_s
          if entry.empty?
            ctx.out.puts 'Usage: !broker remove "<capability>" [--project|--global]'
            return
          end

          approval = BrokerEnvelopeApproval.new(config: ctx.config, out: ctx.out, guard: ctx.guard)
          approval.remove(entry, scope)
        end

        private_class_method def self.register_workspace_command(shell)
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
              ctx.out.puts USAGE_WORKSPACE
            end
          end

          shell.register_command("workspace", description: "Manage multiple workspace roots (list|add <path> [--rw]|allow <path>|remove <path>)",
                                              usage: USAGE_WORKSPACE, &workspace_handler)
          shell.register_command("roots", description: "Alias for !workspace", usage: USAGE_WORKSPACE, &workspace_handler)
        end

        private_class_method def self.handle_workspace_list(ctx, effective_root)
          extra = ctx.buffer_manager&.additional_roots || []
          rw_set = ctx.buffer_manager&.rw_roots || Set.new
          allowed_ext = ctx.buffer_manager&.allowed_external_dirs || []
          rw_allowed_set = ctx.buffer_manager&.rw_allowed_dirs || Set.new
          glob_rw = ctx.buffer_manager&.allow_external_writes || false
          allow_tmp = Rubik::Storage::Layout.config_get(ctx.config, "workspace.allow_temp_dir", true)
          auto_idx = Rubik::Storage::Layout.config_get(ctx.config, "workspace.auto_index_additional", true)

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

          return if agent_grant_veto?(ctx)

          approval = build_workspace_approval(target_path, ctx, read_write: !is_ro, scope: scope)
          approval.allow_dir! if approval.trusted?
        end

        # Thin adapter: trust + mutation + persistence live in
        # WorkspaceApproval (additional root).
        private_class_method def self.handle_workspace_add(target_path, ctx, is_rw, scope)
          if target_path.nil? || target_path.empty?
            ctx.out.puts "Usage: !workspace add <path> [--rw] [--project|--global]"
            return
          end

          return if agent_grant_veto?(ctx)

          approval = build_workspace_approval(target_path, ctx, read_write: is_rw, scope: scope)
          approval.add_root! if approval.trusted?
        end

        # Thin adapter: mutation + persistence live in WorkspaceApproval.
        private_class_method def self.handle_workspace_remove(target_path, ctx, scope, effective_root)
          if target_path.nil? || target_path.empty?
            ctx.out.puts "Usage: !workspace remove <path> [--project|--global]"
            return
          end

          return if agent_grant_veto?(ctx)

          approval = build_workspace_approval(target_path, ctx, read_write: false, scope: scope, effective_root: effective_root)
          approval.remove_root!
        end

        # Explicit dependency wiring (AGENTS.md §5): the value object gets
        # every collaborator injected from ctx — no ambient lookups.
        private_class_method def self.build_workspace_approval(path, ctx, read_write:, scope:, effective_root: nil)
          WorkspaceApproval.new(path: path, read_write: read_write, scope: scope,
                                config: ctx.config,
                                buffer_manager: ctx.buffer_manager,
                                out: ctx.out,
                                guard: ctx.guard,
                                sandbox_runner: ctx.sandbox_runner,
                                index_sync: -> { ctx.sync_workspace_index! },
                                effective_root: effective_root)
        end

        private_class_method def self.register_allow_command(shell)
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
                ctx.out.puts format(USAGE_ALLOW, cmd: cmd_name)
              end
            end
          end

          # Plan (komut-allowlist): `!allow-dir` is the primary command name;
          # `!allow` survives as a one-line deprecation wrapper around the same
          # handler (no silent breakage — Plan 48 muscle memory keeps working).
          shell.register_command("allow-dir",
                                 description: "Allow external directory for Buffer I/O and Sandbox without AST indexing " \
                                              "(!allow-dir <path> [--rw|--ro]|list|remove)",
                                 usage: format(USAGE_ALLOW, cmd: "allow-dir"), &allow_handler)
          deprecated_allow_wrapper = lambda do |args, ctx|
            ctx.out.puts "[Deprecation] '!allow' is an alias — use '!allow-dir' (folders) / '!allow-cmd' (commands)."
            allow_handler.call(args, ctx, invoked_as: :allow)
          end
          shell.register_command("allow", description: "Deprecated alias for !allow-dir",
                                          usage: format(USAGE_ALLOW, cmd: "allow"), &deprecated_allow_wrapper)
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

          return if agent_grant_veto?(ctx)

          approval = build_workspace_approval(target_path, ctx, read_write: false, scope: scope, effective_root: effective_root)
          approval.remove_allowed_dir!
        end

        # Thin adapter: trust + mutation + persistence live in
        # WorkspaceApproval (allow external dir).
        private_class_method def self.handle_allow_add(target_path, ctx, scope, mode_rw)
          if target_path.nil? || target_path.empty?
            ctx.out.puts "Usage: !allow add <path> [--rw|--ro] [--project|--global]"
            return
          end

          return if agent_grant_veto?(ctx)

          approval = build_workspace_approval(target_path, ctx, read_write: mode_rw, scope: scope)
          approval.allow_dir! if approval.trusted?
        end

        # Defense-in-depth caller veto (issue #806 AC): the audience gate in
        # exec_repl_command already keeps these grant commands off the agent's
        # tool surface (audience defaults to :human), but a dispatch that
        # reaches the handler with ctx.agent_caller set must ALSO mutate
        # nothing — an agent may never widen (or retract) its own roots or its
        # own command allowlist. The only agent-visible door is `!request-dir`,
        # which files a request. `message` lets each surface name its own
        # operator-side remedy (path grants steer to !request-dir; the command
        # allowlist has no agent door at all).
        private_class_method def self.agent_grant_veto?(ctx, message = AGENT_GRANT_VETO)
          return false unless ctx.agent_caller

          ctx.out.puts message
          true
        end

        # Agent-visible path-request verb (issue #806 defect 1). audience
        # :both publishes it in build_agent_commands_xml / exec_repl_command,
        # but the handler is asymmetric by caller: for ctx.agent_caller it
        # performs NO mutation whatsoever (no buffer-manager root set, no
        # config, no sandbox) — it files a structured entry in the session
        # PathRequestLog (ctx.pending_path_requests) for the operator to act
        # on via !requests / !allow-dir. The human operator gets a hint to
        # grant directly instead.
        private_class_method def self.register_request_dir_command(shell)
          shell.register_command(
            "request-dir",
            description: "File an operator-approval request for a path outside the workspace " \
                         "(files a request only — grants NO access until an operator runs !allow-dir)",
            usage: USAGE_REQUEST_DIR, audience: :both
          ) do |args, ctx|
            _scope, clean_args = Base.parse_scope(args)
            is_ro = clean_args.include?("--ro") || clean_args.include?("-r")
            is_rw = clean_args.include?("--rw") || clean_args.include?("-w")
            target = clean_args.reject { |a| ["--rw", "-w", "--ro", "-r"].include?(a) }.first

            if target.nil? || target.empty?
              ctx.out.puts USAGE_REQUEST_DIR
            elsif ctx.agent_caller
              handle_request_dir_filing(target, ctx, write_mode: is_rw && !is_ro)
            else
              ctx.out.puts "[Rubik::RequestDir] Operator hint: no request needed — grant directly with " \
                           "'!allow-dir <path> [--rw|--ro]' (or '!workspace add <path> [--rw]')."
            end
          end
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

        # Operator surface for the requests filed by !request-dir: list, then
        # grant with !allow-dir. Default audience (:human) — the agent sees
        # request-dir, the operator sees the queue.
        private_class_method def self.register_requests_command(shell)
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

        # SSOT lives in Config so the REPL gate and the untrusted-project
        # config filter cannot drift apart (issue #687).
        OPERATOR_ONLY_CONFIG_PREFIXES = Rubik::Config::OPERATOR_ONLY_CONFIG_PREFIXES

        def self.operator_only_config_key?(key) = Rubik::Config.operator_only_config_key?(key)

        def self.operator_only_config_ancestor?(key) = Rubik::Config.operator_only_config_ancestor?(key)

        # Issue #809: an agent's operator-only key write may be narrowed by
        # the mode-aware approval broker (deny keeps this gate's refusal
        # byte-identical; ask escalates to the operator; auto/allow decide on
        # the operator-authored envelope). Invariant (a): a security.* write —
        # leaf OR bare root — is categorically NON-BROKERABLE: it is refused
        # here BEFORE the broker is consulted, even when an envelope entry
        # prefix-matches, because the envelope can never re-admit the
        # mutation of its own keys. The broker itself never mutates mode or
        # envelope; only an operator-authored config write can.
        def self.brokered_operator_only_write_approved?(key, ctx)
          # Issue #985: Unicode trim only (keys are case-sensitive); nil/blank
          # returns false BEFORE the security check and broker consult, so an
          # NBSP-padded "security.x" can never reach the broker.
          k = Rubik::LLM::ToolCallId.trim_unicode_whitespace(key.to_s)
          return false if k.nil? || k.empty?

          return false if k == "security" || k.start_with?("security.")

          broker = Rubik::Security::ApprovalBroker.from_config(
            ctx.config,
            audit: (ctx.guard if ctx.guard.respond_to?(:log_audit))
          )
          verdict = broker.resolve(
            k,
            interactive: Rubik::Security::ApprovalBroker.session_interactive?(ctx.input, ctx.output),
            question: "Allow agent write to operator-only config key '#{k}'?",
            prompt: Rubik::Security::ApprovalBroker.keypress_prompt(ctx)
          )
          verdict.equal?(true)
        end

        # Credential-shaped header leaf names (llm.headers.Authorization) are
        # secrets even though their path does not end in api_key (issue #759).
        HEADER_LEAF_PATTERN = /\A(?:[^.]+\.)?headers\.([^.]+)\z/
        private_constant :HEADER_LEAF_PATTERN

        # Secrets never render: plaintext shows as the redaction mask, while
        # a rubik-secret: pointer prints as-is (it names a location, not a
        # credential). The walk is recursive and threads the full dot-path, so
        # a parent key (!config get providers / !config get llm) cannot leak a
        # nested api_key leaf, an MCP env credential or a credential-shaped
        # header value into the transcript. Shared by get/set-echo/list so the
        # three surfaces cannot drift.
        private_class_method def self.display_value(key, val)
          mask_display_secrets(key.to_s, val)
        end

        private_class_method def self.mask_display_secrets(key, val)
          if display_secret_key?(key)
            return val if Rubik::Security::SecretStore.reference?(val)

            return Rubik::Security::Redactor::MASK_STRING
          end

          case val
          when Hash
            val.each_with_object({}) do |(child_key, child_val), out|
              child_path = key.empty? ? child_key.to_s : "#{key}.#{child_key}"
              out[child_key] = mask_display_secrets(child_path, child_val)
            end
          when Array
            val.map { |item| mask_display_secrets(key, item) }
          else
            # A raw string (e.g. the argument echoed by `!config set`) can
            # itself carry a credential-shaped JSON/`key: value` payload;
            # redact it like the structured walk does for hash leaves.
            val.is_a?(String) ? Rubik::Security::Redactor.redact(val) : val
          end
        end

        private_class_method def self.display_secret_key?(key)
          return true if Rubik::Config::SecretPolicy.secret_key?(key)

          match = key.match(HEADER_LEAF_PATTERN)
          match && Rubik::Security::Redactor.secret_key?(match[1])
        end

        private_class_method def self.register_config_command(shell)
          shell.register_command("config", description: "Get, set, or view runtime configuration (set|get|list|path)",
                                           usage: USAGE_CONFIG, audience: :both) do |args, ctx|
            scope, clean_args = Base.parse_scope(args)
            # Issue #984: subcommand through ProviderKey.normalize —
            # the nil?/empty? guard below already treats "" (absent,
            # blank, or invalid) as usage.
            sub = Rubik::LLM::ProviderKey.normalize(clean_args.first)

            if sub.nil? || sub.empty?
              ctx.out.puts USAGE_CONFIG
            elsif ["path", "paths"].include?(sub)
              ctx.out.puts "Global Config  : #{ctx.config.global_config_path} (exists: #{File.exist?(ctx.config.global_config_path)})"
              ctx.out.puts "Project Config : #{ctx.config.project_config_path} (exists: #{File.exist?(ctx.config.project_config_path)})"
            elsif sub == "get"
              # Issue #985: same one-time Unicode trim as set (trim only, never
              # downcased), so a padded key reads the real key it would write.
              key = Rubik::LLM::ToolCallId.trim_unicode_whitespace(clean_args[1].to_s)
              if key.nil? || key.empty?
                ctx.out.puts "Usage: !config get <key>"
              else
                val = ctx.config.fetch(key)
                if val.nil?
                  ctx.out.puts "Config '#{key}' is not set or empty."
                else
                  ctx.out.puts "#{key} = #{display_value(key, val)}"
                end
              end
            elsif sub == "set"
              # Issue #985: normalize the key ONCE (Unicode trim only — keys are
              # case-sensitive, never downcased); gate, broker, config.set and
              # the echo all share this one value, so a padded key can neither
              # slip past the gate nor write a shadow segment. Nil/blank -> usage.
              key = Rubik::LLM::ToolCallId.trim_unicode_whitespace(clean_args[1].to_s)
              val = clean_args[2..]&.join(" ")
              if key.nil? || key.empty? || val.nil? || val.empty?
                ctx.out.puts "Usage: !config set <key> <val> [--project|--global]"
              elsif ctx.agent_caller && (operator_only_config_key?(key) || operator_only_config_ancestor?(key)) &&
                    !brokered_operator_only_write_approved?(key, ctx)
                # Security boundary: agents cannot alter security, sandbox, subagent governance,
                # plugins (arbitrary code execution), LSP binary commands, or external write
                # policies. An ANCESTOR of an operator-only prefix passes the prefix gate, but
                # replacing the bare root resets every protected leaf under it to its permissive
                # default (issue #759), so roots like "buffer" / "tools" are refused too.
                # Issue #809: the refusal may be narrowed ONLY by the mode-aware
                # approval broker (Security::ApprovalBroker) — never for a
                # security.* key, which is refused unconditionally below.
                ctx.out.puts "Security Error: configuration key '#{key}' is operator-only and cannot be altered by autonomous agents."
              else
                begin
                  res = ctx.config.set(key, val, persist: scope)
                rescue ArgumentError, EncodingError => e
                  # Schema coercion raises before any mutation; keep the
                  # error inside the command instead of escaping the REPL.
                  # EncodingError: invalid-UTF8 values trip the coercion
                  # layer's ASCII strip (Encoding::CompatibilityError)
                  # before its ArgumentError validation (issue #985).
                  ctx.out.puts "Error: #{e.message}"
                  next
                end
                next if Base.report_persist_failure(ctx, res, scope)

                ctx.out.puts "Config '#{key}' updated to '#{display_value(key, val)}' [#{Base.scope_label(scope)}]."
                if (info = res[:secret]) && info[:stored]
                  ctx.out.puts "  Secret stored via #{info[:backend]} secret store; the config file holds only a reference."
                elsif (info = res[:secret]) && info[:warning]
                  ctx.out.puts "  Warning: #{info[:warning]}"
                end
              end
            elsif sub == "list"
              # Issue #984: filter through ProviderKey.normalize —
              # NBSP-padded filters match, blank/invalid counts as
              # missing (nil -> unfiltered list) instead of raising
              # or matching nothing. "" is truthy, hence the remap.
              filter = Rubik::LLM::ProviderKey.normalize(clean_args[1])
              filter = nil if filter.empty?
              flattened = {}
              flatten_proc = lambda do |hash, prefix|
                hash.each do |k, v|
                  full_k = prefix.empty? ? k.to_s : "#{prefix}.#{k}"
                  if v.is_a?(Hash)
                    flatten_proc.call(v, full_k)
                  else
                    flattened[full_k] = v
                  end
                end
              end
              flatten_proc.call(ctx.config.data, "")

              matched = filter ? flattened.select { |k, _| Rubik::LLM::ProviderKey.normalize(k).include?(filter) } : flattened
              if matched.empty?
                ctx.out.puts "No configuration entries found#{" matching '#{filter}'" if filter}."
              else
                ctx.out.puts "=== Rubik Configuration (#{matched.size} entries) ==="
                matched.sort.each do |k, v|
                  ctx.out.puts "  • #{k.ljust(35)} = #{display_value(k, v).inspect}"
                end
              end
            else
              # Smart guidance for verbless input
              ctx.out.puts "[Rubik::Config] Invalid usage."
              if clean_args.size >= 2
                ctx.out.puts "  • To set a value: !config set #{clean_args[0]} #{clean_args[1]}"
              else
                ctx.out.puts "  • To set a value: !config set #{clean_args[0]} <val>"
              end
              ctx.out.puts "  • To read a value: !config get #{clean_args[0]}"
            end
          end
        end
      end
    end
  end
end
