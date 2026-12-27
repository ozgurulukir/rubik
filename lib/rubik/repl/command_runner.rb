# frozen_string_literal: true

require "stringio"
require_relative "../ansi_sanitizer"
require_relative "../log"
require_relative "../provider_key"
require_relative "command_parser"

module Rubik
  module REPL
    # UI-agnostic bang-command runner (issue #1257): parses and dispatches
    # `!` commands through a CommandRegistry against a minimal host, and
    # returns a structured result instead of writing to a terminal. This is
    # the embedder entry point for non-TTY hosts (headless runners,
    # IDE/HTTP integrations) that cannot instantiate REPL::Shell.
    #
    # The runner never references REPL::Shell or Rubik::UI::*; it talks to
    # the host through a small duck-typed protocol:
    #
    # - `interactive?` → truthy when TTY-only commands (registered with
    #   `interactive: true`) may run on this host. A host that cannot offer
    #   a live terminal returns false and those commands resolve to
    #   `:unsupported` without their handler ever being invoked.
    # - `build_context(output)` → the per-dispatch handler context. It must
    #   respond to whatever the invoked handlers use (`out`/`puts` at
    #   minimum); Shell's own adapter returns its CommandContext.
    # - `with_output(io) { ... }` (optional) → runs the block with `io` as
    #   the host's active output stream. Hosts that implement it get true
    #   capture semantics; hosts that don't must return a context whose
    #   output already writes to the IO passed to #run.
    # - `resolve_alias(name)` (optional) → maps a normalized command name
    #   through the host's alias table (Shell resolves plugin aliases).
    #
    # Result shape: { handled:, command:, output:, status:, error: } with
    # status one of :ok, :unknown, :unsupported, :not_command, :error,
    # :interrupted. `error` is a String for :unknown/:unsupported, the
    # exception object for :error/:interrupted (so Shell can re-raise it
    # byte-identically), and nil otherwise. #run never raises for handler
    # failures — embedders inspect the result instead.
    #
    # Honest limitation: the runner supplies dispatch, capture, and the
    # capability guard — not collaborators. Built-in handlers still need
    # their services (buffer_manager, config, router, …) reachable through
    # the host context; embedders either register their own headless
    # commands or wire those collaborators explicitly (e.g. from
    # Composition.build parts) via their host.
    class CommandRunner
      attr_reader :registry, :host

      def initialize(registry:, host:)
        @registry = registry
        @host = host
      end

      # Runs one bang command. `input` is a raw String line or an already
      # parsed CommandParser::ParsedInput. `output` is the capture IO
      # (StringIO by default); on a non-interactive host the captured text
      # is ANSI-stripped so headless consumers never see escape sequences.
      def run(input, output: StringIO.new)
        parsed = input.is_a?(String) ? Rubik::REPL::CommandParser.parse(input) : input
        return result(handled: false, command: nil, output: "", status: :not_command, error: nil) unless command_parsed?(parsed)

        normalized = Rubik::ProviderKey.normalize(parsed.command_name).delete_prefix("!")
        cmd_name = capable?(@host, :resolve_alias) ? @host.resolve_alias(normalized) : normalized
        meta = @registry.lookup(cmd_name)
        return result(handled: false, command: cmd_name, output: "", status: :unknown, error: "Unknown command: !#{cmd_name}") unless meta

        if meta[:interactive] && !interactive_host?
          return result(
            handled: false, command: cmd_name, output: "", status: :unsupported,
            error: "Command !#{cmd_name} requires an interactive TTY and is unavailable in headless mode."
          )
        end

        invoke(meta, parsed, cmd_name, output)
      end

      private

      # A ParsedInput carries an explicit type; duck-typed parsed structs
      # (embedder fakes, test doubles) may expose only command_name/args —
      # those are commands by construction.
      def command_parsed?(parsed)
        return false if parsed.nil?
        return parsed.type == :command if capable?(parsed, :type)

        capable?(parsed, :command_name)
      end

      def interactive_host?
        capable?(@host, :interactive?) && @host.interactive?
      end

      # Single capability-probe seam for the duck-typed host protocol
      # (issue #1027: literal respond_to?(: guards in repl/ are ratcheted
      # because they silently skip mandatory internal verbs — probing an
      # external host's optional capabilities is centralized here instead
      # of scattered across dispatch).
      def capable?(object, capability)
        object.respond_to?(capability)
      end

      def invoke(meta, parsed, cmd_name, output)
        status = :ok
        error = nil
        begin
          if capable?(@host, :with_output)
            @host.with_output(output) { meta[:handler].call(parsed.args, @host.build_context(output)) }
          else
            meta[:handler].call(parsed.args, @host.build_context(output))
          end
        rescue Interrupt => e
          status = :interrupted
          error = e
        rescue StandardError => e
          status = :error
          error = e
          Rubik::Log.warn(:repl, "[rubik] command !#{cmd_name} failed: #{e.class}: #{e.message}")
        end

        text = output.is_a?(StringIO) ? output.string.dup : ""
        text = Rubik::AnsiSanitizer.strip(text) unless interactive_host?
        # handled: a registered command was dispatched (it may still have
        # failed — see status/error); unknown/unsupported/not_command are not.
        result(handled: true, command: cmd_name, output: text, status: status, error: error)
      end

      def result(handled:, command:, output:, status:, error:)
        { handled: handled, command: command, output: output, status: status, error: error }
      end
    end
  end
end
