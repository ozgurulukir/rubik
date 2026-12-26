# frozen_string_literal: true

require "uri"
require_relative "../provider"
require_relative "../profiles"

module Rubik
  module LLM
    class OpenAICompatibleProvider < BaseProvider
      # Endpoint URL normalization seam extracted from OpenAICompatibleProvider
      # (issue #1242). Decides on the path only and re-attaches query/fragment.
      module EndpointNormalizer
        # Decide on the PATH only, then re-attach the original query/fragment.
        # Appending to the raw string corrupts Azure-style URLs whose api-version
        # lives in the query (issue #675). Valid HTTP(S) URLs are rebuilt through
        # URI; anything else keeps the historical string behavior.
        def self.normalize(url, capabilities: nil)
          raw = url.to_s.strip
          return raw if raw.empty?

          parsed = begin
            URI.parse(raw)
          rescue URI::Error
            nil
          end
          return legacy_normalize_endpoint(raw, capabilities: capabilities) unless parsed.is_a?(URI::HTTP) && parsed.host

          path = parsed.path.to_s
          path = path.chomp("/") while path.end_with?("/") && path != "/"
          path = "" if path == "/"

          # Issue #886: the host-specific bare-root paths (deepseek,
          # openrouter/cline, openai) live in the profile table now; the
          # generic suffix rules below are dialect-neutral.
          # Issue #901: a resolved endpoint_path (dialect/vendor/host/name
          # selection or an explicit capabilities override) also drives
          # bare-root endpoints on unknown hosts, and the /api exception for
          # openrouter/cline profiles. Versioned/non-empty paths keep the
          # generic rules so existing golden endpoints are unchanged. The
          # Anthropic profile's endpoint_path stays informational (#884).
          # Only chat-completions-shaped profiles may drive the wire path here:
          # anthropic ("/v1/messages") and ollama ("/api/chat") speak different
          # wire formats, so an OpenAI-compatible provider resolving to either
          # profile must keep the generic chat-completions rules. A profile
          # path without a leading "/" (direct Capabilities construction
          # bypassing normalize_overrides) is likewise ignored instead of
          # crashing the URI rebuild below.
          raw_profile_path = capabilities&.endpoint_path
          profile_id = capabilities&.profile_id
          profile_path = raw_profile_path if raw_profile_path&.start_with?("/") && !["anthropic", "ollama"].include?(profile_id)
          host_path = Profiles.host_endpoint_path(parsed.host, path)
          host_path = nil if ["anthropic", "ollama"].include?(profile_id)
          # Already-complete paths stay verbatim, including an already
          # normalized custom profile path (init ran, then complete/stream
          # re-normalize @endpoint): never append another suffix to either.
          already_complete = path.end_with?("/chat/completions") || path.end_with?("/completions") ||
                             (profile_path && path.end_with?(profile_path))
          normalized_path = if already_complete
                              path
                            elsif profile_path && (path.empty? || (path == "/api" && ["openrouter", "cline"].include?(profile_id)))
                              profile_path
                            elsif host_path
                              host_path
                            elsif path.match?(%r{/v\d+\z}i) || path.end_with?("/api") || path.end_with?("/openai")
                              "#{path}/chat/completions"
                            elsif path.end_with?("/chat")
                              "#{path}/completions"
                            else
                              "#{path}/v1/chat/completions"
                            end

          normalized_path = "/#{normalized_path}" unless normalized_path.empty? || normalized_path.start_with?("/")

          rebuilt = parsed.dup
          rebuilt.path = normalized_path
          rebuilt.to_s
        end

        def self.legacy_normalize_endpoint(raw, capabilities: nil)
          # Issue #919: decide on the bare base, then reattach any
          # query/fragment — appending to the raw string corrupts
          # Azure-style URLs and double-suffixes already-complete ones
          # whose query hides the /chat/completions tail.
          base, suffix = split_endpoint_suffix(raw)
          clean = base
          clean = clean.delete_suffix("/") while clean.end_with?("/")
          profile_path = legacy_profile_path(capabilities)
          profile_id = capabilities&.profile_id
          return "#{clean}#{suffix}" if clean.end_with?("/chat/completions") || clean.end_with?("/completions")
          return "#{clean}#{suffix}" if profile_path && clean.end_with?(profile_path)

          # Issue #912: mirror the parseable branch's decision tree on the
          # unparseable-URL path. The resolved profile path drives a bare base
          # (empty path) and openrouter/cline's /api root; a versioned or
          # otherwise non-empty path keeps the generic suffix rules so the
          # profile path is never appended twice.
          path = legacy_path(clean)
          host_base = clean[0, clean.length - path.length]
          if profile_path
            return "#{host_base}#{profile_path}#{suffix}" if path.empty?
            return "#{host_base}#{profile_path}#{suffix}" if path == "/api" && ["openrouter", "cline"].include?(profile_id)
          end

          # Issue #919: mirror the parseable branch's host rule so a
          # schemeless known host (api.deepseek.com, api.cline.bot/api)
          # resolves like its https:// form instead of the generic suffix.
          host_path = Profiles.host_endpoint_path(legacy_host(clean), path)
          host_path = nil if ["anthropic", "ollama"].include?(profile_id)
          return "#{host_base}#{host_path}#{suffix}" if host_path

          if path.match?(%r{/v\d+\z}i) || path.end_with?("/api") || path.end_with?("/openai")
            "#{clean}/chat/completions#{suffix}"
          elsif path.end_with?("/chat")
            "#{clean}/completions#{suffix}"
          else
            "#{clean}/v1/chat/completions#{suffix}"
          end
        end
        private_class_method :legacy_normalize_endpoint

        # [base, suffix] split at the first query/fragment marker.
        def self.split_endpoint_suffix(raw)
          str = raw.to_s
          idx = str.index(/[?#]/)
          return [str, ""] unless idx

          [str[0...idx], str[idx..]]
        end
        private_class_method :split_endpoint_suffix

        # Host portion of a legacy (unparseable) endpoint. Delegates to
        # Profiles.host_for (issue #925) so the schemeless authority rules
        # live in exactly one place.
        def self.legacy_host(clean)
          Profiles.host_for(clean).to_s
        end
        private_class_method :legacy_host

        # Only chat-completions-shaped profiles may drive the legacy wire path
        # (mirrors the parseable branch): anthropic/ollama speak different wire
        # formats, and a path without a leading "/" is not a request path.
        def self.legacy_profile_path(capabilities)
          path = capabilities&.endpoint_path
          return nil unless path&.start_with?("/")
          return nil if ["anthropic", "ollama"].include?(capabilities&.profile_id)

          path
        end
        private_class_method :legacy_profile_path

        # Path portion of a legacy endpoint string ("" when the base has no
        # path), ignoring any scheme://host or bare host:port prefix.
        def self.legacy_path(clean)
          return "" unless clean.include?("/")

          clean.sub(%r{\A(?:[a-z][a-z0-9+.-]*://[^/]+|[^/]+)}, "")
        end
        private_class_method :legacy_path
      end
    end
  end
end
