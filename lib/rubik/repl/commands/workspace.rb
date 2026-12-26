# frozen_string_literal: true

require_relative "base"
require_relative "workspace/support"
require_relative "workspace/directory_commands"
require_relative "workspace/approval_commands"
require_relative "workspace/config_command"

module Rubik
  module REPL
    module Commands
      module Workspace
        extend Base

        USAGE_WORKSPACE = Support::USAGE_WORKSPACE
        USAGE_ALLOW = Support::USAGE_ALLOW
        USAGE_ALLOW_CMD = Support::USAGE_ALLOW_CMD
        USAGE_BROKER = Support::USAGE_BROKER
        USAGE_CONFIG = Support::USAGE_CONFIG
        USAGE_REQUEST_DIR = Support::USAGE_REQUEST_DIR
        AGENT_GRANT_VETO = Support::AGENT_GRANT_VETO
        AGENT_CMD_ALLOW_VETO = Support::AGENT_CMD_ALLOW_VETO
        AGENT_BROKER_VETO = Support::AGENT_BROKER_VETO
        OPERATOR_ONLY_CONFIG_PREFIXES = ConfigCommand::OPERATOR_ONLY_CONFIG_PREFIXES

        def self.register(shell)
          DirectoryCommands.register_workspace_command(shell)
          DirectoryCommands.register_allow_command(shell)
          ApprovalCommands.register_allow_cmd_command(shell)
          ApprovalCommands.register_broker_command(shell)
          DirectoryCommands.register_request_dir_command(shell)
          DirectoryCommands.register_requests_command(shell)
          ConfigCommand.register_config_command(shell)
        end

        def self.agent_grant_veto?(ctx, message = AGENT_GRANT_VETO)
          Support.agent_grant_veto?(ctx, message)
        end

        def self.build_workspace_approval(path, ctx, read_write:, scope:, effective_root: nil)
          Support.build_workspace_approval(path, ctx, read_write: read_write, scope: scope, effective_root: effective_root)
        end

        def self.operator_only_config_key?(key) = ConfigCommand.operator_only_config_key?(key)

        def self.operator_only_config_ancestor?(key) = ConfigCommand.operator_only_config_ancestor?(key)

        def self.brokered_operator_only_write_approved?(key, ctx)
          ConfigCommand.brokered_operator_only_write_approved?(key, ctx)
        end

        private_class_method def self.display_value(key, val)
          ConfigCommand.display_value(key, val)
        end
      end
    end
  end
end
