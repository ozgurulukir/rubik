# frozen_string_literal: true

require "shellwords"
require_relative "../llm/provider_key"
require_relative "../llm/tool_call_id"

module Rubik
  module REPL
    class CommandParser
      ParsedInput = Struct.new(:type, :command_name, :args, :raw, keyword_init: true)

      def self.parse(input)
        new.parse(input)
      end

      def parse(input)
        # Issue #991: trim through the Unicode leaf instead of ASCII
        # strip — an NBSP-leading "!help" now classifies as a command
        # (was :prompt), an NBSP-only line is :empty, and invalid UTF-8
        # (leaf nil) keeps the #985 fail-safe below instead of raising.
        raw_text = Rubik::LLM::ToolCallId.trim_unicode_whitespace(input.to_s)
        if raw_text.nil?
          # Invalid UTF-8: keep the #985 fail-safe — a bang line becomes
          # an empty-named command (unknown at dispatch), anything else
          # is empty; never a raise.
          return ParsedInput.new(type: :command, command_name: "", args: [], raw: input.to_s) if input.to_s.start_with?("!")

          return ParsedInput.new(type: :empty, raw: input.to_s)
        end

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
      # Issue #991: leaf trim per line (NBSP-leading bang lines classify
      # as commands). Invalid UTF-8 anywhere makes split raise before
      # the per-line leaf can run, so the whole block fails safe to []
      # (predicates false; #parse then fail-safes the whole block).
      def self.command_block_lines(text)
        text.to_s.split("\n").map { |line| Rubik::LLM::ToolCallId.trim_unicode_whitespace(line).to_s }.reject(&:empty?)
      rescue ArgumentError, EncodingError
        []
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
        name_part, arg_str = split_command_body(text[1..] || "")
        # Issue #985: command_name carries no "!" (text[1..] dropped it);
        # ProviderKey.normalize trims NBSP padding and counts invalid
        # UTF-8 as "" instead of raising.
        cmd_name = Rubik::LLM::ProviderKey.normalize(name_part)
        args = parse_args(arg_str)

        ParsedInput.new(
          type: :command,
          command_name: cmd_name,
          args: args,
          raw: text
        )
      end

      # Issue #991: split the command body on the first Unicode-
      # whitespace run (/\\s+/ is ASCII-only, so "!help\\u00A0status"
      # stayed a single token). Linear membership scan over the leaf
      # set — same anti-ReDoS shape as the trim leaf; leading
      # whitespace is skipped exactly like the old strip+split did.
      # Argument splitting itself stays Shellwords (ASCII), so NBSP
      # between arguments still joins them into one token downstream.
      # NUL (0x00, in the leaf set) at the name/arg boundary also splits.
      def split_command_body(body)
        chars = body.each_char.to_a
        start = 0
        start += 1 while start < chars.length && unicode_whitespace?(chars[start])
        split_at = start
        split_at += 1 while split_at < chars.length && !unicode_whitespace?(chars[split_at])
        arg_start = split_at
        arg_start += 1 while arg_start < chars.length && unicode_whitespace?(chars[arg_start])
        [chars[start...split_at].join, chars[arg_start..]&.join || ""]
      end

      def unicode_whitespace?(char)
        Rubik::LLM::ToolCallId::UNICODE_WHITESPACE.include?(char.ord)
      end
    end
  end
end
