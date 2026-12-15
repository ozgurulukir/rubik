# frozen_string_literal: true

require "uri"
require_relative "../log"
require_relative "tool_call_id"
require_relative "provider_key"

module Rubik
  module LLM
    # Immutable resolved capability set for one (provider, model) pair
    # (issue #886). Providers never branch on vendor/host/model literals;
    # they read these fields. Build instances through Profiles.resolve so
    # the precedence chain (model entry > provider spec > built-in
    # profile > generic) is applied per field.
    class Capabilities
      FIELDS = [
        :profile_id, :endpoint_path, :token_param, :supports_temperature, :reasoning,
        :stream_usage, :prompt_caching, :mid_system_role, :split_stream_index,
        :replay_reasoning, :context_limit, :max_output_tokens, :tool_native,
        :structured_output, :tool_choice, :parallel_tool_calls
      ].freeze
      REASONING_MODES = [:none, :effort, :adaptive, :budget].freeze
      MID_SYSTEM_ROLES = [:inline, :as_user].freeze
      BOOLEAN_FIELDS = [
        :supports_temperature, :stream_usage, :prompt_caching, :split_stream_index, :replay_reasoning, :tool_native,
        :structured_output, :tool_choice, :parallel_tool_calls
      ].freeze

      attr_reader(*FIELDS)

      def initialize(profile_id: "generic", endpoint_path: nil, token_param: "max_tokens", supports_temperature: true,
                     reasoning: :none, stream_usage: true, prompt_caching: false, mid_system_role: :as_user,
                     split_stream_index: false, replay_reasoning: false, context_limit: nil, max_output_tokens: nil,
                     tool_native: true, structured_output: false, tool_choice: false, parallel_tool_calls: false)
        @profile_id = profile_id.to_s
        endpoint_path_str = endpoint_path&.to_s
        @endpoint_path = endpoint_path_str.nil? || endpoint_path_str.strip.empty? ? nil : endpoint_path_str
        @token_param = ["max_tokens", "max_completion_tokens", "max_output_tokens"].include?(token_param.to_s.strip) ? token_param.to_s.strip : "max_tokens"
        @supports_temperature = self.class.truthy(supports_temperature)
        @reasoning = REASONING_MODES.include?(reasoning.to_s.downcase.to_sym) ? reasoning.to_s.downcase.to_sym : :none
        @stream_usage = self.class.truthy(stream_usage)
        @prompt_caching = self.class.truthy(prompt_caching)
        @mid_system_role = MID_SYSTEM_ROLES.include?(mid_system_role.to_s.downcase.to_sym) ? mid_system_role.to_s.downcase.to_sym : :as_user
        @split_stream_index = self.class.truthy(split_stream_index)
        @replay_reasoning = self.class.truthy(replay_reasoning)
        @context_limit = self.class.positive_int(context_limit)
        @max_output_tokens = self.class.positive_int(max_output_tokens)
        @tool_native = self.class.truthy(tool_native)
        @structured_output = self.class.truthy(structured_output)
        @tool_choice = self.class.truthy(tool_choice)
        @parallel_tool_calls = self.class.truthy(parallel_tool_calls)
        freeze
      end

      # A copy with +overrides+ (symbol or string keys) applied. Unknown
      # keys are dropped; typed values are expected (config hashes should
      # go through Profiles.normalize_overrides first).
      def with(overrides = {})
        merged = to_h.merge(overrides.transform_keys { |k| k.to_s.downcase.to_sym }.slice(*FIELDS))
        self.class.new(**merged)
      end

      def to_h
        FIELDS.to_h { |field| [field, public_send(field)] }
      end

      def ==(other)
        other.is_a?(Capabilities) && to_h == other.to_h
      end
      alias eql? ==

      def hash
        to_h.hash
      end

      def self.positive_int(value)
        int = Integer(value, exception: false)
        int&.positive? ? int : nil
      end

      def self.truthy(value)
        return value if [true, false].include?(value)
        return !!value unless value.is_a?(String)

        case value.strip.downcase
        when "false", "no", "0", "off", "" then false
        else true
        end
      end
    end

    # Built-in capability profiles and the resolver (issue #886).
    #
    # Resolution, first hit wins PER FIELD:
    #   1. the model entry's `capabilities` hash inside providers.<key>.models[]
    #      (plus the legacy top-level context_limit / max_output_tokens keys)
    #   2. `providers.<key>.capabilities`
    #      (plus the legacy top-level tool_native / limits keys)
    #   3. the built-in profile selected by `providers.<key>.dialect`; else
    #      by the `vendor/` prefix of the model name; else by endpoint host;
    #      else by provider name (legacy name-keyed tables, e.g. a provider
    #      literally named "deepseek" behind a proxy host)
    #   4. `generic` (the pre-#886 behavior)
    #
    # Model-name patterns inside a profile are matched against the bare
    # model name (vendor prefix stripped), first match wins. Profiles are
    # pure Ruby data: patterns stay Regexp and no file I/O happens at
    # runtime. The `connect:` block is the SSOT the connect wizard's
    # PINNED preset table is derived from.
    module Profiles
      GENERIC_FIELDS = Capabilities.new.to_h.freeze

      DEFAULT_MODELS = {
        "openai" => "gpt-4o",
        "anthropic" => "claude-sonnet-5-5",
        "ollama" => "qwen2.5-coder:7b"
      }.freeze

      # Vendor/provider spellings that select a differently-named profile.
      PROFILE_ALIASES = { "internlm" => "lmdeploy" }.freeze

      OPENAI_REASONING_OVERRIDE = { token_param: "max_completion_tokens", supports_temperature: false, reasoning: :effort }.freeze

      PROFILES = {
        "generic" => {
          fields: { context_limit: 32_768, max_output_tokens: 8_192 },
          models: [], hosts: [], connect: nil
        },
        "openai" => {
          fields: { endpoint_path: "/v1/chat/completions", context_limit: 128_000, max_output_tokens: 16_384,
                    structured_output: true, tool_choice: true, parallel_tool_calls: true },
          models: [
            [/\Agpt-5\b/i, OPENAI_REASONING_OVERRIDE],
            [/\Ao[134](?:-[a-z0-9]+)?\b/i, OPENAI_REASONING_OVERRIDE]
          ],
          hosts: ["api.openai.com"],
          connect: { label: "OpenAI", type: "openai_compatible", api: "https://api.openai.com/v1", catalog_id: "openai", order: 1 }
        },
        "anthropic" => {
          fields: {
            endpoint_path: "/v1/messages", reasoning: :none, prompt_caching: true, replay_reasoning: true,
            mid_system_role: :inline, context_limit: 200_000, max_output_tokens: 16_384,
            structured_output: true, tool_choice: true
          },
          models: [
            [/claude-3-7-sonnet/i, { reasoning: :budget }],
            [/\Aclaude-[23]/i, { reasoning: :none }],
            [/\Aclaude-(?:sonnet|opus|haiku|fable)-[5-9](?:\b|-)/i, { reasoning: :adaptive }],
            [/\Aclaude-(?:sonnet|opus|haiku|fable)-4-[6-9]/i, { reasoning: :adaptive }],
            [/\Aclaude-(?:sonnet|opus|haiku|fable)-4(?:-[0-5])?\b/i, { reasoning: :budget }]
          ],
          hosts: ["api.anthropic.com"],
          connect: { label: "Anthropic", type: "anthropic", api: "https://api.anthropic.com", catalog_id: "anthropic", order: 2 }
        },
        "openrouter" => {
          fields: { endpoint_path: "/api/v1/chat/completions", context_limit: 128_000 },
          models: [], hosts: ["openrouter.ai", "www.openrouter.ai"],
          connect: { label: "OpenRouter", type: "openai_compatible", api: "https://openrouter.ai/api/v1", catalog_id: "openrouter", order: 3 }
        },
        "deepseek" => {
          fields: { endpoint_path: "/chat/completions", context_limit: 64_000, max_output_tokens: 16_384 },
          models: [], hosts: ["api.deepseek.com"],
          connect: { label: "DeepSeek", type: "openai_compatible", api: "https://api.deepseek.com", catalog_id: "deepseek", order: 4 }
        },
        "groq" => {
          fields: { context_limit: 128_000 },
          models: [], hosts: ["api.groq.com"],
          connect: { label: "Groq", type: "openai_compatible", api: "https://api.groq.com/openai/v1", catalog_id: "groq", order: 5 }
        },
        "mistral" => {
          fields: {}, models: [], hosts: ["api.mistral.ai"],
          connect: { label: "Mistral", type: "openai_compatible", api: "https://api.mistral.ai/v1", catalog_id: "mistral", order: 6 }
        },
        "xai" => {
          fields: {}, models: [], hosts: ["api.x.ai"],
          connect: { label: "xAI (Grok)", type: "openai_compatible", api: "https://api.x.ai/v1", catalog_id: "xai", order: 7 }
        },
        "gemini" => {
          fields: { context_limit: 1_000_000, max_output_tokens: 16_384 },
          models: [], hosts: ["generativelanguage.googleapis.com"],
          connect: { label: "Google (Gemini)", type: "openai_compatible", api: "https://generativelanguage.googleapis.com/v1beta/openai",
                     catalog_id: "google", order: 8, use_catalog_api: false }
        },
        "opencode" => {
          fields: {}, models: [], hosts: ["opencode.ai"],
          connect: { label: "opencode (Go)", type: "openai_compatible", api: "https://opencode.ai/inference/go/openai/v1",
                     catalog_id: "opencode", order: 9, use_catalog_api: false, session_header: "x-opencode-session" }
        },
        "ollama" => {
          fields: { endpoint_path: "/api/chat" },
          models: [], hosts: [],
          connect: { label: "Ollama (yerel / local)", type: "ollama", api: "http://localhost:11434", catalog_id: nil, order: 10 }
        },
        "lmdeploy" => {
          fields: { split_stream_index: true },
          models: [], hosts: [], connect: nil
        },
        "cline" => {
          fields: { endpoint_path: "/api/v1/chat/completions", context_limit: 64_000 },
          models: [], hosts: ["api.cline.bot"], connect: nil
        },
        # Issue #887: Responses dialect — selected only by explicit
        # providers.<key>.dialect: openai_responses (never auto-switched).
        "openai_responses" => {
          fields: { endpoint_path: "/v1/responses", token_param: "max_output_tokens", reasoning: :effort,
                    replay_reasoning: true, structured_output: true, tool_choice: true, parallel_tool_calls: true,
                    context_limit: 128_000, max_output_tokens: 16_384 },
          models: [
            [/\Agpt-5\b/i, OPENAI_REASONING_OVERRIDE.merge(token_param: "max_output_tokens")],
            [/\Ao[134](?:-[a-z0-9]+)?\b/i, OPENAI_REASONING_OVERRIDE.merge(token_param: "max_output_tokens")]
          ],
          hosts: [], connect: nil
        }
      }.freeze

      HOST_TO_PROFILE = PROFILES.each_with_object({}) do |(profile_id, profile), map|
        profile[:hosts].each { |host| map[host] = profile_id }
      end.freeze

      INVALID = Object.new.freeze

      module_function

      def profile_ids
        PROFILES.keys
      end

      # Dialect/provider-name normalization shared by the providers:
      # downcased stripped identifier, nil when blank. Issue #913: hyphens
      # normalize to underscores so the DFS spelling "openai-responses"
      # selects the same profile as "openai_responses" instead of falling
      # through to generic chat-completions behavior.
      def normalize_identifier(value)
        # Issue #974: route through ProviderKey.normalize so NBSP padding
        # is trimmed and invalid-encoding input counts as blank (nil)
        # instead of raising ArgumentError on downcase.
        cleaned = ProviderKey.normalize(value).tr("-", "_")
        cleaned.empty? ? nil : cleaned
      end

      def known?(profile_id)
        normalized = normalize_identifier(profile_id)
        !normalized.nil? && PROFILES.key?(normalized)
      end

      # Canonical model name (issue #951): Unicode-aware trim of the
      # configured value, nil when absent/blank/invalid. String#strip is
      # ASCII-only, so NBSP-padded names would otherwise bypass every
      # blank guard and catalog key. ToolCallId.trim_unicode_whitespace
      # returns a new string (frozen-safe), "" for all-whitespace, and nil
      # for invalid byte sequences — all of which count as missing here.
      # Issue #958: only String/Symbol/Numeric scalars count as names
      # (the ToolCallId.present guard); Array/Hash/boolean config junk
      # stringifying into garbage model names counts as missing instead
      # of constructing a provider for '["gpt-4"]'.
      def normalize_model_name(value)
        return nil unless value.is_a?(String) || value.is_a?(Symbol) || value.is_a?(Numeric)

        trimmed = ToolCallId.trim_unicode_whitespace(value.to_s)
        return nil if trimmed.nil? || trimmed.empty?

        trimmed
      end

      def generic_capabilities
        resolve
      end

      # The profile behind a models.dev catalog id (connect metadata), or
      # nil when the catalog provider has no built-in profile.
      def dialect_for_catalog_id(catalog_id)
        return nil if catalog_id.nil?

        pair = PROFILES.find { |_id, p| p[:connect] && p[:connect][:catalog_id] == catalog_id.to_s }
        pair&.first
      end

      # Endpoint path for a bare host root: the selected profile's
      # endpoint_path when the request path is empty (or "/api" for the
      # openrouter-shaped profiles, whose base URL historically stops
      # there). nil means "use the generic path rules".
      def host_endpoint_path(host, path)
        profile_id = HOST_TO_PROFILE[host.to_s.strip.downcase.delete_suffix(".")]
        return nil unless profile_id

        endpoint_path = PROFILES.dig(profile_id, :fields, :endpoint_path)
        return nil unless endpoint_path
        return endpoint_path if path.to_s.empty?
        return endpoint_path if path == "/api" && ["openrouter", "cline"].include?(profile_id)

        nil
      end

      def resolve(model_name: nil, dialect: nil, endpoint: nil, provider_name: nil, provider_overrides: nil, model_overrides: nil)
        profile_id = select_profile_id(model_name: model_name, dialect: dialect, endpoint: endpoint, provider_name: provider_name)
        profile = PROFILES.fetch(profile_id)
        fields = GENERIC_FIELDS.merge(profile[:fields] || {})
        apply_model_pattern(fields, profile, bare_model_name(model_name))
        fields[:profile_id] = profile_id
        fields.merge!(normalize_overrides(provider_overrides))
        fields.merge!(normalize_overrides(model_overrides))
        Capabilities.new(**fields)
      end

      # Config hashes (string keys, YAML scalars) -> typed symbol-keyed
      # overrides. Unknown keys and invalid values are dropped with a
      # one-time warning instead of detonating mid-request.
      def normalize_overrides(overrides)
        return {} unless overrides.is_a?(Hash)

        overrides.each_with_object({}) do |(key, value), out|
          field = key.to_s.strip.downcase.to_sym
          next unless Capabilities::FIELDS.include?(field)
          next if field == :profile_id

          normalized = normalize_override_value(field, value)
          out[field] = normalized unless normalized.equal?(INVALID)
        end
      end

      def select_profile_id(model_name:, dialect:, endpoint:, provider_name:)
        requested = normalize_identifier(dialect)
        unless requested.nil?
          return requested if PROFILES.key?(requested)

          Rubik::Log.warn_once("llm_unknown_dialect_#{requested}", :llm,
                               "unknown llm dialect #{requested.inspect}; falling back to vendor/host/generic resolution")
        end

        vendor = vendor_prefix(model_name)
        if vendor
          resolved_vendor = PROFILE_ALIASES.fetch(vendor, vendor)
          # Issue #913: same guard as profile_id_for_provider_name — a
          # model vendor prefix named openai_responses must not select
          # the Responses profile without an explicit dialect.
          return resolved_vendor if PROFILES.key?(resolved_vendor) && resolved_vendor != "openai_responses"
        end

        host = host_for(endpoint)&.delete_suffix(".")
        return HOST_TO_PROFILE[host] if host && HOST_TO_PROFILE.key?(host)

        profile_id_for_provider_name(provider_name) || "generic"
      end

      def profile_id_for_provider_name(provider_name)
        name = normalize_identifier(provider_name)
        return nil if name.nil?
        # Issue #913: openai_responses is selected only by an explicit
        # dialect. A provider *named* openai_responses must not inherit
        # Responses capabilities (max_output_tokens) while the class
        # dispatch still sends Chat Completions requests.
        return nil if name == "openai_responses"
        return name if PROFILES.key?(name)

        aliased = PROFILE_ALIASES[name]
        return aliased if aliased

        # Composite keys such as "lmdeploy-internlm" / "vllm-internlm"
        # (issue #880): a delimited lmdeploy/internlm segment selects the
        # lmdeploy profile, whose split_stream_index preserves the
        # same-index slot split for those streams.
        return "lmdeploy" if name.split(/[-_]/).intersect?(["lmdeploy", "internlm"])

        nil
      end

      def vendor_prefix(model_name)
        name = normalize_model_name(model_name)
        return nil if name.nil? || !name.include?("/")

        normalize_identifier(normalize_model_name(name.split("/", 2).first))
      end

      # Model name with any `vendor/` prefix stripped, for profile
      # pattern matching ("openai/o3-mini" -> "o3-mini", issue #883).
      # The whole name is Unicode-trimmed first (issue #951), so padded
      # spellings still hit the anchored patterns (/\Agpt-5\b/i). The
      # historical "" return for nil/blank input is preserved:
      # apply_model_pattern guards nil/empty either way, and the catalog
      # map lookup in Provider#catalog_capability_overrides_for treats
      # "" and nil alike as a miss.
      def bare_model_name(model_name)
        name = normalize_model_name(model_name)
        return "" if name.nil?
        return name unless name.include?("/")

        normalize_model_name(name.split("/", 2).last) || ""
      end

      # Endpoint host, downcased. URI handles schemed and
      # protocol-relative forms; schemeless endpoints ("api.deepseek.com",
      # "api.deepseek.com:443/v1?x=1") carry no URI host, so fall back to
      # manual authority extraction (issue #925): drop any ?query/#fragment
      # and path, then userinfo and port. Bracketed IPv6 literals keep
      # their brackets so the port split cannot mangle them. Extraction
      # does not normalize: a trailing dot (valid FQDN root form, issue
      # #928) is NOT stripped here — the lookup sites (select_profile_id,
      # host_endpoint_path) each strip a single trailing dot, so composing
      # host_for into host_endpoint_path can never double-strip (PR #932
      # review).
      def host_for(endpoint)
        raw = endpoint.to_s.strip
        return nil if raw.empty?

        host = uri_host(raw)
        if host && !host.empty?
          return host.empty? ? nil : host
        end

        authority = raw.split(/[?#]/, 2).first.to_s
                       .sub(%r{\A[a-z][a-z0-9+.-]*://}i, "")
                       .sub(%r{\A//}, "")
                       .split("/", 2).first.to_s
        # Userinfo first: a bracketed IPv6 literal after "@" must not be
        # mangled by the port split below.
        authority = authority.split("@", -1).last.to_s
        authority = authority[/\A\[[^\]]+\]/] || authority.split(":").first.to_s
        host = authority.strip.downcase
        host.empty? ? nil : host
      end

      def uri_host(raw)
        URI.parse(raw).host&.downcase
      rescue URI::Error
        nil
      end

      def apply_model_pattern(fields, profile, bare_name)
        return if bare_name.nil? || bare_name.empty?

        profile[:models]&.each do |pattern, overrides|
          next unless bare_name.match?(pattern)

          fields.merge!(overrides)
          break
        end
      end

      def normalize_override_value(field, value)
        case field
        when :reasoning
          mode = value.to_s.strip.downcase.to_sym
          return mode if Capabilities::REASONING_MODES.include?(mode)
        when :mid_system_role
          role = value.to_s.strip.downcase.to_sym
          return role if Capabilities::MID_SYSTEM_ROLES.include?(role)
        when :token_param
          param = value.to_s.strip
          return param if ["max_tokens", "max_completion_tokens", "max_output_tokens"].include?(param)
        when :endpoint_path
          path = value.to_s.strip
          return path if path.match?(%r{\A/})
        when *Capabilities::BOOLEAN_FIELDS
          bool = boolean_value(value)
          return bool unless bool.nil?
        when :context_limit, :max_output_tokens
          int = Capabilities.positive_int(value)
          return int if int
        end
        warn_invalid_override(field, value)
        INVALID
      end

      def boolean_value(value)
        return value if [true, false].include?(value)
        return true if ["true", "yes", "1", "on"].include?(value.to_s.strip.downcase)
        return false if ["false", "no", "0", "off"].include?(value.to_s.strip.downcase)

        nil
      end

      def warn_invalid_override(field, value)
        Rubik::Log.warn_once("llm_capability_#{field}_#{value.class}", :llm,
                             "ignoring invalid capability #{field}=#{value.inspect}; keeping the profile value")
      end
    end
  end
end
