# frozen_string_literal: true

require_relative "../../../llm"
require_relative "../../../security/approval_broker"
require_relative "../../../config_reader"
require_relative "../base"
require_relative "support"

module Rubik
  module REPL
    module Commands
      module Workspace
        # Registration and helpers for !config (including operator-only write
        # gating, broker routing, and recursive secret masking).
        module ConfigCommand
          # SSOT lives in Config so the REPL gate and the untrusted-project
          # config filter cannot drift apart (issue #687).
          OPERATOR_ONLY_CONFIG_PREFIXES = Rubik::Config::OPERATOR_ONLY_CONFIG_PREFIXES

          # Credential-shaped header leaf names (llm.headers.Authorization) are
          # secrets even though their path does not end in api_key (issue #759).
          HEADER_LEAF_PATTERN = /\A(?:[^.]+\.)?headers\.([^.]+)\z/
          private_constant :HEADER_LEAF_PATTERN

          def self.operator_only_config_key?(key) = Rubik::Config.operator_only_config_key?(key)

          def self.operator_only_config_ancestor?(key) = Rubik::Config.operator_only_config_ancestor?(key)

          # Issue #809: an agent's operator-only key write may be narrowed by
          # the mode-aware approval broker (deny keeps this gate's refusal
          # byte-identical; ask escalates to the operator; auto/allow decide on
          # the operator-authored envelope). Invariant (a): a security.* write —
          # leaf OR bare root — is categorically NON-BROKERABLE: it is refused
          # here BEFORE the broker is consulted, even when an envelope entry
          # prefix-matches, because the envelope can never re-admit the
          # mutation of its own keys. The broker itself never mutates mode or
          # envelope; only an operator-authored config write can.
          def self.brokered_operator_only_write_approved?(key, ctx)
            # Issue #985: Unicode trim only (keys are case-sensitive); nil/blank
            # returns false BEFORE the security check and broker consult, so an
            # NBSP-padded "security.x" can never reach the broker.
            k = Rubik::LLM::ToolCallId.trim_unicode_whitespace(key.to_s)
            return false if k.nil? || k.empty?

            return false if k == "security" || k.start_with?("security.")

            broker = Rubik::Security::ApprovalBroker.from_config(
              ctx.config,
              audit: (ctx.guard if ctx.guard.respond_to?(:log_audit))
            )
            verdict = broker.resolve(
              k,
              interactive: Rubik::Security::ApprovalBroker.session_interactive?(ctx.input, ctx.output),
              question: "Allow agent write to operator-only config key '#{k}'?",
              prompt: Rubik::Security::ApprovalBroker.keypress_prompt(ctx)
            )
            verdict.equal?(true)
          end

          # Secrets never render: plaintext shows as the redaction mask, while
          # a rubik-secret: pointer prints as-is (it names a location, not a
          # credential). The walk is recursive and threads the full dot-path, so
          # a parent key (!config get providers / !config get llm) cannot leak a
          # nested api_key leaf, an MCP env credential or a credential-shaped
          # header value into the transcript. Shared by get/set-echo/list so the
          # three surfaces cannot drift.
          def self.display_value(key, val)
            mask_display_secrets(key.to_s, val)
          end

          def self.register_config_command(shell)
            shell.register_command("config", description: "Get, set, or view runtime configuration (set|get|list|path)",
                                             usage: Support::USAGE_CONFIG, audience: :both) do |args, ctx|
              scope, clean_args = Base.parse_scope(args)
              # Issue #984: subcommand through ProviderKey.normalize —
              # the nil?/empty? guard below already treats "" (absent,
              # blank, or invalid) as usage.
              sub = Rubik::LLM::ProviderKey.normalize(clean_args.first)

              if sub.nil? || sub.empty?
                ctx.out.puts Support::USAGE_CONFIG
              elsif ["path", "paths"].include?(sub)
                ctx.out.puts "Global Config  : #{ctx.config.global_config_path} (exists: #{File.exist?(ctx.config.global_config_path)})"
                ctx.out.puts "Project Config : #{ctx.config.project_config_path} (exists: #{File.exist?(ctx.config.project_config_path)})"
              elsif sub == "get"
                # Issue #985: same one-time Unicode trim as set (trim only, never
                # downcased), so a padded key reads the real key it would write.
                key = Rubik::LLM::ToolCallId.trim_unicode_whitespace(clean_args[1].to_s)
                if key.nil? || key.empty?
                  ctx.out.puts "Usage: !config get <key>"
                else
                  val = ctx.config.fetch(key)
                  if val.nil?
                    ctx.out.puts "Config '#{key}' is not set or empty."
                  else
                    ctx.out.puts "#{key} = #{display_value(key, val)}"
                  end
                end
              elsif sub == "set"
                # Issue #985: normalize the key ONCE (Unicode trim only — keys are
                # case-sensitive, never downcased); gate, broker, config.set and
                # the echo all share this one value, so a padded key can neither
                # slip past the gate nor write a shadow segment. Nil/blank -> usage.
                key = Rubik::LLM::ToolCallId.trim_unicode_whitespace(clean_args[1].to_s)
                val = clean_args[2..]&.join(" ")
                if key.nil? || key.empty? || val.nil? || val.empty?
                  ctx.out.puts "Usage: !config set <key> <val> [--project|--global]"
                elsif ctx.agent_caller && (operator_only_config_key?(key) || operator_only_config_ancestor?(key)) &&
                      !brokered_operator_only_write_approved?(key, ctx)
                  # Security boundary: agents cannot alter security, sandbox, subagent governance,
                  # plugins (arbitrary code execution), LSP binary commands, or external write
                  # policies. An ANCESTOR of an operator-only prefix passes the prefix gate, but
                  # replacing the bare root resets every protected leaf under it to its permissive
                  # default (issue #759), so roots like "buffer" / "tools" are refused too.
                  # Issue #809: the refusal may be narrowed ONLY by the mode-aware
                  # approval broker (Security::ApprovalBroker) — never for a
                  # security.* key, which is refused unconditionally below.
                  ctx.out.puts "Security Error: configuration key '#{key}' is operator-only and cannot be altered by autonomous agents."
                else
                  begin
                    res = ctx.config.set(key, val, persist: scope)
                  rescue ArgumentError, EncodingError => e
                    # Schema coercion raises before any mutation; keep the
                    # error inside the command instead of escaping the REPL.
                    # EncodingError: invalid-UTF8 values trip the coercion
                    # layer's ASCII strip (Encoding::CompatibilityError)
                    # before its ArgumentError validation (issue #985).
                    ctx.out.puts "Error: #{e.message}"
                    next
                  end
                  next if Base.report_persist_failure(ctx, res, scope)

                  ctx.out.puts "Config '#{key}' updated to '#{display_value(key, val)}' [#{Base.scope_label(scope)}]."
                  if (info = res[:secret]) && info[:stored]
                    ctx.out.puts "  Secret stored via #{info[:backend]} secret store; the config file holds only a reference."
                  elsif (info = res[:secret]) && info[:warning]
                    ctx.out.puts "  Warning: #{info[:warning]}"
                  end
                end
              elsif sub == "list"
                # Issue #984: filter through ProviderKey.normalize —
                # NBSP-padded filters match, blank/invalid counts as
                # missing (nil -> unfiltered list) instead of raising
                # or matching nothing. "" is truthy, hence the remap.
                filter = Rubik::LLM::ProviderKey.normalize(clean_args[1])
                filter = nil if filter.empty?
                flattened = {}
                flatten_proc = lambda do |hash, prefix|
                  hash.each do |k, v|
                    full_k = prefix.empty? ? k.to_s : "#{prefix}.#{k}"
                    if v.is_a?(Hash)
                      flatten_proc.call(v, full_k)
                    else
                      flattened[full_k] = v
                    end
                  end
                end
                flatten_proc.call(ctx.config.data, "")

                matched = filter ? flattened.select { |k, _| Rubik::LLM::ProviderKey.normalize(k).include?(filter) } : flattened
                if matched.empty?
                  ctx.out.puts "No configuration entries found#{" matching '#{filter}'" if filter}."
                else
                  ctx.out.puts "=== Rubik Configuration (#{matched.size} entries) ==="
                  matched.sort.each do |k, v|
                    ctx.out.puts "  • #{k.ljust(35)} = #{display_value(k, v).inspect}"
                  end
                end
              else
                # Smart guidance for verbless input
                ctx.out.puts "[Rubik::Config] Invalid usage."
                if clean_args.size >= 2
                  ctx.out.puts "  • To set a value: !config set #{clean_args[0]} #{clean_args[1]}"
                else
                  ctx.out.puts "  • To set a value: !config set #{clean_args[0]} <val>"
                end
                ctx.out.puts "  • To read a value: !config get #{clean_args[0]}"
              end
            end
          end

          private_class_method def self.mask_display_secrets(key, val)
            if display_secret_key?(key)
              return val if Rubik::SecretStore.reference?(val)

              return Rubik::Redactor::MASK_STRING
            end

            case val
            when Hash
              val.each_with_object({}) do |(child_key, child_val), out|
                child_path = key.empty? ? child_key.to_s : "#{key}.#{child_key}"
                out[child_key] = mask_display_secrets(child_path, child_val)
              end
            when Array
              val.map { |item| mask_display_secrets(key, item) }
            else
              # A raw string (e.g. the argument echoed by `!config set`) can
              # itself carry a credential-shaped JSON/`key: value` payload;
              # redact it like the structured walk does for hash leaves.
              val.is_a?(String) ? Rubik::Redactor.redact(val) : val
            end
          end

          private_class_method def self.display_secret_key?(key)
            return true if Rubik::Config::SecretPolicy.secret_key?(key)

            match = key.match(HEADER_LEAF_PATTERN)
            match && Rubik::Redactor.secret_key?(match[1])
          end
        end
      end
    end
  end
end
