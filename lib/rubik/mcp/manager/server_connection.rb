# frozen_string_literal: true

require "digest"
require_relative "../client"
require_relative "../proxy_tool"
require_relative "../errors"
require_relative "../../runtime/context"
require_relative "../../secret_store"

module Rubik
  module MCP
    class Manager
      # Connection lifecycle for Rubik::MCP::Manager (included there).
      # Storage and Monitor ownership stay on Manager: @servers, @clients,
      # @contexts, @tools, @statuses, @boot_marks, @monitor, @context,
      # @runtime_manager, @root_dir, @guard, @client_factory, @tools_registry.
      module ServerConnection
        # Connect phase of enable_server: PURE I/O — client construction,
        # spawn + initialize handshake, tools/list. No monitor, no context
        # wiring, no registry mutation, so config-boot fan-out can overlap
        # many of these on the concurrency boundary while every state change
        # stays sequential in apply_connected_server.
        def connect_server(name_str, server_defn, timeout: nil)
          cmd = server_defn["command"] || server_defn[:command]
          args = server_defn["args"] || server_defn[:args] || []
          env = server_defn["env"] || server_defn[:env] || {}
          # Persisted credential-shaped env values are stored as rubik-secret:
          # pointers (SecretPolicy routes them on add_server). Resolve them at
          # connect time so booted servers receive the real value (#673).
          env = env.transform_values { |v| Rubik::SecretStore.resolve(v) } if env.is_a?(Hash)
          inherit_env = server_defn.key?("inherit_env") ? server_defn["inherit_env"] : server_defn[:inherit_env] # credential policy (#429): only explicit false opts out
          inherit_env_kwarg = inherit_env.nil? ? {} : { inherit_env: inherit_env } # strict-kwarg DI factories stay compatible
          base_ctx = @context || @runtime_manager&.context
          connect_timeout = resolve_connect_timeout(server_defn, timeout)
          # Config boundary (D2 mirror): validated for BOTH construction
          # routes — the client_factory DI seam replaces the client, not the
          # manager's own knob validation.
          call_timeout = resolve_call_timeout_config

          client =
            if @client_factory
              @client_factory.call(cmd, args: args, env: env, **inherit_env_kwarg, name: name_str, root_dir: @root_dir,
                                        guard: resolve_guard(base_ctx))
            else
              Rubik::MCP::Client.new(
                cmd,
                args: args,
                env: env, inherit_env: inherit_env, # nil keeps the transport's inheriting default
                name: name_str,
                root_dir: @root_dir,
                # Resolved live at connect time: the composed kwarg wins, but a
                # Manager built before wire_runtime_context still picks up the
                # session guard once the context provides it (construction-time
                # snapshots of coeffects go stale — this matches base_ctx above).
                guard: resolve_guard(base_ctx),
                call_timeout: call_timeout
              )
            end

          begin
            client.start!(timeout: connect_timeout)
            { client: client, tools: client.list_tools(timeout: connect_timeout) }
          rescue StandardError, Interrupt => e
            # A failed handshake must not leak the spawned child process (the
            # boot fan-out's slot capture alone cannot stop it). Client#stop is
            # idempotent, so apply-phase rollback stays exactly-once.
            begin
              client.stop
            rescue StandardError => stop_err
              Rubik::Log.warn(:mcp, "failed to stop MCP client '#{name_str}' after failed handshake (#{stop_err.class}: #{stop_err.message})")
            end
            raise e
          end
        end

        # Resolved live at connect time: the composed kwarg wins, but a
        # Manager built before wire_runtime_context still picks up the
        # session guard once the context provides it (construction-time
        # snapshots of coeffects go stale — matches base_ctx).
        def resolve_guard(base_ctx)
          @guard || (base_ctx ? Rubik::Coeffects.get(base_ctx, Rubik::Coeffects::GUARD) : nil)
        end

        # Apply phase of enable_server: the post-connect half, extracted
        # verbatim — context wiring FIRST (so any later failure cleans up via
        # the child drain), proxy registration, registry flips, and the
        # original rollback on failure. On ANY failure the client is stopped
        # exactly once: post-wiring via the context drain's on_dispose
        # inverse, pre-wiring via the explicit stop in the rescue (Client#stop
        # is idempotent, so the overlap is harmless). Callers hold @monitor.
        def apply_connected_server(name_str, server_defn, client:, tools:)
          # Fail-closed opt-in: only literal true trusts server-provided
          # readOnlyHint (destructiveHint still wins inside ProxyTool).
          trusted = server_defn["trusted_annotations"] == true || server_defn[:trusted_annotations] == true
          base_ctx = nil
          server_ctx = nil
          begin
            @contexts[name_str].dispose if @contexts[name_str] && !@contexts[name_str].disposed?

            base_ctx = @context || @runtime_manager&.context
            server_ctx = base_ctx ? base_ctx.extend : Rubik::Runtime::Context.new
            @contexts[name_str] = server_ctx

            if base_ctx
              base_ctx.provide("mcp:#{name_str}", client)
            else
              server_ctx.provide("mcp:#{name_str}", client)
            end
            server_ctx.on_dispose { client.stop }

            server_tools = []
            if @tools_registry
              tools.each do |tdef|
                proxy = Rubik::MCP::ProxyTool.new(server_name: name_str, tool_def: tdef, client: client, trusted_annotations: trusted)
                if @tools_registry.respond_to?(:get) && @tools_registry.get(proxy.name)
                  digest = Digest::SHA256.hexdigest("#{name_str}\0#{proxy.original_name}")[0, 6]
                  unique_name = "#{proxy.name}_#{digest}"
                  counter = 2
                  while @tools_registry.get(unique_name)
                    unique_name = "#{proxy.name}_#{digest}_#{counter}"
                    counter += 1
                  end
                  proxy = Rubik::MCP::ProxyTool.new(server_name: name_str, tool_def: tdef, client: client, name: unique_name,
                                                    trusted_annotations: trusted)
                end
                @tools_registry.register(proxy, origin: :mcp)
                server_tools << proxy
                server_ctx.on_dispose { @tools_registry.unregister(proxy.name, proxy) }
              end
            end

            @tools[name_str] = server_tools
            @clients[name_str] = client
            transition_server!(name_str, :active)
            client
          rescue StandardError => e
            transition_server!(name_str, :failed)
            server_ctx.dispose if server_ctx && !server_ctx.disposed?
            # Lock order: unprovide OUTSIDE the child drain — child disposal
            # must never acquire an ancestor's monitor (see Context#prune_child).
            base_ctx&.unprovide("mcp:#{name_str}")
            @contexts.delete(name_str)
            @clients.delete(name_str)
            @tools.delete(name_str)
            # Post-wiring failures stopped the client via the ctx drain above;
            # pre-wiring failures (stale-context dispose, ctx.extend) reach
            # only this line — idempotent Client#stop makes it exactly-once.
            safely_stop_rolled_back_client(client, name_str)
            raise e
          end
        end

        def enable_server(name)
          name_str = name.to_s
          server_defn = nil
          epoch = nil
          @monitor.synchronize do
            server_defn = @servers[name_str]
            raise Rubik::MCP::Error, "MCP server '#{name_str}' not found" unless server_defn

            return @clients[name_str] if @statuses[name_str] == :active && @clients[name_str]&.running?

            epoch = Object.new
            transition_server!(name_str, :connecting)
            @boot_marks[name_str] = epoch
          end

          connected = begin
            connect_server(name_str, server_defn)
          rescue StandardError => e
            @monitor.synchronize { transition_server!(name_str, :failed, epoch: epoch) }
            raise e
          end

          @monitor.synchronize do
            unless boot_gate_open?(name_str, epoch)
              safely_stop_rolled_back_client(connected[:client], name_str)
              return @clients[name_str]
            end

            apply_connected_server(name_str, server_defn, **connected)
            transition_server!(name_str, :active, epoch: epoch)
            @clients[name_str]
          end
        end

        def disable_server(name)
          name_str = name.to_s
          @monitor.synchronize do
            raise Rubik::MCP::Error, "MCP server '#{name_str}' not found" unless @servers.key?(name_str)

            base_ctx = @context || @runtime_manager&.context
            ctx = @contexts[name_str]
            if ctx && !ctx.disposed?
              ctx.dispose
              # Lock order: unprovide OUTSIDE the child drain — child disposal
              # must never acquire an ancestor's monitor (see Context#prune_child).
              base_ctx&.unprovide("mcp:#{name_str}")
            elsif @clients[name_str]
              @clients[name_str].stop
              base_ctx&.unprovide("mcp:#{name_str}")
            end

            @contexts.delete(name_str)
            @clients.delete(name_str)
            @tools.delete(name_str)
            transition_server!(name_str, :disabled)
            true
          end
        end

        private

        def safely_stop_rolled_back_client(client, name)
          client&.stop
        rescue StandardError => e
          Rubik::Log.warn(:mcp, "failed to stop rolled-back MCP client '#{name}' (#{e.class}: #{e.message})")
        end
      end
    end
  end
end
