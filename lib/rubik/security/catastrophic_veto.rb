# frozen_string_literal: true

require_relative "../log"

module Rubik
  module Security
    # Issue #870: the catastrophic destructive-pattern fallback regex is the
    # one approval-authoring layer that may never be bypassed — a dangerous
    # multi-token entry may never be allowlisted or envelope-added, with or
    # without --force. Both authoring surfaces (CommandPrefixApproval for
    # !allow-cmd, BrokerEnvelopeApproval for !broker allow) previously
    # carried their own `catastrophic_pattern_blocked?` twin with DIFFERENT
    # nil-guard semantics: the allowlist twin crashed (NoMethodError) and
    # the broker twin silently skipped the veto (fail-open). This module is
    # the single entry so the veto's raise/rescue flow and its nil-guard
    # semantics live in exactly one place: an absent guard is a degraded
    # security stack, so the veto FAILS CLOSED (issue's option 1) — the
    # entry is blocked with an operator-facing diagnostic, never admitted,
    # and never a crash.
    module CatastrophicVeto
      # True when `entry` must NOT enter the allowlist/envelope. With a real
      # guard the behaviour is the historical twin behaviour: a benign entry
      # passes (false), a catastrophic match blocks (true, message rendered
      # through out). With a nil guard every entry blocks (true): the check
      # cannot run, so nothing may be admitted on its absence.
      #
      # surface: the verb phrase completing "cannot be …" so each authoring
      # command keeps its own vocabulary ("allowlisted" for !allow-cmd,
      # "added to the envelope" for !broker allow) while the semantics stay
      # shared.
      def self.blocked?(entry, guard:, out:, surface:)
        return nil_guard_blocked(entry, out: out, surface: surface) unless guard

        guard.verify_command_fallback_regex!(entry)
        false
      rescue Rubik::Security::BlockedWriteError => e
        out.puts "Blocked: '#{entry}' matches a catastrophic destructive pattern and cannot be #{surface}: #{e.message}"
        true
      end

      # Degraded-stack branch (#870): log the security-observable downgrade
      # (Rubik::Log, never Kernel#warn) and refuse the admission on $stdout
      # so an operator sees why even a benign entry stopped working.
      def self.nil_guard_blocked(entry, out:, surface:)
        Rubik::Log.warn(:security, "catastrophic veto ran without an approval guard; failing closed for '#{entry}'")
        out.puts "Blocked: approval guard unavailable — '#{entry}' cannot be #{surface} " \
                 "(fail-closed: the catastrophic destructive-pattern veto cannot run)."
        true
      end
    end
  end
end
