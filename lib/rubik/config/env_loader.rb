# frozen_string_literal: true

require "json"

require_relative "schema"
require_relative "defaults"

module Rubik
  class Config
    # 12-Factor Universal Environment Variable Loader (AGENTS.md & Plan Remedy Phase 3).
    # Discovers RUBIK_<SECTION>_<KEY> environment variables, coerces them to typed values,
    # and populates Layer 3 of the configuration stack.
    # Provides a backward-compatible deprecation bridge for legacy variables.
    # Only variables with a real config-backed key belong here; consumers that
    # read ENV directly (concurrency, overlays, native search, test armor)
    # never flow through this map.
    module EnvLoader
      LEGACY_MAP = {
        "RUBIK_NATIVE" => "tools.native",
        "RUBIK_TOOLS_CALL_TIMEOUT" => "tools.call_timeout"
      }.freeze

      # Mirror of Rubik::LLM::Capabilities::FIELDS minus "profile_id" so
      # config/env_loader.rb stays free of any require into llm/ (issue #1187).
      CAPABILITY_OVERRIDE_FIELDS = [
        "endpoint_path", "token_param", "supports_temperature", "reasoning",
        "stream_usage", "prompt_caching", "mid_system_role", "split_stream_index",
        "replay_reasoning", "context_limit", "max_output_tokens", "tool_native",
        "structured_output", "tool_choice", "parallel_tool_calls"
      ].freeze

      module_function

      def load_env(env = ENV, schema = Defaults::DEFAULT_CONFIG, warnings = [])
        resolved = {}

        # 1. Parse RUBIK_<SECTION>_<KEY> universal patterns. Two passes for
        # the providers map: the _CAPABILITIES JSON object lands first and
        # per-field _CAPABILITIES_<FIELD> vars merge into it afterwards, so
        # fields win per-key regardless of ENV iteration order (a later
        # deep_set of the whole JSON hash would otherwise replace them).
        [true, false].each do |json_only|
          env.each do |k, v|
            next unless k.start_with?("RUBIK_")

            stripped = k.delete_prefix("RUBIK_").downcase
            parts = stripped.split("_")
            # Issue #899: the open providers map has no DEFAULT_CONFIG keys to
            # walk, so RUBIK_PROVIDERS_* needs its own whitelist branch.
            if parts.first == "providers" && parts.length >= 3
              next if provider_capabilities_json?(parts) != json_only

              provider_env_value(parts, v, k, warnings) do |dotted_key, value|
                deep_set(resolved, dotted_key, value)
              end
              next
            end
            next if json_only

            matching_key = match_schema_key(parts, schema)
            if matching_key
              coerced = Schema.coerce(matching_key, v, inferred_spec(matching_key, schema))
              deep_set(resolved, matching_key, coerced)
            end
          end
        end

        # 2. Process legacy variables with deprecation notice if canonical variable was unset
        LEGACY_MAP.each do |legacy_name, dot_key|
          next unless env.key?(legacy_name)

          current_val = deep_fetch(resolved, dot_key)
          next unless current_val.nil?

          raw_val = env[legacy_name]
          coerced = Schema.coerce(dot_key, raw_val)
          deep_set(resolved, dot_key, coerced)
          warnings << "[DEPRECATION] Environment variable '#{legacy_name}' is deprecated. Use the universal format 'RUBIK_#{dot_key.upcase.tr('.', '_')}' instead."
        end

        resolved
      end

      def match_schema_key(parts, schema, prefix = "")
        (1..parts.length).each do |len|
          head = parts[0...len].join("_")
          tail = parts[len..]
          full = prefix.empty? ? head : "#{prefix}.#{head}"

          next unless schema.is_a?(Hash) && schema.key?(head)
          # A section is a Hash container, not a settable leaf. Without this
          # guard RUBIK_TEST=1 replaces the whole "test" section with a String.
          next if tail.empty? && schema[head].is_a?(Hash)
          return full if tail.empty?

          nested = match_schema_key(tail, schema[head], full)
          return nested if nested
        end
        nil
      end

      # Env values arrive as Strings. Keys with no DEFINITIONS entry would
      # otherwise stay Strings even when their default is an Integer/Array.
      # Infer from the default instead of widening strict validation globally.
      # Issue #899 whitelist for RUBIK_PROVIDERS_<KEY>_... env vars. Only
      # three shapes reach the open providers map: _DIALECT (string),
      # _CAPABILITIES (JSON object string), and _CAPABILITIES_<FIELD>
      # (raw string; Profiles.normalize_overrides coerces/drops fields at
      # consumption, mirroring YAML). Everything else — notably secret
      # shapes like _API_KEY — is warned and ignored, so env-sourced
      # provider secrets can never bypass SecretPolicy routing. Provider
      # keys containing "-" are unreachable via env (documented).
      def provider_env_value(parts, value, env_name, warnings)
        rest = parts[1..]
        if rest.last == "dialect" && rest.length >= 2
          yield "providers.#{rest[0...-1].join('_')}.dialect", value.to_s
        elsif rest.last == "capabilities" && rest.length >= 2
          parsed = begin
            JSON.parse(value.to_s)
          rescue JSON::ParserError
            nil
          end
          if parsed.is_a?(Hash)
            yield "providers.#{rest[0...-1].join('_')}.capabilities", parsed
          else
            warnings << "[rubik] #{env_name} ignored: capabilities env value must be a JSON object string."
          end
        elsif (cap_idx = rest.index("capabilities")) && cap_idx >= 1 && cap_idx < rest.length - 1
          # Field names carry underscores (token_param, context_limit), so
          # everything after the capabilities segment joins back into one.
          # Whitelist against the canonical capability fields so shapes like
          # _CAPABILITIES_API_KEY can never enter the providers map via env;
          # profile_id is a Capabilities field but not an override field
          # (Profiles.normalize_overrides drops it), so it is excluded too.
          field = rest[(cap_idx + 1)..].join("_")
          if capability_field_allowed?(field)
            yield "providers.#{rest[0...cap_idx].join('_')}.capabilities.#{field}", value.to_s
          else
            warnings << "[rubik] #{env_name} ignored: unknown capability field '#{field}'."
          end
        else
          warnings << "[rubik] #{env_name} ignored: only RUBIK_PROVIDERS_<KEY>_DIALECT and " \
                      "RUBIK_PROVIDERS_<KEY>_CAPABILITIES[_<FIELD>] reach the providers map via env."
        end
      end

      # True only for the whole-object _CAPABILITIES JSON shape (the last
      # segment is "capabilities"); per-field shapes end in a field name.
      def provider_capabilities_json?(parts)
        return false unless parts.first == "providers" && parts.length >= 3

        rest = parts[1..]
        rest.last == "capabilities" && rest.length >= 2
      end

      def capability_field_allowed?(field)
        CAPABILITY_OVERRIDE_FIELDS.include?(field)
      end

      def inferred_spec(key, schema)
        spec = Schema::DEFINITIONS[key] || Schema.spec_for(key)
        return spec if spec

        type = case deep_fetch(schema, key)
               when true, false then :boolean
               when Integer then :integer
               when Float then :float
               when Array then :array
               when String then :string
               end
        type ? { type: type } : nil
      end

      def deep_set(hash, dotted_key, value)
        keys = dotted_key.split(".")
        last = keys.pop
        node = keys.reduce(hash) { |acc, k| acc[k] ||= {} }
        node[last] = value
      end

      def deep_fetch(hash, dotted_key)
        keys = dotted_key.split(".")
        keys.reduce(hash) do |acc, k|
          return nil unless acc.is_a?(Hash) && acc.key?(k)

          acc[k]
        end
      end
    end
  end
end
