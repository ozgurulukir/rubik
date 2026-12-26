# frozen_string_literal: true

require_relative "client"
require_relative "../config_reader"
require_relative "../runtime/discovery"
require_relative "../runtime/server_command"

module Rubik
  module LSP
    class StatusReport
      def initialize(config:, root_dir:, enabled:, auto_diagnostics:, clients_snapshot:)
        @config = config
        @root_dir = root_dir
        @enabled = enabled
        @auto_diagnostics = auto_diagnostics
        @clients_snapshot = clients_snapshot
      end

      def summary
        # Snapshot the registry so a hung handshake for one language cannot
        # block status rendering for the others (issue #716).
        snapshot = @clients_snapshot.call
        client_statuses = {}
        Client::SERVERS.each do |lang, def_cmd|
          client_statuses[lang] = server_status(lang, def_cmd, snapshot[lang])
        end

        {
          enabled: @enabled.call,
          auto_diagnostics: @auto_diagnostics.call,
          servers: client_statuses
        }
      end

      private

      def server_status(lang, def_cmd, active_client)
        cmd = Rubik::Config.get(@config, "lsp.servers.#{lang}", nil) || def_cmd
        # A malformed configured command is a real error, not a reason to
        # advertise a probed fallback as "available" (issue #697).
        config_error = validate_command(cmd)
        avail = server_available?(cmd, active_client, config_error)
        probed = avail ? cmd : Runtime::Discovery.probe_lsp(lang, root_dir: @root_dir)

        {
          server_cmd: Rubik::Runtime::ServerCommand.display(cmd),
          probed_cmd: probed,
          available: avail || (!config_error && !probed.nil?),
          config_error: config_error,
          running: active_client&.running || false,
          diagnostics_count: active_client ? active_client.all_diagnostics.values.flatten.size : 0,
          diagnostics_pending_count: active_client ? active_client.all_diagnostic_snapshots.values.count { |s| s[:state] == :pending } : 0
        }
      end

      def validate_command(cmd)
        Rubik::Runtime::ServerCommand.argv(cmd)
        nil
      rescue ArgumentError => e
        e.message
      end

      def server_available?(cmd, active_client, config_error)
        if config_error
          false
        elsif active_client
          active_client.available?
        else
          Runtime::Discovery.binary_available?(cmd)
        end
      end
    end
  end
end
