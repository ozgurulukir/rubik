# frozen_string_literal: true

require_relative "../base"
require_relative "../workspace_approval"

module Rubik
  module REPL
    module Commands
      module Workspace
        # Shared usage synopses, caller-veto messages, and explicit
        # WorkspaceApproval wiring used across the Workspace command surfaces.
        module Support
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

          module_function

          # Defense-in-depth caller veto (issue #806 AC): the audience gate in
          # exec_repl_command already keeps these grant commands off the agent's
          # tool surface (audience defaults to :human), but a dispatch that
          # reaches the handler with ctx.agent_caller set must ALSO mutate
          # nothing — an agent may never widen (or retract) its own roots or its
          # own command allowlist. The only agent-visible door is `!request-dir`,
          # which files a request. `message` lets each surface name its own
          # operator-side remedy (path grants steer to !request-dir; the command
          # allowlist has no agent door at all).
          def agent_grant_veto?(ctx, message = AGENT_GRANT_VETO)
            return false unless ctx.agent_caller

            ctx.out.puts message
            true
          end

          # Explicit dependency wiring (AGENTS.md §5): the value object gets
          # every collaborator injected from ctx — no ambient lookups.
          def build_workspace_approval(path, ctx, read_write:, scope:, effective_root: nil)
            WorkspaceApproval.new(path: path, read_write: read_write, scope: scope,
                                  config: ctx.config,
                                  buffer_manager: ctx.buffer_manager,
                                  out: ctx.out,
                                  guard: ctx.guard,
                                  sandbox_runner: ctx.sandbox_runner,
                                  index_sync: -> { ctx.sync_workspace_index! },
                                  effective_root: effective_root)
          end
        end
      end
    end
  end
end
