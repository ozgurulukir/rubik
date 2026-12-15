# frozen_string_literal: true

require_relative "base"
require_relative "../../llm"
require_relative "secrets"

module Rubik
  module REPL
    module Commands
      # Domain handler for LLM Providers and Endpoint management (Plan 60 D-6).
      module AgentProviders
        extend Base

        # Whole-command synopsis: shared by the spine registration (usage:)
        # and the unknown-subcommand fallback branch, so the two cannot drift.
        USAGE_PROVIDER = "Usage: !provider <list | add <name> <type> <endpoint> | add-model <provider> <model> | " \
                         "set-context <provider> <model> <limit> | remove-model <provider> <model> | " \
                         "set <provider> <field> <val> | remove <name>> [--project|--global]"

        # Provider names become dot-path segments in `providers.<name>`; a
        # dotted name forges a nested key and poisons the registry at boot.
        PROVIDER_NAME = /\A[a-z0-9_-]+\z/
        # Provider types the registry actually builds; anything else silently
        # degrades to an OpenAI-compatible provider there, so it is refused
        # at the command seam instead (issue #761).
        ALLOWED_PROVIDER_TYPES = ["openai_compatible", "openai", "ollama", "anthropic"].freeze
        # Free-form provider fields mapped to the value type their raw
        # argument must coerce to via Config#parse_scalar_value; a mismatched
        # value is refused instead of persisted (#761) — a raw "notabool"
        # String is truthy, and a bad timeout only fails at request time.
        FREE_FORM_FIELD_TYPES = {
          "stream" => :boolean,
          "tool_native" => :boolean,
          "stream_timeout" => :number,
          "open_timeout" => :number,
          "num_ctx" => :integer,
          # Issue #886: built-in capability profile name (see llm/profiles.rb).
          "dialect" => :string
        }.freeze
        FREE_FORM_FIELDS = FREE_FORM_FIELD_TYPES.keys.freeze
        SETTABLE_FIELDS = (FREE_FORM_FIELDS + [
          "key", "api_key", "key-env", "key_env", "api_key_env", "endpoint", "url", "host", "type"
        ]).freeze

        private_class_method def self.valid_provider_name?(name, ctx)
          return true if name.to_s.match?(PROVIDER_NAME)

          ctx.out.puts "Error: Invalid provider name '#{name}'. Use only [a-z0-9_-]."
          false
        end

        private_class_method def self.valid_provider_type?(p_type, ctx)
          return true if ALLOWED_PROVIDER_TYPES.include?(p_type)

          ctx.out.puts "Error: provider type '#{p_type}' is not supported. " \
                       "Valid types: #{ALLOWED_PROVIDER_TYPES.join(', ')}."
          false
        end

        private_class_method def self.free_form_value_acceptable?(coerced, expected)
          case expected
          when :boolean then [true, false].include?(coerced)
          when :number then coerced.is_a?(Numeric)
          when :string
            # Issue #984: Unicode trim, not ASCII strip — strip raises
            # Encoding::CompatibilityError on invalid UTF-8 and leaves
            # NBSP-only values counting as present.
            trimmed = coerced.is_a?(String) ? Rubik::LLM::ToolCallId.trim_unicode_whitespace(coerced) : nil
            !trimmed.nil? && !trimmed.empty?
          else coerced.is_a?(Integer)
          end
        end

        private_class_method def self.free_form_type_label(expected)
          case expected
          when :boolean then "a boolean (true/false)"
          when :number then "a number"
          when :string then "a string"
          else "an integer"
          end
        end

        def self.register(shell)
          register_provider_command(shell)
          register_providers_command(shell)
          register_secrets_command(shell)
        end

        private_class_method def self.register_provider_command(shell)
          shell.register_command("provider",
                                 description: "Manage LLM providers and models: list | add <name> [type] <url> [--key=...] [--model=...] " \
                                              "| add-model <provider> <model> [--context=LIMIT] | remove-model <provider> <model> | " \
                                              "set <provider> <field> <val> | remove <provider>",
                                 usage: USAGE_PROVIDER) do |args, ctx|
            scope, clean_args = Base.parse_scope(args)
            # Issue #984: subcommand through ProviderKey.normalize —
            # NBSP-padded spellings match their branch, invalid counts
            # as missing ("" -> usage below). Absent defaults to list;
            # normalize never returns nil, so `|| "list"` cannot be used.
            sub = clean_args.first.nil? ? "list" : Rubik::LLM::ProviderKey.normalize(clean_args.first)

            case sub
            when "list", "ls", "status"
              render_provider_catalog(ctx)
            when "add"
              handle_add_provider(clean_args, ctx, scope)
            when "add-model", "model-add"
              handle_add_provider_model(clean_args, ctx, scope)
            when "remove-model", "model-remove", "model-rm"
              handle_remove_provider_model(clean_args, ctx, scope)
            when "set"
              handle_set_provider_field(clean_args, ctx, scope)
            when "remove", "rm", "delete"
              handle_remove_provider(clean_args, ctx, scope)
            when "set-context", "context", "limit"
              handle_set_provider_context(clean_args, ctx, scope)
            else
              ctx.out.puts USAGE_PROVIDER
            end
          end
        end

        private_class_method def self.handle_add_provider(clean_args, ctx, scope)
          p_name = Rubik::LLM::ProviderKey.normalize(clean_args[1])
          arg2 = clean_args[2]
          arg3 = clean_args[3]

          p_type = "openai_compatible"
          p_endpoint = nil

          if arg2 && (arg2.start_with?("http://") || arg2.start_with?("https://"))
            p_endpoint = arg2
          elsif arg2 && arg3
            p_type = Rubik::LLM::ProviderKey.normalize(arg2)
            p_endpoint = arg3
          end

          if p_name.nil? || p_name.empty? || p_endpoint.nil? || p_endpoint.empty?
            ctx.out.puts "Usage: !provider add <name> [type] <endpoint_url> " \
                         "[--key=API_KEY | --key-env=ENV_VAR] [--model=NAME] [--context=LIMIT] [--project|--global]"
            return
          end
          return unless valid_provider_name?(p_name, ctx)

          unless p_endpoint.start_with?("http://") || p_endpoint.start_with?("https://")
            ctx.out.puts "Error: Endpoint must be a valid HTTP/HTTPS URL (starting with http:// or https://). " \
                         "Received: '#{p_endpoint}'\nUsage: !provider add <name> [type] <endpoint_url> " \
                         "[--key=API_KEY | --key-env=ENV_VAR] [--model=NAME] [--context=LIMIT] [--project|--global]"
            return
          end
          return unless valid_provider_type?(p_type, ctx)

          key_arg = clean_args.find { |a| a.start_with?("--key=") || a.start_with?("--api-key=") }
          key_env_arg = clean_args.find { |a| a.start_with?("--key-env=") }
          model_arg = clean_args.find { |a| a.start_with?("--model=") }
          context_arg = clean_args.find { |a| a.start_with?("--context=") }

          # Issue #982: delete_prefix, not split — split raises
          # ArgumentError on an invalid-UTF-8 suffix.
          api_key = key_arg&.delete_prefix("--api-key=")&.delete_prefix("--key=")
          key_env = key_env_arg&.delete_prefix("--key-env=")
          m_name = model_arg ? model_arg.delete_prefix("--model=") : "default"
          # Issue #982: refuse invalid-UTF-8 flag values before persist —
          # Config#set deep-sets the spec into @data before save!, so an
          # invalid value would poison every later dump even when that
          # write reports failure. Valid values persist verbatim.
          if [api_key, key_env, m_name].compact.any? { |v| !v.valid_encoding? }
            ctx.out.puts "Error: --key/--api-key/--key-env/--model values must be valid UTF-8."
            return
          end
          # Issue #984: the endpoint persists verbatim too, and
          # normalize_endpoint raises Encoding::CompatibilityError on
          # invalid UTF-8 — refuse before either can happen.
          if p_endpoint.is_a?(String) && !p_endpoint.valid_encoding?
            ctx.out.puts "Error: endpoint values must be valid UTF-8."
            return
          end
          # Issue #984: --model= persists as the initial model name, so
          # route it through normalize_model_name like !model add —
          # NBSP padding must not persist verbatim (exact-string fetch
          # downstream) and a blank value must not write an empty name.
          m_name = Rubik::LLM::Profiles.normalize_model_name(m_name)
          if m_name.nil?
            ctx.out.puts "Error: --model value must not be blank."
            return
          end

          c_limit = 32_768
          if context_arg
            # Issue #982: delete_prefix, not split — split raises
            # ArgumentError on an invalid-UTF-8 suffix.
            c_limit = Base.parse_context_limit(context_arg.delete_prefix("--context="))
            if c_limit.nil?
              ctx.out.puts "Error: --context must be a positive integer."
              return
            end
          end

          normalized_endpoint = if ["openai_compatible", "openai"].include?(p_type)
                                  Rubik::LLM::OpenAICompatibleProvider.normalize_endpoint(p_endpoint)
                                else
                                  p_endpoint
                                end

          p_spec = {
            "type" => p_type,
            "endpoint" => normalized_endpoint,
            "api_key" => api_key,
            "api_key_env" => key_env,
            "models" => [
              { "name" => m_name, "context_limit" => c_limit }
            ]
          }.compact

          res = ctx.config.set("providers.#{p_name}", p_spec, persist: scope)
          ctx.refresh_llm_registry!
          return if Base.report_persist_failure(ctx, res, scope)

          ctx.out.puts "Successfully added provider '#{p_name}' (#{p_type} -> #{normalized_endpoint}) " \
                       "with model '#{m_name}' [#{Base.scope_label(scope)}]."
          render_secret_stored_line(res, ctx) if api_key
        end

        private_class_method def self.handle_add_provider_model(clean_args, ctx, scope)
          p_name = Rubik::LLM::ProviderKey.normalize(clean_args[1])
          # Issue #984: model name through normalize_model_name like
          # !model add — Unicode trim (never persisted padded) and
          # blank/invalid counts as missing (usage) instead of writing
          # an empty-name entry via upsert's ASCII-strip fallback.
          m_name = Rubik::LLM::Profiles.normalize_model_name(clean_args[2])
          if p_name.nil? || p_name.empty? || m_name.nil? || m_name.empty?
            ctx.out.puts "Usage: !provider add-model <provider_name> <model_name> [--context=LIMIT] [--project|--global]"
            return
          end
          return unless valid_provider_name?(p_name, ctx)

          context_arg = clean_args.find { |a| a.start_with?("--context=") }
          c_limit = 32_768
          if context_arg
            # Issue #982: delete_prefix, not split (invalid-UTF-8 safe).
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
            ctx.out.puts "Provider '#{p_name}' not found. Add it first via !provider add."
          else
            Base.report_persist_failure(ctx, res, scope)
          end
        end

        private_class_method def self.handle_remove_provider_model(clean_args, ctx, scope)
          p_name = Rubik::LLM::ProviderKey.normalize(clean_args[1])
          # Issue #984: same normalization as add-model, so a padded
          # spelling removes the stored (trimmed) entry instead of
          # silently no-oping on an exact-string miss.
          m_name = Rubik::LLM::Profiles.normalize_model_name(clean_args[2])
          if p_name.nil? || p_name.empty? || m_name.nil? || m_name.empty?
            ctx.out.puts "Usage: !provider remove-model <provider_name> <model_name> [--project|--global]"
            return
          end
          return unless valid_provider_name?(p_name, ctx)

          res = ctx.config.remove_provider_model(p_name, m_name, persist: scope)
          ctx.refresh_llm_registry!
          if res[:ok]
            ctx.out.puts "Removed model '#{m_name}' from provider '#{p_name}' [#{Base.scope_label(scope)}]."
          elsif res[:reason] == :unknown_provider
            ctx.out.puts "Provider '#{p_name}' not found."
          else
            Base.report_persist_failure(ctx, res, scope)
          end
        end

        private_class_method def self.handle_set_provider_field(clean_args, ctx, scope)
          p_name = Rubik::LLM::ProviderKey.normalize(clean_args[1])
          field = Rubik::LLM::ProviderKey.normalize(clean_args[2])
          val = clean_args[3]
          if p_name.nil? || p_name.empty? || field.nil? || field.empty? || val.nil?
            ctx.out.puts "Usage: !provider set <name> <endpoint|key|key-env|type|stream|stream_timeout|open_timeout|tool_native|num_ctx> <value> [--project|--global]"
            return
          end
          return unless valid_provider_name?(p_name, ctx)

          unless SETTABLE_FIELDS.include?(field)
            ctx.out.puts "Error: Provider field '#{field}' is not settable. Valid fields: #{SETTABLE_FIELDS.join(', ')}."
            return
          end

          # provider_spec returns the @data-resident Hash: dup before
          # mutating, so a refused write (e.g. :project plaintext secret)
          # never leaves plaintext behind in runtime memory or poisons the
          # next whole-Hash write of an unrelated field.
          p_spec = ctx.config.provider_spec(p_name)&.dup
          if p_spec.nil?
            ctx.out.puts "Provider '#{p_name}' not found."
            return
          end

          # Issue #984: key/endpoint/free-form values persist verbatim
          # (never normalized — that would corrupt secrets/URLs), so an
          # invalid-UTF-8 value is refused here instead of poisoning
          # the next config dump, mirroring !provider add (#982).
          if val.is_a?(String) && !val.valid_encoding?
            ctx.out.puts "Error: values must be valid UTF-8."
            return
          end

          case field
          when "key", "api_key"
            p_spec["api_key"] = val
          when "key-env", "key_env", "api_key_env"
            p_spec["api_key_env"] = val
          when "endpoint", "url", "host"
            unless val.start_with?("http://") || val.start_with?("https://")
              ctx.out.puts "Error: Endpoint must be a valid HTTP/HTTPS URL (starting with http:// or https://). Received: '#{val}'"
              return
            end
            p_spec["endpoint"] = val
          when "type"
            # Issue #761: the registry silently substitutes the
            # OpenAI-compatible provider for an unknown type — refuse here
            # instead of persisting a surprise.
            # Issue #984: type value through ProviderKey.normalize —
            # NBSP-padded spellings match the allowlist, invalid
            # counts as unsupported instead of raising.
            normalized_type = Rubik::LLM::ProviderKey.normalize(val)
            return unless valid_provider_type?(normalized_type, ctx)

            p_spec["type"] = normalized_type
          else
            # Free-form fields (stream, tool_native, num_ctx, ...) are
            # typed through parse_scalar_value so "false" becomes a
            # real false — a raw "false" String is truthy in Ruby and
            # would silently re-enable the flag it means to disable.
            # Issue #761: the coerced value must ALSO match the field's
            # expected type; "stream notabool" or "stream_timeout abc"
            # used to persist as-is and only fail at request time.
            expected = FREE_FORM_FIELD_TYPES.fetch(field)
            coerced = ctx.config.parse_scalar_value(val)
            unless free_form_value_acceptable?(coerced, expected)
              ctx.out.puts "Error: provider field '#{field}' expects #{free_form_type_label(expected)}, got '#{val}'."
              return
            end
            p_spec[field] = coerced
          end

          res = ctx.config.set("providers.#{p_name}", p_spec, persist: scope)
          ctx.refresh_llm_registry!
          return if Base.report_persist_failure(ctx, res, scope)

          shown_val = ["key", "api_key"].include?(field) ? Rubik::Security::Redactor::MASK_STRING : val
          ctx.out.puts "Updated provider '#{p_name}' field '#{field}' to '#{shown_val}' [#{Base.scope_label(scope)}]."
          render_secret_stored_line(res, ctx) if ["key", "api_key", "key-env", "key_env", "api_key_env"].include?(field)
        end

        # One honest line about where the credential went: the config file
        # holds only a rubik-secret: pointer when the store took the value.
        private_class_method def self.render_secret_stored_line(res, ctx)
          info = res[:secret]
          return if info.nil?

          if info[:stored]
            ctx.out.puts "  API key stored via #{info[:backend]} secret store; the config file holds only a reference."
          elsif info[:warning]
            ctx.out.puts "  Warning: #{info[:warning]}"
          end
        end

        private_class_method def self.handle_remove_provider(clean_args, ctx, scope)
          p_name = Rubik::LLM::ProviderKey.normalize(clean_args[1])
          if p_name.nil? || p_name.empty?
            ctx.out.puts "Usage: !provider remove <name> [--project|--global]"
            return
          end
          return unless valid_provider_name?(p_name, ctx)

          res = ctx.config.remove_provider(p_name, persist: scope)
          ctx.refresh_llm_registry!
          if res[:ok]
            # Config#delete already cleans the stored secret for the scope it
            # actually removed. Deleting it here regardless leaves a dangling
            # pointer when the provider is still defined in another layer.
            if ctx.config.provider_spec(p_name)
              ctx.out.puts "Provider '#{p_name}' is still defined in another configuration scope; " \
                           "nothing was removed at #{Base.scope_label(scope)}."
            else
              ctx.out.puts "Removed provider '#{p_name}' [#{Base.scope_label(scope)}]."
            end
          elsif res[:reason] == :unknown_provider
            ctx.out.puts "Provider '#{p_name}' not found."
          else
            Base.report_persist_failure(ctx, res, scope)
          end
        end

        private_class_method def self.handle_set_provider_context(clean_args, ctx, scope)
          p_name = Rubik::LLM::ProviderKey.normalize(clean_args[1])
          # Issue #984: same model-name normalization as add-model.
          m_name = Rubik::LLM::Profiles.normalize_model_name(clean_args[2])
          # Issue #761: bare `to_i` truncated "12abc" to 12 and silently
          # mis-set the limit; a positive integer or nothing.
          limit_val = clean_args[3] ? Base.parse_context_limit(clean_args[3]) : nil
          if p_name.nil? || p_name.empty? || m_name.nil? || m_name.empty? || limit_val.nil?
            ctx.out.puts "Usage: !provider set-context <provider> <model> <limit_in_tokens> [--project|--global]"
            return
          end
          return unless valid_provider_name?(p_name, ctx)

          res = ctx.config.upsert_provider_model(p_name, m_name, context_limit: limit_val, persist: scope)
          ctx.refresh_llm_registry!
          if res[:ok]
            ctx.out.puts "Updated context limit for model '#{m_name}' on provider '#{p_name}' to #{limit_val} tokens [#{Base.scope_label(scope)}]."
          elsif res[:reason] == :unknown_provider
            ctx.out.puts "Provider '#{p_name}' not found."
          else
            Base.report_persist_failure(ctx, res, scope)
          end
        end

        private_class_method def self.register_providers_command(shell)
          shell.register_command("providers", description: "List all configured LLM providers, endpoints, and models", audience: :both) do |_args, ctx|
            render_provider_catalog(ctx)
          end
        end

        # !secrets rides this module's registration plumbing (the command
        # domain is provider credentials); its handlers live in Secrets.
        private_class_method def self.register_secrets_command(shell)
          shell.register_command("secrets",
                                 description: "Manage stored provider credentials " \
                                              "(backend | list | has <name> | delete <name> | migrate)",
                                 usage: Rubik::REPL::Commands::Secrets::USAGE_SECRETS) do |args, ctx|
            Secrets.dispatch(args, ctx)
          end
        end

        # Shared rendering for !provider list (human) and !providers (agent):
        # same catalog, same pixels — only the audience differs. Pinned
        # byte-for-byte by TestProviderCatalogRender.
        private_class_method def self.render_provider_catalog(ctx)
          cat = ctx.llm_registry.catalog
          ctx.out.puts "=== Configured LLM Providers & Models ==="
          cat.each do |p_name, info|
            ctx.out.puts "\n• Provider: #{p_name.upcase} (#{info[:type]})"
            ctx.out.puts "  Endpoint: #{info[:endpoint]}"
            if info[:models].empty?
              ctx.out.puts "  Models  : (Default / dynamically requested via model name)"
            else
              ctx.out.puts "  Models  :"
              info[:models].each do |m|
                ctx.out.puts "    - #{m[:name].ljust(35)} [Context: #{m[:context_limit]} tokens]"
              end
            end
          end
        end
      end
    end
  end
end
