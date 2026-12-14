# frozen_string_literal: true

module Rubik
  module LLM
    # Classifies in-band provider errors (HTTP 200 body carrying an error
    # object) as transient or permanent (#910). Gateways surface outages as
    # {"error": {"status": 503, "type": "overloaded_error"}} with a 200
    # status, so every raise site would otherwise hand failover a permanent
    # ClientError and the turn would never switch providers or trip the
    # breaker. Only transport-shaped signals count: 429/5xx statuses and the
    # canonical overloaded/rate-limit/server-error type/code fragments.
    # Validation/auth/not-found payloads stay permanent.
    module InBandError
      # 408 Request Timeout, 409 Conflict (retryable on some gateways),
      # 425 Too Early, 429 Too Many Requests, plus every 5xx.
      TRANSIENT_STATUSES = [408, 409, 425, 429].freeze

      # Vendor-neutral fragments seen in `type` / `code` / `status` fields.
      # Separators are normalized to spaces before matching, so both
      # "rate_limit_exceeded" and "rate limit exceeded" classify alike.
      # Bare "timeout" is deliberately absent: a validation code such as
      # "unsupported_timeout_value" must stay permanent.
      TRANSIENT_FRAGMENTS = [
        "overloaded", "rate limit", "ratelimit", "too many requests",
        "server error", "internal error", "api error",
        "service unavailable", "temporarily unavailable",
        "timeout error", "request timeout", "timed out",
        "gateway timeout", "bad gateway", "connection timeout", "connect timeout",
        "read timeout", "network timeout", "upstream timeout",
        "operation timeout", "deadline exceeded"
      ].freeze

      module_function

      def transient?(error)
        return transient_text?(error) unless error.is_a?(Hash)

        status = numeric_status(error)
        return true if status && transient_status?(status)

        # Accept a full in-band envelope ({"error" => {...}}) as well as the
        # inner error hash that most raise sites pass. A nested transient
        # error wins; otherwise the outer type/code still gets a chance.
        nested = error["error"] || error[:error]
        return true if !nested.nil? && transient?(nested)

        transient_text?(field_text(error))
      end

      def transient_status?(status)
        TRANSIENT_STATUSES.include?(status) || status >= 500
      end

      def numeric_status(error)
        ["status", "status_code", "http_status", "code", :status, :status_code, :http_status, :code].each do |key|
          value = error[key]
          next if value.nil?

          number = value.to_s[/\b\d{3}\b/]
          return number.to_i if number
        end
        nil
      end

      # Only the classification-bearing fields; the human message is not
      # consulted for Hash payloads so a validation note mentioning "timeout"
      # cannot flip a permanent 400 into a failover.
      def field_text(error)
        ["type", "code", "status", :type, :code, :status].filter_map do |key|
          value = error[key]
          value.is_a?(String) ? value : nil
        end.join(" ")
      end

      def transient_text?(text)
        normalized = text.to_s.downcase.gsub(/[\s_-]+/, " ").strip
        return false if normalized.empty?

        TRANSIENT_FRAGMENTS.any? { |fragment| normalized.include?(fragment) }
      end
    end
  end
end
