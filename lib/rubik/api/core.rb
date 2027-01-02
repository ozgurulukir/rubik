# frozen_string_literal: true

require_relative "../api"
require_relative "../coeffects"
require_relative "../log"
require "monitor"
require_relative "../config"
require_relative "../buffer"
require_relative "../context"
require_relative "../ast"
require_relative "../adapter"
require_relative "../security"
require_relative "../sandbox"
require_relative "../shell_sync"
require_relative "../event_bus"
require_relative "../kernel/dmesg"
require_relative "../kernel/dispatcher"
require_relative "../runtime/manager"
require_relative "../tools/registry"
require_relative "../orchestrator/loop"
require_relative "../orchestrator/task_cancellation"
require_relative "../llm/provider"
require_relative "event_stream"
require_relative "approval_gate"
require_relative "evented_provider"
require_relative "command_host"

module Rubik
  module API
    # Headless core driven exclusively through the versioned command/event
    # contract (issue #1375). Owns its turn threads, Runtime::Context,
    # coeffects, event ring, subscriptions and approval suspensions; never
    # requires or touches repl/, ui/ or the line editor.
    class HeadlessCore
      # Minimal embedder shell facade (no TTY, no line editor) consumed by Loop's
      # post-apply sync, ToolRegistry guard wiring and ApprovalBroker.
      HeadlessShell = Struct.new(:context, :config, :buffer_manager, :context_index, :ast_graph,
                                 :snapshot_store, :lsp_manager, :runtime_manager, keyword_init: true) do
        def sync_context_and_ast(files)
          Rubik::ShellSync.sync!(files, root_dir: buffer_manager&.root_dir, context_index: context_index,
                                        ast_graph: ast_graph, lsp_manager: lsp_manager)
        end
      end

      attr_reader :session_id, :ctx, :config, :buffer_manager, :tool_registry,
                  :event_bus, :dmesg, :events, :approvals, :commands

      def initialize(provider:, root_dir: Dir.pwd, config: nil, tool_registry: nil,
                     session_id: nil, approval_policy: :risky, max_steps: 40, dmesg: nil,
                     event_stream: nil)
        @session_id = (session_id || "api-#{Process.pid}-#{Time.now.to_i}-#{rand(10_000..99_999)}").to_s
        # A scoped child config shadows maestro_gate without mutating a
        # caller-supplied Config (the headless core is the orchestrator by
        # definition; tool executions are governed by the approval gate).
        @config = (config || Rubik::Config.new(root_dir: root_dir)).extend("subagents.maestro_gate" => false)
        @dmesg = dmesg || Rubik::Kernel::Dmesg.new
        @manager = Rubik::Runtime::Manager.new
        @ctx = @manager.context
        @events = event_stream || Rubik::API::EventStream.new(session_id: @session_id, dmesg: @dmesg)
        @approvals = Rubik::API::ApprovalGate.new(event_stream: @events)
        @event_bus = Rubik::EventBus.new(dispatcher: Rubik::Kernel::Dispatcher.new(dmesg: @dmesg))
        @evented_provider = Rubik::API::EventedProvider.new(
          provider, emitter: ->(type, **payload) { @events.emit(type, **payload) }
        )
        @max_steps = (max_steps || 40).to_i

        @buffer_manager = Rubik::Buffer::Manager.new(root_dir: root_dir, event_bus: @event_bus, config: @config)
        @context_index = Rubik::Context::Index.new(root_dir: root_dir)
        @ast_graph = Rubik::AST::Graph.new
        @shell = HeadlessShell.new(context: @ctx, config: @config, buffer_manager: @buffer_manager,
                                   context_index: @context_index, ast_graph: @ast_graph,
                                   runtime_manager: @manager)
        @guard = Rubik::Security::Guard.for_config(@config, root_dir: root_dir, shell: @shell)
        @sandbox_runner = Rubik::Sandbox::Runner.new(root_dir: root_dir, config: @config, guard: @guard, context: @ctx)
        @tool_registry = tool_registry || Rubik::Tools::Registry.build_default(
          buffer_manager: @buffer_manager, context_index: @context_index, ast_graph: @ast_graph,
          adapter_registry: Rubik::Adapter::Registry.new, guard: @guard,
          sandbox_runner: @sandbox_runner, runtime_manager: @manager, config: @config,
          shell: @shell, root_dir: root_dir
        )

        wire_coeffects(approval_policy)
        wire_bus_events
        @commands = Rubik::API::CommandHost.new(core: self, dmesg: @dmesg, config: @config)
        @turns = {}
        @turn_mutex = Monitor.new
        @next_turn_id = 0
        @disposed = false
      end

      # ── Front-end commands ──────────────────────────────────────────────

      def submit_prompt(text, turn_opts = {})
        ensure_active!
        raise Rubik::API::ContractError, "Prompt must be a non-empty String" unless text.is_a?(String) && !text.strip.empty?
        raise Rubik::API::ContractError, "turn_opts must be a Hash" unless turn_opts.is_a?(Hash)

        turn_id = nil
        @turn_mutex.synchronize do
          @next_turn_id += 1
          turn_id = "turn-#{@next_turn_id}"
          token = Rubik::Orchestrator::TaskCancellation.new(id: turn_id)
          start_gate = Thread::Queue.new
          thread = Thread.new do
            begin
              start_gate.pop
            rescue Interrupt
              # A cancel arrived while turn_started was being emitted; fall
              # through to run_turn so it emits turn_finished(cancelled).
              nil
            end
            run_turn(turn_id, text, turn_opts, token)
          end
          thread.name = "rubik-api-#{turn_id}"
          @turns[turn_id] = { token: token, thread: thread, start_gate: start_gate }
        end
        # Emit turn_started AFTER releasing @turn_mutex so a slow callback
        # subscriber cannot stall cancel/other turn commands. The turn entry
        # (token + thread) is already registered, so cancel finds it even in
        # this window; start_gate keeps the thread from emitting before
        # turn_started. Register-then-emit thus gives the same atomicity
        # without holding the lock across delivery.
        begin
          @events.emit("turn_started", turn_id: turn_id, text: text, opts: Rubik::API.json_safe(turn_opts))
        rescue StandardError
          @turn_mutex.synchronize { @turns[turn_id]&.dig(:token)&.cancel!("turn_started emit failed") }
          raise
        ensure
          @turn_mutex.synchronize { @turns[turn_id]&.dig(:start_gate)&.push(true) }
        end
        turn_id
      end

      def cancel(turn_id)
        entry = @turn_mutex.synchronize { @turns[turn_id.to_s] }
        return false unless entry

        entry[:token].cancel!("cancelled via contract")
        thread = entry[:thread]
        begin
          thread.raise(Interrupt) if thread&.alive?
        rescue ThreadError
          nil
        end
        true
      end

      def resolve_approval(approval_id, decision, args: nil)
        ensure_active!
        @approvals.resolve(approval_id, decision, args: args)
      end

      def run_command(bang_line)
        ensure_active!
        @commands.run(bang_line)
      end

      def subscribe(filter = nil, replay: false, &callback)
        ensure_active!
        @events.subscribe(filter, replay: replay, &callback)
      end

      def unsubscribe(handle)
        @events.unsubscribe(handle)
      end

      def queue_for(handle)
        @events.queue_for(handle)
      end

      def snapshot(session_id = @session_id)
        active = @turn_mutex.synchronize { @turns.keys.first }
        {
          "session_id" => @session_id,
          "requested_session_id" => session_id.to_s,
          "seq" => @events.seq,
          "active_turn_id" => active,
          "pending_approvals" => @approvals.snapshot,
          "recent_events" => @events.recent_events
        }
      end

      # Emit an explicit notice (issue #1372: wake is modeled as notice(wake: true)).
      def notify(kind: "info", text: "", wake: false, turn_id: nil)
        ensure_active!
        @events.emit("notice", turn_id: turn_id || Thread.current[:rubik_api_turn_id],
                               kind: kind.to_s, text: text.to_s, wake: wake == true)
      end

      # ctx.on_dispose-driven teardown: cancel turns, best-effort join with a
      # 2s grace period per thread (warning on timeout), then LIFO unwind
      # subscriptions, approvals, event bus and all registered coeffect inverses.
      def dispose
        return false if @disposed

        @disposed = true
        @turn_mutex.synchronize do
          @turns.each_value do |entry|
            entry[:token].cancel!("core disposed")
            begin
              entry[:thread].raise(Interrupt) if entry[:thread]&.alive?
            rescue ThreadError
              nil
            end
          end
        end
        @turn_mutex.synchronize { @turns.values.map { |e| e[:thread] } }.each do |thread|
          next if thread.nil? || thread.join(2.0)

          Rubik::Log.warn(:api, "turn thread #{thread.name} did not stop within the 2.0s grace period; continuing best-effort disposal")
        end
        @manager.dispose!
        true
      end

      def disposed? = @disposed

      private

      def ensure_active!
        raise Rubik::API::ContractError, "Cannot use a disposed headless core" if @disposed
      end

      def wire_coeffects(policy)
        @ctx.provide(Rubik::Coeffects::CONFIG, @config)
        @ctx.provide(Rubik::Coeffects::BUFFER_MANAGER, @buffer_manager)
        @ctx.provide(Rubik::Coeffects::CONTEXT_INDEX, @context_index)
        @ctx.provide(Rubik::Coeffects::AST_GRAPH, @ast_graph)
        @ctx.provide(Rubik::Coeffects::GUARD, @guard)
        @ctx.provide(Rubik::Coeffects::SANDBOX_RUNNER, @sandbox_runner)
        @ctx.provide(Rubik::Coeffects::TOOL_REGISTRY, @tool_registry)
        @ctx.provide(Rubik::Coeffects::SHELL, @shell)
        @ctx.provide(Rubik::Coeffects::DMESG, @dmesg)
        @ctx.provide(Rubik::Coeffects::EVENTS, @event_bus)
        @ctx.provide(Rubik::Coeffects::API_EVENTS, ->(type, **payload) { @events.emit(type, **payload) })
        @ctx.provide(Rubik::Coeffects::API_APPROVAL, @approvals.tool_handler(policy: policy))
        @ctx.provide(Rubik::Coeffects::UI_APPROVAL, @approvals.ui_approval_handler)
        # LIFO order: subscriptions detach -> pending turns denied -> event bus stops.
        @ctx.on_dispose { @event_bus.stop }
        @ctx.on_dispose { @approvals.dispose }
        @ctx.on_dispose { @events.dispose }
      end

      def wire_bus_events
        @event_bus.subscribe(:buffer_changed, context: @ctx) do |payload|
          @events.emit("buffer_changed", turn_id: Thread.current[:rubik_api_turn_id], path: payload[:path])
        end
        @event_bus.subscribe(:buffer_applied, context: @ctx) do |payload|
          @events.emit("buffer_changed", turn_id: Thread.current[:rubik_api_turn_id], paths: payload[:paths])
        end
        notice_events = Rubik::Events.constants.filter_map do |const|
          name = Rubik::Events.const_get(const)
          name.to_s if name.to_s.start_with?("subagent_", "goal_")
        end
        (notice_events + ["notice"]).uniq.each do |name|
          @event_bus.subscribe(name.to_sym, context: @ctx) do |payload|
            text = payload[:text] || payload[:message] || payload[:reason] || name.to_s.tr("_", " ")
            @events.emit("notice", turn_id: Thread.current[:rubik_api_turn_id],
                                   kind: name.to_s, text: text.to_s, wake: payload[:wake] == true)
          end
        end
      end

      def run_turn(turn_id, text, turn_opts, token)
        Thread.current[:rubik_api_turn_id] = turn_id
        Thread.current[:rubik_api_approved_key] = nil
        turn_ctx = @ctx.extend
        begin
          raise Rubik::Orchestrator::CancelledError, token.reason || "turn cancelled" if token.cancelled?

          turn_ctx.provide(Rubik::Coeffects::TASK_CANCELLATION, token)
          loop = Rubik::Orchestrator::Loop.new(
            provider: @evented_provider,
            tool_registry: @tool_registry,
            shell: @shell,
            max_steps: (turn_opts["max_steps"] || turn_opts[:max_steps] || @max_steps).to_i,
            on_step: ->(info) { handle_step(turn_id, info) }
          )
          model = turn_opts["model"] || turn_opts[:model]
          result = loop.run(text, model: model, cancellation_token: token,
                                  cancel_check: -> { token.cancelled? }, context: turn_ctx)
          finish_turn(turn_id, token, result)
        rescue Interrupt, Rubik::Orchestrator::CancelledError
          token.cancel!("turn cancelled")
          @events.emit("turn_finished", turn_id: turn_id, kind: "cancelled", reason: "cancelled")
        rescue StandardError => e
          @events.emit("error", turn_id: turn_id, class: e.class.name, message: e.message, recoverable: true)
          @events.emit("turn_finished", turn_id: turn_id, kind: "error", error: e.message)
        ensure
          turn_ctx.dispose
          @turn_mutex.synchronize { @turns.delete(turn_id) }
        end
      end

      def finish_turn(turn_id, token, result)
        if token.cancelled?
          @events.emit("turn_finished", turn_id: turn_id, kind: "cancelled", reason: "cancelled")
        elsif result[:ok]
          @events.emit("turn_finished", turn_id: turn_id, kind: "completed",
                                        output: result[:output].to_s, steps: result[:steps])
        else
          @events.emit("error", turn_id: turn_id, class: "TurnError",
                                message: result[:error].to_s, recoverable: false)
          @events.emit("turn_finished", turn_id: turn_id, kind: "error",
                                        error: result[:error].to_s, steps: result[:steps])
        end
      end

      def handle_step(turn_id, info)
        case info[:type]
        when :tool_call
          @events.emit("tool_call", turn_id: turn_id, tool: info[:tool], args: info[:args], call_id: info[:call_id])
        when :tool_result
          status = info[:status].to_s
          @events.emit("tool_result", turn_id: turn_id, tool: info[:tool], status: status,
                                      output: info[:output].to_s, call_id: info[:call_id],
                                      duration_ms: info[:duration_ms].to_f,
                                      error: status == "error" ? info[:output].to_s : nil)
        when :llm_retry, :malformed_tool_args
          @events.emit("notice", turn_id: turn_id, kind: info[:type].to_s,
                                 text: (info[:reason] || info[:fragment] || info[:type]).to_s, wake: false)
        end
      end
    end
  end
end
