# frozen_string_literal: true

require "json"

module Rubik
  module Session
    class Replayer
      # !replay re-executes recorded input, so only explicitly read-only bang
      # commands may pass. A denylist silently re-ran mutating commands such
      # as !provider set or !session prune --apply.
      READ_ONLY_COMMANDS = [
        "help", "commands", "status", "runtime", "fibers", "agents", "services", "dmesg", "history",
        "diagnostics", "symbols", "outline", "refs", "ast", "providers", "skills", "plugins"
      ].freeze
      READ_ONLY_SUBCOMMANDS = {
        "config" => ["get", "list", "path"],
        "session" => ["list", "info"],
        "model" => ["list"],
        "lsp" => ["status", "servers", "diag", "diagnostics"],
        "mcp" => ["status", "list", "ping"],
        "context" => ["status"],
        "buffer" => ["status"],
        "tasks" => ["list", "status", "logs"],
        "subagents" => ["status"],
        "pruner" => ["status"],
        "storage" => ["status", "list"],
        "workspace" => ["list", "status"]
      }.freeze

      # The recorder's current event vocabulary plus the legacy pair. Only
      # input-shaped events are re-executed; output-shaped ones are still
      # recognized (and reported in replayed_events) so a current-format
      # session is no longer a no-op for `!replay` (issue #562).
      INPUT_EVENT_TYPES = ["input", "command", "prompt", "user_turn", "repl_command"].freeze
      EVENT_TEXT_KEYS = {
        "input" => ["raw", "input", "content"],
        "command" => ["raw", "input", "command"],
        "prompt" => ["raw", "input", "content"],
        "user_turn" => ["content", "text", "raw"],
        "repl_command" => ["command", "raw"],
        "assistant_response" => ["content", "text", "output"],
        "tool_call" => ["tool", "name"],
        "tool_result" => ["tool", "name", "output"]
      }.freeze

      attr_reader :shell, :replayed_events, :skipped_events

      def initialize(shell)
        @shell = shell
        @replayed_events = []
        @skipped_events = []
      end

      def replay_file(session_file_path)
        return false unless File.file?(session_file_path)

        @shell&.instance_variable_set(:@replaying, true)
        File.foreach(session_file_path) do |line|
          next if line.strip.empty?

          event = begin
            JSON.parse(scrub_line(line))
          rescue JSON::ParserError, EncodingError, ArgumentError
            nil
          end
          # A non-object line (null/array/integer) raised a TypeError out of
          # process_event and aborted the whole replay — skip it like an
          # unparseable line (issue #765).
          process_event(event) if event.is_a?(Hash)
        end
        true
      ensure
        @shell&.instance_variable_set(:@replaying, false)
      end

      private

      def process_event(event)
        type = event["type"].to_s
        keys = EVENT_TEXT_KEYS[type]
        return unless keys

        payload = event["payload"]
        cmd_text = if payload.is_a?(Hash)
                     keys.filter_map { |key| payload[key] }.first
                   else
                     payload.to_s
                   end
        return if cmd_text.nil? || cmd_text.to_s.strip.empty?

        input_event = INPUT_EVENT_TYPES.include?(type)
        if input_event && !replay_safe?(cmd_text)
          @skipped_events << { event: event, reason: "[skipped: destructive]" }
        elsif !input_event
          @replayed_events << event
        else
          begin
            @shell.execute_input(cmd_text.to_s)
            @replayed_events << event
          rescue StandardError => e
            # One failing command must not abort the rest of the file. Never
            # log the text: a session line may quote a secret.
            @skipped_events << { event: event, reason: "[skipped: #{e.class}]" }
          end
        end
      end

      # Plain prompts are always replayable; bang commands must be on the
      # read-only list (or carry a read-only subcommand).
      def replay_safe?(cmd_text)
        stripped = cmd_text.to_s.strip
        return true unless stripped.start_with?("!")

        name, sub = stripped.delete_prefix("!").split(/\s+/, 2)
        name = name.to_s.downcase
        return true if READ_ONLY_COMMANDS.include?(name)

        allowed = READ_ONLY_SUBCOMMANDS[name]
        return false unless allowed

        first = sub.to_s.strip.split(/\s+/, 2).first.to_s.downcase
        first.empty? || allowed.include?(first)
      end

      def scrub_line(line)
        text = line.encoding == Encoding::ASCII_8BIT ? line.dup.force_encoding(Encoding::UTF_8) : line
        text.scrub
      end
    end
  end
end
