# frozen_string_literal: true

require "monitor"
require_relative "context"
require_relative "fiber"
require_relative "fiber_ordering"
require_relative "fiber_retry_gate"
require_relative "manager_disposal"

module Rubik
  module Runtime
    class Manager
      include ManagerDisposal

      attr_reader :context, :retry_gate

      def initialize(context = nil)
        @context = context || Context.new
        @fibers = {}
        @monitor = Monitor.new
        # Fiber names whose factory is in flight (reentrant reconcile guard):
        # without it a self-providing factory recurses until SystemStackError.
        @activating = {}
        # Failed-fiber retry budget/backoff (G4): the gate owns the
        # bookkeeping; the manager routes clear/attempt through it.
        @retry_gate = FiberRetryGate.new(@monitor, @context)
        # name -> canonical coeffect keys injected; the reactive surface uses
        # it to deactivate fibers gated on a retracted service (AGENTS.md §5).
        @fiber_deps = {}
        @disposed = false
        # Set for the whole drain (issue #756): registration/provide stay
        # rejected while teardown runs, so a fiber cannot enter the registry
        # after the disposal snapshot and survive the seal.
        @disposing = false
      end

      # Retry-policy aliases keep Manager-facing names stable (G4).
      MAX_FIBER_RETRIES = FiberRetryGate::MAX_RETRIES
      RETRY_BACKOFF_BASE_S = FiberRetryGate::BACKOFF_BASE_S

      def fibers
        @monitor.synchronize { @fibers.dup }
      end

      def disposed?
        @monitor.synchronize { @disposed }
      end

      def register_component(name, inject: [], requires: [], provides: [], config: {}, &factory)
        name_str = name.to_s
        fiber = ComponentFiber.new(name: name_str, inject: inject, requires: requires, provides: provides, config: config, &factory)
        register_fiber(fiber)
      end

      # Monitor is reentrant: register_fiber stores the fiber and activates it
      # OUTSIDE the lock (reconcile_fiber), so backoff sleeps never serialize.
      def register_fiber(fiber)
        deps = Array(fiber.inject).map { |n| n.to_s.downcase }
        previous = @monitor.synchronize do
          raise ContextDisposedError, "Cannot register fiber on a disposed Manager" if @disposed || @disposing

          old = @fibers[fiber.name]
          @fiber_deps.delete(fiber.name) unless deps.empty?
          @fiber_deps[fiber.name] = deps.to_set unless deps.empty?
          @fibers[fiber.name] = fiber
          @retry_gate.clear(fiber.name) # explicit re-registration resets the retry budget
          old
        end
        # Dispose OUTSIDE the monitor: inverses may re-enter the manager (§3.2).
        if previous && !previous.equal?(fiber)
          begin
            previous.dispose!
          rescue StandardError => e
            Rubik::Log.warn(:runtime, "replaced fiber '#{previous.name}' dispose failed: #{e.class}: #{e.message}")
          end
        end
        reconcile_fiber(fiber)
        fiber
      end

      def unregister_component(name)
        name_str = name.to_s
        fiber = detach_fiber(name_str)
        return unless fiber
        return if @monitor.synchronize { @fibers[name_str].equal?(fiber) }

        fiber.dispose!
        nil
      rescue StandardError => e
        Rubik::Log.warn(:runtime, "fiber '#{fiber&.name}' dispose failed: #{e.class}: #{e.message}")
        nil
      end

      # Reactive retraction (AGENTS.md §5, Finding B): unlike Context#unprovide
      # (which removes a service from the coeffect registry without touching
      # dependents), retraction here routes through reconcile_all(changed_service:).
      # Any fiber whose factory injects this coeffect therefore transitions
      # Active->Pending and its partial inverse runs (LIFO via its sub-context),
      # instead of orphaning against a now-stale/coeffect-less context. Re-
      # providing the key afterwards is symmetric to provide: the fiber is
      # reactivated on-demand.
      def unprovide(service_name)
        key = service_name.to_s.downcase
        @monitor.synchronize { @context.unprovide(key) }
        reconcile_all(changed_service: key)
        nil # idempotent no-op returns nil (unprovide has no meaningful return)
      end

      # Reactive provide (AGENTS.md §5): adding a coeffect activates any pending
      # fiber gated on it, and reactivates an active fiber when the SAME service
      # object is re-provided (identity change), so its new instance is injected.
      # Both transitions run reconcile_all(changed_service:) OUTSIDE the monitor.
      def provide(service_name, service)
        @monitor.synchronize do
          raise ContextDisposedError, "Cannot provide service on a disposed Manager" if @disposed || @disposing

          @context.provide(service_name, service)
        end
        # reconcile_all runs OUTSIDE this lock so a failing fiber's backoff sleep
        # never serializes other threads (Finding 3).
        reconcile_all(changed_service: service_name)
      end

      # Detach under the monitor; tear down outside it so a factory inverse cannot invert the lock order.
      def swap_component(name, inject: [], requires: [], provides: [], config: {}, &new_factory)
        name_str = name.to_s
        unregister_component(name_str)
        register_component(name_str, inject: inject, requires: requires, provides: provides, config: config, &new_factory)
      end

      def reconcile_all(changed_service: nil)
        fibers = @monitor.synchronize { @fibers.values.dup }
        sorted_fibers = topological_sort_fibers(fibers)
        sorted_fibers.each do |fiber|
          reconcile_fiber(fiber, changed_service: changed_service)
        end
      end

      def topological_sort_fibers(fibers)
        # Issue #762: cycle detection reads only the declared provides/inject
        # names, never the context — a mutual pair whose keys are supplied
        # from outside (already provided at the root) activated fine at
        # registration but then reported a false cycle on the next
        # reconcile_all and was torn down. The satisfaction predicate drops
        # those edges before the cycle check; the same lookup as
        # ComponentFiber#ready_to_activate? (root-level has?) keeps the two
        # consistent — a fiber with a dropped edge can activate without the
        # provider, so the ordering constraint is genuinely unnecessary.
        sorted, cycled = FiberOrdering.sort(fibers, satisfied: ->(key) { @context.has?(key) })
        handle_fiber_cycle(cycled) unless cycled.empty?
        sorted
      end

      def handle_fiber_cycle(cycle_fibers)
        names = cycle_fibers.map(&:name).join(", ")
        msg = "Dependency cycle detected among fibers: #{names}"
        Rubik::Log.warn(:runtime, msg)
        dmesg = begin
          @context.resolve(Rubik::Coeffects::DMESG)
        rescue StandardError
          nil
        end
        dmesg&.log(:runtime, :err, msg) if dmesg.respond_to?(:log)

        err = StandardError.new(msg)
        @monitor.synchronize do
          cycle_fibers.each { |cf| cf.mark_failed!(err) if cf.respond_to?(:mark_failed!) }
        end
      end

      def reconcile_fiber(fiber, changed_service: nil)
        # pending / active branches activate with the monitor held at depth 1
        # (the factory returns while we still hold it, so nested reconciles see
        # the newest value). The :failed branch defers activation until AFTER
        # the monitor is released so the backoff sleep serializes no one.
        deferred = nil
        @monitor.synchronize do
          # Reentrancy guard: skip fibers whose factory is currently running
          # (nested reconcile from a factory-side provide). The in-flight
          # factory already observes the newest value it provided, so the
          # outer activation converges; a skipped re-run would only recurse.
          return if @activating.key?(fiber.name)

          case fiber.state
          when :pending
            with_activation_marker(fiber) { fiber.activate!(@context) } if fiber.ready_to_activate?(@context)
          when :active
            if !fiber.ready_to_activate?(@context)
              fiber.deactivate!
            elsif changed_service && fiber_depends_on_service?(fiber, changed_service.to_s.downcase)
              with_activation_marker(fiber) { fiber.reactivate!(@context) }
            end
          when :failed
            deferred = fiber if fiber.ready_to_activate?(@context)
          end
        end

        # Monitor is now fully released (depth 0); the deferred retry's backoff
        # sleep therefore runs with no lock held.
        return unless deferred

        @retry_gate.attempt(deferred) do |fiber|
          next unless @fibers[fiber.name].equal?(fiber) && fiber.state != :disposed

          with_activation_marker(fiber) { fiber.activate!(@context) }
        end
      end

      def active_fibers
        @monitor.synchronize { @fibers.values.select { |f| f.state == :active } }
      end

      def pending_fibers
        @monitor.synchronize { @fibers.values.select { |f| f.state == :pending } }
      end

      def failed_fibers
        @monitor.synchronize { @fibers.values.select { |f| f.state == :failed } }
      end

      private

      # Detach a fiber + bookkeeping under the monitor; teardown is deferred.
      def detach_fiber(name_str)
        @monitor.synchronize do
          @fiber_deps.delete(name_str)
          @retry_gate.clear(name_str)
          @fibers.delete(name_str)
        end
      end

      # Marks the fiber while its factory runs so nested reconciles skip it;
      # ensure-based so a raising factory (→ :failed) never wedges the marker.
      def with_activation_marker(fiber)
        @activating[fiber.name] = true
        begin
          yield
        ensure
          @activating.delete(fiber.name)
        end
      end

      # A fiber depends on a changed service when it injects the literal key
      # or a legacy alias of it (Rubik::Coeffects SSOT), so alias-injected
      # fibers react to canonical re-provides instead of holding stale
      # service instances.
      def fiber_depends_on_service?(fiber, changed_key)
        canonical_changed = Rubik::Coeffects.canonical(changed_key)
        fiber.inject.any? { |dep| dep == changed_key || Rubik::Coeffects.canonical(dep) == canonical_changed }
      end
    end
  end
end
