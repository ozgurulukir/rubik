# frozen_string_literal: true

require "reline"
require "stringio"
require "English"
require "monitor"
require_relative "command_parser"
require_relative "command_registry"
require_relative "command_runner"
require_relative "command_context"
require_relative "composition"
require_relative "../coeffects"
require_relative "../provider_key"
require_relative "hooks"
require_relative "commands"
require_relative "config_wiring"
require_relative "tee_io"
require_relative "../config_reader"
require_relative "../shell_sync"
require_relative "../ui/interrupt_handler"
require_relative "reline_adapter"
require_relative "confirmations"
require_relative "presentation"
require_relative "turn_recorder"
require_relative "lifecycle"
require_relative "input_loop"
require_relative "input_execution"
require_relative "paste_support"
require_relative "setup_factories"
require_relative "ast_warmup"
require_relative "wasted_tokens"
require_relative "../runtime"

module Rubik
  module REPL
    class Shell
      include Confirmations
      include Presentation
      include TurnRecorder
      include Lifecycle
      include InputLoop
      include InputExecution
      include PasteSupport
      include SetupFactories
      include AstWarmup
      include WastedTokens

      attr_accessor :output, :conversation_history, :conversation_route_stamp,
                    :active_loop, :agent_caller, :terminal_guard

      # Explicit live-state readers for NoticeRouter (issue #1094); these
      # mirror the ordinary Shell accessors so no dynamic instance-variable
      # probing is needed anywhere in the notice-routing path.
      def replaying? = @replaying
      def autonomous_turn? = @autonomous_turn
      # Shell-owned readers (lifecycle state, not composed services).
      attr_reader :command_registry, :hooks, :tool_registry, :input, :reline, :ui_theme,
                  :ui_renderer, :config_cleanups, :indexer_thread, :pending_path_requests
      # Composed-service readers derive from the ServiceCatalog SSOT
      # (Candidate 05): adding a service = Coeffects key + catalog entry,
      # and the reader follows the entry. Guarded by test_service_catalog.
      attr_reader(*ServiceCatalog.reader_names)

      # Plan 63 Faz B/C: subsystem construction lives in Composition.build; the
      # shell keeps only phased coordination below (inject → invariant → wire →
      # register → sync → warm-up). initialize stays a ~15-line orchestrator.
      def initialize(config: nil, event_bus: nil, buffer_manager: nil, snapshot_store: nil, output: $stdout, input: $stdin, reline: Reline, root_dir: nil,
                     parts: nil, terminal_guard: nil)
        parts ||= Composition.build(config: config, root_dir: root_dir, event_bus: event_bus,
                                    buffer_manager: buffer_manager, snapshot_store: snapshot_store)
        inject_parts(parts, injected_buffer: !buffer_manager.nil?)
        @output = output
        @input = input
        @reline = reline
        # Composition root: one adapter per session owns all front-end private
        # API access, and is registered as the console-restore delegate.
        @reline_adapter = RelineAdapter.wrap(@reline)
        Rubik::UI::InterruptHandler.console_adapter = @reline_adapter
        @terminal_guard = terminal_guard || TerminalGuard.new(
          output: @output,
          reline: @reline,
          quiet: Rubik::Config.get(@config, "ui.quiet_notices", false) == true
        )
        @hooks = Hooks.new
        # Issue #1257: registrations live in the UI-agnostic CommandRegistry
        # (SSOT shared with non-TTY embedders via CommandRunner); Shell only
        # ever delegates to it — see #commands below for the live-hash view.
        @command_registry = CommandRegistry.new
        # Issue #806: session-scoped log the !request-dir command appends to
        # (agents) and the !requests command reads (operators). Owned here so
        # the two command handlers share one instance per session without
        # ambient globals.
        @pending_path_requests = Rubik::REPL::Commands::PathRequestLog.new
        @running = false
        @dirty_turns = 0
        # Plan 91 — set by the !paste command, consumed once by
        # read_and_process_line to enter explicit paste mode.
        @paste_requested = false
        # #684: a paste burst's terminating line is consumed by the collector
        # and re-fed through the normal loop on the next iteration.
        @pending_line = nil
        @pending_line_at = nil
        @stopped = false
        @stop_monitor = Monitor.new
        @conversation_history = []
        # The in-flight Orchestrator::Loop during a free-text/goal turn, nil at
        # idle. Set for the duration of a turn only (same-thread, synchronous
        # tool execution); the ensure block in execute_free_text/goal clears it.
        # NOT the runtime manager's orchestrator_loop fiber instance — that is
        # a different, rebuilt-on-reprovide object no running turn is using.
        @active_loop = nil

        begin
          wire_runtime_context(parts)
          load_plugins(parts)
          register_runtime_services
          build_and_provide_tool_registry
          sync_ui
          sync_default_llm_route
          warm_up!
        rescue StandardError, Interrupt
          # #685: phases 2-8 start threads/services one by one. A mid-boot
          # failure must unwind the partial accumulator (AGENTS.md 1A/5)
          # before the original error reaches the caller.
          stop
          raise
        end
      end

      def sync_context_and_ast(files)
        Rubik::ShellSync.sync!(files, root_dir: @buffer_manager&.root_dir || Dir.pwd,
                                      context_index: @context_index, ast_graph: @ast_graph,
                                      lsp_manager: @lsp_manager, cache_store: @cache_store)
      end

      # Öneri 3 (Kademe 4): warm_ast_graph / stop_background_indexer /
      # join_indexer_safely / perform_warm_ast_graph,
      # lib/rubik/repl/ast_warmup.rb mixin'ine taşındı (AST grafiği ısınma ve
      # arka plan indexer yaşam döngüsü).

      def outline_for(file_path)
        full_path = File.expand_path(file_path, @buffer_manager&.root_dir || Dir.pwd)
        @ast_graph.index_file(full_path) if File.exist?(full_path) && !@ast_graph.indexed?(full_path)
        @ast_graph.outline_for(file_path)
      end

      def symbol_definition(symbol_name)
        res = @ast_graph.symbol_definition(symbol_name)
        if res.nil? && @indexer_thread&.alive?
          join_indexer_safely(0.2)
          res = @ast_graph.symbol_definition(symbol_name)
        end
        res
      end

      def search_symbols(query)
        join_indexer_safely(0.2) if @ast_graph.symbols.empty? && @indexer_thread&.alive?
        @ast_graph.search_symbols(query)
      end

      # Delegates to CommandRegistry (issue #1257) — normalization,
      # custom-over-builtin refusal, and audience/interactive validation all
      # live there so CLI and embedder registrations cannot drift.
      def register_command(name, description:, usage: nil, custom: false, audience: nil, interactive: false, &handler)
        @command_registry.register_command(
          name, description: description, usage: usage, custom: custom,
                audience: audience, interactive: interactive, &handler
        )
      end

      def unregister_command(name)
        @command_registry.unregister_command(name)
      end

      # The live entries hash. Historical shape preserved on purpose:
      # synthesis/unsynthesis rollback reads handler identity straight out
      # of it, so it must stay the registry's live hash, never a copy.
      def commands
        @command_registry.entries
      end

      # Shell as a CommandRunner host (issue #1257): the Shell is the
      # interactive host by definition — its input loop owns stdin/TTY
      # concerns, and piped/stream input is still user-typed commands
      # (!quit must work there), so the runner's TTY guard never blocks
      # Shell dispatch; it protects embedder hosts instead. with_output is
      # the Shell's own swap, so ctx.out is the capture TeeIO exactly as
      # the pre-runner dispatch built it.
      def command_runner_host
        shell = self
        plugin_manager = @plugin_manager
        Object.new.tap do |host|
          host.define_singleton_method(:interactive?) { true }
          host.define_singleton_method(:build_context) { |_output = nil| shell.command_context }
          host.define_singleton_method(:with_output) { |io, &block| shell.with_output(io, &block) }
          host.define_singleton_method(:resolve_alias) do |name|
            plugin_manager ? plugin_manager.resolve_alias(name) : name
          end
        end
      end

      # CommandRunner never raises for handler failures; Shell policy keeps
      # its historical surface on the structured result: Interrupt prints
      # the cancelled line (and the after_command hook still runs), any
      # other handler error re-raises the original exception so callers see
      # the same failure the pre-runner dispatch propagated.
      def settle_command_result!(result)
        case result[:status]
        when :interrupted
          Rubik::UI::InterruptHandler.restore_console_after_interrupt
          @output.puts "\n⚠️ [Rubik] Command cancelled by user (^C)."
        when :error
          raise result[:error]
        end
      end

      def run(input_stream = nil)
        @running = true
        @stop_monitor.synchronize { @stopped = false } # a Shell may be reused after an idempotent stop
        completed = false

        if input_stream
          run_stream(input_stream)
        else
          run_interactive
        end
        completed = true
      ensure
        # #685: stream/script mode must tear down just like interactive mode.
        # run_interactive has its own ensure; stop is idempotent, so the
        # second call is a no-op. Issue #785: only suppress a deferred signal
        # when this body really is unwinding an exception.
        stop(unwinding: !completed)
      end

      # Non-zero when the interactive loop gave up on an unrecoverable console
      # fault; EOF/exit stays 0. bin/rubik uses this as its process exit code.
      def exit_status
        console_failed? ? 1 : 0
      end

      def running?
        !@running.nil? && @running
      end

      def stop(unwinding: false)
        # Issue #1364: check, claim, and teardown in one monitor section so
        # concurrent stops never double-run steps or let a second caller return
        # before teardown finishes. Monitor is reentrant for same-thread nested
        # stops (!quit, dispose inverses), which see @stopped and return at
        # once; teardown steps only join threads that never call stop, so
        # holding the monitor cannot deadlock.
        @stop_monitor.synchronize do
          return if @stopped

          @stopped = true

          # Every step runs unconditionally — a deferred signal must never skip
          # the steps after it (issue #756) — and the FIRST signal wins.
          signals = []
          run_step = ->(label, &block) { signals << isolate_stop_step(label, &block) }

          run_step.call("dirty-buffer warning") do
            if @buffer_manager&.dirty? && (@config.nil? || Rubik::Config.get(@config, "buffer.exit_guard", true) != false)
              count = @buffer_manager.dirty_files.size
              @output.puts "⚠️ Warning: You have #{count} unapplied dirty buffer change(s)! Run '!apply' to persist or '!diff' to review."
            end
          end
          run_step.call("spinner kill") { @ui_renderer&.spinner&.kill }
          run_step.call("input history clear") { clear_input_history }
          run_step.call("background indexer teardown") { stop_background_indexer }
          cleanups = @config_cleanups || []
          @config_cleanups = []
          cleanups.reverse_each { |cleanup| run_step.call("config cleanup") { cleanup.call } }
          # Composition root: last Shell adapter wins at init; clear our
          # registration on dispose only if it still points at this session's
          # adapter (identity check), avoiding stale global state across Shells.
          run_step.call("console adapter release") do
            Rubik::UI::InterruptHandler.console_adapter = nil if Rubik::UI::InterruptHandler.console_adapter.equal?(@reline_adapter)
          end
          # Ordering is load-bearing: disposing the runtime manager drains the
          # ctx.on_dispose inverses (including LSP and MCP stop_all, and the
          # subagent-notice unsubscribe) BEFORE shutdown_all kills subagents,
          # so kill-time completion events find no listener and never spam the
          # terminal on exit. Subsequent stop_all calls are idempotent no-ops.
          # Issue #1262: detach the guard's shell back-reference so a guard
          # reused after this shell stops cannot prompt through a dead shell.
          run_step.call("guard shell detach") do
            @guard.shell = nil if @guard.is_a?(Rubik::Security::Guard) && @guard.shell.equal?(self)
          end
          run_step.call("runtime disposal") { @runtime_manager&.dispose! }
          run_step.call("subagent shutdown") { @subagent_supervisor&.shutdown_all }
          run_step.call("LSP shutdown") { @lsp_manager&.stop_all }
          run_step.call("MCP shutdown") { @mcp_manager&.stop_all }
          # Issue #1256: final session step — a boot that only typed !quit/!exit
          # leaves no session file behind. Runs after every other teardown step
          # (turn execution has ceased) and only ever touches the recorder's
          # own current file; the recorder itself decides triviality and never
          # raises, and run_step isolates any foreign recorder double.
          run_step.call("session discard") { @recorder&.discard_if_empty! }
          deferred_signal = signals.compact.first
          Rubik.current_shell = nil if Rubik.current_shell == self
          Rubik.runtime_manager = nil if Rubik.runtime_manager == @runtime_manager
          @running = false
          # Issue #756: a Ctrl+C landing mid-teardown (the SIGINT trap is still
          # live on the exit path) is deferred above, so every remaining step
          # and the ambient-handle reset still run. The FIRST signal re-raises
          # here — unless the caller is already unwinding. Issue #785: `$!` is
          # non-nil for the whole dynamic extent of a rescue, not only for an
          # exception that will propagate, so the enclosing ensure passes an
          # explicit `unwinding:` instead (isolate_stop_step contract below).
          raise deferred_signal if deferred_signal && !unwinding
        end
      end
      alias close stop
      alias dispose stop

      # #685/#684: teardown steps are independent. One raising cleanup must
      # neither skip the remaining steps nor replace an in-flight exception
      # when stop runs from an ensure block. StandardError failures are
      # logged and dropped; Interrupt/SystemExit follow the complete-drain
      # policy (issue #756, mirrors Context#drain_inverses): the signal is
      # returned so stop can defer it until every step ran.
      def isolate_stop_step(label)
        yield
        nil
      rescue StandardError => e
        Rubik::Log.warn(:repl, "[rubik] stop: #{label} failed: #{e.class}: #{e.message}")
        nil
      rescue Interrupt, SystemExit => e
        Rubik::Log.warn(:repl, "[rubik] stop: #{label} raised #{e.class} (deferred until teardown completes): #{e.message}")
        e
      end

      # Parses and dispatches a single line of REPL input to the appropriate handler.
      #
      # @param input_text [String] the raw input line from the user
      # @return [void]
      def execute_input(input_text)
        parsed = CommandParser.parse(input_text)
        # Redact at the record seam, BEFORE the transcript write: provider
        # CLI forms (`--key=…`, `set <name> key <value>`) are accepted here and
        # must never land in the JSONL even if a recorder wrapper changes
        # (issue #542). The recorder masks again as defence in depth.
        clean_input = Rubik::Redactor.redact(input_text)
        @recorder.record(parsed.type, clean_input) if !@replaying && parsed.type != :empty && parsed.type != :prompt

        case parsed.type
        when :empty
          # noop
        when :command
          execute_command(parsed)
        when :prompt
          # Hata-sonrası turn resume: duraklatılmış bir turn varsa ve satır
          # birebir resume niyeti taşıyorsa taze Loop kurulmaz — aynı Loop
          # örneği, aynı @history ve adım bütçesiyle sürer (stash yoksa
          # "devam et" sıradan bir serbest-metin görevi olarak koşar).
          if resume_intent?(parsed.raw)
            execute_resumed_turn!
          else
            # The redacted form is the one that reaches the recorder, the
            # conversation window and every downstream LLM request — a
            # pasted credential must not become durable prompt memory (#542).
            execute_free_text(clean_input)
          end
        end

        check_dirty_buffer_reminder unless @replaying
      end

      def check_dirty_buffer_reminder
        return unless @buffer_manager

        if @buffer_manager.dirty?
          @dirty_turns += 1
          interval = Rubik::Config.get(@config, "buffer.reminder_interval", 3).to_i
          if interval.positive? && @dirty_turns >= interval
            count = @buffer_manager.dirty_files.size
            @output.puts "💡 [Rubik::Buffer] #{count} unapplied file modification(s) in buffer. Run '!diff' to review or '!apply' to persist to disk."
            @dirty_turns = 0
          end
        else
          @dirty_turns = 0
        end
      end

      def allowed_external_dirs
        @buffer_manager&.allowed_external_dirs || []
      end

      # Öneri 3 (Kademe 2): with_output / capture_output / execute_command /
      # execute_free_text, lib/rubik/repl/input_execution.rb mixin'ine taşındı
      # (I/O geçişi, bang-komut dispatch'i, serbest metin turn yaşam döngüsü).
      # Öneri 3 (Kademe 3): build_tool_registry / orchestrator_loop /
      # build_orchestrator_loop, lib/rubik/repl/setup_factories.rb mixin'ine
      # taşındı (araç kaydı kurulumu ve orchestrator loop fabrikaları).

      def register_default_commands
        Rubik::REPL::Commands.register_all(self)
      end
    end
  end
end
