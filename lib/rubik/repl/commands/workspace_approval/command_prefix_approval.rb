# frozen_string_literal: true

require_relative "../../../config_reader"
require_relative "../../../tool_call_id"
require_relative "../../../log"
require_relative "../../../security/allowlist"
require_relative "../../../security/approval_broker"
require_relative "../../../security/catastrophic_veto"
require_relative "../base"

module Rubik
  module REPL
    module Commands
      # Value object for one operator command-prefix allowlist mutation
      # (!allow-cmd add|remove). Wraps the fail-closed broad-token RCE gate,
      # the catastrophic-pattern veto, duplicate handling and persistence
      # with the exact messages the inline handlers used to emit.
      class CommandPrefixApproval
        def initialize(config:, out:, guard:, classifier: Rubik::Security::Classifier)
          @config = config
          @out = out
          @guard = guard
          @classifier = classifier
        end

        def add(tokens_to_add, scope)
          entry_tokens = tokens_to_add.reject { |a| a == "--force" }
          entry = Rubik::ToolCallId.trim_unicode_whitespace(entry_tokens.join(" ")).to_s
          if entry.empty?
            @out.puts 'Usage: !allow-cmd add "<command prefix>" [--project|--global] [--force]'
            return
          end

          if (reason = Rubik::Security::Allowlist.malformed_entry_reason(entry))
            @out.puts "Blocked: '#{entry}' is not a usable allowlist entry: #{reason}."
            return
          end

          # Issue #1003: warn-only cross-valve check — the same capability may
          # already be admitted by an envelope entry. Informational only; the
          # allowlist decision path and precedence are untouched.
          if (envelope_entry = envelope_covering(entry))
            @out.puts "[Rubik::AllowCmd] Warning: '#{entry}' is already admitted by envelope entry " \
                      "'#{envelope_entry}' — adding anyway."
          end

          return if broad_token_blocked?(entry)

          return if catastrophic_pattern_blocked?(entry)

          current = Array(Rubik::Config.get(@config, "security.command_allowlist", [])).dup
          if current.include?(entry)
            @out.puts "[Rubik::AllowCmd] '#{entry}' is already allowlisted."
            return
          end
          current << entry
          res = @config.set("security.command_allowlist", current, persist: scope)
          @guard&.log_audit("allowlist_add", command: entry, scope: scope)
          return if Base.report_persist_failure(@out, res, scope)

          @out.puts "[Rubik::AllowCmd] Added command prefix: #{entry} [#{Base.scope_label(scope)}]."
        end

        # Legacy shorthand (`!allow-cmd node`) still gets the same security
        # refusal; anything not refused is a typo, not an implicit `add`.
        def blocked_shorthand?(tokens)
          # Issue #984: Unicode trim — ASCII strip raises
          # Encoding::CompatibilityError on invalid UTF-8 tokens.
          entry = Rubik::ToolCallId.trim_unicode_whitespace(tokens.reject { |token| token == "--force" }.join(" ")).to_s
          broad_token_blocked?(entry) || catastrophic_pattern_blocked?(entry)
        end

        def remove(entry, scope)
          current = Array(Rubik::Config.get(@config, "security.command_allowlist", [])).dup
          unless current.include?(entry)
            @out.puts "[Rubik::AllowCmd] '#{entry}' is not in the allowlist."
            return
          end
          current.delete(entry)
          res = @config.set("security.command_allowlist", current, persist: scope)
          @guard&.log_audit("allowlist_remove", command: entry, scope: scope)
          return if Base.report_persist_failure(@out, res, scope)

          @out.puts "[Rubik::AllowCmd] Removed command prefix: #{entry} [#{Base.scope_label(scope)}]."
        end

        private

        # Issue #1003: advisory cross-valve lookup against the envelope. A
        # classifier/parse failure degrades to no warning (logged), never to
        # a blocked add — this is presentation, not authorization.
        def envelope_covering(entry)
          normalized = Rubik::Security::ApprovalBroker.normalize_capability(entry)
          entries = Array(Rubik::Config.get(@config, "security.auto_approve", []))
          Rubik::Security::ApprovalBroker.new(mode: "auto", envelope: entries).envelope_match(normalized)
        rescue StandardError, SystemStackError => e
          Rubik::Log.warn(:security, "envelope cross-valve check failed: #{e.class}: #{e.message}")
          nil
        end

        # Fail closed (G3 triage, Priority-1 site): a classifier crash must
        # not silently skip the broad-token RCE check — treat the token as
        # broad and let the operator pass a narrow prefix.
        def broad_token_blocked?(entry)
          tokens = entry.split(/\s+/)
          broad = begin
            base = @classifier.classify(tokens.first)
            base.classification == :dangerous && tokens.size == 1
          rescue StandardError, SystemStackError => e
            Rubik::Log.warn(:security, "classifier failed for '#{tokens.first}' (#{e.class}: #{e.message}); treating as broad")
            true
          end

          # Fail-closed against unbounded execution: a broad, single-token
          # dangerous entry (e.g. "node", "python", "bash") grants command
          # execution for EVERY invocation of that binary, so `node` →
          # `node -e 'malicious()'` RCE. Such broad tokens are blocked with
          # or without --force — the operator should use a narrow prefix.
          return false unless broad

          @out.puts "Blocked: '#{entry}' is a broad, single-token dangerous command. Even with --force it grants " \
                    "unbounded command execution (e.g. `#{tokens.first} -e 'malicious(...)'` RCE). " \
                    "Use a narrow prefix instead (e.g. \"#{tokens.first} <script>\")."
          true
        end

        # The catastrophic destructive-pattern fallback always runs: a
        # dangerous multi-token entry may never add `rm -rf /`-style chains
        # to the allowlist, with or without --force. Shared veto entry
        # (#870): a nil guard fails closed instead of crashing.
        def catastrophic_pattern_blocked?(entry)
          Rubik::Security::CatastrophicVeto.blocked?(entry, guard: @guard, out: @out, surface: "allowlisted")
        end
      end
    end
  end
end
