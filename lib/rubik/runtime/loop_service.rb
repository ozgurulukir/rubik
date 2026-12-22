# frozen_string_literal: true

require_relative "fiber"
require_relative "../coeffects"
require_relative "../composition_wiring"
require_relative "../storage/layout"
require_relative "service_registration"

module Rubik
  module Runtime
    class AgentLoopFiber < ComponentFiber
      attr_reader :shell

      def initialize(name: "orchestrator_loop", inject: ["llm_client", "tool_registry", "buffer_manager"], config: {}, shell: nil, &factory)
        @shell = shell
        super(name: name, inject: inject, config: config, &factory)
      end

      def build_instance(sub_context, config)
        LoopService.build_loop(sub_context, shell: @shell, config: config)
      end
    end

    module LoopService
      module_function

      def register(runtime_manager_or_context, shell: nil, name: "orchestrator_loop", inject: ["llm_client", "tool_registry", "buffer_manager"], config: {})
        fiber = AgentLoopFiber.new(name: name, inject: inject, config: config, shell: shell)
        # Fiber registration is not a plain provide: Manager#register_fiber
        # reconciles itself, so the spine's trailing reconcile is suppressed.
        ServiceRegistration.call(runtime_manager_or_context, reconcile: false) do |ctx|
          if runtime_manager_or_context.respond_to?(:register_fiber)
            runtime_manager_or_context.register_fiber(fiber)
          elsif ctx && fiber.satisfiable?(ctx)
            fiber.activate!(ctx)
          end
          fiber
        end
      end

      def build_loop(context, shell: nil, config: {}, loop_builder: nil)
        ctx = context.respond_to?(:context) ? context.context : context
        provider = config[:provider] || (ctx.respond_to?(:get) ? Rubik::Coeffects.get(ctx, Rubik::Coeffects::LLM_CLIENT) : nil)
        tool_registry = config[:tool_registry] || (if ctx.respond_to?(:get)
                                                     Rubik::Coeffects.get(ctx,
                                                                          Rubik::Coeffects::TOOL_REGISTRY)
                                                   end) || shell&.build_tool_registry
        app_config = config[:config] || shell&.config ||
                     (ctx.respond_to?(:get) ? Rubik::Coeffects.get(ctx, Rubik::Coeffects::CONFIG) : nil)

        max_steps = config[:max_steps] || Rubik::Storage::Layout.config_get(app_config, "agent.max_steps", 40).to_i
        warn_ratio = config[:warn_at_ratio] || Rubik::Storage::Layout.config_get(app_config, "agent.warn_at_ratio", 0.75).to_f
        model = config[:model]
        on_step = config[:on_step]
        context_limit = config[:context_limit]
        max_output_tokens = config[:max_output_tokens] ||
                            Rubik::Storage::Layout.config_get(app_config, "llm.default_max_output_tokens", 4_096).to_i

        builder = loop_builder || Rubik::CompositionWiring.loop_builder || Rubik::CompositionWiring

        builder.call(
          provider: provider,
          tool_registry: tool_registry,
          max_steps: max_steps,
          warn_at_ratio: warn_ratio,
          model: model,
          shell: shell,
          context_limit: context_limit,
          max_output_tokens: max_output_tokens,
          on_step: on_step
        )
      end
    end
  end
end
