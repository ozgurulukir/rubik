# frozen_string_literal: true

require_relative "../boot_run"
require_relative "../client"
require_relative "../../config_reader"

module Rubik
  module MCP
    class Manager
      # Async/sync config boot orchestration for Rubik::MCP::Manager (included
      # there). Storage and Monitor ownership stay on Manager: @config,
      # @stopped, @boot_thread, @boot_slot, @monitor, @tools, @context,
      # @runtime_manager.
      module BootControl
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

          mcp_enabled = Rubik::Config.get(target_config, "mcp.enabled", true) != false
          servers_cfg = Rubik::Config.get(target_config, "mcp.servers", {})
          return unless servers_cfg.is_a?(Hash)

          BootRun.new(self, servers_cfg, mcp_enabled).run
        end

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
      end
    end
  end
end
