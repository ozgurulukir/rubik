# frozen_string_literal: true

# UnsynthesizeTool: the delete twin of the synthesize pair (Plan 54 D-3 kept
# synthesis.rb as the write side; this extraction keeps every builtin domain
# file under the 350-line architectural guard while the builtin count grew).
# Deletes a previously synthesized command or tool from both the live registry
# and disk (project or global scope), restoring the previous value on context
# dispose (revertible inverse, AGENTS.md §1.A).

require_relative "../base"
require_relative "../output"
require_relative "../../runtime/context"
require_relative "../../runtime/overlay_storage"
require_relative "../../llm/provider_key"

module Rubik
  module Tools
    class UnsynthesizeTool < BaseTool
      DECLARATION = Declaration.new(
        name: "unsynthesize", aliases: ["delete_tool", "delete_command", "remove_tool", "remove_command"],
        description: "Delete a previously synthesized command or tool from both the live registry and disk (project or global scope)",
        risk: :write, maestro_blocked: false, # self-evolution plane (TOOLS.md maestro policy)
        params_schema: {
          type: "object",
          properties: {
            name: { type: "string", description: "Name of the command (without '!') or tool to delete" },
            kind: { type: "string", enum: ["command", "tool"], description: "Whether to delete a command or a tool" },
            scope: { type: "string", enum: ["session", "project", "global"],
                     description: "Storage scope: session (live only), project (.rubik/...), global (~/.rubik/...)" }
          },
          required: ["name", "kind"]
        }
      )
      def initialize(shell = nil, tool_registry = nil, overlay_storage = nil, legacy_runtime_manager = nil, runtime_manager: nil)
        super(DECLARATION)
        @shell = shell
        @tool_registry = tool_registry
        @overlay_storage = overlay_storage || Rubik::Runtime::OverlayStorage.new
        @runtime_manager = runtime_manager || legacy_runtime_manager
      end

      def rebind_to(ctx)
        resolved_reg = if ctx.respond_to?(:get)
                         ctx.get(Rubik::Coeffects::TOOL_REGISTRY) || ctx.get("tool_registry")
                       elsif ctx.respond_to?(:[])
                         ctx["tool_registry"]
                       end

        # The plane's registry wins even when it is this very instance (the
        # ScopedRegistry already provided it): creating a fresh Registry here
        # would swap a live toolbelt for an empty one.
        new_registry = if resolved_reg
                         resolved_reg
                       elsif ctx.respond_to?(:provide)
                         scoped = Rubik::Tools::Registry.new(coeffect_ctx: ctx)
                         ctx.provide(Rubik::Coeffects::TOOL_REGISTRY, scoped)
                         scoped
                       else
                         Rubik::Tools::Registry.new
                       end

        new_runtime_manager = if ctx.is_a?(Rubik::Runtime::Context)
                                Struct.new(:context).new(ctx)
                              elsif ctx.respond_to?(:context)
                                ctx
                              elsif ctx.respond_to?(:get) && ctx.get("runtime_manager")
                                ctx.get("runtime_manager")
                              else
                                @runtime_manager
                              end

        self.class.new(
          @shell,
          new_registry,
          @overlay_storage,
          runtime_manager: new_runtime_manager
        )
      end

      def execute(args = {})
        # One canonical spelling, mirroring SynthesizeCommandTool (Issue #985: ProviderKey.normalize).
        name = Rubik::LLM::ProviderKey.normalize(args["name"] || args[:name]).delete_prefix("!")
        kind = (args["kind"] || args[:kind]).to_s.downcase.to_sym
        scope = (args["scope"] || args[:scope] || "session").to_s.downcase.to_sym

        return ToolOutput.error("Name cannot be empty") if name.empty?
        return ToolOutput.error("kind must be 'command' or 'tool'") unless [:command, :tool].include?(kind)
        return ToolOutput.error("Invalid scope '#{scope}' — must be session, project or global.") unless [:session, :project, :global].include?(scope)

        kind == :command ? delete_command(name, scope) : delete_tool(name, scope)
      end

      private

      def delete_command(name, scope)
        clean = Rubik::LLM::ProviderKey.normalize(name).delete_prefix("!")
        previous_meta = @shell&.commands&.[](clean)

        # Fail-closed: never unsynthesize a built-in command (custom: false).
        # Symmetric with the synthesize twin's refusal to shadow built-ins.
        return ToolOutput.error("Cannot delete built-in command '!#{clean}'") if previous_meta && previous_meta[:custom] == false

        # Nothing live and nothing on disk means the delete would be a no-op;
        # reporting success there is a lie the model will act on.
        return ToolOutput.error("Nothing to delete: command '!#{clean}' is not registered [scope: #{scope}].") unless previous_meta || overlay_present?(:command, clean, scope)

        # Disk first (AGENTS.md §1.A): a failed delete must leave the live
        # registration intact rather than orphaning it for the whole session.
        if [:project, :global].include?(scope)
          res = @overlay_storage.delete_command(name, scope: scope)
          return ToolOutput.error("Failed to delete command from disk: #{res[:error]}") unless res[:ok]
        end

        @shell&.unregister_command(clean)

        # Revertible inverse (AGENTS.md §1.A): restore the previous command on
        # dispose if one existed before deletion.
        with_restore_inverse do
          if previous_meta
            @shell.register_command(clean, description: previous_meta[:description],
                                           custom: previous_meta[:custom], audience: previous_meta[:audience],
                                    &previous_meta[:handler])
          end
        end

        "Successfully deleted command '!#{clean}' [scope: #{scope}]."
      end

      def delete_tool(name, scope)
        clean = name.to_s.downcase.gsub(/[^a-z0-9_]/, "_")

        # Fail-closed: never unsynthesize a built-in tool. Symmetric with the
        # synthesize twin's refusal to shadow built-ins.
        return ToolOutput.error("Cannot delete built-in tool '#{clean}'") if @tool_registry&.origin(clean) == :builtin

        previous_tool = @tool_registry&.get(clean)
        previous_origin = previous_tool ? @tool_registry.origin(clean) : nil

        # Same no-op guard as delete_command: a name absent from both the
        # live registry and the requested scope's disk overlay.
        return ToolOutput.error("Nothing to delete: tool '#{clean}' is not registered [scope: #{scope}].") unless previous_tool || overlay_present?(:tool, clean, scope)

        # Disk first: match delete_command so a failed disk delete never
        # removes a still-live tool from the registry.
        if [:project, :global].include?(scope)
          res = @overlay_storage.delete_tool(name, scope: scope)
          return ToolOutput.error("Failed to delete tool from disk: #{res[:error]}") unless res[:ok]
        end

        @tool_registry&.unregister(clean)

        # Revertible inverse (AGENTS.md §1.A): restore the previous tool on dispose.
        with_restore_inverse do
          @tool_registry.swap(clean, previous_tool, origin: previous_origin || :overlay) if previous_tool
        end

        "Successfully deleted tool '#{clean}' [scope: #{scope}]."
      end

      # Whether the requested scope already holds a disk artifact for this
      # name. Session scope is live-only by definition.
      def overlay_present?(kind, clean, scope)
        return false unless [:project, :global].include?(scope)

        dir = overlay_dir_for(kind, scope)
        return false unless dir

        File.file?(File.join(dir, overlay_filename(kind, clean)))
      end

      # Explicit (scope, kind) -> overlay-storage directory mapping; the
      # method names are statically known, so no computed-name dispatch.
      def overlay_dir_for(kind, scope)
        case [scope, kind]
        when [:project, :command] then @overlay_storage.project_commands_dir
        when [:global, :command] then @overlay_storage.global_commands_dir
        when [:project, :tool] then @overlay_storage.project_tools_dir
        when [:global, :tool] then @overlay_storage.global_tools_dir
        end
      end

      # Filename the overlay store will write for this kind/name pair
      # (mirrors OverlayStorage's Kind normalize_name + filename_for).
      def overlay_filename(kind, clean)
        normalized = if kind == :command
                       clean.gsub(/[^a-z0-9_:]/, "_").gsub(":", "_")
                     else
                       clean.gsub(/[^a-z0-9_]/, "_")
                     end
        "#{normalized}.rb"
      end

      # One inverse-registration seam for both kinds; no inverse is needed on
      # the disk-failure path because no live state was mutated there.
      def with_restore_inverse(&)
        ctx = @runtime_manager&.context
        return unless ctx.is_a?(Rubik::Runtime::Context)

        ctx.on_dispose(&)
      end
    end
  end
end
