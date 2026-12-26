# frozen_string_literal: true

require_relative "../../../config_reader"
require_relative "../../../tool_call_id"
require_relative "../../../log"
require_relative "../../../security/approval_broker"
require_relative "../../../security/adjudication_trace"
require_relative "../../../security/allowlist"
require_relative "../../../security/catastrophic_veto"
require_relative "../base"

module Rubik
  module REPL
    module Commands
      # Value object for one operator approval-envelope mutation (!broker
      # allow|remove) plus the `show` surface that presents BOTH brokered
      # keys side by side (security.auto_approve + security.command_allowlist)
      # so the operator can see which valve governs which denial phase
      # (issue #853c). Unlike the allowlist twin, bare interpreter entries
      # ("ruby") are NOT refused: since #851 they match only themselves
      # exactly, so they are harmless-but-narrow — the editor warns instead
      # of blocking. The catastrophic fallback regex remains a hard veto.
      # Issue #860: a bare `!broker allow` recalls the gate's last blocked
      # capability as an operator typing shortcut, fed through the exact
      # same validation pipeline as typed input.
      class BrokerEnvelopeApproval
        # Issue #1002: an envelope entry authored while approval_mode=deny
        # is saved but has no effect until the operator switches to
        # auto/allow — say so instead of implying the add already worked.
        DENY_MODE_NOTE = "approval_mode=deny → no effect until mode=auto/allow"

        def initialize(config:, out:, guard:, classifier: Rubik::Security::Classifier)
          @config = config
          @out = out
          @guard = guard
          @classifier = classifier
        end

        # Read-only: approval_mode, every envelope entry numbered, the
        # command-allowlist entries, and the one-line phase hint.
        def show
          mode = Rubik::Config.get(@config, "security.approval_mode", "deny")
          envelope = Array(Rubik::Config.get(@config, "security.auto_approve", []))
          allowlist = Array(Rubik::Config.get(@config, "security.command_allowlist", []))

          @out.puts "=== Approval Broker (operator envelope) ==="
          @out.puts "  approval_mode (security.approval_mode): #{mode}"
          @out.puts "  Note: #{DENY_MODE_NOTE}." if mode.to_s == "deny"
          @out.puts "  auto_approve envelope (security.auto_approve — unknown phase; dangerous only as an exact script entry in auto/allow mode):"
          if envelope.empty?
            @out.puts "    (No envelope entries — unknown commands stay denied)"
          else
            envelope.each_with_index { |e, idx| @out.puts "    • [#{idx + 1}] #{e}" }
          end
          @out.puts "  command_allowlist (security.command_allowlist — !allow-cmd valve for dangerous/unknown commands):"
          if allowlist.empty?
            @out.puts "    (No command prefixes allowlisted — unknown/dangerous commands stay blocked)"
          else
            allowlist.each_with_index { |e, idx| @out.puts "    • [#{idx + 1}] #{e}" }
          end
          @out.puts "  Hint: unknown→envelope/allowlist; dangerous→allowlist or exact script envelope entry (see !allow-cmd)."
        end

        # Issue #1004: read-only dry run of the gate's adjudication. The
        # helper is pure — no execution, no config write, no audit record.
        # Its decision covers modeled valves only; the summary names the
        # safe-probe / workspace-trust exemptions it does not model.
        def explain(command)
          trace = Rubik::Security::AdjudicationTrace.call(command, config: @config)
          @out.puts "=== !broker explain: #{command.to_s.empty? ? '<empty>' : command} ==="
          @out.puts "  classification phase: #{trace[:phase]}"
          @out.puts "  matching allowlist entry: #{trace[:allowlist_entry] || '(none)'}"
          @out.puts "  matching envelope prefix: #{trace[:envelope_prefix] || '(none)'}"
          @out.puts "  fallback regex: #{trace[:fallback_regex] ? 'match' : 'no match'}"
          @out.puts "  decision by modeled valves: #{trace[:decision]}"
          @out.puts "  Summary: #{trace[:summary]}. Nothing was executed; no config or audit changes."
        end

        # Authoring validations, in order: empty → recall-or-usage (#860);
        # advisory warnings (interpreter exact-only, dangerous-phase
        # exactness); catastrophic veto; duplicate abort /
        # covered-by-continuation warn-and-proceed; persist + audit. Token
        # handling mirrors CommandPrefixApproval#add so an unquoted
        # multi-token capability joins with single spaces. A recalled
        # capability (#860) enters the SAME admission pipeline as typed
        # input — never a fast-path insert.
        def add(tokens_to_add, scope)
          entry_tokens = tokens_to_add.reject { |a| a == "--force" }
          entry = Rubik::ToolCallId.trim_unicode_whitespace(entry_tokens.join(" ")).to_s
          if entry.empty?
            recalled = recallable_capability
            if recalled
              @out.puts "Reusing last blocked capability: #{recalled}"
              admit_entry(recalled, scope)
            else
              @out.puts 'Usage: !broker allow "<capability>" [--project|--global]'
              @out.puts 'Hint: copy the capability: field from a denial, e.g. !broker allow "bin/watch.sh"'
            end
            return
          end

          admit_entry(entry, scope)
        end

        def remove(entry, scope)
          current = Array(Rubik::Config.get(@config, "security.auto_approve", [])).dup
          unless current.include?(entry)
            @out.puts "[Rubik::Broker] '#{entry}' is not in the auto_approve envelope."
            return
          end
          current.delete(entry)
          res = @config.set("security.auto_approve", current, persist: scope)
          @guard&.log_audit("broker_remove", command: entry, scope: scope)
          return if Base.report_persist_failure(@out, res, scope)

          @out.puts "[Rubik::Broker] Removed envelope entry: #{entry} [#{Base.scope_label(scope)}]."
        end

        private

        # Issue #1002: read live config so a mid-session !config set is
        # reflected without restart; deny is the fail-closed default.
        def deny_mode?
          Rubik::Config.get(@config, "security.approval_mode", "deny").to_s == "deny"
        end

        # Issue #860: the operator's typing shortcut source — the
        # single-slot, in-memory last-blocked store on the gate. An empty
        # string counts as absent, so a fresh session (or one whose slot a
        # successful admission already consumed) keeps the usage+hint
        # answer. In-memory only, never persisted, operator-only (!broker
        # stays :human audience).
        def recallable_capability
          recalled = @guard&.last_blocked_capability
          return nil if recalled.nil? || recalled.empty?

          # Issue #1002: a broker-ineligible denial (dangerous phase, no
          # continuation/prompt valve) must not be silently retyped into the
          # envelope editor — the entry would not reopen the gate. Skip the
          # recall and say why; !allow-cmd remains the honest valve.
          if @guard.respond_to?(:last_blocked_broker_eligible) && @guard.last_blocked_broker_eligible == false
            phase = @guard.respond_to?(:last_blocked_phase) ? @guard.last_blocked_phase : "unknown"
            @out.puts "[Rubik::Broker] No recall: last denial was phase=#{phase} (broker-ineligible); " \
                      "use !allow-cmd instead."
            return nil
          end

          recalled
        end

        # Shared admission body for typed AND recalled entries: warnings →
        # catastrophic veto → duplicate abort / covered-by warning →
        # persist + audit.
        def admit_entry(entry, scope)
          warn_entry_shape(entry)

          return if catastrophic_pattern_blocked?(entry)

          current = Array(Rubik::Config.get(@config, "security.auto_approve", [])).dup
          if current.include?(entry)
            @out.puts "[Rubik::Broker] '#{entry}' is already in the auto_approve envelope."
            return
          end

          if (covered = covered_by_existing?(current, entry))
            @out.puts "[Rubik::Broker] Warning: '#{entry}' is already covered by existing entry '#{covered}' " \
                      "(continuation) — adding anyway; remove the narrower entry later if undesired."
          end

          # Issue #1003: the other valve may already admit this capability.
          # Warn only — never changes the decision path or which valve wins.
          if (allowlisted = allowlist_covering(entry))
            @out.puts "[Rubik::Broker] Warning: '#{entry}' is already admitted by allowlist entry " \
                      "'#{allowlisted}' — redundant; adding anyway."
          end

          current << entry
          res = @config.set("security.auto_approve", current, persist: scope)
          @guard&.log_audit("broker_allow", command: entry, scope: scope)
          return if Base.report_persist_failure(@out, res, scope)

          @out.puts "[Rubik::Broker] Added envelope entry: #{entry} [#{Base.scope_label(scope)}]."
          @out.puts "[Rubik::Broker] Note: entry saved; #{DENY_MODE_NOTE}." if deny_mode?
          # #860: the slot served its purpose once THIS capability is
          # admitted — clear it so the next bare `!broker allow` starts
          # fresh. Cleared only after a successful persist (normalized
          # comparison: a typed "./x" entry still consumes a recalled "x").
          @guard&.clear_last_blocked_capability! if @guard&.last_blocked_capability == Rubik::Security::ApprovalBroker.normalize_capability(entry)
        end

        # Authoring-time warnings only — never blocks the add. An
        # interpreter-led entry matches only itself exactly (#851), and a
        # dangerous-classified capability is admitted by the envelope only
        # as an exact ≥2-token script-path entry in auto/allow mode (#852);
        # anything else needs !allow-cmd. A classifier crash skips the
        # dangerous-phase warning (logged) instead of failing the write:
        # unlike CommandPrefixApproval's broad-token BLOCK, this check is
        # purely advisory, so skip-and-log is the honest degradation.
        def warn_entry_shape(entry)
          normalized = Rubik::Security::ApprovalBroker.normalize_capability(entry)
          first = normalized.split(/\s+/).first.to_s

          if Rubik::Security::ApprovalBroker.interpreter_entry?(normalized)
            @out.puts "[Rubik::Broker] Warning: interpreter-led entry '#{normalized}' matches only the exact " \
                      "capability string; continuation payloads (e.g. `#{first} -c ...`) are NOT admitted — " \
                      "spell the full capability or use a script path."
          end
          return if first.empty?

          classification = begin
            @classifier.classify(first).classification
          rescue StandardError, SystemStackError => e
            Rubik::Log.warn(:security, "broker classifier failed for '#{first}' (#{e.class}: #{e.message}); skipping dangerous-phase warning")
            nil
          end
          return unless classification == :dangerous

          broker = Rubik::Security::ApprovalBroker.new(mode: "auto", envelope: [entry])
          return if broker.dangerous_exact_match(entry)

          @out.puts "[Rubik::Broker] Warning: this capability classifies dangerous: the envelope can admit it only " \
                    "as an exact ≥2-token script-path entry in auto/allow mode; otherwise !allow-cmd is the valve."
        end

        # Continuation coverage (not a duplicate): an existing entry already
        # admits this capability via envelope_match. Warn-and-proceed — the
        # operator may be narrowing intent deliberately.
        def covered_by_existing?(current, entry)
          normalized = Rubik::Security::ApprovalBroker.normalize_capability(entry)
          Rubik::Security::ApprovalBroker.new(mode: "auto", envelope: current).envelope_match(normalized)
        end

        # Issue #1003: advisory cross-valve lookup against the operator
        # allowlist. Uses the same token-prefix matcher as the gate so the
        # warning names the entry that would actually open it. Fail-soft.
        def allowlist_covering(entry)
          normalized = Rubik::Security::ApprovalBroker.normalize_capability(entry)
          argv = normalized.split(/\s+/)
          return nil if argv.empty?

          entries = Array(Rubik::Config.get(@config, "security.command_allowlist", []))
          matched = Rubik::Security::Allowlist.new(entries).allowlist_match_entry(argv)
          Rubik::Security::Allowlist.entry_text(matched) if matched
        rescue StandardError, SystemStackError => e
          Rubik::Log.warn(:security, "allowlist cross-valve check failed: #{e.class}: #{e.message}")
          nil
        end

        # The catastrophic destructive-pattern fallback always runs: a
        # pipe-to-shell entry may never enter the envelope, with or without
        # --force. Shared veto entry (#870): a nil guard fails closed
        # (veto + diagnostic) instead of silently skipping the hard veto.
        def catastrophic_pattern_blocked?(entry)
          Rubik::Security::CatastrophicVeto.blocked?(entry, guard: @guard, out: @out, surface: "added to the envelope")
        end
      end
    end
  end
end
