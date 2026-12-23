# frozen_string_literal: true

require_relative "../../storage/layout"
require_relative "../../llm/tool_call_id"
require_relative "../../security/approval_broker"
require_relative "../../security/adjudication_trace"
require_relative "../../security/allowlist"
require_relative "../../security/catastrophic_veto"

module Rubik
  module REPL
    module Commands
      # Value object resolving one workspace/directory approval request:
      # (path, read-write mode, persistence scope, trust). All collaborators
      # (config, buffer manager, sandbox runner, security guard, output
      # stream) are injected explicitly — no ambient globals (AGENTS.md §5).
      #
      # The REPL command handlers stay thin adapters: they parse the raw
      # argv into these attributes, print usage lines, and delegate the
      # trust check, the runtime mutation and the config persistence here.
      # Every message spelling is pinned to what the handlers used to emit.
      class WorkspaceApproval
        attr_reader :path, :rw, :scope

        def initialize(path:, read_write:, scope:, config:, buffer_manager:, out:, guard:, sandbox_runner: nil,
                       index_sync: nil, effective_root: nil)
          @path = path
          @rw = read_write
          @scope = scope
          @config = config
          @buffer_manager = buffer_manager
          @out = out
          @guard = guard
          @sandbox_runner = sandbox_runner
          @index_sync = index_sync
          @effective_root = effective_root
        end

        # Trust resolution (fail-closed): a dangerous system root is refused
        # with the pinned "Security Error:" line before any mutation runs.
        def trusted?
          @guard.verify_root_safety!(@path)
          true
        rescue Rubik::Security::BlockedWriteError => e
          @out.puts "Security Error: #{e.message}"
          false
        end

        # !workspace add <path> [--rw]: register an additional workspace root
        # on the buffer manager, optionally re-index coeffects, and persist.
        def add_root!
          expanded = @buffer_manager.add_root(@path, rw: @rw)

          sync_index_if_enabled!

          current_roots = Array(Rubik::Storage::Layout.config_get(@config, "workspace.additional_roots", [])).dup
          # Persist the expanded path so `~/x` and its absolute form cannot
          # both accumulate as separate entries (issue #689).
          current_roots << expanded unless current_roots.include?(expanded)
          res = @config.set("workspace.additional_roots", current_roots, persist: @scope)
          return if Base.report_persist_failure(@out, res, @scope)

          mode_str = @rw ? "Read-Write" : "Read-Only"
          @out.puts "[Rubik::Workspace] Added additional root: #{expanded} (Mode: #{mode_str}) " \
                    "[#{Base.scope_label(@scope)}]."
        end

        # !workspace allow / !allow-dir add <path> [--rw|--ro]: allow an
        # external directory for Buffer I/O and Sandbox (Zero-AST: no index
        # sync) and persist.
        def allow_dir!
          expanded = @buffer_manager.add_allowed_dir(@path, rw: @rw)
          @sandbox_runner&.add_allowed_dir(@path, rw: @rw)
          @sandbox_runner&.reconfigure!

          current_dirs = Array(Rubik::Storage::Layout.config_get(@config, "workspace.allowed_external_dirs", [])).dup
          current_dirs << expanded unless current_dirs.include?(expanded)
          res = @config.set("workspace.allowed_external_dirs", current_dirs, persist: @scope)
          return if Base.report_persist_failure(@out, res, @scope)

          rw_dirs = Array(Rubik::Storage::Layout.config_get(@config, "workspace.rw_allowed_dirs", [])).dup
          if @rw
            rw_dirs << expanded unless rw_dirs.include?(expanded)
          else
            rw_dirs.reject! { |d| File.expand_path(d.to_s, @effective_root) == expanded }
          end
          rw_res = @config.set("workspace.rw_allowed_dirs", rw_dirs, persist: @scope)
          return if Base.report_persist_failure(@out, rw_res, @scope)

          mode_str = @rw ? "Read-Write" : "Read-Only"
          @out.puts "[Rubik::Allow] Added allowed external directory: #{expanded} (Mode: #{mode_str}) " \
                    "[#{Base.scope_label(@scope)}]."
        end

        # !workspace remove <path>: unregister an additional root, re-index,
        # and prune persisted entries (matched by resolved path or raw arg).
        def remove_root!
          current_roots = Array(Rubik::Storage::Layout.config_get(@config, "workspace.additional_roots", [])).dup
          expanded = File.expand_path(@path.to_s, @effective_root)
          unless current_roots.any? { |r| File.expand_path(r.to_s, @effective_root) == expanded || r == @path }
            @out.puts "[Rubik::Workspace] '#{@path}' is not a configured additional root."
            return
          end

          expanded = @buffer_manager.remove_root(@path)

          sync_index_if_enabled!

          current_roots.reject! { |r| File.expand_path(r, @effective_root) == expanded || r == @path }
          res = @config.set("workspace.additional_roots", current_roots, persist: @scope)
          return if Base.report_persist_failure(@out, res, @scope)

          @out.puts "[Rubik::Workspace] Removed additional root: #{expanded} [#{Base.scope_label(@scope)}]."
        end

        # !allow-dir remove <path>: retract an allowed external directory
        # from Buffer and Sandbox, then prune persisted entries.
        def remove_allowed_dir!
          current_dirs = Array(Rubik::Storage::Layout.config_get(@config, "workspace.allowed_external_dirs", [])).dup
          expanded = File.expand_path(@path.to_s, @effective_root)
          unless current_dirs.any? { |d| File.expand_path(d.to_s, @effective_root) == expanded || d == @path }
            @out.puts "[Rubik::Allow] '#{@path}' is not a configured allowed external directory."
            return
          end

          expanded = @buffer_manager&.remove_allowed_dir(@path)
          @sandbox_runner&.remove_allowed_dir(@path)

          current_dirs.reject! { |d| File.expand_path(d.to_s, @effective_root) == expanded || d == @path }
          res = @config.set("workspace.allowed_external_dirs", current_dirs, persist: @scope)
          return if Base.report_persist_failure(@out, res, @scope)

          rw_dirs = Array(Rubik::Storage::Layout.config_get(@config, "workspace.rw_allowed_dirs", [])).dup
          rw_dirs.reject! { |d| File.expand_path(d.to_s, @effective_root) == expanded }
          rw_res = @config.set("workspace.rw_allowed_dirs", rw_dirs, persist: @scope)
          return if Base.report_persist_failure(@out, rw_res, @scope)

          @out.puts "[Rubik::Allow] Removed allowed external directory: #{expanded} [#{Base.scope_label(@scope)}]."
        end

        private

        # Sync context index & AST coeffects when auto-indexing is on
        # (workspace.auto_index_additional, default true).
        def sync_index_if_enabled!
          auto_idx = Rubik::Storage::Layout.config_get(@config, "workspace.auto_index_additional", true)
          @index_sync&.call if auto_idx
        end
      end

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
          entry = Rubik::LLM::ToolCallId.trim_unicode_whitespace(entry_tokens.join(" ")).to_s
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

          current = Array(Rubik::Storage::Layout.config_get(@config, "security.command_allowlist", [])).dup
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
          entry = Rubik::LLM::ToolCallId.trim_unicode_whitespace(tokens.reject { |token| token == "--force" }.join(" ")).to_s
          broad_token_blocked?(entry) || catastrophic_pattern_blocked?(entry)
        end

        def remove(entry, scope)
          current = Array(Rubik::Storage::Layout.config_get(@config, "security.command_allowlist", [])).dup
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
          entries = Array(Rubik::Storage::Layout.config_get(@config, "security.auto_approve", []))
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
          mode = Rubik::Storage::Layout.config_get(@config, "security.approval_mode", "deny")
          envelope = Array(Rubik::Storage::Layout.config_get(@config, "security.auto_approve", []))
          allowlist = Array(Rubik::Storage::Layout.config_get(@config, "security.command_allowlist", []))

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
          entry = Rubik::LLM::ToolCallId.trim_unicode_whitespace(entry_tokens.join(" ")).to_s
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
          current = Array(Rubik::Storage::Layout.config_get(@config, "security.auto_approve", [])).dup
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
          Rubik::Storage::Layout.config_get(@config, "security.approval_mode", "deny").to_s == "deny"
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

          current = Array(Rubik::Storage::Layout.config_get(@config, "security.auto_approve", [])).dup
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

          entries = Array(Rubik::Storage::Layout.config_get(@config, "security.command_allowlist", []))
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
