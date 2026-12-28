# frozen_string_literal: true

require "json"
require "stringio"
require "timeout"
require_relative "../base"
require_relative "../output"
require_relative "../preflight_runner"
require_relative "../schema_validator"
require_relative "../../provider_key"
require_relative "../../log"
require_relative "../../runtime/context"
require_relative "../../runtime/overlay_storage"
require_relative "../../runtime/synthesized_command_context"
require_relative "../../runtime/synthesized_tool_context"
module Rubik
  module Tools
    # Shared synthesis security-gate helper for SynthesizeCommandTool and SynthesizeToolTool.
    module SynthesisGate
      private

      def verify_security_gate(code, label)
        Rubik::Security::Guard.run_synthesis_gate(@guard, code)
        nil
      rescue Rubik::Security::BlockedWriteError => e
        ToolOutput.error("Security blocked: capability '#{e.capability}' — #{e.message}")
      rescue StandardError => e
        ToolOutput.error("Security blocked: #{label} contains dangerous operations (#{e.message})")
      end

      # §1.A: one inverse per name across hot updates; keep the first baseline.
      def register_synthesis_inverse(ctx, name, original)
        @synthesis_originals ||= {}
        @synthesis_inverses ||= {}
        @synthesis_originals[name] = original unless @synthesis_originals.key?(name)
        prior = @synthesis_inverses[name]
        ctx.unregister_disposable(prior) if prior && ctx.respond_to?(:unregister_disposable)
        hook = ctx.respond_to?(:on_dispose) ? :on_dispose : :register_disposable
        @synthesis_inverses[name] = ctx.send(hook) do
          baseline = @synthesis_originals.delete(name)
          @synthesis_inverses.delete(name)
          yield(baseline)
        end
      end
    end

    class SynthesizeCommandTool < BaseTool
      include SynthesisGate

      DECLARATION = Declaration.new(
        name: "synthesize_command", aliases: ["create_command", "add_command"],
        description: "Dynamically create and register a new Rubik REPL bang command or tool at runtime (session, project, or global scope)",
        risk: :write, maestro_blocked: false, # self-evolution plane (TOOLS.md maestro policy)
        params_schema: {
          type: "object",
          properties: {
            name: { type: "string", description: "Name of the new command without '!' (e.g. 'db_seed', 'benchmark_api')" },
            description: { type: "string", description: "Short description of what the command does for !help" },
            scope: { type: "string", enum: ["session", "project", "global"],
                     description: "Storage scope: session (in-memory only), project (.rubik/commands), global (~/.rubik/commands)" },
            code: { type: "string", description: "Ruby handler code: ->(args, ctx) { ... }. For 2-arity, ctx is the OUTPUT VIEW " \
                                                 "(ctx.out / ctx.puts / ctx.print / ctx.flush). For config/services/full shell, " \
                                                 "declare 3-arity ->(args, out, shell) instead." },
            test_args: { type: "object", description: "Optional sample arguments to pre-flight verify the handler before registration (recommended)" }
          },
          required: ["name", "code"]
        }
      )
      def initialize(shell = nil, overlay_storage = nil, guard = nil, legacy_runtime_manager = nil, runtime_manager: nil, config: nil)
        super(DECLARATION)
        @shell = shell
        # guard, fallback overlay storage'a da geçilir: bootstrap kabul taraması
        # aynı operatör-policy guard örneğini kullanır (bkz. OverlayStorage).
        @guard = guard || Rubik::Security::Guard.new
        @overlay_storage = overlay_storage || Rubik::Runtime::OverlayStorage.new(guard: @guard)
        @runtime_manager = runtime_manager || legacy_runtime_manager
        @config = config
      end

      def execute(args = {})
        name = Rubik::ProviderKey.normalize(args["name"] || args[:name]).delete_prefix("!")
        description = (args["description"] || args[:description] || "Custom dynamic command").to_s.strip
        scope = (args["scope"] || args[:scope] || "session").to_s.downcase.to_sym
        code = (args["code"] || args[:code]).to_s.strip
        test_args = args["test_args"] || args[:test_args]

        return ToolOutput.error("Command name cannot be empty") if name.empty?
        # Live name is verbatim but disk names are normalized; reject divergence.
        return ToolOutput.error("Invalid command name '#{name}' — use lowercase letters, digits, '_' and ':' only.") unless name.match?(/\A[a-z0-9_]+(?::[a-z0-9_]+)*\z/)
        return ToolOutput.error("Invalid scope '#{scope}' — must be session, project or global.") unless [:session, :project, :global].include?(scope)
        return ToolOutput.error("Handler code cannot be empty") if code.empty?

        previous_meta = @shell&.commands&.[](name)
        return ToolOutput.error("Cannot overwrite reserved built-in command '!#{name}'") if previous_meta && !previous_meta[:custom]

        gate_error = verify_security_gate(code, "Synthesized command code")
        return gate_error if gate_error

        proc_handler = compile_and_verify_command(name, code, test_args)
        return proc_handler if proc_handler.is_a?(ToolOutput)

        if [:project, :global].include?(scope)
          save_res = @overlay_storage.save_command(name, code, scope: scope, description: description)
          return ToolOutput.error("Failed to persist command: #{save_res[:error]}") unless save_res[:ok]
        end

        register_live_command(name, description, scope, proc_handler, previous_meta) if @shell

        "Successfully synthesized and registered !#{name} [scope: #{scope}]#{' (pre-flight verified)' if test_args}. " \
          "You can now run it using !#{name} or via exec_repl_command('!#{name}')."
      end

      private

      # Subprocess preflight (§3.4) runs BEFORE host-side eval so malicious
      # top-level code (e.g. sleep/exit) cannot execute in the host process.
      def compile_and_verify_command(name, code, test_args)
        timeout = PreflightRunner.timeout_from(@config)
        preflight = test_args ? PreflightRunner.run(code, test_args, mode: :command, guard: @guard, timeout: timeout) : nil
        return ToolOutput.error("Pre-flight verification failed for command '!#{name}': #{preflight}") if preflight.is_a?(String)

        proc_handler = begin
          eval(code, PreflightRunner.clean_binding, __FILE__, __LINE__) # rubocop:disable Security/Eval -- sentez çekirdegi; @guard.verify_synthesis_safety! ön kosulu çalisir
        rescue SystemExit, ScriptError, StandardError => e
          return ToolOutput.error("Syntax error in synthesized code: #{e.message}") # rubocop:disable Lint/NoReturnInBeginEndBlocks -- araç hata akisinda bilinçli erken dönüş
        end

        unless proc_handler.respond_to?(:call)
          return ToolOutput.error("Code must evaluate to a callable Proc or Lambda (e.g. ->(args, ctx) { ... } or ->(args, out, shell) { ... })")
        end

        if test_args && preflight == :spawn_failed
          failure = run_command_in_process_preflight(proc_handler, test_args, timeout)
          return ToolOutput.error("Pre-flight verification failed for command '!#{name}': #{failure}") if failure
        end

        proc_handler
      end

      def run_command_in_process_preflight(proc_handler, test_args, timeout)
        sub_ctx = @runtime_manager&.context.is_a?(Rubik::Runtime::Context) ? @runtime_manager.context.extend : nil
        PreflightRunner.verify_in_process(timeout: timeout) { PreflightRunner.call_handler(proc_handler, test_args, mode: :command, shell: @shell) }
      ensure
        sub_ctx&.dispose
      end

      def register_live_command(name, description, scope, proc_handler, previous_meta)
        @shell.register_command(name, description: "#{description} [#{scope}]", custom: true) do |cmd_args, ctx|
          dispatch_synthesized_command(proc_handler, cmd_args, ctx)
        end

        # Sound rollback (§1.A): restore the previous handler on dispose.
        ctx = @runtime_manager&.context || (@shell.respond_to?(:runtime_manager) ? @shell.runtime_manager&.context : nil)
        if ctx.respond_to?(:on_dispose) || ctx.respond_to?(:register_disposable)
          register_synthesis_inverse(ctx, name, previous_meta) do |original_meta|
            if original_meta
              @shell.register_command(
                name,
                description: original_meta[:description], usage: original_meta[:usage], custom: original_meta[:custom],
                audience: original_meta[:audience], interactive: original_meta[:interactive], &original_meta[:handler]
              )
            else
              @shell.unregister_command(name)
            end
          end
        else
          Rubik::Log.warn(:tools, "[Synthesize] no runtime context; dispose inverse not registered for '!#{name}'")
        end
      end

      def dispatch_synthesized_command(proc_handler, cmd_args, ctx)
        if proc_handler.arity == 1
          proc_handler.call(cmd_args)
        elsif proc_handler.arity == 2
          sealed_ctx = Rubik::Runtime::SynthesizedCommandContext.wrap(ctx, shell: @shell, runtime_manager: @runtime_manager)
          proc_handler.call(cmd_args, sealed_ctx)
        else
          # Operator-trusted escape hatch (issue #398): only explicitly authored 3-arity handlers land here; the RAW shell bypasses SealedCoeffects.
          out_ctx = if ctx
                      ctx
                    elsif @shell.respond_to?(:command_context)
                      Rubik::Log.warn(:tools, "[rubik] custom command invoked without a dispatch CommandContext") unless ENV["RUBIK_TEST"]
                      @shell.command_context
                    else
                      @shell.output
                    end
          proc_handler.call(cmd_args, out_ctx.respond_to?(:out) ? out_ctx.out : out_ctx, @shell)
        end
      end
    end

    class SynthesizeToolTool < BaseTool
      include SynthesisGate

      ContextHolder = Data.define(:context)

      DECLARATION = Declaration.new(
        name: "synthesize_tool", aliases: ["create_tool", "add_tool"],
        description: "Synthesize, verify, and register a new native function calling tool into the agent's live toolbelt " \
                     "at runtime (session, project, or global scope)",
        risk: :write, maestro_blocked: false, # self-evolution plane (TOOLS.md maestro policy)
        params_schema: {
          type: "object",
          properties: {
            name: { type: "string", description: "Name of the new tool (e.g. 'calc_stats', 'inspect_ast_node')" },
            description: { type: "string", description: "Clear explanation of what the tool does for model selection" },
            scope: { type: "string", enum: ["session", "project", "global"],
                     description: "Storage scope: session (in-memory only), project (.rubik/tools), global (~/.rubik/tools)" },
            params_schema: {
              type: "object",
              description: "JSON Schema definition of the tool parameters (provide properties/required when the tool " \
                           "accepts arguments; defaults to an empty object schema `{ type: 'object', properties: {} }` " \
                           "for tools that take no arguments)"
            },
            code: { type: "string", description: "Ruby implementation of tool handler: ->(args) { ... } or ->(args, ctx) { ... }" },
            test_args: { type: "object", description: "Optional test arguments to perform pre-flight verification in an isolated sandbox" }
          },
          required: ["name", "description", "code"]
        }
      )
      def initialize(tool_registry = nil, overlay_storage = nil, guard = nil, legacy_runtime_manager = nil, runtime_manager: nil, runtime_context: nil, config: nil)
        super(DECLARATION)
        @tool_registry = tool_registry
        @guard = guard || Rubik::Security::Guard.new
        @overlay_storage = overlay_storage || Rubik::Runtime::OverlayStorage.new(guard: @guard)
        @runtime_manager = runtime_manager || legacy_runtime_manager
        @runtime_context = runtime_context
        @config = config
      end

      def rebind_to(ctx)
        resolved_reg = ctx.respond_to?(:get) ? (ctx.get(Rubik::Coeffects::TOOL_REGISTRY) || ctx.get("tool_registry")) : (ctx["tool_registry"] if ctx.respond_to?(:[]))
        new_registry = if resolved_reg then resolved_reg
                       elsif ctx.respond_to?(:provide)
                         scoped = Rubik::Tools::Registry.new(coeffect_ctx: ctx)
                         ctx.provide(Rubik::Coeffects::TOOL_REGISTRY, scoped)
                         scoped
                       else Rubik::Tools::Registry.new
                       end
        new_runtime_manager = if ctx.is_a?(Rubik::Runtime::Context) then ContextHolder.new(context: ctx)
                              elsif ctx.respond_to?(:context) then ctx
                              elsif ctx.respond_to?(:get) && ctx.get("runtime_manager") then ctx.get("runtime_manager")
                              else @runtime_manager
                              end
        new_runtime_ctx = if ctx.is_a?(Rubik::Runtime::Context) then ctx
                          elsif ctx.respond_to?(:context) && ctx.context.is_a?(Rubik::Runtime::Context) then ctx.context
                          else @runtime_context
                          end
        self.class.new(new_registry, @overlay_storage, @guard, runtime_manager: new_runtime_manager, runtime_context: new_runtime_ctx, config: @config)
      end

      def execute(args = {})
        name = (args["name"] || args[:name]).to_s.strip.downcase.gsub(/[^a-z0-9_]/, "_")
        description = (args["description"] || args[:description] || "Custom native tool").to_s.strip
        scope = (args["scope"] || args[:scope] || "session").to_s.downcase.to_sym
        risk = :execute # Synthesized tools run arbitrary Ruby; ignore model-supplied risk (issue #1117).

        schema = parse_params_schema(args["params_schema"] || args[:params_schema])
        return schema if schema.is_a?(ToolOutput)

        code = (args["code"] || args[:code]).to_s.strip
        test_args = args["test_args"] || args[:test_args]
        test_args_defaulted = test_args.nil? && !PreflightRunner.required_params?(schema)
        test_args = {} if test_args_defaulted

        return ToolOutput.error("Tool name cannot be empty") if name.empty?
        return ToolOutput.error("Invalid scope '#{scope}' — must be session, project or global.") unless [:session, :project, :global].include?(scope)
        return ToolOutput.error("Tool code cannot be empty") if code.empty?

        previous_tool = @tool_registry&.get(name)
        return ToolOutput.error("Cannot overwrite built-in tool '#{name}'. Choose a distinct name (e.g. 'my_#{name}').") if previous_tool && @tool_registry.origin(name) == :builtin

        gate_error = verify_security_gate(code, "Synthesized tool code")
        return gate_error if gate_error

        tool_instance = compile_and_verify_tool(name, description, scope, risk, schema, code, test_args)
        return tool_instance if tool_instance.is_a?(ToolOutput)

        if [:project, :global].include?(scope)
          save_res = @overlay_storage.save_tool(name, code, scope: scope, description: description, params_schema: schema, risk: risk)
          return ToolOutput.error("Failed to persist tool: #{save_res[:error]}") unless save_res[:ok]
        end

        register_live_tool(name, tool_instance, previous_tool) if @tool_registry

        verification_note = PreflightRunner.verification_note(test_args, test_args_defaulted)
        "🎉 Successfully synthesized and registered native tool '#{name}' [scope: #{scope}]. " \
          "#{verification_note} It is now immediately available in your active toolbelt for function calling."
      end

      private

      def compile_and_verify_tool(name, description, scope, risk, schema, code, test_args)
        ctx_for_preflight = active_context
        timeout = PreflightRunner.timeout_from(@config)
        preflight = if test_args
                      PreflightRunner.run(code, test_args, mode: :tool, guard: @guard, timeout: timeout, context: ctx_for_preflight, defer_context_call: !ctx_for_preflight.nil?)
                    end
        return ToolOutput.error("Pre-flight verification failed for tool '#{name}': #{preflight}") if preflight.is_a?(String)

        evaluated = eval(code, PreflightRunner.clean_binding, __FILE__, __LINE__) # rubocop:disable Security/Eval -- sentez çekirdegi
        tool_instance = build_tool_instance(evaluated, name, description, scope, risk, schema)
        return tool_instance if tool_instance.is_a?(ToolOutput)

        needs_in_process = preflight == :spawn_failed || (!ctx_for_preflight.nil? && Rubik::Runtime::SynthesizedToolContext.accepts_context?(evaluated)) || evaluated.is_a?(Class)
        if test_args && needs_in_process
          failure = run_tool_in_process_preflight(evaluated, tool_instance, test_args, ctx_for_preflight, timeout)
          return ToolOutput.error("Pre-flight verification failed for tool '#{name}': #{failure}") if failure
        end

        tool_instance
      rescue SystemExit, ScriptError, StandardError => e
        ToolOutput.error("Pre-flight verification failed for tool '#{name}': #{e.message}")
      end

      def build_tool_instance(evaluated, name, description, scope, risk, schema)
        return evaluated.new if evaluated.is_a?(Class) && evaluated < Rubik::Tools::BaseTool

        return ToolOutput.error("Tool code must evaluate to a callable Proc (e.g. ->(args) { ... } or ->(args, ctx) { ... }).") unless evaluated.respond_to?(:call)

        rt_ctx = active_context
        Class.new(Rubik::Tools::BaseTool) do
          define_method(:initialize) do
            super(name: name, description: "#{description} [#{scope}]", risk: risk, params_schema: schema)
            @handler = evaluated
            @runtime_context = rt_ctx
          end

          define_method(:execute) do |exec_args = {}, ctx = nil|
            if @handler.respond_to?(:arity) && @handler.arity.zero?
              @handler.call
            elsif Rubik::Runtime::SynthesizedToolContext.accepts_context?(@handler)
              effective_ctx = ctx || @runtime_context || Rubik::Runtime::Context.new
              @handler.call(exec_args, Rubik::Runtime::SynthesizedToolContext.wrap(effective_ctx))
            else
              @handler.call(exec_args)
            end
          end
        end.new
      end

      def run_tool_in_process_preflight(evaluated, tool_instance, test_args, ctx_for_preflight, timeout)
        sub_ctx = ctx_for_preflight.respond_to?(:extend) ? ctx_for_preflight.extend : nil
        if evaluated.respond_to?(:call)
          PreflightRunner.verify_in_process(timeout: timeout) do
            PreflightRunner.call_handler(evaluated, test_args, mode: :tool, context: sub_ctx || ctx_for_preflight)
          end
        else
          PreflightRunner.verify_in_process(timeout: timeout) { tool_instance.execute(test_args) }
        end
      ensure
        sub_ctx.respond_to?(:dispose!) ? sub_ctx.dispose! : sub_ctx&.dispose
      end

      def register_live_tool(name, tool_instance, previous_tool)
        previous_origin = previous_tool ? @tool_registry.origin(name) : nil
        @tool_registry.register(tool_instance, origin: :synthesis)

        ctx = active_context
        return unless ctx.respond_to?(:on_dispose) || ctx.respond_to?(:register_disposable)

        register_synthesis_inverse(ctx, name, [previous_tool, previous_origin]) do |orig_tool, orig_origin|
          if orig_tool && @tool_registry.respond_to?(:swap)
            @tool_registry.swap(name, orig_tool, origin: orig_origin || :overlay)
          else
            @tool_registry.unregister(name)
          end
        end
      end

      # Returns a validated params schema Hash, or a ToolOutput.error describing the problem.
      def parse_params_schema(raw_schema)
        return { type: "object", properties: {} } if raw_schema.nil? || (raw_schema.is_a?(String) && raw_schema.strip.empty?)

        schema = raw_schema.is_a?(Hash) ? raw_schema : JSON.parse(raw_schema.to_s)
        err = SchemaValidator.validate(schema)
        err ? ToolOutput.error(err) : schema
      rescue JSON::ParserError => e
        ToolOutput.error("Invalid params_schema JSON: #{e.message}")
      end

      def active_context
        @runtime_context || (@runtime_manager&.context if @runtime_manager.respond_to?(:context)) ||
          (@tool_registry.coeffect_ctx if @tool_registry.respond_to?(:coeffect_ctx))
      end
    end
  end
end
