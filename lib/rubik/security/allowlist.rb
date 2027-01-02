# frozen_string_literal: true

require "shellwords"
require_relative "../log"
require_relative "../platform"
require_relative "classifier"

module Rubik
  module Security
    # Operator-controlled command allowlist (Plan: komut-allowlist-güvenlik-kapısı),
    # split out of Guard (#403) as the allowlist leaf: state (@command_allowlist),
    # the AST gate, the raw Shellwords gate, and every token-prefix matcher.
    # Entries are token-prefixes: "node" allows every node invocation (broad);
    # "node .gitnexus/run.cjs" allows only that script (narrow — preferred).
    # Applied AFTER classifier verdict, BEFORE the raise, and the catastrophic
    # fallback regex still runs afterwards (defense-in-depth is never skipped).
    class Allowlist
      # Shell metacharacters that make a raw (AST-less) token-prefix allowlist
      # match dishonest: they can join, redirect, substitute, or line-split
      # the string, so "the first tokens match" would not mean "the whole
      # simple command matches". The classifier-crash rescue only accepts a
      # single simple command; anything else fails closed.
      RAW_ALLOWLIST_UNSAFE_PATTERN = /[;&|<>`$(){}\[\]\\\n\r]/

      # Delegation modes whose inner argv is literally made of outer argv
      # tokens. Expression and env-assignment inners execute a value that is
      # NOT an argv tail, so they always need their own allowlist entry.
      ARGV_TOKEN_DELEGATION_MODES = ["rest_are_argv", "after_separator", "terminated_argv"].freeze

      # Separators a compound entry can name unambiguously. `&`, newlines,
      # pipelines and non-toplevel contexts are deliberately excluded.
      COMPOUND_OPERATORS = ["&&", "||", ";"].freeze

      def initialize(entries = [])
        reload(entries)
      end

      def command_allowlist
        @command_allowlist.dup
      end

      def allowed_commands=(entries)
        reload(entries)
      end
      alias set_allowed_commands allowed_commands=

      def command_allowlisted?(ast, cmd_str: nil)
        _ = cmd_str
        return false if @command_allowlist.empty? && @compound_allowlist.empty?
        return false unless ast.respond_to?(:commands)

        ast_commands = ast.commands.to_a
        return false if ast_commands.empty?

        # An operator-bearing entry authorizes the whole expression segment by
        # segment using the same parser that produced ast.commands.
        return true if compound_allowlist_match?(ast)

        # EVERY dangerous segment (recursively incl. pipeline inner commands)
        # must match an entry — a single allowlisted prefix cannot rescue
        # `allowlisted-cmd && rm -rf /` chains.
        ast_commands.all? { |c| command_matches_allowlist?(c) }
      end

      # Token-prefix allowlist check for an input whose AST does not exist
      # (classifier crashed). Only a single simple command qualifies: with
      # shell metacharacters present the string may hold several segments
      # and the gate's "every segment must match" contract cannot be
      # honored — fail closed instead of over-promising the prefix match.
      # Quoting is handled by Shellwords; an unparseable string (unbalanced
      # quote) fails closed.
      def command_allowlisted_raw?(cmd_str)
        return false if @command_allowlist.empty?
        return false if cmd_str.match?(RAW_ALLOWLIST_UNSAFE_PATTERN)

        tokens = nil
        begin
          tokens = Shellwords.split(cmd_str)
        rescue ArgumentError
          return false
        end
        return false if tokens.empty?
        return false if Rubik::Security::Classifier::Engine.builtin_dangerous?(tokens[0])
        # The raw path has no AST delegation structure, so a dangerous builtin
        # anywhere in the token stream cannot be distinguished from a delegated
        # inner command; fail closed (the operator can rely on the AST path
        # when classification works). This accepts over-blocking benign
        # arguments whose name coincides with a builtin (e.g. `echo source`).
        return false if tokens[1..].any? { |token| Rubik::Security::Classifier::Engine.builtin_dangerous?(token) }

        allowlist_match_argv?(tokens)
      end

      # Split an entry into argv tokens; returns [tokens, reason, raw_text].
      # Shared by runtime normalization and operator add-time validation.
      # An argument that keeps a backslash is refused because no parsed
      # command can be verified against it (see #allowlist_match_argv?).
      def self.parse_entry(entry)
        raw = entry.to_s.strip
        return [nil, nil, raw] if raw.empty?

        begin
          tokens = if raw.match?(/["']/)
                     Shellwords.split(raw)
                   else
                     raw.split(/\s+/).reject(&:empty?)
                   end
          return [nil, nil, raw] if tokens.empty? || tokens.any?(&:empty?)
          return [nil, "arguments with backslash escapes cannot be matched (use forward slashes in paths)", raw] if escaped_argument?(tokens)

          [tokens, nil, raw]
        rescue ArgumentError => e
          [nil, "#{e.message} (check quoting)", raw]
        end
      end

      # Only the command itself may carry backslashes, as a Windows path does.
      def self.escaped_argument?(tokens)
        tokens.drop(1).any? { |token| token.to_s.include?("\\") }
      end

      def self.malformed_entry_reason(entry)
        _tokens, reason, = parse_entry(entry)
        reason
      end

      def self.warn_malformed(snippet, reason)
        Rubik::Log.warn_once("allowlist-malformed:#{snippet}", :security,
                             "[Allowlist] ignoring malformed command allowlist entry #{snippet.inspect}: #{reason}")
      end

      # Stored entries are argv token arrays; render one as the space-joined
      # prefix humans and audit records expect (issue #1003).
      def self.entry_text(entry)
        entry.is_a?(Array) ? entry.join(" ") : entry.to_s
      end

      private

      def reload(entries)
        list = Array(entries)
        @command_allowlist = normalize_allowlist(list)
        @compound_allowlist = normalize_compound_allowlist(list)
      end

      # Entries are shell-argv grammars; quoted and unquoted spellings share
      # one tokenization so the AST and raw gates agree. Invalid quoting fails closed.
      def normalize_allowlist(entries)
        Array(entries).filter_map do |entry|
          tokens, error, raw = self.class.parse_entry(entry)
          if error
            snippet = raw[0, 80]
            self.class.warn_malformed(snippet, error)
            next
          end
          tokens
        end
      end

      # Fail-closed limits: only toplevel `&&`, `||`, `;` between simple
      # commands are representable. Pipelines, `&`, newlines and subshells
      # are unsupported; redirects and pre-command assignments are compared
      # by exact signature, so only expressions with the same signatures as
      # the entry match a compound entry (flat per-segment entries stay
      # unaffected).
      def normalize_compound_allowlist(entries)
        entries.each_with_object([]) do |entry, out|
          _tokens, error, raw = self.class.parse_entry(entry)
          next if error || !raw.match?(/[;&|\n]/)

          invocations, warnings = Rubik::Security::Classifier::Parser.parse(raw)
          next unless warnings.empty?

          shape = compound_shape(invocations)
          out << shape.merge(raw: raw) if shape
        rescue StandardError, SystemStackError
          next
        end
      end

      # Structural fingerprint of a parsed expression, or nil when it cannot
      # be safely represented by a compound entry. Operators capture the
      # separator before each segment; redirects and assignments are compared
      # by exact signature so an entry never admits added side effects.
      def compound_shape(invocations)
        return nil if invocations.length < 2

        operators = invocations.map(&:operator_before)
        return nil unless operators.first.nil?
        return nil unless operators.drop(1).all? { |op| COMPOUND_OPERATORS.include?(op) }
        return nil if invocations.any? do |inv|
          inv.pipeline_length != 1 || inv.is_background || inv.context != "toplevel" ||
          inv.argv.empty? || self.class.escaped_argument?(inv.argv)
        end

        {
          segments: invocations.map(&:argv),
          operators: operators,
          redirects: invocations.map { |inv| redirect_signature(inv) },
          assignments: invocations.map { |inv| Array(inv.assignments) }
        }
      end

      def redirect_signature(inv)
        Array(inv.respond_to?(:redirects) ? inv.redirects : []).map { |r| [r.operator, r.target] }
      end

      # Shape of an AST's expression, or [] when the expression cannot be
      # verified. Empty means no compound entry can match.
      def compound_shape_for_ast(ast)
        expression = ast.respond_to?(:expression) ? ast.expression : nil
        return nil unless expression.is_a?(String) && !expression.empty?

        invocations, warnings = Rubik::Security::Classifier::Parser.parse(expression)
        return nil unless warnings.empty?

        shape = compound_shape(invocations)
        return nil unless shape && shape[:segments] == ast.commands.to_a.map(&:argv)

        shape
      rescue StandardError, SystemStackError
        nil
      end

      def compound_allowlist_match?(ast)
        return false if @compound_allowlist.empty?

        shape = compound_shape_for_ast(ast)
        return false unless shape

        @compound_allowlist.any? { |entry| compound_entry_match?(entry, ast, shape) }
      end

      def compound_entry_match?(entry, ast, shape = compound_shape_for_ast(ast))
        return false unless shape

        ast_commands = ast.commands.to_a
        return false if entry[:segments].length != ast_commands.length
        return false unless entry[:operators] == shape[:operators]
        return false unless entry[:redirects] == shape[:redirects]
        return false unless entry[:assignments] == shape[:assignments]

        entry[:segments].zip(ast_commands).all? do |segment_argv, cmd|
          command_matches_allowlist?(cmd, entries: [segment_argv])
        end
      rescue StandardError, SystemStackError
        false
      end

      def canonical_binary_path(bin)
        return nil if bin.nil? || bin.to_s.empty?

        str = bin.to_s
        if str.include?("/") || str.include?("\\") || File.exist?(str)
          Rubik::Platform.normalize_path(File.expand_path(str))
        else
          resolved = Rubik::Platform.which(str)
          resolved ? Rubik::Platform.normalize_path(resolved) : nil
        end
      end

      def binary_allowlist_match?(arg, token)
        return true if arg == token
        # Windows exe-alias fast path (#103): on a windows host "node.exe"
        # IS the allowlisted "node" — a lexical alias, no filesystem probe.
        # The canonical-path probe below resolves through Platform.which +
        # File.file?, a second host seam the windows? stub cannot cover (a
        # linux host has no node.exe on disk, so the probe fails and the
        # allowlist would dead-close). On a posix host the alias is FALSE:
        # node.exe is a different binary than node there.
        return true if windows_executable_alias?(arg, token)

        c_arg = canonical_binary_path(arg)
        c_token = canonical_binary_path(token)

        return true if c_arg && c_token && Rubik::Platform.path_equal?(c_arg, c_token)

        false
      end

      # True when arg carries an executable extension from PATHEXT and its
      # stem equals the token (case-insensitive — windows path semantics).
      # Bare stems only: a path-form arg ("C:/x/node.exe") keeps going
      # through the canonical-path probe, which resolves both sides.
      def windows_executable_alias?(arg, token)
        return false unless Rubik::Platform.windows?

        ext = ::File.extname(arg)
        return false if ext.empty? || !Rubik::Platform.pathext.include?(ext.downcase)

        arg.delete_suffix(ext).casecmp?(token)
      end

      # Returns the covering entry for an AST command, or false.
      #
      # An entry is seeded ONLY at offset 0 of the outermost argv — never by
      # scanning for a mid-argv match, so `sudo shutdown` can never match an
      # entry `shutdown`. Coverage then propagates down argv-token delegations
      # as (covering_entry, entry_pos), where entry_pos is the index of the
      # entry token aligned with the current argv's first token. At each level
      # `matched` counts consecutive entry tokens (from entry_pos) matched by
      # argv from position 0. A wrapper may hand coverage to an inner at
      # `tail_start` only when the wrapper tokens argv[0...tail_start] lie
      # inside that matched prefix; two continuations exist:
      #   * suffix continuation: inner aligns at entry_pos + tail_start and
      #     must consume entry[entry_pos + tail_start..] (e.g. `bundle exec
      #     nanoc compile` -> `nanoc compile`);
      #   * doubled-wrapper replay: when the wrapper consumed exactly the
      #     matched prefix, the inner may also re-anchor at entry_pos 0 and
      #     must consume the full entry (e.g. `bundle exec bundle exec nanoc
      #     compile`).
      # A leaf must consume its entire remaining entry suffix, so a shorter
      # command never matches. Neither path can authorize wrapper tokens
      # absent from the entry.
      def command_matches_allowlist?(result, entries: @command_allowlist, covering_entry: nil, entry_pos: 0)
        argv = result.respond_to?(:argv) ? result.argv : nil
        return false if argv.nil? || argv.empty?

        if covering_entry.nil?
          # Seed ONLY at offset 0 of the outer argv; never scan for an entry
          # at an inner delegation tail. Try candidates in order so a shorter
          # partial-matching entry cannot mask a full-prefix entry.
          covering_entry = entries.find do |candidate|
            entry_prefix_match_length(candidate, 0, argv).positive? &&
              entry_covers_command?(result, argv, entries, candidate, 0)
          end
          return false unless covering_entry
        end

        entry_covers_command?(result, argv, entries, covering_entry, entry_pos) && covering_entry
      end

      # True when (covering_entry, entry_pos) covers this command and every
      # delegated inner recursively. Dangerous shell builtins (`source`, `.`)
      # are never rescuable by allowlist at any delegation level: they execute
      # arbitrary file content by design. Checked here (not only at seed time)
      # so propagation into an inner command cannot bypass the invariant.
      def entry_covers_command?(result, argv, entries, covering_entry, entry_pos)
        return false if Rubik::Security::Classifier::Engine.builtin_dangerous?(argv[0])

        inners = result.respond_to?(:inner_commands) ? Array(result.inner_commands) : []
        matched = entry_prefix_match_length(covering_entry, entry_pos, argv)
        return false if matched.zero?
        return false if inners.empty? && matched < covering_entry.length - entry_pos

        inners.all? do |inner|
          tail_start = delegated_tail_start(inner, argv)
          unless tail_start && tail_start <= matched
            # Expression and env-assignment inners (or non-contiguous tails)
            # execute a value, not an argv tail: they need their own entry.
            next command_matches_allowlist?(inner, entries: entries)
          end

          continuation_pos = entry_pos + tail_start
          positions = []
          positions << continuation_pos if continuation_pos < covering_entry.length
          # The wrapper tokens argv[0...tail_start] were matched by the
          # covering_entry slice at entry_pos; re-anchoring the inner at 0
          # still requires it to consume the full entry from the start.
          positions << 0 if continuation_pos == matched &&
                            argv[0...tail_start] == covering_entry[entry_pos...(entry_pos + tail_start)]
          positions.any? do |pos|
            entry_covers_command?(inner, inner.argv, entries, covering_entry, pos)
          end
        end
      end

      # Number of consecutive entry tokens from entry_pos matched by argv from
      # position 0 (binary canonical-path probe at argv[0], equality elsewhere).
      # A backslash in an argument makes its meaning depend on quote context,
      # so such an argv is never verifiable.
      def entry_prefix_match_length(entry, entry_pos, argv)
        return 0 if self.class.escaped_argument?(argv)

        limit = [entry.length - entry_pos, argv.length].min
        count = 0
        while count < limit
          token = entry[entry_pos + count]
          arg = argv[count]
          ok = count.zero? ? binary_allowlist_match?(arg, token) : arg == token
          break unless ok

          count += 1
        end
        count
      end

      # Index of inner's first token when it is a strict contiguous argv
      # suffix reached through an argv-token delegation mode; nil otherwise.
      # Expression-mode (`bash -c`, `eval`) and synthetic `env_assignment`
      # inners execute a parsed value, not trailing argv tokens.
      def delegated_tail_start(inner, argv)
        return nil unless inner.respond_to?(:delegation_mode)
        return nil unless ARGV_TOKEN_DELEGATION_MODES.include?(inner.delegation_mode.to_s)

        inner_argv = inner.respond_to?(:argv) ? inner.argv : nil
        return nil if inner_argv.nil? || inner_argv.empty? || inner_argv.length >= argv.length

        start = argv.length - inner_argv.length
        argv.last(inner_argv.length) == inner_argv ? start : nil
      end

      public

      # The single token-prefix matching home shared by the AST path
      # (#command_matches_allowlist?) and the raw Shellwords path
      # (#command_allowlisted_raw?) — two callers, one contract: an entry
      # matches when its tokens are a prefix of argv (position 0 through the
      # binary canonical-path probe, the rest by equality).
      #
      # A backslash in an argument makes its meaning depend on the quote
      # context the parsed command no longer carries, so it is never
      # verifiable; the raw gate refuses the same commands.
      def allowlist_match_argv?(argv)
        !allowlist_match_entry(argv).nil?
      end

      # The matching entry (as authored) or nil. Split out of
      # #allowlist_match_argv? (issue #1003) so the audit trail can name the
      # exact prefix that opened the gate and the editor can warn about
      # cross-valve redundancy — without changing the boolean verdict.
      def allowlist_match_entry(argv)
        @command_allowlist.find { |entry| allowlist_match_entry_against?(argv, entry) }
      end

      # Matching entry (as authored) for a full AST, or nil. Used by the audit
      # trail to name the exact prefix — flat or compound — that opened the gate.
      def allowlist_match_for_ast(ast)
        return nil unless ast.respond_to?(:commands)

        ast_commands = ast.commands.to_a
        return nil if ast_commands.empty?

        shape = compound_shape_for_ast(ast)
        compound = shape && @compound_allowlist.find { |entry| compound_entry_match?(entry, ast, shape) }
        return compound[:raw] if compound

        # Flat path: every segment must be covered by an entry; name the entry
        # from the last (decisive) segment rather than always the first one.
        ast_commands.map { |cmd| command_matches_allowlist?(cmd) }.last || nil
      rescue StandardError, SystemStackError
        nil
      end

      def allowlist_match_entry_against?(argv, entry)
        return false if self.class.escaped_argument?(argv)
        return false if entry.length > argv.length

        entry.each_with_index.all? do |token, i|
          arg = argv[i]
          if i.zero?
            binary_allowlist_match?(arg, token)
          else
            arg == token
          end
        end
      end
    end
  end
end
