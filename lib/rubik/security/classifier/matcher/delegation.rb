# frozen_string_literal: true

require_relative "../models"

module Rubik
  module Security
    module Classifier
      module Matcher
        module Delegation
          ASSIGNMENT_RE = /\A[A-Za-z_][A-Za-z0-9_]*=/
          # Variables whose VALUE the host command executes as a shell
          # command (git ssh/editor/pager hooks, shell startup files,
          # askpass helpers) or loads as code (issue #670). An
          # unclassifiable payload here must fail closed instead of hiding
          # behind a clean outer allowlist entry (issue #540). Shared with
          # the Engine so prefix assignments and `env`-wrapped assignments
          # classify through one list (issue #739).
          EXECUTED_ENV_VARS = [
            "GIT_SSH", "GIT_SSH_COMMAND", "GIT_EDITOR", "GIT_SEQUENCE_EDITOR", "GIT_EXTERNAL_DIFF",
            "GIT_PAGER", "GIT_ASKPASS", "EDITOR", "VISUAL", "PAGER", "SHELL", "BASH_ENV", "ENV",
            "SSH_ASKPASS", "SSH_COMMAND", "LESSOPEN",
            "LD_PRELOAD", "LD_LIBRARY_PATH", "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH",
            "NODE_OPTIONS", "NODE_PATH", "PERL5OPT", "PERL5LIB",
            "RUBYLIB", "RUBYOPT", "PYTHONPATH", "PYTHONINSPECT", "PYTHONSTARTUP"
          ].freeze
          EXECUTED_ENV_PREFIXES = ["GIT_CONFIG_"].freeze

          def self.executed_env_var?(name)
            n = name.to_s
            EXECUTED_ENV_VARS.include?(n) || EXECUTED_ENV_PREFIXES.any? { |prefix| n.start_with?(prefix) }
          end

          # False-positive firewall for ORDINARY env values: they are usually
          # scalars (LANG=C) or config blobs (CFLAGS="-O2 -Wall"). A value
          # counts as a command payload only when it parses into an
          # invocation whose binary the database KNOWS or that is invoked by
          # path — the same trust boundary the matcher applies to any
          # argv[0]. Host-executed variables bypass this firewall and fail
          # closed with an UNKNOWN floor.
          def self.command_shaped?(inner_invs, database, shell: nil)
            inner_invs.any? do |inv|
              binary = inv.argv.first.to_s
              !binary.empty? && !binary.start_with?("-") &&
                (database.get(binary, shell: shell) || binary.include?("/") || binary.include?("\\"))
            end
          end

          def self.handle_delegation(
            remaining_positional, delegation, database, full_argv,
            command_def, parse_warnings, shell: nil, &
          )
            results = []

            case delegation.mode
            when DelegationMode::REST_ARE_ARGV
              inner_argv = remaining_positional.dup
              stripped_assignments = []
              stripped_assignments << inner_argv.shift while delegation.strip_assignments && inner_argv.first&.match?(ASSIGNMENT_RE)

              # `env GIT_SSH_COMMAND='rm -rf x' git status`: stripping the
              # assignment off the delegated argv must not discard the
              # payload — the wrapped command still executes the VALUE.
              # Classify it like the prefix form (issue #739).
              stripped_assignments.each do |assignment|
                results.concat(classify_stripped_assignment(
                                 assignment, database, shell: shell, parse_warnings: parse_warnings, &
                               ))
              end

              if inner_argv.any?
                results << match_inner_command(
                  inner_argv, database, delegation_mode: "rest_are_argv",
                                        delegation_source: command_def.command, min_classification: delegation.min_classification,
                                        parse_warnings: parse_warnings, &
                )
              end

            when DelegationMode::AFTER_SEPARATOR
              separator = delegation.separator || "--"
              sep_index = remaining_positional.index(separator)
              if sep_index
                inner_argv = remaining_positional[(sep_index + 1)..]
                if inner_argv.any?
                  results << match_inner_command(
                    inner_argv, database, delegation_mode: "after_separator",
                                          delegation_source: separator, min_classification: delegation.min_classification,
                                          parse_warnings: parse_warnings, &
                  )
                end
              end

            when DelegationMode::ARGS_ARE_EXPRESSION
              expr_val = full_argv[1..].join(" ")
              if expr_val.strip.length.positive?
                require_relative "../parser"
                inner_invs, nested_warns = Parser.parse(expr_val, shell: shell)
                record_warnings(parse_warnings, nested_warns)
                inner_invs.each do |inv|
                  results << match_inner_command(
                    inv.argv, database, delegation_mode: "args_are_expression",
                                        delegation_source: command_def.command, min_classification: delegation.min_classification,
                                        parse_warnings: parse_warnings, redirects: inv.redirects, &
                  )
                end
              end

            when DelegationMode::FLAG_VALUE_IS_EXPRESSION
              return results unless delegation.flag

              expr_val = find_flag_value(full_argv, delegation.flag)
              if expr_val
                require_relative "../parser"
                inner_invs, nested_warns = Parser.parse(expr_val, shell: shell)
                record_warnings(parse_warnings, nested_warns)
                inner_invs.each do |inv|
                  results << match_inner_command(
                    inv.argv, database, delegation_mode: "flag_value_is_expression",
                                        delegation_source: delegation.flag, min_classification: delegation.min_classification,
                                        parse_warnings: parse_warnings, redirects: inv.redirects, &
                  )
                end
              end
            end

            results
          end

          # Mirror of the Engine's prefix-assignment classification
          # (apply_assignment_payloads) for assignments stripped by the
          # REST_ARE_ARGV delegation path: parse the VALUE, keep the
          # ordinary-variable firewall, and floor host-executed variables
          # that cannot be classified to UNKNOWN (issues #540, #739).
          def self.classify_stripped_assignment(assignment, database, shell:, parse_warnings:, &matcher_proc)
            name, value = assignment.split("=", 2)
            value = strip_quotes(value.to_s)
            return [] if value.strip.empty?

            executed = executed_env_var?(name)
            require_relative "../parser"
            inner_invs, warnings = Parser.parse(value, shell: shell)
            record_warnings(parse_warnings, warnings)
            if inner_invs.empty? && executed
              # A code-loading variable holding an opaque flag blob (e.g.
              # `NODE_OPTIONS=--require=...`) parses to no command at all.
              # Surface it as an UNKNOWN inner so the outer allowlist cannot
              # rescue a command whose runtime was silently reconfigured.
              return [match_inner_command(
                [name], database,
                delegation_mode: "env_assignment", delegation_source: name,
                min_classification: Classification::UNKNOWN,
                parse_warnings: parse_warnings, &matcher_proc
              )]
            end
            return [] if inner_invs.empty?

            shaped = command_shaped?(inner_invs, database, shell: shell)
            # A host-executed variable whose payload we cannot classify is
            # the #540 bypass: floor it to UNKNOWN so the gate fails closed
            # instead of trusting the outer allowlist entry.
            return [] if !shaped && !executed

            floor = executed && !shaped ? Classification::UNKNOWN : nil

            inner_invs.map do |inner_inv|
              match_inner_command(
                inner_inv.argv, database,
                delegation_mode: "env_assignment",
                delegation_source: name,
                min_classification: floor,
                parse_warnings: parse_warnings,
                redirects: inner_inv.redirects, &matcher_proc
              )
            end
          end

          def self.handle_option_delegation(
            opt_name, delegation, delegation_tokens, database,
            parse_warnings, &
          )
            return [] unless delegation.mode == DelegationMode::TERMINATED_ARGV
            return [] if delegation_tokens.empty?

            # Keep `{}` when it is argv[0]: the matched path is executed directly
            # and must fail closed as an unknown binary rather than returning []
            # or promoting argv[1] into command position.
            inner_argv = delegation_tokens.first == "{}" ? delegation_tokens.dup : delegation_tokens.reject { |t| t == "{}" }
            return [] if inner_argv.empty?

            [match_inner_command(
              inner_argv, database, delegation_mode: "terminated_argv",
                                    delegation_source: opt_name, min_classification: delegation.min_classification,
                                    parse_warnings: parse_warnings, &
            )]
          end

          def self.match_inner_command(
            argv, database, delegation_mode:, delegation_source:,
            min_classification: nil, parse_warnings: nil, redirects: [], &matcher_proc
          )
            inner_inv = CommandInvocation.new(
              argv: argv, redirects: [], position_in_pipeline: 0,
              pipeline_length: 1, context: "toplevel", operator_before: nil,
              is_background: false
            )

            inner_result = matcher_proc.call(inner_inv, database, parse_warnings)

            reason = inner_result.classification_reason
            classification = inner_result.classification
            risk = inner_result.risk
            if min_classification && Classification.severity(min_classification) > Classification.severity(classification)
              # Append, never overwrite: the inner's own evidence ("command
              # not in database", option override) stays visible.
              floor = "elevated by delegation floor to #{min_classification}"
              reason = reason ? "#{reason}; #{floor}" : floor
              classification = Classification.max_severity(classification, min_classification)
              risk = Risk.max_severity(risk, default_risk(min_classification))
            end

            risk = clamp_risk(classification, risk)

            InnerCommandResult.new(
              delegation_mode: delegation_mode,
              delegation_source: delegation_source,
              command: inner_result.command,
              argv: argv.dup,
              classification: classification,
              risk: risk,
              matched_rule: inner_result.matched_rule,
              inner_commands: inner_result.inner_commands,
              ignored_options: inner_result.ignored_options,
              remaining_options: inner_result.remaining_options,
              classification_reason: reason,
              overriding_option: inner_result.overriding_option,
              options: inner_result.options,
              positionals: inner_result.positionals,
              redirects: Array(redirects)
            )
          end

          def self.find_flag_value(argv, flag)
            argv.each_with_index do |token, i|
              return strip_quotes(argv[i + 1]) if token == flag && i + 1 < argv.size
              return strip_quotes(token[(flag.length + 1)..]) if token.start_with?("#{flag}=")
            end
            nil
          end

          def self.strip_quotes(str)
            s = str.to_s
            if s.length >= 2 && ((s.start_with?('"') && s.end_with?('"')) ||
               (s.start_with?("'") && s.end_with?("'")))
              return s[1..-2]
            end

            s
          end

          def self.record_warnings(collector, warnings)
            return if collector.nil? || warnings.nil?

            warnings.each do |w|
              collector << w unless collector.include?(w)
            end
          end

          def self.default_risk(classification)
            case classification
            when Classification::DANGEROUS, Classification::UNKNOWN
              Risk::HIGH
            when Classification::READONLY
              Risk::LOW
            else
              Risk::MEDIUM
            end
          end

          def self.clamp_risk(classification, risk)
            if [Classification::DANGEROUS, Classification::UNKNOWN].include?(classification)
              Risk::HIGH
            else
              risk
            end
          end
        end
      end
    end
  end
end
