# frozen_string_literal: true

require_relative "approval_broker"
require_relative "command_gate"
require_relative "errors"

module Rubik
  module Security
    # Situation-specific prose for a blocked command. The evidence and the
    # gate-honest policy (which allowlist entry would open the gate) arrive
    # as plain data on BlockedWriteError; this module only formats. It lives
    # in the security domain, next to the error it renders —
    # RunCommandTool.blocked_guidance is the stable public seam.
    #
    # Contract for every variant: the FIRST line starts with the literal
    # "Security blocked:" and stays single-line (StepExecutor::ERROR_PREFIXES
    # classifies by start_with?). The REPL/UI formatters collapse to that
    # first line and append the structured hint from #hint — carried on
    # Tools::Result.metadata, never regex-scraped out of the prose.
    module BlockedGuidance
      # Render caps for the multi-segment variant: how many dangerous
      # segments and passed siblings to list, and how long the collapsed
      # command preview on the first line may be.
      SEGMENT_HINT_LIMIT = 5
      SAFE_SEGMENT_LIMIT = 8
      BLOCKED_PREVIEW_CAP = 80

      # Path checks run before any admission, so no allowlist entry can open them.
      PATH_POLICY_KINDS = [:critical_path_write, :dangerous_system_root].freeze

      # The gate's catastrophic verdict on the RAW command, carried on the
      # error by every command-gate raise site (#1059). Guidance must read
      # this instead of re-running the predicate on capability (whitespace
      # collapsed) or blocked_command (control chars escaped): both are
      # lossy and can miss a newline-anchored catastrophic pattern.
      def self.catastrophic?(err)
        err.respond_to?(:catastrophic) ? err.catastrophic == true : false
      end

      # Structured, copy-pasteable remediation hint for the denial. Derived
      # ONLY from the error's capability/broker_eligible fields (issue #1001)
      # — no message regex, no guessing which valve the prose happens to
      # mention. Unknown-class blocks are broker-reachable; dangerous blocks
      # are not, EXCEPT via a ward-checked exact envelope entry (the same
      # criteria ApprovalBroker#dangerous_exact_match applies). nil when the
      # payload has no capability, or when the gate's raw-command catastrophic
      # verdict is set — no honest operator valve exists for either case.
      def self.hint(err)
        capability = err.respond_to?(:capability) ? err.capability : nil
        return nil if capability.nil? || capability.to_s.empty?

        cap = Rubik::Security.display_command(capability)
        return nil if cap.empty?

        # A catastrophic fallback-regex hit has NO admitting valve: the regex
        # re-runs after every allowlist/envelope admission, so neither
        # !broker allow nor !allow-cmd add could ever open the gate. Read the
        # verdict carried from the raw command, not a re-check on the lossy
        # capability (#1047, #1059). The capability re-check stays as a
        # belt-and-suspenders guard for hand-built errors whose verdict was
        # never carried (catastrophic=nil) and for the normalized-capability
        # case (./shutdown now -> "shutdown now"): CatastrophicVeto refuses
        # an entry naming the capability, so a hint copied from it could
        # never be admitted. cap is already display-scrubbed above, so this
        # cannot raise on invalid encodings the raw capability might carry.
        return nil if catastrophic?(err) || Rubik::Security::CommandGate.fallback_regex_match?(cap)

        eligible = err.respond_to?(:broker_eligible) ? err.broker_eligible : nil
        broker_valve = eligible == true ||
                       (eligible == false && Rubik::Security::ApprovalBroker.dangerous_exact_ward?(cap))
        broker_valve ? %( !broker allow "#{cap}").strip : %( !allow-cmd add "#{cap}").strip
      end

      # No-valve steer shared by every catastrophic denial (both the
      # :dangerous_command fallback-regex hit and the :dangerous_pattern
      # raise site). The veto re-runs after every allowlist/envelope
      # admission, so naming either valve would promise a remedy that cannot
      # work (#1047, #1055). Kept in one place so the two branches cannot
      # drift apart.
      def self.catastrophic_steer_lines
        [
          "No operator valve can admit this command — not the allowlist, not an auto-approve envelope; " \
          "the catastrophic-pattern veto runs after every admission.",
          "Restructure the command so it no longer matches a catastrophic pattern — there is no admission for it."
        ]
      end

      # No-valve tail for path-policy blocks: the path check re-runs after
      # every admission, so steer to a safe target instead of a dead valve.
      # nil for every other kind, whose caller keeps its admitting remedy.
      def self.path_policy_tail(kind)
        return nil unless PATH_POLICY_KINDS.include?(kind)

        if kind == :dangerous_system_root
          [
            "No operator valve can admit a dangerous system root as a workspace; the path check runs before any admission.",
            "Choose a workspace root outside system and secret locations — report the request to the operator and stop retrying."
          ]
        else
          [
            "No operator valve can open a critical-path write block; the path check runs before any allowlist admission.",
            "Restructure the write so no critical path (.git, .env, keys, secrets) is touched — report the command to the operator and stop retrying."
          ]
        end
      end

      # Operator-side tail shared by the two unknown-class branches. A
      # catastrophic verdict has no admitting valve, so it gets the no-valve
      # steer instead of the prompt line and `!allow-cmd` entry (#1059).
      def self.unknown_class_tail(quoted, catastrophic, prompt)
        return catastrophic_steer_lines if catastrophic

        [prompt, "  !allow-cmd add #{quoted}"]
      end

      # The operator-facing allowlist syntax is always a copy-pasteable
      # one-liner: `!allow-cmd add "<command>"`.
      def self.render(err)
        cmd = err.respond_to?(:blocked_command) ? err.blocked_command : nil
        cmd = Rubik::Security.display_command(cmd) if cmd
        rule = err.respond_to?(:rule_name) ? err.rule_name : nil
        kind = err.respond_to?(:kind) ? err.kind : nil
        quoted = cmd ? "\"#{cmd}\"" : nil
        # Unstructured raises (critical-write) carry all their context in
        # #message — never discard it behind "rule: unknown". Defense in depth:
        # escape control chars even if a raise site forgets to.
        message = Rubik::Security.display_command(err.message)
        structural = cmd || rule
        catastrophic = catastrophic?(err)

        lines = if kind == :chdir_outside_root
                  # Sandbox path fence: the working gate is !allow-dir, not
                  # !allow-cmd — point the operator at the right one. Structured
                  # kind:/path: from Runner#verify_chdir_safety! (no message
                  # regex); the '<directory>' fallback covers a hypothetical
                  # field-less raise.
                  path = err.respond_to?(:path) ? err.path : nil
                  [
                    "Security blocked: #{message}",
                    "If intended, the operator can extend the sandbox once:",
                    "  !allow-dir add \"#{path || '<directory>'}\""
                  ]
                elsif !structural && message
                  [
                    "Security blocked: #{message}",
                    *(path_policy_tail(kind) || ["If genuinely required and safe, the operator can allowlist it once:"])
                  ]
                elsif kind == :unknown_command
                  # Database-less binary (fail-closed), NOT an interpreter
                  # blocklist hit — the probe variant below would mislabel
                  # it ("base rule for shell interpreters").
                  [
                    "Security blocked: #{message}",
                    "The binary is not in the command database, so its effects could not be classified.",
                    *unknown_class_tail(quoted, catastrophic, "If genuinely required and safe, the operator can allowlist it once:")
                  ]
                elsif kind == :approval_unavailable
                  # Issue #805: same fail-closed unknown verdict, but this
                  # session has no interactive approval channel — nobody could
                  # be asked. Guidance stays operator-side; the requester can
                  # only surface the request. A catastrophic hit here (e.g. a
                  # fork bomb in deny mode) has no admitting valve (#1059).
                  [
                    "Security blocked: #{message}",
                    "No interactive operator approval is available in this session, so nobody could be asked.",
                    *unknown_class_tail(quoted, catastrophic, "If genuinely required and safe, ask the operator to allowlist it once:")
                  ]
                elsif kind == :classifier_error
                  # AST walk crashed (fail-closed): the command was never
                  # classified, so no rule matched — blame-free guidance
                  # plus the explicit statement that AST evaluation failed.
                  [
                    "Security blocked: #{message}",
                    "The command AST could not be evaluated (classifier error), so the command was not classified.",
                    "If genuinely required and safe, the operator can allowlist the exact simple command once:",
                    "  !allow-cmd add #{quoted}"
                  ]
                elsif kind == :parse_ambiguous
                  # Tree-sitter reported syntax errors: a partial verdict is
                  # not a verdict — the command was blocked unparsed. A
                  # catastrophic verdict has no admitting valve, so it gets
                  # the no-valve steer instead of the !allow-cmd entry (#1059).
                  [
                    "Security blocked: #{message}",
                    "The command AST could not be fully parsed (tree-sitter syntax error), so the command was not classified.",
                    *unknown_class_tail(quoted, catastrophic, "If genuinely required and safe, the operator can allowlist it once:")
                  ]
                elsif cmd && err.respond_to?(:probe_like) && err.probe_like
                  # Probe branch first: `python3 --version` is probe-shaped and
                  # must not be hijacked by the text-munging variant below.
                  # Reachable with a catastrophic verdict when the safe-probe
                  # exemption is disabled (e.g. `halt -h`): no valve can admit
                  # it, so it gets the no-valve steer instead (#1059).
                  [
                    "Security blocked: `#{cmd}` is blocklisted by the base rule for shell interpreters, even for version checks.",
                    *unknown_class_tail(quoted, catastrophic,
                                        "This looks like a safe read-only probe. If intended, the operator can allowlist it once:")
                  ]
                elsif (segment_lines = dangerous_segment_lines(err, cmd, catastrophic))
                  segment_lines
                elsif (expression_lines = expression_elevation_lines(err, cmd))
                  expression_lines
                elsif kind == :dangerous_command && !text_munging?(cmd)
                  # Issue #854: a lone dangerous-classified command (the
                  # segment variant above only fires for wrapper/multi-
                  # segment shapes) previously fell through to the generic
                  # "was denied (rule: …)" lines, which imply a routine
                  # allowlist retry. The dangerous phase has no broker
                  # continuation/prompt valve — the only honest remedies are
                  # an operator-narrowed allowlist entry or an exact
                  # auto_approve envelope entry (see #852), and the agent
                  # must stop retrying. Placed AFTER the probe/segment/
                  # expression variants so richer renderings keep priority,
                  # and text-munging commands keep their native-tools
                  # variant below (the dangerous guard is the !cmd-first
                  # clause so sed/awk/perl/python/ruby keep steering to
                  # read_file → replace_file_content). The first line keeps
                  # the historical concise "was denied (rule: …)" phrasing
                  # and stays single-line (module contract); the phase
                  # steer rides the following lines — never into the
                  # message, whose "(reason: …)" tail the gate owns.
                  capability = err.respond_to?(:capability) ? err.capability : nil
                  exact_cmd = capability || cmd
                  # A catastrophic fallback-regex hit has no admitting valve:
                  # the regex re-runs after every allowlist/envelope admission
                  # (#1047). Read the verdict carried from the raw command
                  # instead of re-checking the lossy capability (#1059).
                  steer_lines = if catastrophic
                                  catastrophic_steer_lines
                                else
                                  [
                                    "This dangerous command is not broker-reachable by envelope continuation or prompt — " \
                                    "only an exact operator admission can open it, if allowlistable.",
                                    "If genuinely required and safe, the operator can allowlist it once:",
                                    "  !allow-cmd add #{quoted}",
                                    "or author the exact string as a security.auto_approve envelope entry (auto/allow mode):",
                                    "  \"#{exact_cmd}\""
                                  ]
                                end
                  [
                    "Security blocked: `#{cmd || 'command'}` was denied (rule: #{rule || 'unknown'}).",
                    *steer_lines,
                    "Report the command to the operator and stop retrying; the agent itself cannot run it."
                  ]
                elsif kind == :dangerous_pattern
                  # The fallback-regex raise site (verify_command_fallback_regex!)
                  # sets this kind. It is categorically catastrophic — the
                  # regex re-runs after every admission — so it must never
                  # fall through to the generic branch that names a valve
                  # which cannot open the gate (#1055). Same no-valve steer
                  # as the :dangerous_command catastrophic case above.
                  [
                    "Security blocked: `#{cmd || 'command'}` was denied (rule: #{rule || 'unknown'}).",
                    *catastrophic_steer_lines,
                    "Report the command to the operator and stop retrying; the agent itself cannot run it."
                  ]
                elsif text_munging?(cmd)
                  # Reached for catastrophic text-munging commands because the
                  # dangerous branch above guards `!text_munging?(cmd)`. The
                  # native-tools steer still applies, but a catastrophic
                  # verdict has no admitting valve, so it gets the no-valve
                  # steer instead of the !allow-cmd entry (#1059).
                  [
                    "Security blocked: shell text-munging is not allowed for file edits.",
                    "Use the native tools instead: read_file → replace_file_content / write_file,",
                    "then verify with lsp_diagnostics or run_tests.",
                    *(path_policy_tail(kind) ||
                      unknown_class_tail(quoted, catastrophic, "If genuinely required, the operator can allowlist the exact command:"))
                  ]
                else
                  [
                    "Security blocked: `#{cmd || 'command'}` was denied (rule: #{rule || 'unknown'}).",
                    *(path_policy_tail(kind) || [
                      "If genuinely required and safe, the operator can allowlist it once:",
                      "  !allow-cmd add #{quoted}"
                    ])
                  ]
                end

        # Never print the generic text-munging boilerplate for probe scenarios.
        lines.compact.join("\n")
      end

      # Wrapper / multi-segment variant: names EVERY dangerous segment with
      # its rule and trigger instead of blaming the whole script on the first
      # rule hit (a wrapped `bash -c '...'` used to render as one giant
      # multi-line `cmd` plus "rule: git.merge" while the real triggers —
      # `git merge --abort`, `git branch -D` — were discarded). Rendered when
      # the danger lives inside a wrapper (depth > 0), spans several
      # top-level commands, or shares the line with safe top-level siblings
      # (the gate demands an entry for them too, and the concise variant
      # would suggest the un-allowlistable compound string). A lone dangerous
      # top-level command keeps the concise one-rule message. Returns nil so
      # the caller falls through.
      def self.dangerous_segment_lines(err, cmd, catastrophic = catastrophic?(err))
        report = err.respond_to?(:segment_report) ? err.segment_report : nil
        return nil unless report.is_a?(Hash)

        segments = Array(report[:segments]).grep(Hash)
        return nil if segments.empty?
        return nil if segments.size == 1 && segments.first[:depth].to_i.zero? && Array(report[:safe]).empty?

        wrapper = report[:wrapper_preview]
        preview = wrapper || cmd.to_s.gsub(/\s+/, " ").strip
        preview = "command" if preview.empty?
        preview = "#{preview[0, BLOCKED_PREVIEW_CAP - 1]}..." if preview.length > BLOCKED_PREVIEW_CAP

        count = segments.size
        plural = count == 1 ? "" : "s"
        lines = ["Security blocked: #{count} dangerous segment#{plural} in `#{preview}` — nothing was executed."]
        segments.first(SEGMENT_HINT_LIMIT).each_with_index do |s, i|
          lines << "  #{i + 1}. #{s[:display]}   (rule: #{segment_annotation(s)})"
        end
        lines << "  ...and #{count - SEGMENT_HINT_LIMIT} more dangerous segment#{plural}" if count > SEGMENT_HINT_LIMIT

        safe = Array(report[:safe]).map(&:to_s).reject(&:empty?)
        unless safe.empty?
          shown = safe.first(SAFE_SEGMENT_LIMIT).join(", ")
          shown += ", ..." if safe.size > SAFE_SEGMENT_LIMIT
          lines << "Everything else in the #{wrapper ? 'script' : 'command'} passed classification (#{shown})."
        end

        # A catastrophic segment cannot be admitted by any entry — the
        # fallback regex re-runs after admission — so print the shared
        # no-valve steer instead of a valve that cannot open the gate (#1059).
        if catastrophic
          lines.concat(catastrophic_steer_lines)
        else
          entries = Array(report[:allowlist_entries]).map(&:to_s).reject(&:empty?)
          lines << "Options: drop the blocked segment#{plural} and rerun each safe command directly, " \
                   "or the operator can allowlist #{wrapper ? 'once' : 'each one'}:"
          entries.first(SEGMENT_HINT_LIMIT).each { |e| lines << %(  !allow-cmd add "#{e}") }
          lines << "(segment-level entries only cover top-level commands, not wrapped scripts)" if wrapper
        end
        lines << "This phase is not broker-reachable by continuation or prompt; report the command and stop retrying."
        lines
      end

      # Trigger annotation for one segment. The option form is used ONLY
      # when the classifier reason confirms the override reached DANGEROUS —
      # an option may override to a milder class (curl -o → external) while
      # the real trigger is a system-path elevation named in the reason.
      def self.segment_annotation(segment)
        rule = segment[:rule] || "unknown"
        reason = segment[:reason].to_s.strip
        return "#{rule} — option #{segment[:option]} overrides to DANGEROUS" if segment[:option] && reason.match?(/overridden by option \S+ to dangerous\z/i)

        # Base-rule reasons restate matched_rule ("base rule: rm (…)") — the
        # rule is already displayed; keep only the elevation evidence.
        reason = reason.sub(/\A(?:blocked by default |base )rule:[^;]*;?\s*/i, "").strip
        reason.empty? ? rule : "#{rule} — #{reason}"
      end

      # Expression-level variant: the danger emerges from the pipeline's
      # shape (a mutating step reaching a system directory), not from any
      # single dangerous segment — no segment report exists and NO allowlist
      # entry would honestly open the gate, so steer toward restructuring
      # instead of `!allow-cmd`.
      def self.expression_elevation_lines(err, cmd)
        return nil if err.respond_to?(:segment_report) && err.segment_report

        reason = err.respond_to?(:classification_reason) ? err.classification_reason.to_s.strip : ""
        return nil if reason.empty?

        preview = cmd.to_s.gsub(/\s+/, " ").strip
        preview = "command" if preview.empty?
        preview = "#{preview[0, BLOCKED_PREVIEW_CAP - 1]}..." if preview.length > BLOCKED_PREVIEW_CAP

        [
          "Security blocked: `#{preview}` — nothing was executed.",
          "#{reason}.",
          "Restructure the pipeline so no mutating step touches a system directory —",
          "stage intermediate output under /tmp, or run the steps as separate commands."
        ]
      end

      # (b) variant trigger: file-editing via text-munging interpreters.
      def self.text_munging?(cmd)
        return false if cmd.to_s.strip.empty?

        ["sed", "awk", "perl", "python3", "python", "ruby"].include?(cmd.split(/\s+/).first.to_s.downcase)
      end
    end
  end
end
