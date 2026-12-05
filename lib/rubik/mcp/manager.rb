# frozen_string_literal: true

require "digest"
require "monitor"
require_relative "boot_lifecycle"
require_relative "../storage/layout"
require_relative "boot_run"
require_relative "client"
require_relative "proxy_tool"
require_relative "errors"
require_relative "../runtime/context"
require_relative "../security/secret_store"
require_relative "../security/redactor"

module Rubik
  module MCP
    class Manager
      include BootLifecycle

      attr_reader :config, :root_dir, :servers, :clients, :tools, :guard
      attr_accessor :tools_registry, :runtime_manager, :context

      # Exact flag names only (issue #747): a name that merely CONTAINS one of
      # these words (`--secret-file`) is not a credential flag, and a bare
      # credential-bearing value (`Authorization: Bearer …`,
      # `{"api_key":"…"}`) is never one — both fall through to
      # Redactor.redact, which masks their value parts.
      CREDENTIAL_FLAGS = [
        "token", "access-token", "access_token", "api-key", "api_key", "apikey", "key",
        "secret", "password", "passwd", "auth", "authorization", "credential",
        "client-secret", "client_secret", "auth-token", "auth_token"
      ].freeze
      # Short flags have no word for the shared Redactor vocabulary to key on.
      CREDENTIAL_SHORT_FLAGS = ["k", "p"].freeze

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

        Rubik::Storage::Layout.config_get(@config, "mcp.enabled", true) != false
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
        env = env.transform_values { |v| Rubik::Security::SecretStore.resolve(v) } if env.is_a?(Hash)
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

      # The single boot race gate (D5), checked at apply time under the
      # monitor: a disable/remove/enable during boot wins over the boot's
      # own apply, and a stop_all skips it entirely. Epoch-complete: this
      # boot may only apply into the slot its own phase-0 claim marked,
      # so a user decision that moved the slot or a newer boot's fresh
      # mark wins. Callers hold @monitor.
      def boot_gate_open?(name_str, epoch)
        !@stopped && @statuses[name_str] == :connecting && @boot_marks[name_str].equal?(epoch)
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
      def apply_connected_server(name_str, _server_defn, client:, tools:)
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
              proxy = Rubik::MCP::ProxyTool.new(server_name: name_str, tool_def: tdef, client: client)
              if @tools_registry.respond_to?(:get) && @tools_registry.get(proxy.name)
                digest = Digest::SHA256.hexdigest("#{name_str}\0#{proxy.original_name}")[0, 6]
                unique_name = "#{proxy.name}_#{digest}"
                counter = 2
                while @tools_registry.get(unique_name)
                  unique_name = "#{proxy.name}_#{digest}_#{counter}"
                  counter += 1
                end
                proxy = Rubik::MCP::ProxyTool.new(server_name: name_str, tool_def: tdef, client: client, name: unique_name)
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

      # Config boot dispatcher (mcp-async-boot D4): synchronous by default,
      # or spawned onto a named background thread with async: true. The
      # thread is returned in async mode (test seam); sync mode returns nil
      # exactly as before. Repeated async boots first drain any previous
      # boot thread (AstWarmup precedent) and re-open the @stopped gate; the
      # sync path re-opens it only when no boot thread is alive, so a wedged
      # background boot stays gated after a stop_all.
      def load_from_config(cfg = nil, async: false)
        unless async
          @monitor.synchronize { @stopped = false if @boot_thread.nil? }
          return perform_load_from_config(cfg)
        end

        join_boot_safely(2.0)
        epoch = Object.new
        @monitor.synchronize { @stopped = false }
        thread = Thread.new do
          perform_load_from_config(cfg)
        rescue StandardError, Interrupt => e
          Rubik::Log.warn(:mcp, "background MCP boot failed (#{e.class}: #{e.message})")
        ensure
          # Epoch-tagged clear: only clear OUR reference so a wedged boot A
          # expiring past the drain bound cannot clobber a newer boot B's slot.
          @monitor.synchronize do
            @boot_slot = @boot_thread = nil if @boot_slot && @boot_slot[:epoch].equal?(epoch)
          end
        end
        thread.name = "rubik-mcp-boot" if thread.respond_to?(:name=)
        @monitor.synchronize do
          if thread.alive?
            @boot_slot = { thread: thread, epoch: epoch }
            @boot_thread = thread
          elsif @boot_slot && @boot_slot[:epoch].equal?(epoch)
            @boot_slot = @boot_thread = nil
          end
        end
        thread
      end

      private

      # !mcp status is printed to the terminal and recorded in the transcript:
      # a token passed as a server argument must never appear verbatim
      # (issues #676, #747). Exact credential flags mask their value; every
      # other argument goes through Redactor.redact, which masks the value
      # part of credential-shaped `Key: value` arguments, inline JSON values
      # and any recognizable token shape.
      def mask_command_display(parts)
        masked = []
        mask_next = false
        parts.each do |part|
          token = part.to_s
          flag, separator, = token.partition("=")
          # A credential flag with no value must not swallow the next flag:
          # re-classify it so both values stay masked (issue #676).
          if mask_next && !(separator.empty? && flag.start_with?("-") && credential_flag?(flag))
            masked << Rubik::Security::Redactor::MASK_STRING
            mask_next = false
            next
          end

          mask_next = false
          if credential_flag?(flag)
            if separator.empty?
              mask_next = true
              masked << flag
            else
              masked << "#{flag}=#{Rubik::Security::Redactor::MASK_STRING}"
            end
          else
            masked << Rubik::Security::Redactor.redact(token)
          end
        end
        masked.join(" ")
      end

      def credential_flag?(flag)
        token = flag.to_s
        return false unless token.start_with?("-")

        name = token.sub(/\A--?/, "").downcase
        return true if CREDENTIAL_FLAGS.include?(name)

        !token.start_with?("--") && CREDENTIAL_SHORT_FLAGS.include?(name)
      end

      # Config boot, decomposed into a BootRun (boot_run.rb): the five named
      # boot phases moved verbatim onto a private run object that owns
      # entries / connected / outcomes / boot_epoch, replacing the former
      # side-channel parameters. N servers' connect handshakes (spawn +
      # initialize + tools/list — the slow I/O) overlap while every
      # observable state change stays sequential in config order (sum → max
      # wall clock). This method only parses the config and opens the run.
      def perform_load_from_config(cfg = nil)
        target_config = cfg || @config
        return unless target_config

        mcp_enabled = Rubik::Storage::Layout.config_get(target_config, "mcp.enabled", true) != false
        servers_cfg = Rubik::Storage::Layout.config_get(target_config, "mcp.servers", {})
        return unless servers_cfg.is_a?(Hash)

        BootRun.new(self, servers_cfg, mcp_enabled).run
      end

      public

      # Boot seam for BootRun (boot_run.rb): the D5 race gate, one monitor
      # hold deciding :skipped vs :applied. Moved verbatim — the hold
      # boundary, the @stopped/@statuses/@boot_marks epoch gate and the
      # guarded writes inside are exactly the former inline block; BootRun
      # only receives the decision.
      def boot_apply_gate(name_str, parsed_defn, boot_epoch, client:, tools:)
        @monitor.synchronize do
          # In the synchronous path nothing can interleave, so the
          # gate is provably inert there.
          if boot_gate_open?(name_str, boot_epoch)
            apply_connected_server(name_str, parsed_defn, client: client, tools: tools)
            # Post-apply revalidation under the boot actor: a no-op
            # when apply already landed :active.
            transition_server!(name_str, :active, epoch: boot_epoch)
            :applied
          else
            :skipped
          end
        end
      end

      # Boot seam for BootRun: the advisory @tools count read for the
      # :mcp_server_loaded event — the same unguarded read the inline phase
      # performed (observability only, never a state decision).
      def tool_count(name_str)
        (@tools[name_str] || []).size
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

      # Boot observability door (mcp-async-boot D7): publish through the
      # session event bus so the dispatcher's dmesg door records boot
      # outcomes under the "mcp" subsystem. post (enqueue) — never emit
      # (drain): the caller may be the boot thread. An unresolved bus
      # (headless manager) is a no-op; a failing post is a warn, never a
      # boot failure.
      def emit_mcp_event(event_name, level, name_str, **data)
        ctx = @context || @runtime_manager&.context
        bus = Rubik::Coeffects.get(ctx, Rubik::Coeffects::EVENTS)
        return unless bus.respond_to?(:post)

        bus.post(event_name, { server: name_str }, subsystem: :mcp, level: level, **data)
      rescue StandardError => e
        Rubik::Log.warn(:mcp, "failed to emit MCP event '#{event_name}' (#{e.class}: #{e.message})")
      end

      private

      # Bounded drain of the boot thread. Mechanics live in
      # Concurrency::Join (monotonic-deadline poll, never raises); the
      # still-alive warn and the :mcp log channel stay here. Reads
      # @boot_thread under the monitor but joins OUTSIDE it (G5).
      def join_boot_safely(timeout = nil)
        result = Rubik::Concurrency::Join.thread(@monitor.synchronize { @boot_thread }, timeout: timeout)
        case result
        when :timeout
          Rubik::Log.warn(:mcp, "MCP boot thread still alive after #{timeout}s join; continuing (stop gate armed)")
        when StandardError
          Rubik::Log.warn(:mcp, "MCP boot thread join failed (#{result.class}: #{result.message})")
        end
        nil
      rescue StandardError => e
        # Join.thread never raises; this covers the monitor acquisition
        # (and Log itself) — hence "drain", not "join".
        Rubik::Log.warn(:mcp, "MCP boot thread drain failed (#{e.class}: #{e.message})")
        nil
      end

      # mcp.call_timeout at the config boundary (D2 mirror): an invalid
      # value warns and falls through to the client default, exactly like a
      # bad mcp.timeout — the knob must never fail the boot silently.
      def resolve_call_timeout_config
        raw = @config&.fetch("mcp.call_timeout", nil)
        return nil if raw.nil?
        return raw if raw.is_a?(Numeric) && raw.positive?

        Rubik::Log.warn(:mcp, "ignoring non-positive MCP call_timeout #{raw.inspect}; using the client default")
        nil
      end

      # Handshake timeout resolution (explicit kwarg > per-server "timeout" >
      # mcp.timeout config > DEFAULT_TIMEOUT). A non-positive value warns and
      # falls through to the next source — a miswritten knob must never fail
      # the boot at the config boundary.
      def resolve_connect_timeout(server_defn, explicit)
        sources = [explicit, server_defn["timeout"] || server_defn[:timeout], @config&.fetch("mcp.timeout", nil)]

        sources.each do |candidate|
          return candidate if candidate.is_a?(Numeric) && candidate.positive?
          next if candidate.nil?

          Rubik::Log.warn(:mcp, "ignoring non-positive MCP timeout #{candidate.inspect}; falling back to the next source")
        end
        Client::DEFAULT_TIMEOUT
      end

      def safely_stop_rolled_back_client(client, name)
        client&.stop
      rescue StandardError => e
        Rubik::Log.warn(:mcp, "failed to stop rolled-back MCP client '#{name}' (#{e.class}: #{e.message})")
      end
    end
  end
end
