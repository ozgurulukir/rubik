# frozen_string_literal: true

require "monitor"
require_relative "base"
require_relative "services"
require_relative "../coeffects"

module Rubik
  module Tools
    class Registry
      attr_reader :coeffect_ctx

      def initialize(coeffect_ctx: nil)
        @tools = {}
        @aliases = {}
        @alias_owners = {}
        @tool_aliases = {}
        @origins = {}
        @coeffect_ctx = coeffect_ctx
        @monitor = Monitor.new
      end

      # origin labels where a tool came from (:builtin, :overlay, :mcp,
      # :synthesis). The synthesizer uses it to refuse shadowing built-ins
      # while still allowing hot-updates of non-builtin tools.
      def register(tool_instance, aliases: [], origin: :builtin)
        @monitor.synchronize do
          name_str = tool_instance.name
          clear_tool_aliases_unlocked(name_str)

          @tools[name_str] = tool_instance
          @origins[name_str] = origin
          all_aliases = (tool_instance.respond_to?(:aliases) ? Array(tool_instance.aliases) : []) + Array(aliases)
          @tool_aliases[name_str] = []
          all_aliases.each do |al|
            clean_al = al.to_s.downcase
            owners = (@alias_owners[clean_al] ||= [])
            owners.delete(name_str)
            owners << name_str
            @aliases[clean_al] = name_str
            @tool_aliases[name_str] << clean_al unless @tool_aliases[name_str].include?(clean_al)
          end
          tool_instance
        end
      end

      def unregister(name, expected_instance = nil)
        @monitor.synchronize do
          canonical_name = @tools.key?(name.to_s) ? name.to_s : @aliases[name.to_s.downcase]
          return nil unless canonical_name
          return nil if expected_instance && !@tools[canonical_name].equal?(expected_instance)

          removed_tool = @tools.delete(canonical_name)
          @origins.delete(canonical_name)
          clear_tool_aliases_unlocked(canonical_name)
          removed_tool
        end
      end

      # Atomic hot-swap of an existing tool with a new tool instance.
      # Reentrant lock safety: Monitor#synchronize is explicitly reentrant (recursive),
      # meaning the calling thread can safely enter unregister and register without deadlock.
      def swap(name, new_tool, origin: :builtin)
        @monitor.synchronize do
          unregister(name)
          register(new_tool, origin: origin) if new_tool
        end
      end

      def get(tool_name)
        @monitor.synchronize do
          @tools[tool_name.to_s] || begin
            canonical = @aliases[tool_name.to_s.downcase]
            canonical ? @tools[canonical] : nil
          end
        end
      end

      # Registration origin of the tool resolved by name (canonical or alias),
      # or nil when no such tool is registered.
      def origin(name)
        @monitor.synchronize do
          canonical = @tools.key?(name.to_s) ? name.to_s : @aliases[name.to_s.downcase]
          canonical ? @origins[canonical] : nil
        end
      end

      def list
        @monitor.synchronize do
          @tools.values.dup
        end
      end

      # Schemas of tools whose declared coeffects (REQUIRES) are currently
      # satisfied — the toolbelt-side of the fiber state machine (AGENTS.md
      # §2): a tool missing its coeffects sits PENDING (hidden from the LLM)
      # and activates reactively when a provider supplies the service.
      # Called per agent step, so the filter re-evaluates live. Tools remain
      # invocable via Registry#get for graceful self-correction errors.
      def schemas
        @monitor.synchronize do
          @tools.values.select { |t| coeffects_satisfied?(t) }.map(&:to_h)
        end
      end

      def aliases_map
        @monitor.synchronize do
          @aliases.dup
        end
      end

      # Service slots (guard, context_index, adapter_registry, ast_graph,
      # task_manager, sandbox_runner, subagent_supervisor) resolve through
      # the house triple chain in Tools::Services — explicit kwarg (the
      # **service_overrides above), then the runtime coeffect, then a fresh
      # standalone default — so standalone/test constructions stay
      # fail-closed. Unknown service kwargs raise ArgumentError, naming the
      # valid slots.
      def self.build_default(
        buffer_manager:, shell: nil, overlay_storage: nil, runtime_manager: nil,
        lsp_manager: nil, config: nil, root_dir: Dir.pwd, **service_overrides
      )
        ctx = runtime_manager&.context
        registry = new(coeffect_ctx: ctx.respond_to?(:satisfied?) ? ctx : nil)
        native_switch = config || shell&.config
        svc = Services.new(ctx: ctx, overrides: service_overrides, root_dir: root_dir, native_switch: native_switch)
        # Issue #1262: attach the embedder shell to the resolved guard when
        # it carries none, so run_command approvals reach the shell's TTY
        # keypress seam / UI_APPROVAL coeffect. Nil-guarded: a guard with a
        # preset shell keeps it; a shell-less guard stays fail-closed.
        attach_guard_shell(svc.guard, shell, ctx)
        # Raw kwarg, NOT svc.context_index — preserved verbatim from the
        # pre-catalog registry: RunTestsTool takes the caller-supplied (and
        # possibly nil) index while list/grep tools take the resolved one.
        raw_context_index = service_overrides[:context_index]

        register_file_and_search_tools(registry, buffer_manager: buffer_manager, svc: svc, root_dir: root_dir, native_switch: native_switch, ctx: ctx)
        register_lsp_tools(registry, lsp_manager: lsp_manager, buffer_manager: buffer_manager, ctx: ctx)
        register_execution_tools(registry, svc: svc, raw_context_index: raw_context_index, root_dir: root_dir, native_switch: native_switch, ctx: ctx)
        register_repl_and_synthesis_tools(
          registry,
          shell: shell,
          overlay_storage: overlay_storage,
          runtime_manager: runtime_manager,
          lsp_manager: lsp_manager,
          svc: svc,
          native_switch: native_switch,
          root_dir: root_dir
        )
        register_buffer_and_ui_tools(registry, buffer_manager: buffer_manager, shell: shell, ctx: ctx)
        register_subagent_tools(registry, svc: svc, ctx: ctx)
        register_system_tools(registry, svc: svc, native_switch: native_switch, root_dir: root_dir, ctx: ctx)

        overlay_storage&.load_tools(registry)
        # Inverse-by-construction (AGENTS.md §1.A): one monoidal inverse for
        # the whole registry — context teardown unregisters every tool in
        # strict LIFO order together with the rest of the session effects.
        ctx&.register_disposable { registry.list.each { |t| registry.unregister(t.name) } } if ctx.respond_to?(:register_disposable)
        registry
      end

      def self.register_file_and_search_tools(registry, buffer_manager:, svc:, root_dir:, native_switch:, ctx:)
        registry.register(ReadFileTool.new(buffer_manager, runtime_context: ctx))
        registry.register(ReplaceFileContentTool.new(buffer_manager))
        registry.register(WriteFileTool.new(buffer_manager))
        registry.register(ListFilesTool.new(svc.context_index, root_dir: root_dir, runtime_context: ctx))
        registry.register(GrepSearchTool.new(buffer_manager, svc.context_index, root_dir: root_dir, runtime_context: ctx, config: native_switch))
        registry.register(SearchSymbolsTool.new(svc.ast_graph, runtime_context: ctx))
        registry.register(GetOutlineTool.new(svc.ast_graph, runtime_context: ctx))
        registry.register(FindReferencesTool.new(svc.ast_graph, runtime_context: ctx))
        registry.register(GetSymbolTool.new(svc.ast_graph, runtime_context: ctx))
      end

      def self.register_lsp_tools(registry, lsp_manager:, buffer_manager:, ctx: nil)
        registry.register(LSPDiagnosticsTool.new(lsp_manager, buffer_manager: buffer_manager, runtime_context: ctx))
        registry.register(LSPHoverTool.new(lsp_manager, buffer_manager: buffer_manager, runtime_context: ctx))
        registry.register(LSPDefinitionTool.new(lsp_manager, buffer_manager: buffer_manager, runtime_context: ctx))
        registry.register(LSPReferencesTool.new(lsp_manager, buffer_manager: buffer_manager, runtime_context: ctx))
      end

      def self.register_execution_tools(registry, svc:, raw_context_index:, root_dir:, native_switch:, ctx:)
        registry.register(RunTestsTool.new(svc.adapter_registry, raw_context_index, root_dir: root_dir,
                                                                                    config: native_switch, guard: svc.guard))
        registry.register(RunCommandTool.new(
                            guard: svc.guard,
                            runner: svc.sandbox_runner,
                            root_dir: root_dir,
                            task_manager: svc.task_manager,
                            runtime_context: ctx
                          ))
        registry.register(ManageTaskTool.new(task_manager: svc.task_manager, guard: svc.guard, runtime_context: ctx))
      end

      def self.register_repl_and_synthesis_tools(registry, shell:, overlay_storage:, runtime_manager:, lsp_manager:, svc:, native_switch:, root_dir:)
        registry.register(ExecReplCommandTool.new(shell))
        registry.register(SynthesizeCommandTool.new(shell, overlay_storage, svc.guard, runtime_manager: runtime_manager, config: native_switch))
        registry.register(SynthesizeToolTool.new(registry, overlay_storage, svc.guard, runtime_manager: runtime_manager, config: native_switch))
        registry.register(UnsynthesizeTool.new(shell, registry, overlay_storage, runtime_manager: runtime_manager))
        registry.register(InspectRuntimeTool.new(runtime_manager, registry, shell))
        registry.register(ProvideServiceTool.new(runtime_manager))
        registry.register(RepairRuntimeTool.new(
                            runtime_manager: runtime_manager,
                            lsp_manager: lsp_manager,
                            adapter_registry: svc.adapter_registry,
                            overlay_storage: overlay_storage,
                            config: native_switch,
                            root_dir: root_dir,
                            guard: svc.guard
                          ))
      end

      def self.register_buffer_and_ui_tools(registry, buffer_manager:, shell:, ctx:)
        registry.register(ApplyBufferTool.new(buffer_manager, shell))
        registry.register(AskQuestionTool.new(shell: shell, runtime_context: ctx))
      end

      def self.register_subagent_tools(registry, svc:, ctx:)
        registry.register(InvokeSubagentTool.new(supervisor: svc.subagent_supervisor, runtime_context: ctx))
        registry.register(ManageSubagentsTool.new(supervisor: svc.subagent_supervisor, runtime_context: ctx))
        registry.register(SendMessageTool.new(supervisor: svc.subagent_supervisor, runtime_context: ctx))
        registry.register(DefineSubagentTool.new(supervisor: svc.subagent_supervisor, runtime_context: ctx))
      end

      def self.register_system_tools(registry, svc:, native_switch:, root_dir:, ctx:)
        registry.register(DmesgTool.new(svc.dmesg, runtime_context: ctx))
        registry.register(StorageTool.new(nil, runtime_context: ctx, config: native_switch, root_dir: root_dir))
        registry.register(VakanuvisTool.new(runtime_context: ctx))
        registry.register(PruneContextTool.new(runtime_context: ctx))
        registry.register(UpdateGoalLedgerTool.new(runtime_context: ctx))
        registry.register(ShowFileTool.new(runtime_context: ctx))
        registry.register(FinishTool.new)
        registry.register(GitStatusTool.new(root_dir: root_dir))
      end

      def self.attach_guard_shell(resolved_guard, shell, ctx)
        return unless shell && resolved_guard.respond_to?(:shell=)
        return if resolved_guard.respond_to?(:shell) && !resolved_guard.shell.nil?

        resolved_guard.shell = shell
        return unless ctx.respond_to?(:register_disposable)

        ctx.register_disposable do
          resolved_guard.shell = nil if resolved_guard.respond_to?(:shell) && resolved_guard.shell.equal?(shell)
        end
      end

      private_class_method :attach_guard_shell,
                           :register_file_and_search_tools,
                           :register_lsp_tools,
                           :register_execution_tools,
                           :register_repl_and_synthesis_tools,
                           :register_buffer_and_ui_tools,
                           :register_subagent_tools,
                           :register_system_tools

      private

      # A tool is satisfied when it declares no REQUIRES, when no coeffect
      # context is wired (plain registries keep advertising everything), or
      # when the context chain satisfies every declared dependency.
      def coeffects_satisfied?(tool)
        deps = tool.class.requires if tool.is_a?(BaseTool) || tool.class.respond_to?(:requires)
        return true if deps.nil? || deps.empty?
        return true unless @coeffect_ctx.respond_to?(:satisfied?)

        @coeffect_ctx.satisfied?(deps)
      end

      def clear_tool_aliases_unlocked(canonical_name)
        old_aliases = @tool_aliases.delete(canonical_name) || []
        old_aliases.each do |al|
          owners = @alias_owners[al]
          next unless owners

          owners.delete(canonical_name)
          if owners.empty?
            @alias_owners.delete(al)
            @aliases.delete(al)
          else
            @aliases[al] = owners.last
          end
        end
        @aliases.delete_if { |_k, v| v == canonical_name }
      end
    end
  end
end
