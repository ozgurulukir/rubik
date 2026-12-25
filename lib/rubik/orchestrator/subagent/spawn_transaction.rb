# frozen_string_literal: true

require_relative "../../errors"
require_relative "../../config_reader"
require_relative "../../workspace_mode"

module Rubik
  module Orchestrator
    module Subagent
      # Owns the transactional boundary for one subagent spawn. Kept separate
      # from the root supervisor's query and lifecycle APIs.
      module SpawnSupervisor
        RESERVED_ROLE_PROFILES = {
          "vakanüvis distiller" => "vakanuvis",
          "context pruner" => "pruner"
        }.freeze

        VALID_WORKSPACES = Rubik::WorkspaceMode::VALID

        CHILD_CONTEXT_COEFFECTS = [
          Rubik::Coeffects::SUBAGENT_QUESTION_ASKER,
          Rubik::Coeffects::SUBAGENT_SENDER_ID,
          Rubik::Coeffects::TASK_CANCELLATION
        ].freeze

        # Start-gate release failure (issue #448): the worker start gate
        # could not be released after a deferred activation — the spawn
        # transaction rolls the instance back. Typed under Rubik::Error so
        # callers can distinguish it from ordinary RuntimeError noise.
        class StartGateReleaseError < Rubik::Error; end

        def spawn(role:, prompt:, type_name: "research", system_prompt: nil,
                  parent_id: ConversationId::ROOT_ID, workspace: "inherit", model: "inherit",
                  max_steps: nil, provider: nil, depends_on: nil, reserved_id: nil, owner: nil)
          role_str, prompt_str = validate_spawn_args!(role, prompt)
          workspace_str = normalize_workspace!(workspace)

          # Issue #125: the owner's task was cancelled — refuse before any
          # reservation, slot or context work happens.
          refute_cancelled_owner!(owner)

          # Bağımlı spec doğrudan spawn edilmez: kuyruğa girer (FS/SS
          # kısıtı), bırakma süpürmesi gerçek koreografiyi oynatır.
          if depends_on
            return spawn_batch([{ role: role_str, prompt: prompt_str, type_name: type_name,
                                  system_prompt: system_prompt, parent_id: parent_id, workspace: workspace_str,
                                  model: model, max_steps: max_steps, provider: provider, depends_on: depends_on }],
                               owner: owner).first[1]
          end

          # Sweep grace-expired and overflow settled instances outside the
          # supervisor monitor so terminated subagents cannot accumulate full
          # history indefinitely across long sessions (issue #1115).
          prune_settled_instances_on_spawn!

          activation_init = nil
          generated_id = nil
          subagent_id = nil
          child_ctx = nil
          inst = nil
          failure = nil
          # Critical section: validation, id reservation and registration only.
          # The blocking start-gate wait, journal append and rollback join run
          # OUTSIDE the monitor (#680) so list/status/sibling spawns never stall.
          ready = @monitor.synchronize do
            validate_concurrency!
            validate_depth!(parent_id)

            profile_snapshot = resolve_profile_snapshot(type_name: type_name, role: role_str,
                                                        system_prompt: system_prompt)
            # A profile update must not redirect rollback to a newly provided
            # init supervisor after this spawn registered its unit.
            activation_init = init_for_activation
            # Transcript persistence needs the full custom prompt, whereas an
            # unchanged built-in prompt can be reconstructed from its type.
            prompt_reconstructible = system_prompt.to_s.strip.empty? && !profile_snapshot.custom_prompt

            subagent_id, generated_id = reserve_subagent_id!(reserved_id)

            begin
              child_ctx = extend_root_context!(:spawn)
              inst = build_subagent_instance(
                subagent_id: subagent_id, parent_id: parent_id, role_str: role_str, prompt_str: prompt_str,
                profile_snapshot: profile_snapshot, workspace: workspace_str, model: model, max_steps: max_steps,
                provider: provider, owner: owner, prompt_reconstructible: prompt_reconstructible,
                child_ctx: child_ctx
              )
              @instances[subagent_id] = inst
              # Activation only ARMS the worker (start_async defers the gate);
              # release_start! below does the ready.wait + journal append.
              activate_instance!(inst, child_ctx: child_ctx, owner_token: owner,
                                       init_supervisor: activation_init, defer_start: true)
              true
            rescue StandardError => e
              failure = e
              rollback_spawn_registry!(subagent_id: subagent_id, inst: inst, generated_id: generated_id)
              false
            end
          end

          unless ready
            rollback_spawn_effects!(inst: inst, child_ctx: child_ctx, init_supervisor: activation_init)
            raise failure
          end

          begin
            raise StartGateReleaseError, "Subagent worker start gate could not be released." unless inst.release_start!
          rescue StandardError
            @monitor.synchronize do
              rollback_spawn_registry!(subagent_id: subagent_id, inst: inst, generated_id: generated_id)
            end
            rollback_spawn_effects!(inst: inst, child_ctx: child_ctx, init_supervisor: activation_init)
            raise
          end

          # SS bırakma kancası: yeni başlayan instance, onu bekleyen kuyruk
          # spesifikasyonlarını serbest bırakır (kilit DIŞINDA — emit kuralı).
          begin
            release_ready!
          rescue StandardError => e
            Rubik::Log.warn(:orchestrator, "subagent dependency release failed after successful spawn (#{e.class}: #{e.message})")
          end
          inst
        end

        private

        def validate_spawn_args!(role, prompt)
          role_str = role.to_s.strip
          prompt_str = prompt.to_s.strip
          raise ArgumentError, "Subagent role cannot be empty" if role_str.empty?
          raise ArgumentError, "Subagent prompt cannot be empty" if prompt_str.empty?

          [role_str, prompt_str]
        end

        def normalize_workspace!(workspace)
          value = (workspace || Rubik::WorkspaceMode::DEFAULT).to_s.downcase.strip
          unless VALID_WORKSPACES.include?(value)
            raise ArgumentError, "Unknown subagent workspace '#{workspace}' " \
                                 "(expected one of: #{VALID_WORKSPACES.join(', ')})"
          end

          value
        end

        def reserve_subagent_id!(reserved_id)
          # Queued specs already reserved this id; fresh spawns reserve the
          # next sequence number here and return it if activation rolls back.
          generated_id = reserved_id.nil?
          subagent_id = generated_id ? "subagent-#{@counter + 1}" : reserved_id.to_s
          id_in_use = @instances.key?(subagent_id) || @finished.key?(subagent_id)
          raise ArgumentError, "Subagent id '#{subagent_id}' is already in use." if id_in_use

          @counter += 1 if generated_id
          [subagent_id, generated_id]
        end

        def build_subagent_instance(subagent_id:, parent_id:, role_str:, prompt_str:,
                                    profile_snapshot:, workspace:, model:, max_steps:,
                                    provider:, owner:, prompt_reconstructible:, child_ctx:)
          # Issue #828: the instance id scopes the branch manager's snapshot
          # store (crash-durable apply artifacts live per instance).
          effective_buffer = branch_or_inherit_buffer(workspace, instance_id: subagent_id)
          # Workspace "inherit" shares the ROOT manager object by design; a
          # ScopedView binds this agent's fixed scope token at the tool
          # boundary without mutating the shared manager (incident 2026-12-06).
          buffer_scope = "subagent:#{subagent_id}"
          scoped_registry = build_scoped_registry(profile_snapshot, child_ctx, effective_buffer,
                                                  buffer_scope: buffer_scope)
          prov, effective_model = resolve_provider_and_model(model)
          prov = provider if provider

          context_limit = Rubik::Config.get(@config, "context.max_tokens", 32_768)
          effective_steps = Budget.normalize_max_steps(max_steps, default: @default_max_steps)
          child_config = if @config.is_a?(Rubik::Config)
                           @config.extend(
                             "agent.max_steps" => effective_steps,
                             "context.max_tokens" => context_limit
                           )
                         else
                           @config
                         end
          child_ctx.provide(Rubik::Coeffects::CONFIG, child_config) if child_ctx.respond_to?(:provide) && defined?(Rubik::Coeffects::CONFIG)

          Instance.new(
            id: subagent_id, parent_id: parent_id, role: role_str, type_name: profile_snapshot.name,
            prompt: prompt_str, system_prompt: profile_snapshot.effective_system_prompt, workspace: workspace,
            model: effective_model, context: child_ctx, tool_registry: scoped_registry,
            provider: prov, buffer_manager: effective_buffer, max_steps: effective_steps,
            provider_gate: @provider_gate, root_dir: @root_dir, config: child_config,
            context_limit: context_limit, event_bus: @event_bus,
            transcript_storage: absorb_storage, owner_task: owner,
            prompt_reconstructible: prompt_reconstructible, profile_snapshot: profile_snapshot,
            buffer_scope: buffer_scope
          )
        end

        def resolve_profile_snapshot(type_name:, role:, system_prompt:)
          reserved_name = RESERVED_ROLE_PROFILES[role.to_s.downcase.strip]
          if reserved_name
            requested = type_name.to_s.downcase.strip
            unless requested.empty? || requested == "research" || requested == reserved_name
              raise ReservedProfileError,
                    "Reserved subagent role '#{role}' must use built-in archetype '#{reserved_name}', not '#{requested}'."
            end

            type_def = @type_registry.builtins.find { |candidate| candidate.name.to_s.downcase == reserved_name }
            unless type_def
              raise ReservedProfileError,
                    "Reserved subagent role '#{role}' requires built-in archetype '#{reserved_name}', which is unavailable."
            end

            if !system_prompt.to_s.strip.empty? && system_prompt.to_s != type_def.system_prompt.to_s
              raise ReservedProfileError, "Reserved subagent role '#{role}' cannot override its built-in system prompt."
            end

            effective_prompt = type_def.system_prompt
          else
            requested = type_name.to_s.strip
            requested = "research" if requested.empty?
            type_def = @type_registry.get(requested)
            raise ArgumentError, "Unknown subagent archetype '#{type_name}' (no such type is registered)." unless type_def

            effective_prompt = system_prompt.nil? ? type_def.system_prompt : system_prompt
          end

          snapshot = ProfileSnapshot.capture(type_def, effective_system_prompt: effective_prompt)
          missing = snapshot.requires.reject do |name|
            CHILD_CONTEXT_COEFFECTS.include?(name) || !Rubik::Coeffects.get(@root_context, name).nil?
          end
          raise UnsatisfiedCoeffectsError.new(snapshot.name, missing) unless missing.empty?

          snapshot
        end

        # Registry/counter cleanup is monitor-guarded (callers already hold it
        # on the spawn-failure path); the blocking thread join + context
        # disposal run outside it (#680).
        def rollback_spawn_registry!(subagent_id:, inst:, generated_id:)
          @instances.delete(subagent_id) if inst && @instances[subagent_id].equal?(inst)
          @counter -= 1 if generated_id && subagent_id == "subagent-#{@counter}"
        end

        def prune_settled_instances_on_spawn!
          return unless respond_to?(:reap_finished!)

          reap_finished!
          limit = [tombstone_limit, 1].max
          excess_ids = @monitor.synchronize do
            settled = @instances.values.select { |i| i.respond_to?(:terminal_and_settled?) && i.terminal_and_settled? }
            next [] if settled.size <= limit

            settled.sort_by { |i| i.ended_at || Time.at(0) }.first(settled.size - limit).map(&:id)
          end
          reap_finished!(force: true, only_ids: excess_ids) unless excess_ids.empty?
        rescue StandardError => e
          Rubik::Log.warn(:orchestrator, "subagent finished-instance sweep on spawn failed (#{e.class}: #{e.message})")
        end

        def rollback_spawn_effects!(inst:, child_ctx:, init_supervisor:)
          begin
            inst&.abort_start!
          rescue StandardError => e
            Rubik::Log.warn(:orchestrator, "subagent spawn thread rollback failed (#{e.class}: #{e.message})")
          end

          begin
            init_supervisor&.unregister(inst.unit) if inst&.unit
          rescue StandardError => e
            Rubik::Log.warn(:orchestrator, "subagent kernel unit rollback failed (#{e.class}: #{e.message})")
          end

          begin
            child_ctx&.dispose
          rescue StandardError => e
            Rubik::Log.warn(:orchestrator, "subagent context rollback failed (#{e.class}: #{e.message})")
          end
        end
      end
    end
  end
end
