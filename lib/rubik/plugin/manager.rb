# frozen_string_literal: true

require_relative "../log"
require_relative "../llm/provider_key"
require_relative "requires_dag"

module Rubik
  module Plugin
    class Manager
      attr_reader :registered_plugins, :aliases

      def initialize(logger: Rubik::Log.forwarder(:plugin_manager))
        @logger = logger
        @registered_plugins = []
        @aliases = {}
        @load_path_refs = Hash.new(0)
      end

      def normalize_alias_key(key)
        # Issue #985: ProviderKey.normalize SSOT (Unicode trim/downcase, invalid -> "").
        Rubik::LLM::ProviderKey.normalize(key).delete_prefix("!")
      end

      def register_alias(short_name, full_command)
        norm_short = normalize_alias_key(short_name)
        norm_full = normalize_alias_key(full_command)

        return false if norm_short.empty? || norm_full.empty?

        if resolve_alias(norm_full) == norm_short
          @logger.warn("Circular alias detected for #{short_name} -> #{full_command}")
          return false
        end

        @aliases[norm_short] = norm_full
        true
      end

      def resolve_alias(cmd_name)
        visited = []
        curr = normalize_alias_key(cmd_name)

        while @aliases.key?(curr)
          if visited.include?(curr)
            @logger.warn("Circular alias chain detected: #{visited.join(' -> ')} -> #{curr}")
            break
          end

          if visited.length >= 8
            @logger.warn("Alias chain length exceeded 8 for #{cmd_name}")
            break
          end

          visited << curr
          curr = @aliases[curr]
        end

        curr
      end

      def load_plugin_gem(gem_name, runtime_manager: nil, _context: nil)
        component_name = "plugin_#{gem_name}"
        if runtime_manager
          if runtime_manager.fibers.key?(component_name)
            runtime_manager.unregister_component(component_name)
            @registered_plugins.delete(gem_name)
          end

          runtime_manager.register_component(component_name) do |ctx|
            require gem_name

            ctx.on_dispose do
              Rubik::Plugin::Hooks.on_unload if defined?(Rubik::Plugin::Hooks) && Rubik::Plugin::Hooks.respond_to?(:on_unload)
              @registered_plugins.delete(gem_name)
            end
            @registered_plugins << gem_name unless @registered_plugins.include?(gem_name)
            true
          rescue StandardError => e
            @logger.error("Plugin '#{gem_name}' raised an error during initialization: #{e.message}")
            raise e
          end

          return true
        end

        require gem_name
        @registered_plugins << gem_name unless @registered_plugins.include?(gem_name)
        true
      rescue LoadError => e
        @logger.error("Failed to load plugin '#{gem_name}': #{e.message}")
        # ComponentFiber re-raises LoadError after rollback; the fiber holds
        # the original exception, so registration itself still succeeded.
        return true if runtime_manager&.fibers&.key?(component_name)

        false
      rescue StandardError => e
        @logger.error("Plugin '#{gem_name}' raised an error during initialization: #{e.message}")
        false
      end

      def load_dropin_plugins(runtime_manager:, storage:)
        storage.discover_plugins.each do |plugin_meta|
          content = File.exist?(plugin_meta[:path]) ? File.binread(plugin_meta[:path]) : nil
          next unless verify_plugin_access(plugin_meta, storage: storage, content: content, verb: "Skipping")

          load_plugin_file(plugin_meta, runtime_manager: runtime_manager, content: content, verified: true)
        end
      end

      def load_plugin_file(plugin_meta, runtime_manager:, content: nil, storage: nil, verified: false)
        name = plugin_meta[:name]
        unless verified
          content = File.binread(plugin_meta[:path]) if storage && content.nil? && File.exist?(plugin_meta[:path])
          return false unless verify_plugin_access(plugin_meta, storage: storage, content: content, verb: "Refusing")
        end
        component_name = "plugin_#{name}"

        # If plugin is already running, prepare the replacement first (issue #309).
        # Unloading before prepare would destroy the live plugin if the replacement has a syntax/prepare error.
        already_running = runtime_manager.fibers.key?(component_name)
        previous_def = Rubik::Plugin::Registry.get(name) if already_running
        previous_fiber = runtime_manager.fibers[component_name] if already_running
        was_active = previous_fiber&.state == :active

        definition = prepare_plugin_definition(plugin_meta, content: content)
        return false unless definition

        unload_plugin(name, runtime_manager: runtime_manager) if already_running
        Rubik::Plugin::Registry.register(definition)

        fiber = register_plugin_component(name, definition, plugin_meta, runtime_manager: runtime_manager)
        if fiber.nil? || fiber.state == :failed || (was_active && fiber.state == :pending)
          if already_running && previous_def
            @logger.error("Failed to activate replacement for plugin '#{name}' (state: #{fiber&.state}); rolling back to previous version")
            runtime_manager.unregister_component(component_name)
            restore_previous_plugin(name, previous_def, plugin_meta, runtime_manager: runtime_manager)
          end
          return false
        end

        fiber.state != :failed
      end

      def unload_plugin(name, runtime_manager:)
        component_name = "plugin_#{name}"
        if runtime_manager.fibers.key?(component_name)
          runtime_manager.unregister_component(component_name)
          @registered_plugins.delete(name)
          Rubik::Plugin::Registry.definitions.delete(name.to_s)
          true
        else
          false
        end
      end

      # Reload is transactional (issue #144): discovery, whole-package
      # integrity verification, and definition preparation all happen BEFORE
      # the running component is touched, so a missing, tampered, legacy, or
      # unparseable replacement leaves the old version running. An activation
      # failure then rolls the swap back — ComponentFiber#activate! has
      # already run the failed instance's partial inverses — and re-registers
      # the previous definition so the plugin stays usable.
      #
      # In-flight work: this runtime serializes component lifecycle on the
      # REPL turn boundary (single-threaded), so a reload never interleaves
      # with a tool call; calls after a successful swap hit the new version
      # only, calls after a failed reload hit the restored previous version
      # only — no silent old/new mix.
      def reload_plugin(name, storage:, runtime_manager:)
        target = storage.discover_plugins.find { |p| p[:name] == name.to_s }
        unless target
          @logger.error("Reload of drop-in plugin '#{name}' failed: plugin not found in storage; previous version kept")
          return false
        end

        content = File.exist?(target[:path]) ? File.binread(target[:path]) : nil
        return false unless verify_plugin_access(target, storage: storage, content: content, verb: "Reload refused for", severity: :error)

        component_name = "plugin_#{name}"
        previous = Rubik::Plugin::Registry.get(name)
        previous_fiber = runtime_manager.fibers[component_name]
        was_active = previous_fiber&.state == :active

        definition = prepare_plugin_definition(target, content: content)
        unless definition
          @logger.error("Reload of drop-in plugin '#{name}' failed during preparation; previous version kept")
          return false
        end

        unload_plugin(name, runtime_manager: runtime_manager)
        Rubik::Plugin::Registry.register(definition)
        fiber = register_plugin_component(name, definition, target, runtime_manager: runtime_manager)
        return true if fiber && fiber.state != :failed && (!was_active || fiber.state == :active)

        state_reason = fiber ? fiber.state.to_s : "nil fiber"
        @logger.error("Reload of drop-in plugin '#{name}' failed during activation (ended #{state_reason}); rolling back")
        runtime_manager.unregister_component(component_name)
        restore_previous_plugin(name, previous, target, runtime_manager: runtime_manager)
        false
      end

      private

      def verify_plugin_access(plugin_meta, storage:, content: nil, verb: "Skipping", severity: :warn)
        log = ->(message) { severity == :error ? @logger.error(message) : @logger.warn(message) }
        unless storage
          log.call("#{verb} drop-in plugin '#{plugin_meta[:name]}': storage verifier is required.")
          return false
        end
        if plugin_meta[:scope]&.to_sym == :project && storage.respond_to?(:project_plugins_trusted?) && !storage.project_plugins_trusted?
          log.call("#{verb} drop-in plugin '#{plugin_meta[:name]}': workspace is not trusted.")
          return false
        end
        return true unless storage.verify_integrity(plugin_meta[:path], scope: plugin_meta[:scope], content: content) == :rejected

        log.call("#{verb} drop-in plugin '#{plugin_meta[:name]}' due to integrity check failure.")
        false
      end

      # Prepare phase (issue #144): load the plugin file and validate the
      # definition WITHOUT touching any running component, so a rejected
      # replacement can never cost the old version. Returns the new
      # Definition on success; nil on failure, with the previous registry
      # entry restored and the load-path claim released.
      def prepare_plugin_definition(plugin_meta, content: nil)
        name = plugin_meta[:name]
        path = plugin_meta[:path]
        load_path = plugin_meta[:load_path]

        previous = Rubik::Plugin::Registry.get(name)
        claim_load_path(load_path)

        begin
          if content
            TOPLEVEL_BINDING.eval(content, path)
          else
            load path
          end
        rescue StandardError, ScriptError => e
          @logger.error("Failed to parse drop-in plugin '#{name}': #{e.message}")
          rollback_prepared_definition(name, previous)
          release_load_path(load_path)
          return nil
        end

        definition = Rubik::Plugin::Registry.get(name)
        # Identity check: a re-load that did not run the DSL leaves the
        # PREVIOUS definition parked in the registry — that is "no new
        # definition", not a successful prepare.
        if definition.nil? || definition.equal?(previous)
          @logger.warn("Drop-in plugin '#{name}' did not register via Rubik.plugin DSL.")
          rollback_prepared_definition(name, previous)
          release_load_path(load_path)
          return nil
        end

        # Coeffect DAG validation (Plan 86 D-3): requires: cycles among known
        # plugins are rejected; external coeffect requirements resolve at runtime.
        if cyclic_definition?(name, definition)
          @logger.error("Drop-in plugin '#{name}' has a cyclic requires: dependency: #{definition.requires.join(' -> ')}")
          rollback_prepared_definition(name, previous)
          release_load_path(load_path)
          return nil
        end

        release_load_path(load_path)
        definition
      end

      # Sound rollback of a failed prepare: the previous definition (when one
      # existed) goes back into the registry; otherwise the failed load leaves
      # no trace.
      def rollback_prepared_definition(name, previous)
        previous ? Rubik::Plugin::Registry.register(previous) : Rubik::Plugin::Registry.definitions.delete(name.to_s)
      end

      def cyclic_definition?(name, definition)
        return false if definition.requires.nil? || definition.requires.empty?

        # Build the current requires map from all registered definitions
        requires_map = {}
        Rubik::Plugin::Registry.definitions.each do |plugin_name, plugin_def|
          requires_map[plugin_name] = plugin_def.requires if plugin_def.requires && !plugin_def.requires.empty?
        end
        # Include the new plugin's requirements
        requires_map[name] = definition.requires
        RequiresDag.cyclic?(requires_map)
      end

      # Activation phase: register the definition as a runtime component. The
      # Each activation owns its own load-path claim and paired inverse.
      # Pending fibers own none, and reactivation acquires a fresh claim.
      def register_plugin_component(name, definition, plugin_meta, runtime_manager:)
        load_path = plugin_meta[:load_path]
        runtime_manager.register_component("plugin_#{name}", inject: definition.inject, requires: definition.requires) do |ctx|
          claim_load_path(load_path)
          ctx.on_dispose do
            release_load_path(load_path)
            @registered_plugins.delete(name)
          end
          definition.factory_block&.call(ctx)
          @registered_plugins << name unless @registered_plugins.include?(name)
          true
        end
      rescue StandardError => e
        @logger.error("Failed to register drop-in plugin '#{name}': #{e.class}: #{e.message}")
        nil
      end

      # Roll back a failed activation swap: drop the failed replacement's
      # definition, then re-register the previous definition (when one
      # existed) so the plugin stays usable. The caller has already disposed
      # the failed fiber, so the name is free to re-register.
      def restore_previous_plugin(name, previous, plugin_meta, runtime_manager:)
        Rubik::Plugin::Registry.definitions.delete(name.to_s)
        return false unless previous

        Rubik::Plugin::Registry.register(previous)
        fiber = register_plugin_component(name, previous, plugin_meta, runtime_manager: runtime_manager)
        unless fiber && fiber.state != :failed
          @logger.error("Reload of drop-in plugin '#{name}': previous version could not be restored")
          return false
        end

        @logger.warn("Reload of drop-in plugin '#{name}': previous version restored after failed activation")
        true
      end

      def claim_load_path(path)
        return unless path

        $LOAD_PATH.unshift(path) unless $LOAD_PATH.include?(path)
        @load_path_refs[path] += 1
      end

      # Only drop from $LOAD_PATH when the last sibling reference releases.
      def release_load_path(path)
        return unless path

        @load_path_refs[path] -= 1
        return unless @load_path_refs[path] <= 0

        $LOAD_PATH.delete(path)
        @load_path_refs.delete(path)
      end
    end
  end
end
