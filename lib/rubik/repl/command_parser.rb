# frozen_string_literal: true

require "shellwords"

module Rubik
  module REPL
    class CommandParser
      ParsedInput = Struct.new(:type, :command_name, :args, :raw, keyword_init: true)

      def self.parse(input)
        new.parse(input)
      end

      def parse(input)
        raw_text = input.to_s.strip
        return ParsedInput.new(type: :empty, raw: raw_text) if raw_text.empty?

        if raw_text.start_with?("!")
          parse_command(raw_text)
        else
          ParsedInput.new(type: :prompt, raw: raw_text)
        end
      end

      # Issue #755: pasted blocks arrive joined with newlines and #parse
      # inspects only the first character, so the whole block would ride ONE
      # command turn with every following line as an argument of the first
      # command ("!sh a / !sh b" -> a single `sh a !sh b` call). The input
      # loop classifies multi-line input with the helpers below before
      # dispatching; #parse itself stays single-turn.

      # Non-empty stripped lines of a (possibly pasted) block.
      def self.command_block_lines(text)
        text.to_s.split("\n").map(&:strip).reject(&:empty?)
      end

      # True when the block carries multiple lines and EVERY one of them is a
      # bang command — such a block must be dispatched line by line, never
      # joined. Same predicate #parse uses (strip + leading "!"), so the two
      # cannot disagree.
      def self.bang_command_block?(text)
        lines = command_block_lines(text)
        lines.size > 1 && lines.all? { |line| line.start_with?("!") }
      end

      # True for a bang-FIRST block that also carries non-command lines: it
      # can neither run as one command (the prose becomes arguments) nor be
      # dispatched line by line (the prose would fire prompt turns), so the
      # input loop refuses it outright.
      def self.bang_mixed_block?(text)
        lines = command_block_lines(text)
        lines.size > 1 && lines.first.start_with?("!") && lines.any? { |line| !line.start_with?("!") }
      end

      def parse_args(arg_string)
        Shellwords.split(arg_string.to_s)
      rescue ArgumentError
        arg_string.to_s.split
      end

      private

      def parse_command(text)
        parts = text[1..].strip.split(/\s+/, 2)
        cmd_name = parts[0] ? parts[0].downcase : ""
        arg_str = parts[1] || ""
        args = parse_args(arg_str)

        ParsedInput.new(
          type: :command,
          command_name: cmd_name,
          args: args,
          raw: text
        )
      end
    end
  end
end
