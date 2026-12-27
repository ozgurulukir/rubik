# frozen_string_literal: true

require_relative "../provider_key"

module Rubik
  module REPL
    # UI-agnostic bang-command registry (issue #1257): the single source of
    # truth for command registrations, shared by the interactive
    # Rubik::REPL::Shell and by non-TTY embedders driving CommandRunner.
    #
    # This class is deliberately standalone: it requires only the
    # ProviderKey core leaf and never references REPL::Shell or Rubik::UI::*,
    # so an embedder can `require "rubik/repl/command_registry"` without
    # pulling the interactive shell (or any TTY code) into the process.
    # Registration semantics (name normalization, custom-over-builtin
    # refusal, audience validation) are identical to the ones Shell used to
    # inline; Shell#register_command now delegates here.
    #
    # Entry shape: { description:, usage:, handler:, custom:, audience:,
    # interactive: }. `audience` (:human/:agent/:both) is the agent-
    # visibility axis; `interactive` is the orthogonal TTY-capability axis —
    # true marks commands that need a live terminal (wizards, paste mode,
    # session replay, UI-refresh toggles) and must not run on a headless
    # host. The two axes are deliberately independent: several headless-safe
    # commands are :human-only for the agent tool path, and vice versa.
    class CommandRegistry
      AUDIENCES = { human: :human, agent: :agent, both: :both }.freeze

      # The live entries hash, keyed by normalized command name. Exposed
      # (not copied) because Shell#commands historically returned the live
      # hash and synthesis/unsynthesis rollback reads handler identity out
      # of it; embedders must treat it as read-only.
      attr_reader :entries

      def initialize
        @entries = {}
      end

      # Registers a bang command. Returns true on success; a custom command
      # never replaces a built-in (returns false, existing entry kept).
      # Raises ArgumentError on an invalid audience or interactive flag.
      def register_command(name, description:, usage: nil, custom: false, audience: nil, interactive: false, &handler)
        # Issue #985: ProviderKey.normalize — padded spellings register
        # under the same key dispatch looks up; invalid counts as "".
        key = normalize_name(name)
        return false if custom && @entries.key?(key) && !@entries[key][:custom]

        resolved = AUDIENCES.fetch(audience || (custom ? :both : :human)) do
          raise ArgumentError, "invalid audience: #{audience.inspect}"
        end
        raise ArgumentError, "invalid interactive: #{interactive.inspect}" unless [true, false].include?(interactive)

        @entries[key] = {
          description: description, usage: usage, handler: handler,
          custom: custom, audience: resolved, interactive: interactive
        }
        true
      end

      # Removes a command by (normalized) name; returns the removed entry
      # or nil, matching the delete semantics Shell exposed historically.
      def unregister_command(name)
        @entries.delete(normalize_name(name))
      end

      # Normalized lookup: accepts "status", "!status", or padded spellings.
      def lookup(name)
        @entries[normalize_name(name)]
      end
      alias [] lookup

      def key?(name)
        @entries.key?(normalize_name(name))
      end

      def names
        @entries.keys
      end

      def size
        @entries.size
      end

      def empty?
        @entries.empty?
      end

      # A shallow copy of the live entries (use #entries for the live view).
      def to_h
        @entries.dup
      end

      private

      def normalize_name(name)
        Rubik::ProviderKey.normalize(name).delete_prefix("!")
      end
    end
  end
end
