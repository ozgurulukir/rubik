# frozen_string_literal: true

require "digest"
require_relative "../log"
require_relative "../provider_key"

module Rubik
  module LLM
    # Single diagnostic seam for empty provider completions (issue #1390).
    # Called when a Response is finalized (both #complete and streaming
    # assembly). Emits one warn per provider+model via Rubik::Log.warn_once so
    # a misbehaving provider cannot flood the log, and never logs payload text
    # — only a short SHA-256 digest of request metadata.
    module EmptyResponseLog
      DIGEST_CHARS = 12
      MAX_LABEL_CHARS = 64

      module_function

      # Log-only invariant: a diagnostic failure must never break a completion.
      def log_if_empty(response, provider: nil, model: nil, chunk_count: nil, request: nil)
        return unless empty_response?(response)

        provider_name = normalize_provider(provider) || "unknown"
        # Unnamed models collapse under "unknown": all empty responses from
        # the same provider without a model share one warn_once key. Accepted
        # limitation — the diagnostic identifies the provider first.
        model_name = normalize_model(model) || "unknown"
        Rubik::Log.warn_once(
          "llm_empty_response:#{provider_name}:#{model_name}",
          :llm,
          "empty response: provider=#{provider_name} model=#{model_name} " \
          "stop_reason=#{safe_label(stop_reason(response.raw)) || 'unknown'} " \
          "chunks=#{chunk_count.nil? ? 'n/a' : chunk_count} " \
          "usage=#{usage_detail(response.usage)} request=#{request_digest(request)}"
        )
      rescue StandardError
        nil
      end

      # Blank text alone is not empty: tool calls, thought and reasoning
      # blocks are legitimate content (e.g. a tool-only or thinking-only turn).
      def empty_response?(response)
        return false unless response.respond_to?(:text) && response.text.to_s.strip.empty?
        return false if response.respond_to?(:tool_calls?) && response.tool_calls?
        return false if response.respond_to?(:thought) && !response.thought.to_s.strip.empty?
        return false if response.respond_to?(:reasoning_blocks) && !Array(response.reasoning_blocks).empty?

        true
      end

      # Canonical provider spelling (Unicode whitespace trim + downcase) so
      # batch (ProviderKey.normalize) and stream (raw name) callers converge
      # on one warn_once key per provider. nil/blank logs as "unknown".
      def normalize_provider(provider)
        canonical = Rubik::ProviderKey.normalize(provider)
        return nil if canonical.empty?

        safe_label(canonical)
      end

      # Model names are case-sensitive-ish: trim whitespace, never downcase.
      def normalize_model(model)
        safe_label(model)
      end

      def stop_reason(raw)
        return "unknown" unless raw.is_a?(Hash)

        choice = raw["choices"].is_a?(Array) && raw["choices"][0].is_a?(Hash) ? raw["choices"][0] : {}
        value = raw["stop_reason"] || raw["finish_reason"] || raw["done_reason"] ||
                choice["finish_reason"] || choice["stop_reason"] ||
                (raw["incomplete_details"].is_a?(Hash) ? raw["incomplete_details"]["reason"] : nil)
        value.to_s.empty? ? "unknown" : value.to_s
      end

      # Only report token counts that were actually provided; no estimates.
      def usage_detail(usage)
        return "none" unless usage.is_a?(Hash)

        input = usage[:input_tokens] || usage["input_tokens"]
        output = usage[:output_tokens] || usage["output_tokens"]
        return "none" if input.nil? && output.nil?

        "input=#{input.nil? ? 0 : input.to_s[0, 20]},output=#{output.nil? ? 0 : output.to_s[0, 20]}"
      end

      # Bound and flatten untrusted labels so a crafted provider/model/stop
      # string cannot inject newlines or bloat the diagnostic line. Retag and
      # scrub UTF-8 locally (matching Platform.safe_utf8) to keep this seam
      # independent of the heavier platform component.
      def safe_label(value)
        text = value.to_s
        text = text.dup.force_encoding(Encoding::UTF_8) unless text.encoding == Encoding::UTF_8
        text = text.scrub("") unless text.valid_encoding?
        cleaned = text.gsub(/[[:cntrl:]]/, " ").strip[0, MAX_LABEL_CHARS]
        trimmed = Rubik::ToolCallId.trim_unicode_whitespace(cleaned)
        trimmed.nil? || trimmed.empty? ? nil : trimmed
      rescue StandardError
        nil
      end

      # Content-blind fingerprint: message/role counts and total character
      # length only, so no prompt or response text can reach the log.
      def request_digest(request)
        return "n/a" unless request.is_a?(Array) || request.is_a?(Hash)

        rows = request.is_a?(Array) ? request : [request]
        shape = rows.map do |row|
          role = row.is_a?(Hash) ? (row[:role] || row["role"]).to_s : "other"
          content = row.is_a?(Hash) ? (row[:content] || row["content"]) : nil
          "#{role}:#{content.to_s.length}"
        end
        Digest::SHA256.hexdigest(shape.join("|"))[0, DIGEST_CHARS]
      end
    end
  end
end
