# frozen_string_literal: true

module Rubik
  module Buffer
    # Per-subagent view over a shared Buffer::Manager (incident 2026-12-06).
    #
    # When multiple "inherit" subagents share the root Buffer::Manager, mutating
    # `manager.staging_scope=` on the shared instance races across concurrent
    # agents and leaves the root manager polluted after they finish. ScopedView
    # binds one fixed `scope` token to the tool boundary instead:
    # - `write` routes through `Manager#write_for_scope`
    # - `dirty?` / `apply!` restrict unscoped calls to this `scope`
    # - all read/inspection methods delegate directly to the underlying manager
    class ScopedView
      attr_reader :manager, :scope

      def initialize(manager, scope:)
        @manager = manager
        @scope = scope
      end

      def write(path, content)
        @manager.write_for_scope(path, content, @scope)
      end

      def dirty?(path = nil)
        return @manager.dirty?(path) if path

        @manager.dirty?(scope: @scope)
      end

      def apply!(target_paths = nil, policy: nil)
        @manager.apply!(target_paths, policy: policy, scope: @scope)
      end

      def method_missing(name, ...)
        return super unless @manager.respond_to?(name)

        @manager.public_send(name, ...)
      end

      def respond_to_missing?(name, include_private = false)
        @manager.respond_to?(name, include_private) || super
      end
    end
  end
end
