# frozen_string_literal: true

require_relative "provider_key"
require_relative "registry"
require_relative "session_header"
require_relative "../log"
require_relative "../storage/layout"

module Rubik
  module LLM
    class Router
      HEAVY_KEYWORDS = ["plan", "goal", "architect", "architecture", "refactor", "redesign", "benchmark", "security", "optimize"].freeze
      FAST_KEYWORDS = ["syntax", "typo", "lint", "diagnose", "format", "quick", "check", "helper"].freeze
      # Common inflections (#896): plurals and -s/-ed/-ing forms classify like
      # their base ("benchmarks", "planning", "linting"); a naive trailing
      # (?:s|es|ing|ed)? would mint non-words ("optimizeing"), so e-drop verbs
      # spell their stems out. Keywords absent here match exactly.
      INFLECTIONS = {
        "plan" => "plan(?:s|ned|ning)?", "goal" => "goals?",
        "architect" => "architect(?:s|ed|ing)?", "architecture" => "architectures?",
        "refactor" => "refactor(?:s|ed|ing)?", "redesign" => "redesign(?:s|ed|ing)?",
        "benchmark" => "benchmark(?:s|ed|ing)?", "optimize" => "optimiz(?:e|es|ed|ing|ation)",
        "syntax" => "syntax(?:es)?", "typo" => "typos?",
        "lint" => "lint(?:s|ed|ing)?", "diagnose" => "diagnos(?:e|es|ed|ing)",
        "format" => "format(?:s|ted|ting)?", "check" => "check(?:s|ed|ing)?",
        "helper" => "helpers?"
      }.freeze
      # Whole-word patterns built once at load: substring matching misrouted
      # prompts like "explanation" (contains "plan") or "information"
      # (contains "format") to the advanced/fast roles. Alphanumeric
      # lookarounds (not \b) so "_" is a separator ("my_plan" matches) while
      # letters/digits still block ("unplanned", "helperful" stay :default).
      def self.keyword_pattern(keywords)
        alts = keywords.map { |kw| INFLECTIONS.fetch(kw) { Regexp.escape(kw) } }.join("|")
        /(?<![A-Za-z0-9])(?:#{alts})(?![A-Za-z0-9])/i
      end

      HEAVY_PATTERN = keyword_pattern(HEAVY_KEYWORDS)
      FAST_PATTERN = keyword_pattern(FAST_KEYWORDS)
      private_class_method :keyword_pattern

      attr_reader :config, :registry

      def initialize(config:, registry: nil)
        @config = config
        @registry = registry || Registry.new(config)
      end

      def route(task_type: :auto, prompt: "")
        mode = Rubik::Storage::Layout.config_get(@config, "router.mode", "auto").to_s.downcase
        role = determine_role(task_type, prompt, mode)
        spec = @config.model_spec(role)

        provider = @registry.get_for(spec)
        unless provider
          fallback_spec = @config.model_spec(:default)
          default_provider = @registry.get_for(fallback_spec)
          provider = default_provider || failover_ollama
          substituted = if default_provider
                          "#{fallback_spec['provider']}/#{fallback_spec['name']}"
                        elsif provider
                          "ollama (failover)"
                        else
                          "no provider (ollama failover also unresolved)"
                        end
          # Issue #924: a stale role spec (e.g. a provider evicted by a
          # config reload) must not silently change which model answers.
          # warn_once keyed by role + requested -> substituted: route()
          # also runs on the statusline before every prompt read, so a
          # plain warn would repeat the same line indefinitely.
          requested = "#{spec['provider']}/#{spec['name']}"
          Rubik::Log.warn_once("router_fallback_#{role}:#{requested}->#{substituted}", :llm,
                               "router: role #{role} requested #{requested}, which did not resolve; falling back to #{substituted}")
          # Issue #927: when ollama failover supplies the provider, the
          # routed spec must describe that provider — keeping the default
          # spec would send its model name to ollama and query the wrong
          # provider's context limit. A failover spec built from a
          # provider-only key may carry no model name; fill it from the
          # resolved provider (get_for defaults ollama's model, and a
          # FailoverProvider delegates #model to its primary).
          spec = if default_provider || provider.nil?
                   fallback_spec
                 else
                   failover_spec = failover_spec_for_key("ollama")
                   if failover_spec["name"].to_s.empty? && provider.respond_to?(:model)
                     # Issue #951: Unicode-aware trim (NBSP-only models
                     # are nameless, padded ones canonical) with the
                     # guard on the normalized presence, not ASCII strip.
                     normalized_model = Profiles.normalize_model_name(provider.model)
                     failover_spec["name"] = normalized_model if normalized_model
                   end
                   failover_spec
                 end
        end

        # The routed spec name bypassed Registry normalization on the
        # mainline path: NBSP-padded names reached the wire verbatim and
        # whitespace-only names became a truthy "" model via Loop opts.
        # Normalize here (falling back to the resolved provider's model,
        # which FailoverProvider delegates to its primary) so limits and
        # the returned model/spec always carry the canonical name. A
        # nameless route keeps no "name" key, matching the failover seam.
        normalized_model = Profiles.normalize_model_name(spec["name"])
        normalized_model = Profiles.normalize_model_name(provider.model) if normalized_model.nil? && provider.respond_to?(:model)
        if normalized_model != spec["name"]
          spec = spec.dup
          if normalized_model
            spec["name"] = normalized_model
          else
            spec.delete("name")
          end
        end

        # Issue #966: the provider half of the routed spec gets the same
        # canonicalization — a padded provider name must not leak raw into
        # the stamp/display consumers (Registry lookups already normalize,
        # so this is SSOT hygiene, not a routing fix). Blank counts as
        # nameless and drops the key, mirroring the model handling above.
        normalized_provider = ProviderKey.normalize(spec["provider"])
        if normalized_provider != spec["provider"] || (normalized_provider.empty? && spec.key?("provider"))
          spec = spec.dup
          if normalized_provider.empty?
            spec.delete("provider")
          else
            spec["provider"] = normalized_provider
          end
        end

        context_limit = @registry.context_limit_for(spec["provider"], spec["name"])
        max_output_tokens = @registry.max_output_tokens_for(spec["provider"], spec["name"])

        {
          provider: provider,
          model: normalized_model,
          role: role,
          spec: spec,
          context_limit: context_limit,
          max_output_tokens: max_output_tokens
        }
      end

      # Streaming variant. Resolves a provider via `#route` (or accepts an
      # explicit `provider:` opt) and delegates to its `#stream_chat`.
      # Yields Chunks. Without a block, returns an Enumerator.
      #
      # `session_key:` is opt-in (issue #534): when given, the resolved
      # provider's per-provider session header knob
      # (`providers.<key>.session_header`) is applied with the same
      # SessionHeader.apply! semantics as the orchestrator lanes. Without
      # it, behavior is unchanged.
      def stream_chat(messages, task_type: :auto, prompt: "", provider: nil, session_key: nil, **opts, &block)
        chosen_route = if provider
                         # #910: an explicit provider key must still go
                         # through the failover seam (llm.fallback); only a
                         # ready provider object bypasses the registry.
                         resolved = if provider.respond_to?(:stream_chat)
                                      provider
                                    else
                                      failover_for_key(provider)
                                    end
                         { provider: resolved }
                       else
                         route(task_type: task_type, prompt: prompt)
                       end
        chosen = chosen_route[:provider]
        raise ClientError, "No provider available for streaming" unless chosen

        # Inject the router-computed context limit (and matching output ceiling)
        # into the provider opts so downstream truncation respects the resolved
        # model's actual window instead of a stale default. Without this the
        # computed limits are dead values.
        context_limit = chosen_route[:context_limit]
        max_output_tokens = chosen_route[:max_output_tokens]
        unless context_limit.nil?
          opts = opts.merge(
            context_limit: context_limit,
            max_output_tokens: max_output_tokens || opts[:max_output_tokens]
          )
        end

        # Opt-in per-provider session-header injection for external callers
        # (issue #534): same SessionHeader.apply! semantics as the orchestrator
        # lanes — knob lookup, explicit-beats-automatic, and the key-absent-when-
        # unset discipline all live there. Without the kwarg this is a no-op, so
        # the pass-through stays byte-identical for existing callers.
        if session_key
          Rubik::LLM::SessionHeader.apply!(opts, provider_key: Rubik::LLM::ProviderKey.derive(chosen),
                                                 config: @config, session_key: session_key)
        end

        return to_enum(:stream_chat, messages, task_type: task_type, prompt: prompt, provider: chosen, **opts) unless block # rubocop:disable Lint/ToEnumArguments -- provider: chosen bilinçli; enumerator routing anlik görüntüsünü tasir

        chosen.stream_chat(messages, opts, &block)
      end

      private

      # Rebuild a routed provider through the failover seam, carrying the
      # registered instance's model so the rebuild does not reset a built-in
      # provider to its constructor default (#910 review). Endpoint and
      # credentials are already preserved by Registry#get_for_unwrapped.
      def failover_for_key(provider_key)
        registered = @registry.get(provider_key)
        spec = failover_spec_for_key(provider_key, registered)
        @registry.get_for(spec) || registered
      end

      # Spec half of the failover seam (#910/#927): provider key plus the
      # registered instance's model, when it has one.
      def failover_spec_for_key(provider_key, registered = @registry.get(provider_key))
        spec = { "provider" => ProviderKey.normalize(provider_key) }
        model = registered.model if registered.respond_to?(:model)
        normalized_model = Profiles.normalize_model_name(model)
        spec["name"] = normalized_model if normalized_model
        spec
      end

      # Same model-preserving rebuild for the no-role-provider fallback.
      def failover_ollama
        failover_for_key("ollama")
      end

      def determine_role(task_type, prompt, mode)
        # router.mode fast/advanced (issue #588): schema-valid enum values
        # that previously silently degraded to auto classification. A sensible
        # forced mapping exists — each mode maps to the identically named role
        # — so instead of restricting the schema, honor the mode as a forced
        # role, bypassing keyword classification.
        return :fast if mode == "fast"
        return :advanced if mode == "advanced"

        case task_type.to_sym
        when :fast, :quick, :repair, :diagnose
          :fast
        when :advanced, :plan, :goal, :refactor
          :advanced
        when :default
          :default
        else
          return :default if mode == "manual"

          classify_prompt(prompt)
        end
      end

      def classify_prompt(prompt)
        text = prompt.to_s

        return :advanced if text.match?(HEAVY_PATTERN)
        return :fast if text.match?(FAST_PATTERN)

        :default
      end
    end
  end
end
