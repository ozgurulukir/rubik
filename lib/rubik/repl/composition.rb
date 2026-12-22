# frozen_string_literal: true

require_relative "service_catalog"

module Rubik
  module REPL
    # Plan 63 Faz B: pure construction layer extracted from Shell#initialize.
    # Candidate 05: WHAT gets built, in which order, and with which wiring
    # facts lives in ServiceCatalog (the single declaration point); this
    # module only resolves the effective root, seeds the override scope,
    # folds the catalog and packs the Parts struct. Every part stays
    # injectable for tests through the Shell's optional parts: kwarg (and
    # through this module's config/event_bus/buffer_manager/snapshot_store
    # override kwargs, which adopt their catalog entry verbatim).
    module Composition
      # Explicit member list (the SSOT for the composed shell parts). Kept
      # in lockstep with ServiceCatalog.member_names by test_service_catalog.
      Parts = Struct.new(
        :config, :dmesg, :dispatcher, :event_bus, :extra_roots, :allowed_ext_dirs, :allow_ext_writes,
        :scratch_root, :guard, :buffer_manager, :snapshot_store, :cache_store, :ast_graph,
        :context_index, :recorder, :adapter_registry, :llm_registry, :router,
        :runtime_manager, :overlay_storage, :lsp_manager, :mcp_manager,
        :skill_manager, :sandbox_runner, :plugin_manager, :plugin_storage,
        :task_manager, :subagent_supervisor, :init,
        keyword_init: true
      )

      def self.build(config:, root_dir: nil, event_bus: nil, buffer_manager: nil, snapshot_store: nil, dmesg: nil, dispatcher: nil, init: nil)
        fallback_root = (ENV["RUBIK_TEST"] == "1" && ENV.fetch("RUBIK_TEST_ROOT", nil)) || Dir.pwd
        effective_root = File.expand_path(root_dir || buffer_manager&.root_dir || config&.root_dir || fallback_root)
        scope = ServiceCatalog::Scope.new(
          root_dir: effective_root,
          overrides: {
            config: config, event_bus: event_bus,
            buffer_manager: buffer_manager, snapshot_store: snapshot_store,
            dmesg: dmesg, dispatcher: dispatcher, init: init
          }.compact
        )
        Parts.new(**ServiceCatalog.build(scope))
      end
    end
  end
end
