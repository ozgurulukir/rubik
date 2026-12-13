# frozen_string_literal: true

require "fileutils"
require_relative "http"
require_relative "../platform"
require_relative "../llm/profiles"

module Rubik
  module Connect
    # models.dev catalog integration: fetch the provider/model directory
    # (a single literal URL — no user input reaches the request, so the
    # fetch carries no SSRF surface), cache it under ~/.rubik/cache with a
    # 24h TTL, degrade to the stale cache when the network fails, and
    # classify providers into the shapes rubik's registry can speak
    # (openai_compatible | anthropic | ollama-local).
    module ModelsDev
      CATALOG_URL = "https://models.dev/catalog.json"
      CACHE_FILE = "models_dev_catalog.json"
      TTL_SECONDS = 24 * 60 * 60
      FETCH_TIMEOUT = 30 # the document is multi-MB JSON
      # The probe-grade transport caps bodies at 1 MiB; the catalog is
      # routinely larger, so it gets its own tens-of-MiB ceiling (issue #745).
      MAX_BODY_BYTES = 64 * 1024 * 1024
      # Mirrors LLM::Registry's per-model fallback so manual entries behave
      # exactly like !provider add defaults.
      DEFAULT_CONTEXT_LIMIT = 32_768

      # Everyday providers first; the 300+ catalog tail stays behind the
      # wizard's filter submenu. api is the offline fallback when the
      # catalog is unreachable — online runs prefer the catalog's own api
      # field (so catalog updates win over hardcoded bases).
      #
      # Issue #886: PINNED is derived from the capability profiles'
      # `connect:` metadata (llm/profiles.rb) — the same table the
      # registry resolves dialects from — so `rubik connect` and request
      # routing read one vendor table. Quirks preserved per profile:
      # gemini's catalog api is the native Gemini API rubik cannot speak
      # (use_catalog_api: false, documented OpenAI-compatible base
      # instead); opencode's catalog api is the CONSOLE endpoint, not the
      # Go gateway (use_catalog_api: false; the /v1 tail is REQUIRED for
      # normalize_endpoint, and the session_header pre-answers the
      # wizard's MissingSessionID question).
      ordered_profiles = LLM::Profiles::PROFILES.sort_by { |_id, p| p[:connect] ? p[:connect][:order] : Float::INFINITY }
      pinned_rows = ordered_profiles.filter_map do |profile_id, profile|
        connect = profile[:connect]
        next unless connect

        row = {
          id: profile_id, label: connect[:label], type: connect[:type], api: connect[:api],
          catalog_id: connect[:catalog_id], dialect: profile_id
        }
        row[:use_catalog_api] = false if connect[:use_catalog_api] == false
        row[:session_header] = connect[:session_header] if connect[:session_header]
        row.freeze
      end
      PINNED = pinned_rows.freeze

      module_function

      # -> {catalog: Hash(provider_id => entry), source: :fresh|:cache|:stale|:none}
      # Resolution order: valid cache -> stale-accepted cache (network
      # failed) -> empty (:none). The cache envelope is
      # {"fetched_at" => epoch, "providers" => {...}}; a corrupt file is a
      # miss, never a raise.
      def load(home_dir:, now: -> { Time.now.to_i }, fetcher: nil, ttl: TTL_SECONDS)
        path = cache_path(home_dir)
        cached = read_cache(path)

        return { catalog: cached[:providers], source: :cache } if cached && (now.call.to_i - cached[:fetched_at]) < ttl

        fetched = Http.get_json(CATALOG_URL, timeout: FETCH_TIMEOUT, fetcher: fetcher, max_body_bytes: MAX_BODY_BYTES)
        if fetched[:ok] && fetched[:json].is_a?(Hash) && fetched[:json]["providers"].is_a?(Hash)
          write_cache(path, fetched[:json]["providers"], now.call.to_i)
          { catalog: fetched[:json]["providers"], source: :fresh }
        elsif cached
          { catalog: cached[:providers], source: :stale }
        else
          { catalog: {}, source: :none }
        end
      end

      def cache_path(home_dir)
        File.join(home_dir.to_s, ".rubik", "cache", CACHE_FILE)
      end

      def read_cache(path)
        parsed = JSON.parse(File.read(path))
        providers = parsed["providers"]
        fetched_at = parsed["fetched_at"]
        return nil unless providers.is_a?(Hash) && fetched_at.is_a?(Numeric)

        { providers: providers, fetched_at: fetched_at.to_i }
      rescue StandardError => e
        # A permanently broken cache would otherwise degrade every catalog
        # fetch with zero diagnostics — the miss must stay observable.
        Rubik::Log.debug(:connect, "[Connect] catalog cache read failed for #{path}: #{e.class}: #{e.message.to_s.chars.first(120).join}")
        nil
      end

      # Use the shared atomic primitive so a crash mid-write can never leave
      # a half-JSON cache behind for the stale path to trip on. It also uses
      # an O_EXCL random temp, so a pre-placed symlink cannot redirect the
      # write and a failed write leaves no temp file behind.
      def write_cache(path, providers, fetched_at)
        payload = JSON.generate({ "fetched_at" => fetched_at, "providers" => providers })
        Rubik::Platform.atomic_write(path, payload)
      rescue StandardError => e
        Rubik::Log.debug(:connect, "[Connect] catalog cache write failed for #{path}: #{e.class}: #{e.message.to_s.chars.first(120).join}")
        nil
      end

      # True when the catalog entry speaks an OpenAI-compatible API rubik
      # can drive: explicit npm package, or an api URL with a compatible
      # path shape (versioned / OpenAI / compatible / PaaS) and not an
      # /anthropic/ path. Entries without any api URL are dropped — the
      # submenu can't prefill a base URL for them (they remain reachable
      # via the custom-endpoint branch).
      def openai_compatible?(entry)
        return false unless entry.is_a?(Hash)

        npm = entry["npm"].to_s
        return true if ["@ai-sdk/openai-compatible", "@ai-sdk/openai"].include?(npm)

        api = entry["api"].to_s
        return false if api.empty? || api.include?("/anthropic")

        api.match?(%r{/v\d+|/openai|/compatible|/paas/})
      end

      # Catalog entries the submenu offers, sorted by display name.
      # -> [{id:, name:, api:, entry:}]
      def compatible_providers(catalog)
        return [] unless catalog.is_a?(Hash)

        compatible = catalog.filter_map do |id, entry|
          next unless openai_compatible?(entry)

          { id: id.to_s, name: entry["name"].to_s.empty? ? id.to_s : entry["name"].to_s,
            api: entry["api"], entry: entry }
        end
        compatible.sort_by { |p| p[:name].downcase }
      end

      # Models of one catalog provider, best first: widest context on top,
      # tool-capable models ahead of plain ones at equal width.
      # -> [{id:, name:, context_limit:, output_limit:, tool_call:}]
      # tool_call is tri-state (issue #886): true/false when the catalog
      # states it, nil when silent — the wizard only writes
      # capabilities.tool_native on an explicit false.
      def models_for(catalog, provider_id)
        entry = catalog.is_a?(Hash) ? catalog[provider_id] : nil
        return [] unless entry.is_a?(Hash) && entry["models"].is_a?(Hash)

        entries = entry["models"].filter_map do |id, m|
          next unless m.is_a?(Hash)

          limit = m["limit"].is_a?(Hash) ? m["limit"] : {}
          { id: id.to_s, name: m["name"].to_s.empty? ? id.to_s : m["name"].to_s,
            context_limit: limit["context"].is_a?(Numeric) ? limit["context"].to_i : nil,
            output_limit: limit["output"].is_a?(Numeric) ? limit["output"].to_i : nil,
            tool_call: m.key?("tool_call") ? (m["tool_call"] == true) : nil }
        end
        entries.sort_by { |m| [m[:context_limit].to_i * -1, m[:name].downcase] }
      end

      # The pre-highlighted model choice: widest tool-capable context wins;
      # falls back to the first entry. Models are already context-sorted.
      def default_model(models)
        models.find { |m| m[:tool_call] } || models.first
      end

      # Sanitizes a catalog/display name into a providers.<id> storage key
      # (downcase, alnum/dash/underscore only). Mirrors the downcasing the
      # registry applies when registering provider specs. The trim stays
      # linear (delete_prefix/suffix) — regex-based end-trimming on
      # uncontrolled catalog names triggers CodeQL's polynomial-ReDoS check.
      def provider_key(name)
        key = name.to_s.downcase.gsub(/[^a-z0-9_]+/, "-")
        key.delete_prefix("-").delete_suffix("-")
      end
    end
  end
end
