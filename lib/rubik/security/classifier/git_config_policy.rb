# frozen_string_literal: true

require_relative "models"
require_relative "parser"
require_relative "matcher"

module Rubik
  module Security
    module Classifier
      # Pre-subcommand git config assignments and execution-risk checks
      # extracted from Classifier::Engine (issue #1232).
      class GitConfigPolicy
        # Pre-subcommand git config assignments that redirect execution
        # (editors, hooks, pagers, ssh, aliases). Global-option stripping
        # removes these before subcommand options are evaluated, so the
        # Engine must gate them from the raw argv (#539 residual).
        GIT_CONFIG_FLAGS = ["-c", "--config"].freeze
        # Values of these options are prose/payload, never config flags —
        # `git commit -m "--config=core.editor=evil"` must stay a commit.
        GIT_MESSAGE_OPTIONS = ["-m", "--message", "--fixup", "--squash"].freeze
        DANGEROUS_GIT_CONFIG_KEYS = [
          "core.editor", "core.hookspath", "core.pager", "core.sshcommand",
          "core.fsmonitor", "core.gitproxy", "diff.external", "include.path",
          "credential.helper", "sequence.editor"
        ].freeze
        DANGEROUS_GIT_CONFIG_PATTERNS = [
          /\Aalias\./i,
          /\Aincludeif\..*\.path\z/i,
          /\Aprotocol\..*\.allow\z/i,
          /\Afilter\..*/i,
          /\Amerge\..*\.driver\z/i,
          /\Adiff\..*\.command\z/i,
          /\Adifftool\..*\.cmd\z/i,
          /\Aurl\..*\.insteadof\z/i,
          /\Asubmodule\..*\.url\z/i
        ].freeze
        # `ext::`/`fd::`/`<helper>::` transports spawn a shell (issue #670).
        DANGEROUS_GIT_URL_SCHEME = /\A[a-zA-Z][a-zA-Z0-9+.-]*::/

        def initialize(database:, shell:, append_reason:)
          @database = database
          @shell = shell
          @append_reason = append_reason
        end

        # `git -c core.editor='curl ... | bash' clone ...` is stripped as a
        # global option before subcommand options run, so the payload stayed
        # invisible (#539 residual). Gate the dangerous key directly and
        # surface its value through inner-command classification so the
        # verdict is at least as strict as typing the payload itself.
        def apply_git_config_overrides(result, inv, parse_warnings)
          return result unless result.command.first.to_s == "git"

          assignments = dangerous_git_config_assignments(result, inv.argv)
          execution_risk = git_execution_risks?(result, inv)
          return result if assignments.empty? && !execution_risk

          inners = assignments.flat_map do |key, value|
            inner_invs, warnings = Parser.parse(value, shell: @shell)
            Matcher::Delegation.record_warnings(parse_warnings, warnings)
            inner_invs.map do |inner_inv|
              Matcher::Delegation.match_inner_command(
                inner_inv.argv, @database,
                delegation_mode: "git_config",
                delegation_source: key,
                parse_warnings: parse_warnings,
                redirects: inner_inv.redirects
              ) { |i, db, w| Matcher.match_command(i, db, w, shell: @shell) }
            end
          end

          detail = if assignments.empty?
                     "dangerous git execution path"
                   else
                     "dangerous git config #{assignments.map(&:first).join(', ')}"
                   end
          reason = @append_reason.call(result.classification_reason, detail)
          result.with(
            inner_commands: result.inner_commands + inners,
            classification: Classification::DANGEROUS,
            risk: Risk::HIGH,
            classification_reason: reason
          )
        end

        private

        def dangerous_git_config_key?(key)
          k = key.to_s.downcase
          DANGEROUS_GIT_CONFIG_KEYS.include?(k) || DANGEROUS_GIT_CONFIG_PATTERNS.any? { |p| p.match?(k) }
        end

        # Message-option values are prose, never flags or remote URLs —
        # `git commit -m "foo::bar"` must stay an ordinary commit.
        def git_scannable_tokens(argv)
          skipped = {}
          GIT_MESSAGE_OPTIONS.each do |opt|
            argv.each_with_index { |token, i| skipped[i + 1] = true if token == opt }
          end
          argv.each_with_index.reject do |token, i|
            skipped[i] || GIT_MESSAGE_OPTIONS.any? { |opt| token.start_with?("#{opt}=") }
          end
        end

        # `ext::`, `fd::` and helper transports spawn a shell; a `+` refspec
        # force-updates a ref just like `-f` (issue #670).
        def git_execution_risks?(result, inv)
          return false unless result.command.first.to_s == "git"

          tokens = git_scannable_tokens(inv.argv).map(&:first)
          return true if tokens.any? { |t| DANGEROUS_GIT_URL_SCHEME.match?(t) }
          return true if result.command[1] == "push" && tokens.any? { |t| t.start_with?("+") }

          false
        end

        def dangerous_git_config_assignments(result, argv)
          return [] unless result.command.first.to_s == "git"

          assignments = []

          # `git config <key> <value>` writes the key directly; a dangerous
          # key here changes how git executes later commands (issue #670).
          if result.command[1] == "config"
            rest = (argv[2..] || []).dup
            while (opt = rest.first)
              if ["--global", "--system", "--local", "--worktree"].include?(opt) ||
                 (opt.start_with?("--file=", "-f") && opt.length > 2)
                # Scope flags and attached `--file=`/`-f` forms each consume
                # one token. Missing the attached forms let the option itself
                # be read as the key, hiding the real dangerous key (#703).
                rest.shift
              elsif ["--file", "-f"].include?(opt)
                rest.shift(2)
              else
                break
              end
            end
            key = rest.first
            value = rest[1]
            assignments << [key, value] if key && value && dangerous_git_config_key?(key)
          end

          # Scan every position: `-c`/`--config` are global options but git
          # accepts them after the subcommand too, and stripping them before
          # subcommand options (issue #539) otherwise hides the payload.
          git_scannable_tokens(argv).each do |token, i|
            spec = if GIT_CONFIG_FLAGS.include?(token)
                     argv[i + 1].to_s
                   elsif token.start_with?("--config=")
                     token.delete_prefix("--config=")
                   elsif token.start_with?("-c") && token.length > 2
                     token[2..]
                   end
            next if spec.nil? || !spec.include?("=")

            key, payload = spec.split("=", 2)
            assignments << [key, payload] if dangerous_git_config_key?(key)
          end
          assignments
        end
      end
    end
  end
end
