# frozen_string_literal: true

require_relative "../base"
require_relative "../output"
require_relative "../../composition_wiring"
require_relative "../../runtime/context"
require_relative "../../runtime/discovery"
require_relative "../../runtime/diagnostic_engine"
require_relative "../../runtime/server_command"
require_relative "../../lsp/repair_probe"
require_relative "../../buffer/apply_contract"
require_relative "../../config_reader"

module Rubik
  module Tools
    class ApplyBufferTool < BaseTool
      # maestro_blocked: false is declared policy (TOOLS.md): apply_buffer is the manual flush of a coder branch's merge.
      DECLARATION = Declaration.new(
        name: "apply_buffer", aliases: ["save_buffer", "commit_changes", "save"],
        description: "Persist all pending in-memory file buffer modifications to disk immediately (skips files with external conflicts unless force: true)",
        risk: :write, archetypes: [:coder], write_grant: true, maestro_blocked: false, buffer_bound: true,
        params_schema: {
          type: "object",
          properties: {
            reason: { type: "string", description: "Optional explanation of why buffer is being applied (e.g. 'prior to running tests')" },
            force: { type: "boolean", description: "If true, overwrites disk files even if modified externally by formatters (resolves [CONFLICT])" }
          }
        }
      )
      def initialize(buffer_manager = nil, shell = nil)
        super(DECLARATION)
        @buffer_manager = buffer_manager
        @shell = shell
      end

      def execute(args = {})
        return ToolOutput.error("Buffer manager is not connected.") unless @buffer_manager

        shell_config = @shell.respond_to?(:config) ? @shell.config : nil
        manager_config = @buffer_manager.respond_to?(:config) ? @buffer_manager.config : nil
        unless Rubik::Buffer::ApplyContract.model_can_apply?(shell_config: shell_config, manager_config: manager_config)
          return ToolOutput.error("Model buffer application is disabled by configuration " \
                                  "(buffer.model_can_apply: false). The human operator will review and apply changes.")
        end

        force = [args["force"], args[:force], args["overwrite"], args[:overwrite]].intersect?([true, "true"])
        policy = force ? "overwrite" : nil

        if @buffer_manager.dirty?
          applied = nil
          begin
            applied = @buffer_manager.apply!(policy: policy)
          rescue Rubik::Buffer::ApplyFailedError => e
            # Partial apply: e.applied files ARE on disk — sync the model's view and report the remainder honestly (#146).
            lines = Rubik::Buffer::ApplyContract.failure_lines(e, sync: ->(paths) { @shell&.sync_context_and_ast(paths) })
            return ToolOutput.error(lines.join("\n"))
          end
          conflicts = @buffer_manager.last_conflicts || []
          @shell&.sync_context_and_ast(applied) unless applied.empty?

          messages = []
          messages << "Successfully applied #{applied.size} modified file(s) to disk: #{applied.join(', ')}" unless applied.empty?
          conflicts.each do |c|
            messages << "[CONFLICT] #{c}: disk content changed since last read — skipped to prevent data loss.\n" \
                        "To force overwrite with your buffer changes, call: apply_buffer(force: true)\n" \
                        "Call read_file(path: \"#{c}\", reload: true) to inspect external changes or resolve."
          end
          skipped = @buffer_manager.respond_to?(:last_skipped) ? (@buffer_manager.last_skipped || []) : []
          skipped.each do |s|
            path = s.is_a?(Hash) ? s[:path] : s.to_s
            reason = s.is_a?(Hash) ? s[:reason] : "invalid path"
            messages << "[SKIPPED] #{path}: discarded as invalid path (#{reason}) and NOT written to disk."
          end

          if applied.empty?
            if conflicts.empty? && skipped.empty?
              # Inside the dirty? branch with zero applies and zero conflicts,
              # every buffered entry was discarded as an invalid path
              # (apply!'s garbage-skip) — the edits are NOT on disk, and citing
              # an earlier apply here would be a lie.
              "No unapplied buffer changes to write: the buffered entries were discarded as invalid paths and are NOT on disk. " \
                "Re-check the target paths and buffer them again."
            else
              ToolOutput.error(messages.join("\n"))
            end
          else
            conflicts.any? || skipped.any? ? ToolOutput.error(messages.join("\n")) : messages.join("\n")
          end
        else
          Rubik::Buffer::ApplyContract.clean_buffer_message(@buffer_manager.last_applied, auto_apply_mode)
        end
      end

      private

      def auto_apply_mode
        return nil unless @shell.respond_to?(:config)

        Rubik::Config.get(@shell.config, "buffer.auto_apply", "manual")
      end
    end

    class RepairRuntimeTool < BaseTool
      DECLARATION = Declaration.new(
        name: "repair_runtime_service", aliases: ["fix_service", "repair_lsp", "repair_runner", "repair_runtime"],
        description: "Diagnose, adapt, or synthesize a replacement command/adapter for a failing runtime component " \
                     "(LSP, test runner, linter, or shell command) with pre-flight verification in an isolated sub-context",
        risk: :execute, maestro_blocked: false, # runtime self-healing plane (TOOLS.md maestro policy)
        params_schema: {
          type: "object",
          properties: {
            target: { type: "string", enum: ["lsp", "test_runner", "linter", "command"], description: "Runtime component type to repair or adapt" },
            language_or_type: { type: "string", description: "Language or service identifier (e.g., 'ruby', 'python', 'rust', 'go', 'zig', 'c', 'bash')" },
            proposed_command: {
              oneOf: [{ type: "string" },
                      { type: "object", properties: { executable: { type: "string" }, args: { type: "array", items: { type: "string" } } },
                        required: ["executable", "args"], additionalProperties: false },
                      { type: "array", items: { type: "string" }, minItems: 1 }],
              description: "Replacement command: a legacy string or, for LSP, {executable, args} / argv array. Omit to probe automatically."
            },
            probe_args: { type: "array", items: { type: "string" },
                          description: "Explicit non-mutating probe arguments appended to proposed command; required for unknown executables" },
            auto_probe: { type: "boolean", description: "Whether to automatically probe system binaries and candidate commands (default: true)" }
          },
          required: ["target", "language_or_type"]
        }
      )
      def initialize(runtime_manager: nil, lsp_manager: nil, adapter_registry: nil, overlay_storage: nil, config: nil, root_dir: Dir.pwd,
                     guard: nil, adapter_factory: nil)
        super(DECLARATION)
        @runtime_manager = runtime_manager
        @lsp_manager = lsp_manager
        @adapter_registry = adapter_registry
        @overlay_storage = overlay_storage
        @config = config
        @root_dir = File.expand_path(root_dir)
        @guard = guard
        @adapter_factory = adapter_factory
      end

      def execute(args = {})
        target = (args["target"] || args[:target]).to_s.downcase.strip
        lang = (args["language_or_type"] || args[:language_or_type]).to_s.downcase.strip
        raw_command = args["proposed_command"] || args[:proposed_command]
        if raw_command.is_a?(Hash) || raw_command.is_a?(Array)
          return ToolOutput.error("Structured command argv is supported only for LSP repairs.") unless target == "lsp"

          proposed_cmd = raw_command
        else
          proposed_cmd = raw_command.to_s.strip
        end
        auto_probe = args.fetch("auto_probe", args.fetch(:auto_probe, true))

        return ToolOutput.error("Target and language_or_type must be provided.") if target.empty? || lang.empty?

        # A command target names a binary (python3.12); runner/linter keys may not contain dots.
        lang_pattern = target == "command" ? /\A[a-z0-9_+.-]+\z/ : /\A[a-z0-9_+-]+\z/
        return ToolOutput.error("Invalid language_or_type '#{lang}'") unless lang.match?(lang_pattern)

        # Phase 1: discovery (automatic probing when no command was provided)
        if !command_provided?(proposed_cmd) && auto_probe
          candidate = discover_target(target, lang)

          if candidate
            proposed_cmd = candidate
          else
            candidates = discovery_candidates(target, lang)
            cand_str = candidates.empty? ? "none" : candidates.join(", ")
            return ToolOutput.error("Auto-probe failed to discover any installed candidate for #{target} (#{lang}). " \
                                    "Candidates checked: [#{cand_str}]. Please provide a specific `proposed_command`.")
          end
        end

        return ToolOutput.error("No command provided or discovered for #{target} (#{lang}).") unless command_provided?(proposed_cmd)

        # Phase 2: pre-flight verification in an isolated sub-context (ctx.extend())
        root_ctx = @runtime_manager&.context || Rubik::Runtime::Context.new
        verified, error_diagnostic = verify_in_sandbox(target, lang, proposed_cmd, root_ctx,
                                                       probe_args: args["probe_args"] || args[:probe_args])
        return ToolOutput.error("Verification failed for #{target} (#{lang}):\n#{error_diagnostic&.format_for_llm}") unless verified

        # Phase 3: promotion into a disposable transaction sub-context
        result = promote(target, lang, proposed_cmd, root_ctx)
        return result if result.is_a?(ToolOutput)

        # Keep one lifetime inverse per repaired key, preserving the original
        # baseline across repeated repairs without retaining every transaction.
        promotion_ctx = result.promotion_ctx
        scope_key = [root_ctx, result.service_key]
        if @repair_scopes.key?(scope_key)
          result.state.released = true
          promotion_ctx.dispose
        else
          @repair_scopes[scope_key] = promotion_ctx
        end

        if @config.nil? && ["lsp", "test_runner", "linter"].include?(target)
          return "⚠️ Promoted '#{display_command(proposed_cmd)}' for #{target} (#{lang}) — no config is attached, " \
                 "so the command is active for this session only and was not saved."
        end

        "✨ Successfully verified and promoted runtime service for #{target} (#{lang}): '#{display_command(proposed_cmd)}'. " \
          "Service is now active in the live context."
      end

      private

      # Phase 1: automatic probing of an installed candidate for the target.
      def discover_target(target, lang)
        case target
        when "lsp" then Rubik::Runtime::Discovery.probe_lsp(lang, root_dir: @root_dir)
        when "test_runner" then Rubik::Runtime::Discovery.discover_test_runners(root_dir: @root_dir, lang: lang).first
        when "linter" then Rubik::Runtime::Discovery.discover_formatters(root_dir: @root_dir, lang: lang).first
        when "command" then Rubik::Runtime::Discovery.binary_available?(lang) ? lang : nil
        end
      end

      # Candidates surfaced in the error message when discovery finds nothing.
      def discovery_candidates(target, lang)
        case target
        when "lsp" then Rubik::Runtime::Discovery.lsp_candidates(lang)
        when "test_runner" then Rubik::Runtime::Discovery.test_runner_candidates(lang, root_dir: @root_dir)
        when "linter" then Rubik::Runtime::Discovery::FORMATTER_CANDIDATES[lang] || []
        else []
        end
      end

      # Phase 2: pre-flight verification in an isolated sub-context. The probe
      # sub-context is always disposed, even when verification raises.
      def verify_in_sandbox(target, lang, proposed_cmd, root_ctx, probe_args: nil)
        sub_ctx = root_ctx.extend
        verified = false
        error_diagnostic = nil
        begin
          verified, error_diagnostic = verify_binary(target, lang, proposed_cmd, sub_ctx, probe_args: probe_args)
        rescue StandardError => e
          error_diagnostic = Rubik::Runtime::DiagnosticEngine.diagnose(
            cmd: proposed_cmd,
            exit_code: 1,
            stderr: "Exception during pre-flight sandbox check: #{e.message}"
          )
        ensure
          sub_ctx.dispose
        end
        [verified, error_diagnostic]
      end

      # Phase 3: apply the promoted command inside a disposable transaction
      # sub-context. Returns a Promotion on success or a ToolOutput error with
      # the rollback report; the `phase` marker distinguishes Promotion from
      # Persistence failures. Rollbacks are named objects (see RollbackState)
      # registered in LIFO order into the promotion sub-context.
      def promote(target, lang, proposed_cmd, root_ctx)
        # Live changes belong to a disposable transaction. Successful project
        # persistence is an operator decision and outlives lifecycle cleanup.
        promotion_ctx = root_ctx.extend
        state = RollbackState.new
        @repair_scopes ||= {}
        cfg_key = { "lsp" => "lsp.servers", "test_runner" => "test.runners",
                    "linter" => "linter.commands" }[target]
        cfg_key = "#{cfg_key}.#{lang}" if cfg_key
        prev_cmd = @config&.fetch(cfg_key) if cfg_key
        service_key = "#{{ 'test_runner' => 'runner' }.fetch(target, target)}:#{lang}"
        previous_services = root_ctx.services
        phase = "Promotion"
        begin
          promotion_ctx.on_dispose(ServiceRollback.new(
                                     root_ctx: root_ctx, promotion_ctx: promotion_ctx, service_key: service_key,
                                     previous_services: previous_services, target: target, lang: lang,
                                     lsp_manager: @lsp_manager, repair_scopes: @repair_scopes, state: state
                                   ))
          if cfg_key && @config
            promotion_ctx.on_dispose(ConfigRollback.new(config: @config, cfg_key: cfg_key, prev_cmd: prev_cmd, state: state))
            @config.set(cfg_key, proposed_cmd)
          end

          case target
          when "lsp"
            raise RepairRuntimeError, "LSP manager and config are required for live activation" unless @lsp_manager && @config

            had_client = !@lsp_manager.clients[lang].nil?
            # The manager owns its client table. Restore the old configured
            # client on rollback; probe clients never enter that table.
            promotion_ctx.on_dispose(LspClientRollback.new(
                                       lsp_manager: @lsp_manager, lang: lang, config: @config, cfg_key: cfg_key,
                                       prev_cmd: prev_cmd, root_ctx: root_ctx, had_client: had_client, state: state
                                     ))
            @lsp_manager.stop_client(lang)
            start_res = @lsp_manager.start_client(lang)
            raise RepairRuntimeError, "Failed to start LSP server: #{start_res}" unless start_res.is_a?(Hash) && start_res[:ok]

            service = @lsp_manager.clients[lang]
            raise RepairRuntimeError, "LSP manager reported success without an active client" unless service
          when "test_runner", "linter"
            if @adapter_registry
              adapter = @adapter_registry.get(lang)
              if adapter
                field = target == "test_runner" ? :custom_test_cmd : :custom_format_cmd
                old_config = adapter.config
                old_value = adapter.custom_command(field)
                # The public API validates exactly once before mutating. The
                # rollback is registered first so any later failure in this
                # phase restores the previous command and config.
                promotion_ctx.on_dispose(AdapterFieldRollback.new(adapter: adapter, field: field,
                                                                  old_value: old_value, old_config: old_config, state: state))
                adapter.apply_custom_command!(field, proposed_cmd, config: @config)
              else
                options = target == "test_runner" ? { test_cmd: proposed_cmd } : { format_cmd: proposed_cmd }
                factory = @adapter_factory || Rubik::CompositionWiring
                adapter = factory.build_generic_adapter(lang, guard: @guard, **options)
                adapter.config = @config
                promotion_ctx.on_dispose(AdapterUnregisterRollback.new(
                                           adapter_registry: @adapter_registry, lang: lang, adapter: adapter, state: state
                                         ))
                @adapter_registry.register(lang, adapter)
              end
            end
            service = proposed_cmd
          when "command"
            service = proposed_cmd
          end

          root_ctx.provide(service_key, service)
          phase = "Persistence"
          persist_res = @config.set(cfg_key, proposed_cmd, persist: :project) if cfg_key && @config
          raise persist_res[:error].to_s if persist_res.is_a?(Hash) && !persist_res[:ok]
        rescue StandardError => e
          promotion_ctx.dispose
          rollback_errors = promotion_ctx.last_dispose_errors
          detail = rollback_errors.empty? ? "previous session state restored" : "rollback incomplete: #{rollback_errors}"
          return ToolOutput.error("#{phase} failed for #{target} (#{lang}): #{e.message}; #{detail}")
        end
        Promotion.new(promotion_ctx: promotion_ctx, service_key: service_key, state: state)
      end

      def verify_binary(target, lang, proposed_cmd, sub_ctx, probe_args: nil)
        Rubik::LSP::RepairProbe.new(root_dir: @root_dir, guard: @guard).verify(target, lang, proposed_cmd, sub_ctx, probe_args: probe_args)
      end

      def command_provided?(command)
        if command.is_a?(String)
          !command.strip.empty?
        elsif command.is_a?(Hash) || command.is_a?(Array)
          !Rubik::Runtime::ServerCommand.argv(command).empty?
        else
          false
        end
      rescue ArgumentError
        false
      end

      def display_command(command)
        command.is_a?(Hash) || command.is_a?(Array) ? Rubik::Runtime::ServerCommand.display(command) : command.to_s
      end
    end

    class FinishTool < BaseTool
      DECLARATION = Declaration.new(
        name: "finish", aliases: ["complete", "done", "task_complete", "exit"],
        description: "Signal task completion with final message. Before finishing, re-verify headline claims " \
                     "(file lists, counts, command outcomes) against your raw command output — context " \
                     "compaction can blur report details, and the final report must match observed evidence.",
        risk: :execute, maestro_blocked: false, # the completion signal — handled before the gate; must stay direct
        terminal: true, # dispatch planes route it before gates/malformed-args handling (Catalog.terminal?)
        params_schema: { type: "object",
                         properties: { message: { type: "string",
                                                  description: "Final summary message for the user describing what was accomplished (optional)" } } }
      )

      def initialize
        super(DECLARATION)
      end

      def execute(args = {})
        args["message"] || args[:message] || "Task finished"
      end
    end
  end
end

# Named rollback objects for RepairRuntimeTool are kept in a companion file
# (required after the class definition so it reopens it safely).
require_relative "../lifecycle_rollbacks"
