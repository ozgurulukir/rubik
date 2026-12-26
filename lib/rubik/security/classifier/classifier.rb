# frozen_string_literal: true

require_relative "models"
require_relative "database"
require_relative "parser"
require_relative "matcher"
require_relative "git_config_policy"
require_relative "path_policy"
require_relative "expression_assembler"

module Rubik
  module Security
    module Classifier
      class Engine
        def self.default_database
          @default_database ||= CommandDatabase.new
        end

        def self.classify_expression(expression, database: nil, shell: nil, root: nil)
          new(database: database, shell: shell, root: root).classify(expression)
        end

        # Public interface predicate over the Matcher's builtin vocabulary.
        # External gates (e.g. Guard's allowlist) depend on this instead of
        # reaching into Matcher::BUILTIN_DANGEROUS_CMDS — a non-interface
        # constant of another module.
        def self.builtin_dangerous?(binary)
          Matcher::BUILTIN_DANGEROUS_CMDS.include?(binary.to_s)
        end

        def initialize(database: nil, shell: nil, root: nil)
          @database = database || self.class.default_database
          @shell = shell
          @root = root
          @paths = PathPolicy.new(root: @root)
          @git = GitConfigPolicy.new(
            database: @database,
            shell: @shell,
            append_reason: method(:append_reason)
          )
          @expression = ExpressionAssembler.new(
            path_policy: @paths,
            extract_paths: method(:extract_paths),
            inner_redirects: method(:inner_redirects)
          )
        end

        def classify(expression)
          invocations, parse_warnings = Parser.parse(expression, shell: @shell)
          command_results = []
          all_redirects = []

          invocations.each do |inv|
            result = classify_invocation(inv, parse_warnings)
            command_results << result
            all_redirects.concat(inv.redirects)
          end

          @expression.build_expression_result(expression, command_results, all_redirects, parse_warnings)
        end

        def system_path?(path)
          @paths.system_path?(path)
        end

        private

        def classify_invocation(inv, parse_warnings)
          result = if inv.argv.any? && inv.argv[0].start_with?("$")
                     CommandResult.new(
                       command: [inv.argv[0]], argv: inv.argv.dup, classification: Classification::DANGEROUS,
                       risk: Risk::HIGH, matched_rule: nil, inner_commands: [],
                       classification_reason: "variable expansion in command position"
                     )
                   else
                     Matcher.match_command(inv, @database, parse_warnings, shell: @shell)
                   end

          # Pre-command env assignments (VAR="value cmd"): the wrapped
          # command may execute the VALUE (GIT_SSH_COMMAND) — classify it
          # as a sibling inner command BEFORE redirects/system-path checks
          # so the rest of the pipeline sees the elevation.
          result = apply_assignment_payloads(result, inv, parse_warnings)
          result = @git.apply_git_config_overrides(result, inv, parse_warnings)

          write_paths, read_paths, all_temp = extract_paths(inv.redirects)
          result = apply_redirects(result, inv.redirects, write_paths, all_temp)
          result = apply_network_checks(result, inv)
          result = apply_backgrounding(result, inv)
          result = apply_system_path_elevation(result, inv)

          result.with(write_paths: (write_paths.empty? ? nil : write_paths),
                      read_paths: (read_paths.empty? ? nil : read_paths))
        end

        # `GIT_SSH_COMMAND="node -e evil" git push` — git executes the value
        # as a shell command; `FOO=$(rm -rf /) cmd` substitutes one in. The
        # VALUE becomes a classification input through the same inner-command
        # machinery delegation uses, while the outer argv stays untouched so
        # allowlist entries never derive from assignment payloads.
        def apply_assignment_payloads(result, inv, parse_warnings)
          return result if inv.assignments.empty?

          inners = inv.assignments.flat_map do |assignment|
            name, value = assignment.split("=", 2)
            value = Matcher::Delegation.strip_quotes(value.to_s)
            next [] if value.strip.empty?

            executed = Matcher::Delegation.executed_env_var?(name)
            inner_invs, warnings = Parser.parse(value, shell: @shell)
            Matcher::Delegation.record_warnings(parse_warnings, warnings)
            if inner_invs.empty? && executed
              # A code-loading variable holding an opaque flag blob (e.g.
              # `NODE_OPTIONS=--require=...`) parses to no command at all.
              # Surface it as an UNKNOWN inner so the outer allowlist cannot
              # rescue a command whose runtime was silently reconfigured.
              next [Matcher::Delegation.match_inner_command(
                [name], @database,
                delegation_mode: "env_assignment", delegation_source: name,
                min_classification: Classification::UNKNOWN,
                parse_warnings: parse_warnings
              ) { |i, db, w| Matcher.match_command(i, db, w, shell: @shell) }]
            end
            next [] if inner_invs.empty?

            shaped = Matcher::Delegation.command_shaped?(inner_invs, @database, shell: @shell)
            # A host-executed variable whose payload we cannot classify is
            # the #540 bypass: `GIT_SSH_COMMAND='nc ...' git push` used to
            # read as a clean `git push`. Floor it to UNKNOWN so the gate
            # fails closed instead of trusting the outer allowlist entry.
            next [] if !shaped && !executed

            floor = executed && !shaped ? Classification::UNKNOWN : nil

            inner_invs.map do |inner_inv|
              Matcher::Delegation.match_inner_command(
                inner_inv.argv, @database,
                delegation_mode: "env_assignment",
                delegation_source: name,
                min_classification: floor,
                parse_warnings: parse_warnings,
                redirects: inner_inv.redirects
              ) { |i, db, w| Matcher.match_command(i, db, w, shell: @shell) }
            end
          end
          return result if inners.empty?

          classification = result.classification
          risk = result.risk
          reason = result.classification_reason
          inners.each do |inner|
            if Classification.severity(inner.classification) > Classification.severity(classification)
              classification = Classification.max_severity(classification, inner.classification)
              reason = reason ? "#{reason}; elevated by env assignment payload" : "elevated by env assignment payload"
            end
            risk = Risk.max_severity(risk, inner.risk)
          end
          result.with(inner_commands: result.inner_commands + inners,
                      classification: classification, risk: risk, classification_reason: reason)
        end

        def extract_paths(redirects)
          write_paths = []
          read_paths = []
          all_temp = true

          redirects.each do |red|
            next unless @paths.real_file_path?(red.target)

            # The write predicate is shared with the parser's
            # affects_classification flag so the two lists cannot diverge;
            # it normalizes fd prefixes and the noclobber `|` suffix, making
            # `1>`, `2>>`, `>|` and `1>|` land on the same list as their
            # plain spellings (issue #738).
            if Parsers::BashExtractors.redirect_affects_classification(red.operator, red.target)
              write_paths << red.target
              all_temp = false unless @paths.temp_path?(red.target)
            elsif PathPolicy::READ_OPERATORS.include?(Parsers::BashExtractors.normalize_redirect_operator(red.operator))
              read_paths << red.target
            end
          end
          [write_paths, read_paths, all_temp]
        end

        def apply_redirects(result, redirects, write_paths, all_temp)
          c = result.classification
          r = result.risk
          reason = result.classification_reason

          redirects.each do |red|
            if red.affects_classification
              elevated = Classification.max_severity(c, Classification::LOCAL_EFFECTS)
              if elevated != c
                c = elevated
                reason = reason ? "#{reason}; elevated by output redirect" : "elevated by output redirect"
              end
              r = Risk.max_severity(r, Risk::MEDIUM) unless write_paths.any? && all_temp
            end

            next unless red.target.start_with?("/dev/tcp/") || red.target.start_with?("/dev/udp/")

            c = Classification::DANGEROUS
            r = Risk::HIGH
            reason = "elevated to DANGEROUS: /dev/tcp or /dev/udp access detected"
          end

          result.with(classification: c, risk: r, classification_reason: reason)
        end

        def apply_network_checks(result, inv)
          if inv.argv.any? { |arg| arg.start_with?("/dev/tcp/") || arg.start_with?("/dev/udp/") }
            return result.with(
              classification: Classification::DANGEROUS, risk: Risk::HIGH,
              classification_reason: "elevated to DANGEROUS: /dev/tcp or /dev/udp access detected"
            )
          end
          result
        end

        def apply_backgrounding(result, inv)
          return result unless inv.is_background

          c = Classification.max_severity(result.classification, Classification::LOCAL_EFFECTS)
          r = Risk.max_severity(result.risk, Risk::MEDIUM)
          reason = result.classification_reason ? "#{result.classification_reason}; elevated by backgrounding" : "elevated by backgrounding"
          result.with(classification: c, risk: r, classification_reason: reason)
        end

        def apply_system_path_elevation(result, inv)
          updated_inners = result.inner_commands.map { |inner| check_inner_system_paths(inner) }
          result = result.with(inner_commands: updated_inners) if updated_inners != result.inner_commands

          if result.inner_commands.any? { |i| i.classification == Classification::DANGEROUS }
            reason = "#{result.classification_reason}; elevated to DANGEROUS by inner command"
            result = result.with(classification: Classification::DANGEROUS, risk: Risk::HIGH, classification_reason: reason)
          end

          return result if Classification.severity(result.classification) < Classification.severity(Classification::LOCAL_EFFECTS)

          sys_paths = inv.argv.select { |t| system_path?(t) || @paths.dangerous_path_token?(t) }
          sys_paths.concat(@paths.option_value_tokens(inv.argv).select { |t| system_path?(t) || @paths.dangerous_path_token?(t) })
          sys_paths.concat(inv.redirects.map(&:target).select { |t| system_path?(t) || @paths.dangerous_path_token?(t) })

          if sys_paths.any? && result.classification != Classification::DANGEROUS
            reason = "#{result.classification_reason}; elevated to DANGEROUS: system path #{sys_paths[0]}"
            result = result.with(classification: Classification::DANGEROUS, risk: Risk::HIGH, classification_reason: reason)
          end
          result
        end

        def check_inner_system_paths(inner)
          # Redirect floor BEFORE the severity gate: an `echo ... > /etc/x`
          # inner sits at READONLY until its redirects lift it to LOCAL.
          inner = apply_inner_redirects(inner)
          updated_sub = inner.inner_commands.map { |sub| check_inner_system_paths(sub) }
          inner = inner.with(inner_commands: updated_sub) if updated_sub != inner.inner_commands

          if inner.inner_commands.any? { |sub| sub.classification == Classification::DANGEROUS }
            return inner.with(classification: Classification::DANGEROUS, risk: Risk::HIGH,
                              classification_reason: append_reason(inner.classification_reason,
                                                                   "elevated to DANGEROUS by inner command"))
          end

          return inner if Classification.severity(inner.classification) < Classification.severity(Classification::LOCAL_EFFECTS)

          sys_path = inner.argv.find { |t| system_path?(t) || @paths.dangerous_path_token?(t) }
          sys_path ||= @paths.option_value_tokens(inner.argv).find { |t| system_path?(t) || @paths.dangerous_path_token?(t) }
          if !sys_path && (inner.classification != Classification::DANGEROUS)
            # Redirect targets are attack surface too — the parser moved them
            # out of argv. Skipped when already DANGEROUS so a /dev/tcp
            # redirect does not stack a second reason (outer parity, line ~147).
            sys_path = inner_redirects(inner).map(&:target).find { |t| system_path?(t) || @paths.dangerous_path_token?(t) }
          end
          if sys_path
            inner.with(classification: Classification::DANGEROUS, risk: Risk::HIGH,
                       classification_reason: append_reason(inner.classification_reason,
                                                            "elevated to DANGEROUS: system path #{sys_path}"))
          else
            inner
          end
        end

        # Delegated scripts previously lost their redirects at the Matcher
        # boundary (the synthetic re-match was argv-only), so `bash -c
        # 'echo pwned > /etc/shadow'` classified clean while the unwrapped
        # form was blocked. The Matcher now transports redirects as plain
        # data; every bit of redirect semantics stays here — one source of
        # classification truth.
        def apply_inner_redirects(inner)
          redirects = inner_redirects(inner)
          return inner if redirects.empty?

          write_paths, _read_paths, all_temp = extract_paths(redirects)
          apply_redirects(inner, redirects, write_paths, all_temp)
        end

        # Nested layers may be plain CommandResults (no redirects field).
        def inner_redirects(inner)
          inner.respond_to?(:redirects) ? Array(inner.redirects) : []
        end

        # Inner elevations previously overwrote nothing (the reason field did
        # not exist on InnerCommandResult); when one now fires on a result
        # that already carries a reason, keep both, outer-elevation style.
        def append_reason(prefix, suffix)
          prefix.to_s.empty? ? suffix : "#{prefix}; #{suffix}"
        end
      end
    end
  end
end
