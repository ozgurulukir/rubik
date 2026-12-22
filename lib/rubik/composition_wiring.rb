# frozen_string_literal: true

# Composition-root wiring for cross-layer factories (Issue #1093).
#
# lib/rubik.rb owns the requires for the orchestrator (loop builder) and the
# adapter (generic adapter factory), so lower layers (Runtime, Tools) never
# need require_relative edges back toward them. Loading this file alone does
# NOT eagerly load either layer: the factories are installed by lib/rubik.rb
# once both layers are on the load path, and consumers can also inject their
# own factories explicitly (see LoopService.build_loop's `loop_builder:` and
# RepairRuntimeTool's `adapter_factory:`).

module Rubik
  module CompositionWiring
    class << self
      attr_accessor :loop_builder, :generic_adapter_factory

      def configure!(loop_builder:, generic_adapter_factory:)
        @loop_builder = loop_builder
        @generic_adapter_factory = generic_adapter_factory
        self
      end

      def build_loop(**)
        raise "loop_builder not configured (require 'rubik' first)" unless @loop_builder

        @loop_builder.call(**)
      end

      def build_generic_adapter(lang, guard: nil, **)
        raise "generic_adapter_factory not configured (require 'rubik' first)" unless @generic_adapter_factory

        @generic_adapter_factory.call(lang, guard: guard, **)
      end
    end
  end
end
