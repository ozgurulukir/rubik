# frozen_string_literal: true

require "monitor"
require_relative "boot_lifecycle"
require_relative "../config_reader"
require_relative "errors"
require_relative "manager/command_display"
require_relative "manager/server_connection"
require_relative "manager/boot_control"

module Rubik
  module MCP
    class Manager
      include BootLifecycle
      include CommandDisplay
      include ServerConnection
      include BootControl

      attr_reader :config, :root_dir, :servers, :clients, :tools, :guard
      attr_accessor :tools_registry, :runtime_manager, :context

      # Frozen-by-copy snapshot of the boot states (Context#services
      # precedent); the guarded write path is transition_server!. The former
      # attr_reader handed out the live hash — an unlocked race against the
      # boot thread. Read through this door.
      def statuses
        @monitor.synchronize { @statuses.dup }
      end

      # Boot race gate state (mcp-async-boot D5): true while the manager is
      # being torn down, so an in-flight boot thread never applies state into
      # a dying context.
      def stopped?
        @stopped
      end

      def initialize(config: nil, tools_registry: nil, runtime_manager: nil, context: nil, root_dir: Dir.pwd, guard: nil,
                     client_factory: nil)
        @config = config
        @tools_registry = tools_registry
        @runtime_manager = runtime_manager
        @context = context || runtime_manager&.context
        @root_dir = File.expand_path(root_dir)
        @guard = guard
        # DI seam for tests: production always builds Rubik::MCP::Client.
        @client_factory = client_factory

        @servers = {}
        @clients = {}
        @contexts = {}
        @tools = {}
        @statuses = {}
        # Boot race guards (mcp-async-boot D5/D6): @stopped flips when the
        # manager is being torn down; :connecting marks are tagged with the
        # boot epoch that owns them (@boot_marks).
        @stopped = false
        @boot_thread = nil
        @boot_slot = nil
        @boot_marks = {}
        @monitor = Monitor.new
      end

      def enabled?
        return true unless @config

        Rubik::Config.get(@config, "mcp.enabled", true) != false
      end

      # Returns {ok:, tools:} — the config persist outcome plus the registered
      # tool count; ok is false when the disk write failed (the server still
      # runs for this session).
      def add_server(name, defn, auto_start: true, persist: nil)
        name_str = name.to_s
        parsed_defn = defn.is_a?(Hash) ? defn.transform_keys(&:to_s) : {}
        persist_res = { ok: true }

        @monitor.synchronize do
          disable_server(name_str) if @statuses[name_str] == :active || @clients.key?(name_str) || @contexts.key?(name_str)

          @servers[name_str] = parsed_defn
          @statuses[name_str] ||= :disabled

          if @config && persist && @config.persisting?(persist)
            server_hash = { "command" => parsed_defn["command"], "args" => Array(parsed_defn["args"]), "env" => parsed_defn["env"] || {} }
            # Per-server handshake override round-trips only when present,
            # so `!mcp add` output stays minimal (the knob is hand-written
            # config, not a CLI flag).
            server_hash["timeout"] = parsed_defn["timeout"] if parsed_defn["timeout"]
            # Minimal round-trip rule (#429): only written when explicitly configured.
            server_hash["inherit_env"] = parsed_defn["inherit_env"] if parsed_defn.key?("inherit_env")
            # Trust opt-in round-trips only on literal true; hand-written config survives re-save.
            server_hash["trusted_annotations"] = true if parsed_defn["trusted_annotations"] == true
            persist_res = @config.set("mcp.servers.#{name_str}", server_hash, persist: persist)
          end

          transition_server!(name_str, :disabled) unless auto_start && enabled?
        end

        enable_server(name_str) if auto_start && enabled?

        tools_count = @monitor.synchronize { (@tools[name_str] || []).size }
        persist_res.merge(tools: tools_count)
      end

      # Returns the config persist outcome ({ok:, error?:}); the server is
      # always torn down from the live session, deletion is idempotent.
      def remove_server(name, persist: nil)
        name_str = name.to_s
        persist_res = { ok: true }
        @monitor.synchronize do
          disable_server(name_str) if @statuses[name_str] == :active || @clients.key?(name_str)

          @servers.delete(name_str)
          @contexts.delete(name_str)
          @clients.delete(name_str)
          @tools.delete(name_str)
          clear_server_record!(name_str)

          persist_res = @config.delete("mcp.servers.#{name_str}", persist: persist) if @config
        end
        persist_res
      end

      # The single boot race gate (D5), checked at apply time under the
      # monitor: a disable/remove/enable during boot wins over the boot's
      # own apply, and a stop_all skips it entirely. Epoch-complete: this
      # boot may only apply into the slot its own phase-0 claim marked,
      # so a user decision that moved the slot or a newer boot's fresh
      # mark wins. Callers hold @monitor.
      def boot_gate_open?(name_str, epoch)
        !@stopped && @statuses[name_str] == :connecting && @boot_marks[name_str].equal?(epoch)
      end

      def connect(name, command, args = [], env = {})
        add_server(name, { "command" => command, "args" => args, "env" => env }, auto_start: true, persist: nil)
      end

      def disconnect(name)
        remove_server(name, persist: nil)
      end

      def ping(name)
        name_str = name.to_s
        client = @monitor.synchronize { @clients[name_str] }
        raise Rubik::MCP::Error, "MCP server '#{name_str}' is not running" unless client&.running?

        client.ping
      end

      # Teardown (mcp-async-boot slice 3): arms the boot gate, drains an
      # in-flight boot thread, then disables every server. The join happens
      # OUTSIDE the monitor (G5): the boot thread takes @monitor in its apply
      # phase, so joining under it would deadlock.
      def stop_all(join_timeout: 2.0)
        @monitor.synchronize { @stopped = true }
        join_boot_safely(join_timeout)

        @monitor.synchronize do
          @servers.each_key do |name|
            disable_server(name)
          rescue StandardError => e
            Rubik::Log.warn(:mcp, "failed to stop MCP server '#{name}' during teardown (#{e.class}: #{e.message})")
          end
        end
      end
      alias dispose! stop_all
      alias dispose stop_all

      def status_summary
        @monitor.synchronize { @servers.keys.map { |name| server_status(name) }.compact }
      end

      def server_status(name)
        name_str = name.to_s
        defn = @servers[name_str]
        return nil unless defn

        cmd_display = mask_command_display(([defn["command"] || defn[:command]] + Array(defn["args"] || defn[:args])).compact)
        {
          name: name_str,
          status: @statuses[name_str] || :disabled,
          tools_count: (@tools[name_str] || []).size,
          tools: (@tools[name_str] || []).map(&:name),
          command: cmd_display
        }
      end

      def client(name)
        @monitor.synchronize { @clients[name.to_s] }
      end

      def active_tools
        @monitor.synchronize { @tools.values.flatten }
      end
    end
  end
end
