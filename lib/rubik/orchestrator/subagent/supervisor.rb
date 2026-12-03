# frozen_string_literal: true

require "monitor"
require_relative "../../errors"
require_relative "../../platform"
require_relative "../task_cancellation"
require_relative "type_registry"
require_relative "profile_snapshot"
require_relative "spawn_transaction"
require_relative "instance"
require_relative "result_archive"
require_relative "execution_reads"
require_relative "task_ownership"
require_relative "waiting"
require_relative "reuse"
require_relative "notices"
require_relative "concurrency_gate"
require_relative "scoped_registry"
require_relative "completion"
require_relative "dependency"
require_relative "messaging"
require_relative "activation"
require_relative "conversation_id"

module Rubik
  module Orchestrator
    module Subagent
      class DepthExceededError < Rubik::Error; end
      class ConcurrencyExceededError < Rubik::Error; end
      # New owned work after task cancellation (issue #125): the owner's token
      # is already cancelled — spawning into it would violate "no pending owned
      # descendant starts after cancellation".
      # Deliberately NOT under Rubik::Error (issue #652): this is the
      # cancellation-refusal control-flow signal, so a future generic
      # `rescue Rubik::Error` catcher must not intercept the spawn refusal.
      class TaskCancelledError < StandardError; end

      # Root Supervisor Agent governing the entire subagent process hierarchy:
      # this class models Linux init's PID-1 supervisory ROLE (parent of the
      # tree, orphan reaper) and is driven by the maestro persona (machine id
      # `agent-0`). Also owns concurrent pool limits and LIFO shutdown (Plan 94).
      class Supervisor
        attr_accessor :tool_registry, :router, :init
        attr_reader :root_context, :type_registry, :instances, :max_depth, :max_concurrency, :default_max_steps,
                    :max_total_steps,
                    :provider_gate, :result_archive

        include RedeploySupervisor
        include ReaperSupervisor
        include CompletionSupervisor
        include DependencySupervisor
        include MessagingSupervisor
        include ActivationSupervisor
        include SpawnSupervisor
        include ExecutionReads
        include TaskOwnershipSupervisor
        include WaitSupervisor

        def initialize(root_context:, buffer_manager: nil, tool_registry: nil,
                       provider: nil, router: nil, config: nil, root_dir: Dir.pwd, event_bus: nil, init: nil)
          @root_context = root_context
          @buffer_manager = buffer_manager
          @tool_registry = tool_registry
          @provider = provider
          @router = router
          @config = config
          @root_dir = root_dir
          @event_bus = event_bus
          @init = init

          @type_registry = TypeRegistry.new(default_context: @root_context)
          @instances = {}
          # Tombstone table (reaped executions) is born here beside its
          # sibling maps — ReaperSupervisor writes it, every reader may
          # assume it is initialized.
          @finished = {}
          @deferred = {}
          @monitor = Monitor.new
          @wait_cond = @monitor.new_cond
          @counter = 0
          @max_depth = (config&.fetch("subagents.max_depth", 2) || 2).to_i
          @max_concurrency = (config&.fetch("subagents.max_concurrency", 10) || 10).to_i
          configured_max_total_steps = config&.fetch("subagents.max_total_steps", Budget::DEFAULT_MAX_TOTAL_STEPS) ||
                                       Budget::DEFAULT_MAX_TOTAL_STEPS
          @max_total_steps = [configured_max_total_steps.to_i, 1].max
          configured_default_steps = config&.fetch("subagents.default_max_steps", Budget::DEFAULT_MAX_STEPS) ||
                                     Budget::DEFAULT_MAX_STEPS
          @default_max_steps = [configured_default_steps.to_i, @max_total_steps].min
          @provider_concurrency = (config&.fetch("subagents.provider_concurrency", 2) || 2).to_i
          @provider_gate = ConcurrencyGate.new(@provider_concurrency)
          # Retained completed-run results (issue #122): session-scoped,
          # redacted, paginated — see ResultArchive.
          @result_archive = ResultArchive.new(config: @config)

          if @event_bus.respond_to?(:subscribe)
            @wake_subscriptions = [
              [Notices::ERROR_PAUSED_EVENT, @event_bus.subscribe(Notices::ERROR_PAUSED_EVENT) { notify_wait! }],
              [Notices::BUDGET_EXHAUSTED_EVENT, @event_bus.subscribe(Notices::BUDGET_EXHAUSTED_EVENT) { notify_wait! }],
              [Notices::COMPLETED_EVENT, @event_bus.subscribe(Notices::COMPLETED_EVENT) { notify_wait! }]
            ]
            if defined?(Notices::QUESTION_EVENT)
              @wake_subscriptions << [Notices::QUESTION_EVENT,
                                      @event_bus.subscribe(Notices::QUESTION_EVENT) { notify_wait! }]
            end
          end

          # Register inverse in root context (maestro hook): drop the wake
          # subscriptions and then unwind the subagent instances (LIFO).
          return unless @root_context.respond_to?(:register_disposable)

          @root_context.register_disposable do
            @event_bus.unsubscribe(*@wake_subscriptions.shift) while @wake_subscriptions&.any?
            shutdown_all
          end
        end

        def get(id) = @monitor.synchronize { @instances[id.to_s] || @finished[id.to_s] || queued_spec(id.to_s) }

        def extend_budget(id, steps = Budget::DEFAULT_GRANT_STEPS)
          inst = get(id)
          return false unless inst.is_a?(Instance)

          res = inst.extend_budget(steps)
          notify_wait! if res
          res
        end

        def resume(id, additional_steps: nil)
          inst = get(id)
          res = inst.respond_to?(:resume!) ? inst.resume!(additional_steps: additional_steps) : false
          notify_wait! if res
          res
        end

        def resume_all
          resumed = @monitor.synchronize do
            @instances.values.select(&:parked?).map do |i|
              i.resume! ? i.id : nil
            end.compact
          end
          notify_wait! unless resumed.empty?
          resumed
        end

        def list(parent_id: nil)
          @monitor.synchronize do
            items = @instances.values + @finished.values + @deferred.values
            items = items.select { |i| i.parent_id == parent_id.to_s } if parent_id
            items.sort_by { |i| i.started_at || Time.at(0) }
          end
        end

        # İki-düzlem adlandırma doktrini (makine "agent-0", persona
        # "maestro"; kök alıcı alias'ları) ConversationId'de yaşar.

        def kill(id, cascade: false)
          cancelled = []
          targets = []
          found = @monitor.synchronize do
            kill_locked(id.to_s, cascade, cancelled, targets)
          end
          # Instance#kill does thread kill, journal IO, context dispose and
          # emit — all OUTSIDE the supervisor monitor (#680). A slow completion
          # subscriber must never stall list/spawn/status behind it.
          outcomes = targets.map(&:kill)
          announce_cancellations(cancelled)
          release_ready!
          notify_wait!
          already = found == :already_finished || outcomes.any? { |o| o == :already_finished }
          already ? :already_finished : found
        end

        def kill_all(parent_id: nil)
          cancelled = []
          targets = []
          @monitor.synchronize do
            # Route through kill_locked (not a bare Instance#kill) so the
            # cascade reaches children and the dependency DAG's queued
            # dependents are cancelled to a fixed point (#553) — otherwise a
            # killed predecessor leaves its dependents stuck in @deferred.
            ids = if parent_id
                    @instances.values.select { |i| i.parent_id == parent_id.to_s }.map(&:id)
                  else
                    @instances.keys + @deferred.keys
                  end
            ids.each { |id| kill_locked(id.to_s, true, cancelled, targets) }
            @deferred.clear if parent_id.nil?
          end
          targets.each(&:kill)
          announce_cancellations(cancelled)
          notify_wait!
        end

        def shutdown_all
          targets = @monitor.synchronize do
            # maestro: orderly LIFO shutdown of all instances — collect under
            # the monitor, unwind their effects outside it (#680).
            instances = @instances.values.reverse
            @instances.clear
            @deferred.clear
            instances
          end
          targets.each do |inst|
            # Shutdown is unconditional teardown: a settled run has no result
            # to protect, so dispose its context instead of skipping it via
            # kill's already-finished guard (#680).
            inst.respond_to?(:settled?) && (inst.settled? || inst.disposed?) ? inst.cleanup : inst.kill
          end
          notify_wait!
        end

        def reap_orphans
          @monitor.synchronize do
            @instances.delete_if { |_k, v| v.disposed? }
          end
          # reap_finished! is a three-pass sweep: its FS probes and tombstone
          # cleanup must run with the supervisor monitor RELEASED (#680 / #595-5).
          reap_finished!
          @monitor.synchronize do
            # Reparent only when the parent is UNKNOWN (not live, not a
            # tombstone, not queued). A completed parent still exists even
            # though active? is false; treating inactivity as death
            # reparented a just-completed child to agent-0, flaking hierarchy
            # assertions and losing the true parent in the tree view
            # (issue #729).
            known = (@instances.keys + @finished.keys + @deferred.keys).to_set
            @instances.each_value do |inst|
              inst.parent_id = ConversationId::ROOT_ID if inst.parent_id != ConversationId::ROOT_ID && !known.include?(inst.parent_id)
            end
          end
        end

        # Dispatched-work view for the goal-completion guard (issue #594):
        # in_flight? units — active? (slot-holding) PLUS :budget_exhausted
        # parked mid-task. Concurrency-slot accounting keeps active_count;
        # the completion guard must not declare a goal achieved while a
        # parked unit still owes a result.
        def dispatched_count
          @monitor.synchronize do
            @instances.values.count(&:in_flight?)
          end
        end

        def active_count
          @monitor.synchronize do
            @instances.values.count(&:active?)
          end
        end

        # Provider-gate occupancy for status surfaces (issue #722).
        def provider_status
          @provider_gate.status
        end

        private

        def validate_concurrency!
          active = @instances.values.count(&:active?)
          return unless active >= @max_concurrency

          raise ConcurrencyExceededError,
                "Max subagent concurrency limit reached (#{@max_concurrency}). Please wait for active subagents to finish or kill idle tasks."
        end

        def validate_depth!(parent_id)
          depth = calculate_depth(parent_id)
          return unless depth >= @max_depth

          raise DepthExceededError,
                "Subagent recursion depth limit exceeded (current depth: #{depth}, max: #{@max_depth}). Nested subagent creation is restricted."
        end

        def calculate_depth(parent_id)
          depth = 0
          curr = parent_id.to_s
          while curr != ConversationId::ROOT_ID && !curr.empty?
            # Finished instances live in the tombstone map; a disposed or
            # unknown parent has no provable lineage. Fail closed instead of
            # treating it as root, which would let a stale parent id bypass
            # the recursion limit after the parent was reaped.
            parent_inst = @instances[curr] || @finished[curr]
            return @max_depth unless parent_inst

            depth += 1
            curr = parent_inst.parent_id
          end
          depth
        end

        def branch_or_inherit_buffer(workspace)
          return @buffer_manager unless workspace == "branch" && @buffer_manager

          Rubik::Buffer::Manager.new(
            root_dir: @buffer_manager.root_dir,
            additional_roots: @buffer_manager.additional_roots,
            allowed_external_dirs: @buffer_manager.allowed_external_dirs,
            allow_external_writes: @buffer_manager.allow_external_writes,
            guard: @buffer_manager.guard,
            config: @buffer_manager.config
          )
        end

        def effective_tool_registry
          @tool_registry || (Rubik::Coeffects.get(@root_context, :tool_registry) if @root_context.respond_to?(:get))
        end

        def resolve_provider_and_model(requested_model)
          req = requested_model.to_s.strip
          if @router
            role = case req.downcase
                   when "flash", "flash_lite", "fast" then :fast
                   when "pro", "advanced" then :advanced
                   else :default
                   end
            begin
              routed = @router.route(task_type: role)
              if routed && routed[:provider]
                is_custom = req.downcase != "inherit" && !req.empty? && !["flash", "flash_lite", "fast", "pro", "advanced"].include?(req.downcase)
                eff_model = is_custom ? req : routed[:model]
                return [routed[:provider], eff_model]
              end
            rescue StandardError => e
              Rubik::Log.warn(:orchestrator, "subagent router failed (#{e.class}: #{e.message}); falling back to default provider")
              nil
            end
          end

          prov = @provider || (Rubik::Coeffects.get(@root_context, Rubik::Coeffects::LLM_CLIENT) if @root_context.respond_to?(:get))
          [prov, req == "inherit" ? nil : req]
        end

        def build_scoped_registry(type_def, child_ctx, buffer)
          ScopedRegistry.build(source_registry: effective_tool_registry, type_def: type_def,
                               child_ctx: child_ctx, buffer: buffer, parent_buffer: @buffer_manager)
        end

        # Storage (rubik://storage FS-DB) KULLANIM ANINDA çözülür — ctor
        # anında snapshot alınamaz: supervisor Composition'da (shell.rb),
        # STORAGE_STORE provide'u ise Phase 4'te (lifecycle.rb) olur; ctor
        # snapshot'ı üretime ölü kod bırakır (review bulgusu 1). Absorb
        # yalnız açık config onayıyla (defaults: true; bare construction
        # legacy kalır).
        def storage_store
          Rubik::Coeffects.get(@root_context, Rubik::Coeffects::STORAGE_STORE) if @root_context.respond_to?(:get)
        end

        def absorb_storage
          store = storage_store
          store && Rubik::Storage::Layout.absorb_artifacts?(@config) ? store : nil
        end
      end
    end
  end
end
