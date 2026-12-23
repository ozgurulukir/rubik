# frozen_string_literal: true

module Rubik
  module Prompt
    # Frozen-in view of everything the prompt renderer needs (architecture
    # review 2026-10-01, candidate 2). Unlike Tools::Services there is NO
    # fresh tier and NO coeffect lookup here: the prompt layer never
    # constructs services (a Guard/Sandbox built here would be policy the
    # caller never granted) and never resolves coeffects — the orchestrator
    # resolves, the prompt renders. Unsatisfied slots degrade to empty
    # sections, exactly matching the builder's historical nil-tolerant
    # rendering.
    #
    # Owns: the slot list (the Struct members are the SSOT) and its frozen
    # snapshot semantics.
    # Leaves: where values come from — the composition root builds the
    # view (from_shell / explicit kwargs); coeffect resolution (skills
    # index, type registry) stays in the orchestrator.
    Services = Struct.new(
      :config, :commands, :buffer_manager, :snapshot_store, :context_index,
      :lsp_manager, :skills_index, :type_registry, :context_limit,
      :max_output_tokens, :root_dir, :extra_context, :ast_graph,
      keyword_init: true
    ) do
      def initialize(config: nil, commands: nil, buffer_manager: nil, snapshot_store: nil, context_index: nil,
                     lsp_manager: nil, skills_index: nil, type_registry: nil, context_limit: nil,
                     max_output_tokens: nil, root_dir: Dir.pwd, extra_context: "", ast_graph: nil)
        super
        freeze
      end

      # Reader-only shell view: a public reader contributes its value, a
      # reader-less duck type contributes nothing (graceful degradation,
      # never a raise — an ivar without a reader is invisible here, by
      # design). Explicit non-nil overrides beat shell readers, preserving
      # the historical kwarg-over-shell precedence
      # (test_from_shell_overrides_beat_shell_readers).
      # root_dir/context_limit/max_output_tokens/skills_index/extra_context
      # are per-run values, not shell state — they arrive via overrides.
      def self.from_shell(shell, **overrides)
        base = {
          config: reader(shell, :config),
          commands: reader(shell, :commands),
          buffer_manager: reader(shell, :buffer_manager),
          snapshot_store: reader(shell, :snapshot_store),
          context_index: reader(shell, :context_index),
          lsp_manager: reader(shell, :lsp_manager),
          ast_graph: reader(shell, :ast_graph),
          type_registry: reader(shell, :subagent_supervisor)&.type_registry
        }
        new(**base, **overrides.compact)
      end

      def self.reader(shell, name)
        shell.respond_to?(name) ? shell.public_send(name) : nil
      end

      private_class_method :reader
    end
  end
end
