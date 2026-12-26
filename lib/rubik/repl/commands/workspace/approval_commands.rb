# frozen_string_literal: true

require_relative "../../../llm"
require_relative "../base"
require_relative "../workspace_approval"
require_relative "support"

module Rubik
  module REPL
    module Commands
      module Workspace
        # Registration and thin command handlers for operator-only command
        # allowlist (!allow-cmd) and approval-broker envelope (!broker) editors.
        module ApprovalCommands
          # Operator-only command allowlist gate (Plan: komut-allowlist).
          # audience defaults to :human in Shell#register_command, so the agent
          # can never invoke this via exec_repl_command (fail-closed).
          def self.register_allow_cmd_command(shell)
            shell.register_command("allow-cmd",
                                   description: "Operator-only command allowlist: add|list|remove token-prefix entries " \
                                                '(e.g. add "node .gitnexus/run.cjs" --project)',
                                   usage: Support::USAGE_ALLOW_CMD) do |args, ctx|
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
                next if Support.agent_grant_veto?(ctx, Support::AGENT_CMD_ALLOW_VETO)

                handle_allow_cmd_add(ctx, clean_args[1..], scope)
              when "remove", "rm", "delete"
                next if Support.agent_grant_veto?(ctx, Support::AGENT_CMD_ALLOW_VETO)

                handle_allow_cmd_remove(ctx, clean_args, scope)
              when "help", "-h", "--help"
                ctx.out.puts Support::USAGE_ALLOW_CMD
              else
                # Keep the fail-closed refusal for dangerous shorthand, but a
                # typo like `ad` must never become an implicit `add` mutation.
                approval = CommandPrefixApproval.new(config: ctx.config, out: ctx.out, guard: ctx.guard)
                ctx.out.puts "Unknown !allow-cmd subcommand '#{sub}'. #{Support::USAGE_ALLOW_CMD}" unless approval.blocked_shorthand?(clean_args)
              end
            end
          end

          # Operator-only approval-envelope editor (issue #853c): inspects and
          # edits security.auto_approve, and shows both brokered keys together
          # so the operator sees which valve governs which phase. audience
          # defaults to :human in Shell#register_command, so the agent can
          # never invoke this via exec_repl_command (fail-closed), same as
          # !allow-cmd. `show` is read-only (unvetoed, like !allow-cmd list);
          # allow/remove additionally pass the agent veto below.
          def self.register_broker_command(shell)
            shell.register_command("broker",
                                   description: "Operator-only approval-broker envelope editor: show|allow|remove|explain " \
                                                "security.auto_approve entries (mode: security.approval_mode; dangerous " \
                                                "valve: security.command_allowlist via !allow-cmd)",
                                   usage: Support::USAGE_BROKER) do |args, ctx|
              scope, clean_args = Base.parse_scope(args)
              # Issue #984: same normalization as !allow-cmd above.
              sub = clean_args.first.nil? ? "show" : Rubik::LLM::ProviderKey.normalize(clean_args.first)

              case sub
              when "show", "list", "status"
                handle_broker_show(ctx)
              when "allow"
                next if Support.agent_grant_veto?(ctx, Support::AGENT_BROKER_VETO)

                handle_broker_allow(ctx, clean_args[1..], scope)
              when "remove", "rm", "delete"
                next if Support.agent_grant_veto?(ctx, Support::AGENT_BROKER_VETO)

                handle_broker_remove(ctx, clean_args, scope)
              when "explain"
                handle_broker_explain(ctx, clean_args[1..])
              when "help", "-h", "--help"
                ctx.out.puts Support::USAGE_BROKER
              else
                ctx.out.puts "Unknown !broker subcommand '#{sub}'. #{Support::USAGE_BROKER}"
              end
            end
          end

          private_class_method def self.handle_allow_cmd_list(ctx)
            entries = Array(Rubik::Config.get(ctx.config, "security.command_allowlist", []))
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
        end
      end
    end
  end
end
