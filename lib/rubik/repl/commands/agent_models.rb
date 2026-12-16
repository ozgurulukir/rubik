# frozen_string_literal: true

require_relative "base"
require_relative "../../security/approval_broker"
require_relative "../../storage/layout"
require_relative "../../llm"

module Rubik
  module REPL
    module Commands
      module AgentModels
        extend Base

        # Issue #809: an agent's model-routing change may be narrowed by the
        # mode-aware approval broker so escalation is uniform with the other
        # permission gates. Capability = "model.<subcmd>": an envelope entry
        # "model." admits every routing subcommand, "model.set" only that
        # one. Deny mode (the default) resolves nil, keeping today's
        # refusal; the broker never mutates mode or envelope (invariant a),
        # and the ask path prompts only through the keypress seam — never
        # through AskQuestionTool#auto_select_fallback (invariant c).
        def self.brokered_model_change_approved?(subcmd, ctx)
          broker = Rubik::Security::ApprovalBroker.from_config(
            ctx.config,
            audit: (ctx.guard if ctx.guard.respond_to?(:log_audit))
          )
          verdict = broker.resolve(
            "model.#{subcmd}",
            interactive: Rubik::Security::ApprovalBroker.session_interactive?(ctx.input, ctx.output),
            question: "Allow agent model-routing change (#{subcmd})?",
            prompt: Rubik::Security::ApprovalBroker.keypress_prompt(ctx)
          )
          verdict.equal?(true)
        end

        # Configured default provider, or "ollama" when unconfigured.
        # Single home for the fallback every parse path below shares, so
        # missing/blank/invalid targets resolve identically (issue #982).
        def self.default_provider_name(ctx)
          config = ctx&.config
          config&.model_spec(:default)&.dig("provider") || "ollama"
        end

        # Issue #1012: resolve the whole normalized target against configured
        # provider catalogs before guessing a provider from a separator. Only
        # exact normalized names hit; a catalog key's "provider/" prefix is
        # the fallback when the entry itself carries no provider field.
        def self.catalog_target_match(raw_target, ctx)
          registry = ctx&.llm_registry
          catalog = registry.models_catalog if registry.respond_to?(:models_catalog)
          return nil unless catalog.is_a?(Hash)

          catalog.each do |key, entry|
            next unless entry.is_a?(Hash)

            key_text = Rubik::LLM::Profiles.normalize_model_name(key.to_s)
            key_provider, key_model = key_text.to_s.split("/", 2)
            name = Rubik::LLM::Profiles.normalize_model_name(entry[:name] || entry["name"])
            name ||= key_model if key_model
            name ||= key_text
            next if name.nil? || name != raw_target

            provider = entry[:provider] || entry["provider"]
            provider ||= key_provider if key_model && !Rubik::LLM::ProviderKey.normalize(key_provider).empty?
            provider ||= registered_provider_names(ctx).find { |p| catalog.key?("#{p}/#{raw_target}") }
            provider = Rubik::LLM::ProviderKey.normalize(provider)
            return [provider, raw_target] unless provider.empty?
          end
          nil
        end
        private_class_method :catalog_target_match

        def self.parse_model_target(target, ctx)
          return [default_provider_name(ctx), ""] if target.nil? || target.empty?

          # Issue #974: Unicode-trim (NBSP included, invalid-encoding-safe)
          # while preserving case for model names; nil target handled above.
          raw_target = Rubik::LLM::Profiles.normalize_model_name(target) || ""

          # Extract registered providers from registry and config
          registered_providers = registered_provider_names(ctx)

          # Issue #1012: an exact registry catalog hit wins before any
          # positional splitting. Model names legitimately carry both ":"
          # (Ollama tags) and "/" (quantization suffixes); splitting those
          # first can mistake the leading token for a provider and route to
          # a provider that was never configured.
          catalog_hit = catalog_target_match(raw_target, ctx)
          return catalog_hit if catalog_hit

          # 1. Explicit provider prefix with colon: e.g. "openrouter:anthropic/claude-3.5-sonnet"
          if raw_target.include?(":")
            parts = raw_target.split(":", 2)
            first_part = Rubik::LLM::ProviderKey.normalize(parts.first)

            if registered_providers.include?(first_part)
              prov = first_part
              mod = parts[1]
              return [prov, mod]
            end
          end

          # 2. Explicit provider prefix with slash: e.g. "ollama/qwen2.5-coder:7b" or "openrouter/cline-pass/deepseek-v4-flash"
          if raw_target.include?("/")
            parts = raw_target.split("/")
            first_part = Rubik::LLM::ProviderKey.normalize(parts.first)

            if registered_providers.include?(first_part)
              prov = first_part
              mod = parts[1..].join("/")
              return [prov, mod]
            end

            # First part is not a known provider; treat entire string as model under default provider
            return [default_provider_name(ctx), raw_target]
          end

          # 3. No slash, exactly registered provider name alone
          normalized_target = Rubik::LLM::ProviderKey.normalize(raw_target)
          if registered_providers.include?(normalized_target)
            default_mod = ctx.llm_registry.get(normalized_target).respond_to?(:model) ? ctx.llm_registry.get(normalized_target).model : raw_target
            return [normalized_target, default_mod]
          end

          # 4. Fallback: model name under default provider (e.g. "qwen2.5-coder:7b", "llama3")
          [default_provider_name(ctx), raw_target]
        end

        # Provider names are the only valid first token of a multi-argument
        # `!model <provider> <model>` switch. Shared with the parsers so
        # validation and parsing cannot disagree (issue #689).
        def self.registered_provider_names(ctx)
          names = []
          names += ctx.llm_registry.list if ctx.llm_registry
          names += Rubik::Storage::Layout.config_get(ctx.config, "providers", {}).keys if ctx.config
          # Issue #974: canonical provider spelling so padded/invalid
          # registry or config keys cannot miss their comparisons.
          # Issue #979: blank entries are dropped — "" is nameless
          # everywhere else (ProviderKey.derive falls back, Router drops
          # the key, !provider add can never create one), so keeping it
          # let junk spellings (blank/invalid/":foo"/"/foo") resolve to
          # provider "" instead of the default fallback.
          names.map { |p| Rubik::LLM::ProviderKey.normalize(p) }.reject(&:empty?).uniq
        end

        # A single token is always a model name under the default provider.
        # Multiple tokens are only meaningful when the first names a known
        # provider; otherwise it is a mistyped subcommand, not a mutation.
        def self.valid_model_switch_args?(clean_args, ctx)
          args = Array(clean_args)
          return true if args.size <= 1

          registered_provider_names(ctx).include?(Rubik::LLM::ProviderKey.normalize(args.first))
        end

        def self.parse_model_args(clean_args, ctx)
          return [default_provider_name(ctx), ""] if clean_args.nil? || clean_args.empty?

          # Issue #979: route every path through the Unicode-trimming,
          # invalid-encoding-safe normalizers. A bare strip/split raises
          # Encoding::CompatibilityError on invalid input and lets NBSP
          # padding leak into model names; normalize_model_name counts
          # invalid/blank as missing instead.
          # Issue #982: a blank/invalid wholesale String resolves directly
          # to the configured default provider (what parse_model_target
          # yields for blank/invalid targets) — no shape may fall back to a
          # hardcoded provider the other shape avoids, and a nil ctx must
          # not dereference llm_registry inside parse_model_target.
          if clean_args.is_a?(Array)
            clean_array = clean_args
          else
            text = Rubik::LLM::Profiles.normalize_model_name(clean_args.to_s)
            return [default_provider_name(ctx), ""] if text.nil?

            clean_array = text.split(/\s+/)
          end
          return [default_provider_name(ctx), ""] if clean_array.empty?

          registered_providers = registered_provider_names(ctx)

          # 1. If 2 or more space-separated arguments: e.g. ["openrouter", "deepseek/deepseek-v4-flash"]
          if clean_array.length >= 2
            first_candidate = Rubik::LLM::ProviderKey.normalize(clean_array.first)
            if registered_providers.include?(first_candidate)
              prov = first_candidate
              mod = Rubik::LLM::Profiles.normalize_model_name(clean_array[1..].join(" ")) || ""
              return [prov, mod]
            end
          end

          # 2. Otherwise join and parse as single target (parse_model_target
          # Unicode-trims, so no ASCII strip here).
          parse_model_target(clean_array.join(" "), ctx)
        end

        def self.register(shell)
          register_model_command(shell)
        end

        # Shared tail of the three !model context forms: apply the limit
        # through the Config verb, refresh the runtime, report — or refuse
        # honestly (unknown provider vs a disk write that failed).
        private_class_method def self.update_context_limit(ctx, scope, provider, model, limit_val, label)
          res = ctx.config.upsert_provider_model(provider, model, context_limit: limit_val, persist: scope)
          ctx.refresh_llm_registry!
          if res[:ok]
            ctx.out.puts "Updated context limit for #{label} to #{limit_val} tokens [#{Base.scope_label(scope)}]."
          elsif res[:reason] == :unknown_provider
            ctx.out.puts "Provider '#{provider}' not found."
          else
            Base.report_persist_failure(ctx, res, scope)
          end
        end

        private_class_method def self.handle_list_models(ctx)
          mode = Rubik::Storage::Layout.config_get(ctx.config, "router.mode", "auto")
          def_spec = ctx.config.model_spec(:default)
          fast_spec = ctx.config.model_spec(:fast)
          adv_spec = ctx.config.model_spec(:advanced)

          def_limit = ctx.llm_registry.context_limit_for(def_spec["provider"], def_spec["name"])
          fast_limit = ctx.llm_registry.context_limit_for(fast_spec["provider"], fast_spec["name"])
          adv_limit = ctx.llm_registry.context_limit_for(adv_spec["provider"], adv_spec["name"])

          def_ep = def_spec["endpoint"] || def_spec["host"] || "cloud"
          fast_ep = fast_spec["endpoint"] || fast_spec["host"] || "cloud"
          adv_ep = adv_spec["endpoint"] || adv_spec["host"] || "cloud"

          ctx.out.puts "Model Router Configuration (Mode: #{mode}):"
          ctx.out.puts "  • default  : #{def_spec['provider']}/#{def_spec['name']} [Context: #{def_limit} tokens] (#{def_ep})"
          ctx.out.puts "  • fast     : #{fast_spec['provider']}/#{fast_spec['name']} [Context: #{fast_limit} tokens] (#{fast_ep})"
          ctx.out.puts "  • advanced : #{adv_spec['provider']}/#{adv_spec['name']} [Context: #{adv_limit} tokens] (#{adv_ep})"
          ctx.out.puts "Global Config  : #{ctx.config.global_config_path}"
          ctx.out.puts "Project Config : #{ctx.config.project_config_path}"
        end

        private_class_method def self.handle_route_command(clean_args, ctx, scope)
          # Issue #982: ProviderKey.normalize (Unicode trim + downcase,
          # invalid-safe) — a bare downcase missed NBSP-padded modes and
          # raised ArgumentError on invalid UTF-8.
          mode = Rubik::LLM::ProviderKey.normalize(clean_args[1])
          if ["auto", "manual"].include?(mode)
            res = ctx.config.set("router.mode", mode, persist: scope)
            return if Base.report_persist_failure(ctx, res, scope)

            ctx.out.puts "Router mode set to #{mode} [#{Base.scope_label(scope)}]."
          else
            ctx.out.puts "Usage: !model route <auto|manual>"
          end
        end

        private_class_method def self.handle_add_model(clean_args, ctx, scope)
          # Issue #979: provider through ProviderKey.normalize (Unicode
          # trim + downcase, invalid-safe) — upsert_provider_model fetches
          # by exact string, so a bare downcase missed NBSP-padded names.
          # Model name likewise through normalize_model_name so padding
          # never persists verbatim.
          p_name = Rubik::LLM::ProviderKey.normalize(clean_args[1])
          m_name = Rubik::LLM::Profiles.normalize_model_name(clean_args[2])
          if p_name.nil? || p_name.empty? || m_name.nil? || m_name.empty?
            ctx.out.puts "Usage: !model add <provider_name> <model_name> [--context=LIMIT] [--project|--global]"
          else
            # Issue #761: the !provider equivalents reject zero/negative and
            # truncated limits — parse through the same shared helper (a 0
            # limit makes the compactor run on every step and reaches the
            # provider after reboot).
            context_arg = clean_args.find { |a| a.start_with?("--context=") }
            c_limit = 32_768
            if context_arg
              # Issue #982: delete_prefix, not split — split raises
              # ArgumentError on an invalid-UTF-8 suffix before
              # parse_context_limit can refuse it.
              c_limit = Base.parse_context_limit(context_arg.delete_prefix("--context="))
              if c_limit.nil?
                ctx.out.puts "Error: --context must be a positive integer."
                return
              end
            end
            res = ctx.config.upsert_provider_model(p_name, m_name, context_limit: c_limit, persist: scope)
            ctx.refresh_llm_registry!
            if res[:ok]
              ctx.out.puts "Added model '#{m_name}' (#{c_limit} tokens) to provider '#{p_name}' [#{Base.scope_label(scope)}]."
            elsif res[:reason] == :unknown_provider
              ctx.out.puts "Provider '#{p_name}' not found. Add provider first via !provider add."
            else
              Base.report_persist_failure(ctx, res, scope)
            end
          end
        end

        private_class_method def self.handle_context_command(clean_args, ctx, scope)
          # Issue #761: limits are positive integers only via the shared
          # parse_context_limit — 0 used to persist (the /^\d+$/ check let
          # it through) and garbage fell through to the wrong branch.
          if clean_args.size == 2 && (limit = Base.parse_context_limit(clean_args[1]))
            def_spec = ctx.config.model_spec(:default)
            update_context_limit(ctx, scope, def_spec["provider"], def_spec["name"],
                                 limit, "default model #{def_spec['provider']}/#{def_spec['name']}")
          elsif clean_args.size == 3 &&
                ["default", "fast", "advanced"].include?(role_name = Rubik::LLM::ProviderKey.normalize(clean_args[1])) &&
                (limit = Base.parse_context_limit(clean_args[2]))
            # Issue #982: role through ProviderKey.normalize like the
            # provider below — bare downcase missed NBSP-padded roles
            # and raised ArgumentError on invalid UTF-8.
            role = role_name.to_sym
            spec = ctx.config.model_spec(role)
            update_context_limit(ctx, scope, spec["provider"], spec["name"],
                                 limit, "#{role} model #{spec['provider']}/#{spec['name']}")
          elsif clean_args.size == 4 && (limit = Base.parse_context_limit(clean_args[3])) &&
                (provider = Rubik::LLM::ProviderKey.normalize(clean_args[1])) && !provider.empty? &&
                (model_name = Rubik::LLM::Profiles.normalize_model_name(clean_args[2]))
            # Issue #979: same ProviderKey.normalize routing as
            # handle_add_model — a bare downcase missed NBSP-padded
            # providers downstream (exact-string fetch in upsert).
            update_context_limit(ctx, scope, provider, model_name,
                                 limit, "#{provider}/#{model_name}")
          else
            ctx.out.puts "Usage: !model context <limit> | !model context <default|fast|advanced> <limit> | " \
                         "!model context <provider> <model> <limit> [--project|--global]"
          end
        end

        private_class_method def self.handle_set_role_command(clean_args, ctx, scope)
          # Issue #982: ProviderKey.normalize — NBSP-padded roles match,
          # invalid counts as missing (usage), never raises.
          role = Rubik::LLM::ProviderKey.normalize(clean_args[1])
          model_args = clean_args[2..]
          unless ["default", "fast", "advanced"].include?(role)
            ctx.out.puts "Usage: !model set <default|fast|advanced> [<provider>] <model_name> [--project|--global]"
            return
          end
          if model_args.nil? || model_args.empty?
            ctx.out.puts "Usage: !model set <default|fast|advanced> [<provider>] <model_name> [--project|--global]"
          else
            prov, mod = parse_model_args(model_args, ctx)
            if mod.nil? || mod.empty?
              ctx.out.puts "Usage: !model set <default|fast|advanced> [<provider>] <model_name> [--project|--global]"
              return
            end

            res = ctx.config.set_model_spec(role, provider: prov, name: mod, persist: scope)
            ctx.resync_llm_route!
            return if Base.report_persist_failure(ctx, res, scope)

            limit = ctx.llm_registry.context_limit_for(prov, mod)
            ctx.out.puts "Set model role '#{role}' to #{prov}/#{mod} [Context: #{limit} tokens] [#{Base.scope_label(scope)}]."
          end
        end

        private_class_method def self.handle_switch_default_model(clean_args, ctx, scope)
          prov, mod = parse_model_args(clean_args, ctx)
          if mod.nil? || mod.empty?
            ctx.out.puts "Usage: !model [<provider>] <model_name> [--project|--global]"
            return
          end

          res = ctx.config.set_model_spec(:default, provider: prov, name: mod, persist: scope)
          ctx.resync_llm_route!
          return if Base.report_persist_failure(ctx, res, scope)

          limit = ctx.llm_registry.context_limit_for(prov, mod)
          ctx.out.puts "Switched default model to #{prov}/#{mod} [Context: #{limit} tokens] [#{Base.scope_label(scope)}]."
        end

        private_class_method def self.register_model_command(shell)
          shell.register_command("model",
                                 audience: :both,
                                 description: "Switch or view LLM provider/model roles (default, fast, advanced) with auto-persistence") do |args, ctx|
            scope, clean_args = Base.parse_scope(args)
            # Issue #982: subcommand through ProviderKey.normalize — an
            # NBSP-padded spelling matches its branch (a padded "list" is
            # the read-only listing, ungated like the plain spelling) and
            # an invalid token counts as missing ("") instead of raising
            # ArgumentError before the gate below.
            subcmd = Rubik::LLM::ProviderKey.normalize(clean_args.first)

            # Model/router selection is runtime policy — an agent must not
            # redirect the runtime at another provider (issue #687).
            # Issue #809: the refusal may be narrowed ONLY by the mode-aware
            # approval broker (Security::ApprovalBroker); deny keeps this
            # gate byte-identical.
            if ctx.agent_caller && !subcmd.empty? && subcmd != "list" &&
               !brokered_model_change_approved?(subcmd, ctx)
              ctx.out.puts "Security Error: model routing changes are operator-only and cannot be altered by autonomous agents."
              next
            end

            if clean_args.empty? || subcmd == "list"
              handle_list_models(ctx)
            elsif subcmd == "route"
              handle_route_command(clean_args, ctx, scope)
            elsif subcmd == "add"
              handle_add_model(clean_args, ctx, scope)
            elsif ["context", "limit"].include?(subcmd)
              handle_context_command(clean_args, ctx, scope)
            elsif subcmd == "set"
              handle_set_role_command(clean_args, ctx, scope)
            elsif subcmd.empty? || !valid_model_switch_args?(clean_args, ctx)
              # `!model contekt 100` is a mistyped `context`, and any other
              # unknown first token is equally not a provider/model switch.
              # Refuse instead of silently writing it as a model name (#689).
              # A present-but-blank/invalid first token (normalized subcmd
              # "") is refused the same way (#982) — never an empty-model
              # write under the default provider.
              ctx.out.puts "Unknown !model form '#{clean_args.first}'. " \
                           "Use a subcommand (list|route|add|context|set) or a registered provider."
            else
              handle_switch_default_model(clean_args, ctx, scope)
            end
          end
        end
      end
    end
  end
end
