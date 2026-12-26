# frozen_string_literal: true

require_relative "../coeffects"
require_relative "../event_bus" unless defined?(Rubik::EventBus)
require_relative "../orchestrator/subagent/supervisor"
require_relative "../runtime/service_definition"
require_relative "../ui/dialog"

module Rubik
  module REPL
    # The ONE ordered, declarative catalog of everything Composition builds
    # and the Shell publishes (architecture-review Candidate 05). Entry order
    # IS construction order — the historical Shell#initialize sequence, which
    # is load-bearing: the shared guard is built BEFORE every consumer
    # (buffer, mcp, sandbox runner, task manager); runtime_manager precedes
    # task_manager / skills / mcp, which wire into its context; buffer
    # precedes the subagent supervisor.
    #
    #   owns   : the entries (builders, provide keys, optional/reader flags,
    #            inject hooks) and the load-time derivations — Parts struct
    #            members, shell reader names, the build fold, wire provide rows
    #   leaves : key STRINGS and legacy aliases (Rubik::Coeffects SSOT —
    #            entries reference the constants); shell-identity phases
    #            (lifecycle.rb); override-kwarg and root resolution
    #            (composition.rb); tool-layer fallbacks (Tools::Services)
    #
    # Adding a runtime service = its file + barrel require + a Coeffects key
    # constant + ONE entry here; Parts members, the Shell ivar, the reader
    # and the wire provide derive from it. test_service_catalog.rb locks
    # catalog <-> Parts <-> readers <-> provides <-> Coeffects consistency.
    module ServiceCatalog
      # The fold scope: root inputs, caller-supplied overrides, and hash
      # access to already-constructed entries. Service constants inside
      # builders resolve lazily (at fold time): order carries no coupling.
      class Scope
        attr_reader :root_dir, :built

        def initialize(root_dir:, overrides:)
          @root_dir = root_dir
          @overrides = overrides
          @built = {}
        end

        def override_for(name)
          @overrides[name]
        end

        def store(name, instance)
          @built[name] = instance
        end

        # Forward-reference guard: a builder reaching for a service the fold
        # has not produced yet fails loudly instead of threading nil
        # downstream. Overrides are visible immediately.
        def [](name)
          return @built[name] if @built.key?(name)
          return @overrides[name] if @overrides.key?(name)

          raise KeyError, "ServiceCatalog: :#{name} is not constructed yet — ordered later in the catalog (or missing)"
        end

        # Real Config exposes #home_dir; fallback covers duck-typed configs.
        def home_dir
          config = self[:config]
          @home_dir ||= (config.home_dir if config.respond_to?("home_dir")) || ENV.fetch("HOME", nil)
        end
      end

      DEFINITION = Rubik::Runtime::ServiceDefinition

      ENTRIES = [
        DEFINITION.new(
          name: :config,
          builder: ->(s) { Rubik::Config.new(root_dir: s.root_dir) },
          provide: Rubik::Coeffects::CONFIG
        ),
        DEFINITION.new(
          name: :dmesg,
          builder: ->(_s) { Rubik::Kernel::Dmesg.new },
          provide: Rubik::Coeffects::DMESG
        ),
        DEFINITION.new(
          name: :dispatcher,
          builder: ->(s) { Rubik::Kernel::Dispatcher.new(dmesg: s[:dmesg]) },
          provide: Rubik::Coeffects::DISPATCHER,
          after_inject: lambda do |values, _parts, _injected|
            dispatcher = values.fetch(:dispatcher)
            values[:runtime_manager]&.context&.on_dispose { dispatcher.stop }
          end
        ),
        DEFINITION.new(
          name: :event_bus,
          builder: ->(s) { Rubik::EventBus.new(dispatcher: s[:dispatcher]) },
          provide: Rubik::Coeffects::EVENTS,
          after_build: ->(s) { s[:config].event_bus = s[:event_bus] if s[:config].respond_to?(:event_bus=) }
        ),
        DEFINITION.new(name: :extra_roots, input: true,
                       builder: ->(s) { Array(s[:config].fetch("workspace.additional_roots", [])).compact }),
        DEFINITION.new(name: :allowed_ext_dirs, input: true,
                       builder: ->(s) { Array(s[:config].fetch("workspace.allowed_external_dirs", [])).compact }),
        DEFINITION.new(name: :allow_ext_writes, input: true,
                       builder: ->(s) { s[:config].fetch("workspace.allow_external_writes", false) || false }),
        # Session scratch root (issue #805): granted to BOTH guardrails below.
        DEFINITION.new(name: :scratch_root, input: true,
                       builder: ->(s) { Rubik::Workspace::ScratchRoot.prepare(config: s[:config], root_dir: s.root_dir) }),
        # The ONE operator-policy guard (security.*) — built BEFORE every
        # consumer below (buffer, mcp, sandbox runner, task manager) so they
        # all share this instance. Live in-place mutation from !allow-cmd /
        # !config (repl/config_wiring.rb) reaches every verification path
        # without restarts.
        DEFINITION.new(
          name: :guard,
          builder: ->(s) { Rubik::Security::Guard.for_config(s[:config], root_dir: s.root_dir) },
          provide: Rubik::Coeffects::GUARD
        ),
        DEFINITION.new(
          name: :buffer_manager,
          builder: lambda do |s|
            Rubik::Buffer::Manager.new(
              root_dir: s.root_dir, additional_roots: s[:extra_roots],
              allowed_external_dirs: s[:allowed_ext_dirs], allow_external_writes: s[:allow_ext_writes],
              event_bus: s[:event_bus], config: s[:config], guard: s[:guard]
            )
          end,
          provide: Rubik::Coeffects::BUFFER_MANAGER,
          after_inject: lambda do |values, parts, injected_buffer|
            next unless injected_buffer

            # Injected-buffer post-wiring runs only on the buffer_manager
            # kwarg route, where Composition did not own the manager's config.
            bm = values.fetch(:buffer_manager)
            (parts.extra_roots || []).each { |r| bm.add_root(r) }
            (parts.allowed_ext_dirs || []).each { |d| bm.add_allowed_dir(d) if bm.respond_to?(:add_allowed_dir) }
            bm.allow_external_writes = parts.allow_ext_writes if bm.respond_to?(:allow_external_writes=)
          end
        ),
        DEFINITION.new(
          name: :snapshot_store,
          builder: lambda do |s|
            # Issue #589/#715: debounced persist; digest-qualified identity, legacy readable.
            slug = Rubik::Storage::Layout.project_slug(s.root_dir, s[:config])
            legacy = Rubik::Storage::Layout.legacy_project_slug(s.root_dir, s[:config])
            Rubik::Buffer::SnapshotStore.new(storage_dir: File.join(s.home_dir, ".rubik", "snapshots", slug),
                                             legacy_storage_dir: legacy && File.join(s.home_dir, ".rubik", "snapshots", legacy),
                                             min_interval: 1.0, max_snapshots: 200).tap(&:load_snapshots)
          end,
          provide: Rubik::Coeffects::SNAPSHOT_STORE
        ),
        DEFINITION.new(
          name: :cache_store,
          builder: ->(s) { Rubik::AST::CacheStore.new(root_dir: s.root_dir, home_dir: s.home_dir) }
        ),
        DEFINITION.new(
          name: :ast_graph,
          # Provided into the context later, by Runtime::ASTService (Shell
          # phase 4) — not by wire_runtime_context.
          builder: ->(_s) { Rubik::AST::Graph.new },
          # Sync load: cache is small (no bodies), symbols instantly
          # available; the expensive walk/extract stays in the background
          # warm-up phase.
          after_inject: lambda do |values, _parts, _injected|
            values.fetch(:ast_graph).load_from_cache(values.fetch(:cache_store))
          end
        ),
        # Provided into the context later, by Runtime::IndexService (Shell
        # phase 4) — not by wire_runtime_context.
        DEFINITION.new(
          name: :context_index,
          builder: lambda do |s|
            includes = Array(s[:config]&.fetch("context.include", [])).compact
            excludes = Array(s[:config]&.fetch("context.exclude", [])).compact
            Rubik::Context::Index.new(
              root_dir: s.root_dir,
              additional_roots: (s[:config].fetch("workspace.auto_index_additional", true) ? s[:extra_roots] : []),
              includes: includes,
              excludes: excludes,
              native: s[:config]&.fetch("tools.native")
            )
          end
        ),
        DEFINITION.new(
          name: :recorder,
          # Absorb (storage.absorb_artifacts, default true): yeni oturumlar
          # storage köküne yazılır — worktree .rubik/'sü temiz kalır; okuma
          # tarafı (Session::Manager) her iki konumu da tarar.
          builder: lambda { |s|
            Rubik::Session::Recorder.new(root_dir: s.root_dir, home_dir: s.home_dir,
                                         sessions_dir: Rubik::Storage::Layout.sessions_dir_for(s.root_dir, s[:config]))
          }
        ),
        DEFINITION.new(
          name: :adapter_registry,
          builder: ->(_s) { Rubik::Adapter::Registry.new },
          provide: Rubik::Coeffects::ADAPTER_REGISTRY
        ),
        DEFINITION.new(name: :llm_registry, builder: ->(s) { Rubik::LLM::Registry.new(s[:config]) }),
        DEFINITION.new(
          name: :router,
          builder: ->(s) { Rubik::LLM::Router.new(config: s[:config], registry: s[:llm_registry]) },
          provide: Rubik::Coeffects::ROUTER
        ),
        # The context owner every later entry wires into; provided to tools by constructor injection, never as a coeffect.
        DEFINITION.new(name: :runtime_manager, builder: ->(_s) { Rubik::Runtime::Manager.new }),
        DEFINITION.new(name: :overlay_storage,
                       builder: ->(s) { Rubik::Runtime::OverlayStorage.new(root_dir: s.root_dir, home_dir: s.home_dir, guard: s[:guard]) }),
        DEFINITION.new(
          name: :lsp_manager,
          builder: ->(s) { Rubik::LSP::Manager.new(config: s[:config], root_dir: s.root_dir) },
          provide: Rubik::Coeffects::LSP_MANAGER,
          after_inject: lambda do |values, _parts, _injected|
            lsp = values.fetch(:lsp_manager)
            values[:runtime_manager]&.context&.on_dispose { lsp&.stop_all }
          end,
          optional: true
        ),
        DEFINITION.new(
          name: :mcp_manager,
          builder: lambda do |s|
            Rubik::MCP::Manager.new(config: s[:config], root_dir: s.root_dir,
                                    runtime_manager: s[:runtime_manager], guard: s[:guard])
          end,
          provide: Rubik::Coeffects::MCP_MANAGER,
          after_inject: lambda do |values, _parts, _injected|
            mcp = values.fetch(:mcp_manager)
            values[:runtime_manager]&.context&.on_dispose { mcp&.stop_all }
          end,
          optional: true
        ),
        DEFINITION.new(
          name: :skill_manager,
          builder: lambda do |s|
            Rubik::Skills::Manager.new(config: s[:config], root_dir: s.root_dir, home_dir: s.home_dir,
                                       runtime_context: s[:runtime_manager].context)
          end,
          provide: Rubik::Coeffects::SKILL_MANAGER,
          optional: true
        ),
        # Provide key differs from the member name: third parties resolve "sandbox" (ctx.require / Coeffects bridge).
        DEFINITION.new(
          name: :sandbox_runner,
          builder: lambda do |s|
            ctx = s[:runtime_manager]&.context
            runner = Rubik::Sandbox::Runner.new(root_dir: s.root_dir, config: s[:config], allowed_external_dirs: s[:allowed_ext_dirs], guard: s[:guard], context: ctx)
            Rubik::Workspace::ScratchRoot.attach(path: s[:scratch_root], buffer: s[:buffer_manager], runner: runner, context: ctx)
            Rubik::Workspace::TempDirBoundary.attach(config: s[:config], buffer: s[:buffer_manager], runner: runner, guard: s[:guard], context: ctx)
            runner
          end,
          provide: Rubik::Coeffects::SANDBOX_RUNNER
        ),
        DEFINITION.new(
          name: :plugin_manager,
          builder: ->(_s) { Rubik::Plugin::Manager.new },
          provide: Rubik::Coeffects::PLUGIN_MANAGER,
          reader: false
        ),
        DEFINITION.new(
          name: :plugin_storage,
          builder: lambda do |s|
            defined?(Rubik::Plugin::Storage) ? Rubik::Plugin::Storage.new(root_dir: s.root_dir, home_dir: s.home_dir) : nil
          end,
          provide: Rubik::Coeffects::PLUGIN_STORAGE,
          provide_from: :parts,
          assign_ivar: false
        ),
        DEFINITION.new(
          name: :task_manager,
          builder: lambda do |s|
            Rubik::Runtime::TaskManager.new(guard: s[:guard], context: s[:runtime_manager].context, root_dir: s.root_dir)
          end,
          provide: Rubik::Coeffects::TASK_MANAGER,
          optional: true
        ),
        DEFINITION.new(
          name: :subagent_supervisor,
          builder: lambda do |s|
            Rubik::Orchestrator::Subagent::Supervisor.new(
              root_context: s[:runtime_manager].context,
              buffer_manager: s[:buffer_manager],
              tool_registry: nil,
              provider: nil,
              router: s[:router],
              config: s[:config],
              root_dir: s.root_dir,
              event_bus: s[:event_bus]
            )
          end,
          provide: Rubik::Coeffects::SUBAGENT_SUPERVISOR,
          optional: true
        ),
        DEFINITION.new(
          name: :init,
          builder: lambda do |s|
            Rubik::Kernel::Init.new(
              context: s[:runtime_manager]&.context,
              dmesg: s[:dmesg],
              dispatcher: s[:dispatcher]
            )
          end,
          provide: Rubik::Coeffects::INIT,
          after_inject: lambda do |values, _parts, _injected|
            init = values.fetch(:init)
            values[:runtime_manager]&.context&.on_dispose { init.stop }
            values[:task_manager].init = init if values[:task_manager].respond_to?(:init=)
            values[:subagent_supervisor].init = init if values[:subagent_supervisor].respond_to?(:init=)
          end
        ),
        # The shell identity itself — provided at wire time, never built.
        DEFINITION.new(name: :shell, parts_member: false, builder: nil, provide: Rubik::Coeffects::SHELL, provide_from: :self),
        # Human interactive dialog — built from shell at wire time (unsatisfied headless).
        DEFINITION.new(name: :ui_dialog, parts_member: false, builder: ->(shell) { Rubik::UI::Dialog.new(shell: shell) },
                       provide: Rubik::Coeffects::UI_DIALOG, provide_from: :wire)
      ].each(&:freeze).freeze

      class << self
        def member_names
          ENTRIES.reject { |e| e.parts_member == false }.map(&:name)
        end

        # Canonical struct is REPL::Composition::Parts; standalone requires derive it from member_names.
        def parts_struct = defined?(Rubik::REPL::Composition::Parts) ? Rubik::REPL::Composition::Parts : Struct.new(*member_names, keyword_init: true)

        def injectable
          ENTRIES.select(&:injectable?)
        end

        def reader_names
          ENTRIES.select(&:expose_reader?).map(&:name)
        end

        def provided
          ENTRIES.select(&:provided?)
        end

        def wire_after_inject(values, parts = nil, injected_buffer: false)
          rm = values[:runtime_manager]
          unless rm&.instance_variable_get(:@_catalog_after_injected)
            rm&.instance_variable_set(:@_catalog_after_injected, true)
            injectable.each { |e| e.after_inject&.call(values, parts, injected_buffer) }
          end
          injectable.find { |e| e.name == :buffer_manager }&.after_inject&.call(values, parts, true) if injected_buffer
        end

        # Construction fold: overrides adopt their entry; run after_build / after_inject.
        def build(scope)
          ENTRIES.each do |entry|
            next if entry.parts_member == false

            scope.store(entry.name, scope.override_for(entry.name) || entry.builder&.call(scope))
            entry.after_build&.call(scope)
          end
          wire_after_inject(scope.built)
          scope.built
        end

        WIRE_READERS = { # explicit shell readers for :ivar provide rows; nil reads parts
          config: :config, event_bus: :event_bus, guard: :guard, buffer_manager: :buffer_manager,
          snapshot_store: :snapshot_store, lsp_manager: :lsp_manager, mcp_manager: :mcp_manager,
          skill_manager: :skill_manager, sandbox_runner: :sandbox_runner, adapter_registry: :adapter_registry,
          plugin_manager: nil, plugin_storage: nil, task_manager: :task_manager,
          subagent_supervisor: :subagent_supervisor, router: :router, dmesg: :dmesg, dispatcher: :dispatcher, init: :init
        }.freeze

        def wire_rows(shell, parts)
          provided.to_h do |entry|
            value = case entry.provide_from
                    when :ivar
                      (r = WIRE_READERS.fetch(entry.name)) ? shell.public_send(r) : parts[entry.name]
                    when :parts then parts.respond_to?(entry.name) ? parts[entry.name] : nil
                    when :self  then shell
                    when :wire  then entry.builder&.call(shell)
                    end
            [entry.provide, value]
          end
        end
      end
    end
  end
end
