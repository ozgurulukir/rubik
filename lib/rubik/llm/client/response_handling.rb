# frozen_string_literal: true

require "json"
require "time"
require "uri"
require_relative "../../platform"
require_relative "../../redactor"
require_relative "../backoff"
require_relative "../sse_parser"
require_relative "errors"

module Rubik
  module LLM
    class HTTPClient
      # Response/error/URI/retry-hint helpers extracted from HTTPClient
      # (issue #1239). HTTPClient exposes thin class-method delegates and
      # constant aliases so existing callers remain unaffected.
      module ResponseHandling
        # Shared hosted-model concurrency limits (429) arrive in bursts lasting
        # seconds to minutes and advertise their window via `Retry-After`. The
        # generic budget (max_retries: 2, ~1.2s backoff) gives up mid-burst and
        # loses the turn; rate limiting gets its own, larger budget and honors
        # the server's hint, capped so a pathological header can't stall an
        # interactive agent turn indefinitely.
        RATE_LIMIT_MAX_DELAY_S = 60

        # Issue #634: provider bodies are untrusted and can carry prompts, tool
        # arguments or credentials. Exception messages embed a bounded, redacted
        # preview by default; the verbatim body is opt-in via RUBIK_DEBUG.
        MAX_ERROR_BODY_CHARS = 512

        # Userinfo is a credential. A malformed URL can embed it in URI's own
        # exception text too, so both the URL and the exception message are
        # scrubbed before they reach an error message (issue #674 finding 7).
        # One possessive run up to the `@` covers both `user@` and `user:pass@`.
        # `@` is excluded from the class, so nothing is lost by refusing to
        # backtrack; the earlier nested-quantifier form was a polynomial ReDoS
        # (and a plain greedy `+` still re-scans from every `gsub` start offset).
        USERINFO_IN_TEXT = %r{[^/\s@]++@}

        # Issue #890: provider request id for support tickets.
        def self.request_id_for(res)
          header_value(res, "x-request-id") || header_value(res, "request-id")
        end

        # Read a response header defensively: test doubles and exotic response
        # objects may not implement the Net::HTTPHeader interface.
        def self.header_value(res, name)
          res.respond_to?(:key?) && res.key?(name) ? res[name] : nil
        rescue StandardError
          nil
        end

        # Retry-After may be delay-seconds or an HTTP-date; anything else is
        # unparseable -> nil (caller falls back to exponential backoff).
        def self.parse_retry_after(value)
          return nil if value.nil?

          s = value.to_s.strip
          return s.to_f if s.match?(/\A\d+(\.\d+)?\z/)

          t = Time.httpdate(s)
          d = (t - Time.now).ceil
          d.positive? ? d : 0
        rescue StandardError
          nil
        end

        # Delay before re-sending after a 429: the server's Retry-After hint
        # when present (honored exactly — the server knows its own window);
        # otherwise exponential backoff with ±20% jitter to de-synchronize
        # concurrent clients hammering the same endpoint. Both capped.
        # Arithmetic delegated to Backoff; the one-based `retries` counter
        # maps to the zero-based exponent index as `retries - 1` (issue #810).
        def self.retry_delay_after(res, retries, backoff_base, max_delay: RATE_LIMIT_MAX_DELAY_S)
          hint = parse_retry_after(header_value(res, "Retry-After"))
          Backoff.delay(base: backoff_base, attempt: retries - 1, max_delay: max_delay, retry_after: hint)
        end

        # Bounded, redacted representation of a provider error body for an
        # exception message (issue #634). The shared Redactor is the SSOT for
        # secret masking; RUBIK_DEBUG opts back into the full body for diagnosis.
        def self.error_body_detail(body)
          text = Rubik::Platform.safe_utf8(body).to_s
          return text if ENV["RUBIK_DEBUG"]
          return text if text.empty?

          redacted = Rubik::Redactor.redact(text)
          return redacted if redacted.length <= MAX_ERROR_BODY_CHARS

          "#{redacted[0, MAX_ERROR_BODY_CHARS]}… (truncated #{redacted.length - MAX_ERROR_BODY_CHARS} chars; " \
            "set RUBIK_DEBUG for full body)"
        end

        # `retries` is nil when the streaming path fails after events were
        # already delivered (no retry applies), so the message omits the
        # attempt count instead of falsely claiming "gave up after 0 retries".
        #
        # `body` overrides `res.body` for the streaming path: inside Net::HTTP's
        # block form (`http.request { |response| ... }`) the accessor returns an
        # unmaterialized Net::ReadAdapter sink, not the transferred bytes, so the
        # caller must pass the chunks it drained.
        def self.rate_limit_error(res, retries, body = nil)
          hint = parse_retry_after(header_value(res, "Retry-After"))
          detail = hint ? "server hinted #{hint}s" : "no Retry-After hint"
          budget = retries ? " (gave up after #{retries} rate-limit retries)" : ""
          RateLimitError.new(
            "HTTP 429 rate limited#{budget}, #{detail}: #{error_body_detail(body || res.body)}",
            retry_after: hint, request_id: request_id_for(res)
          )
        end

        def self.redact_userinfo(text)
          text.to_s.gsub(USERINFO_IN_TEXT, "[REDACTED]@")
        end

        def self.parse_and_validate_uri(url_str)
          uri = URI.parse(url_str.to_s)
          unless uri.is_a?(URI::HTTP) || uri.is_a?(URI::HTTPS)
            raise ClientError, "Invalid endpoint URL '#{redact_userinfo(url_str)}'. URL must start with http:// or https:// (e.g. https://api.openai.com/v1/chat/completions)"
          end

          uri
        rescue URI::InvalidURIError => e
          raise ClientError, "Invalid endpoint URL '#{redact_userinfo(url_str)}': #{redact_userinfo(e.message)}"
        end

        # A body without a charset arrives tagged ASCII-8BIT; embedding it
        # raw makes every ClientError message binary and the UTF-8 output
        # layer raises inside the REPL's rescue clause (masking the real
        # HTTP error as Encoding::CompatibilityError).
        # Exhausted 5xx is transport-class (provider outage) → transient;
        # a 4xx is content/auth/moderation → permanent. One raise point
        # for both, the flag decided by status (issue #106).
        def self.sse_response?(res, body)
          content_type = header_value(res, "content-type").to_s.downcase
          return true if content_type.include?("text/event-stream")

          head = Rubik::Platform.safe_utf8(body.to_s.byteslice(0, 256)).to_s.lstrip
          head.start_with?("data:", "event:")
        end

        # Issue #1107: some gateways (e.g. opencode) answer HTTP 200 with SSE
        # framing even when stream: false was requested. Parse the events via
        # SSEParser; when the caller provides an assembler callback, reconstruct
        # the response hash, otherwise classify as transient so retry/failover
        # can recover cleanly.
        def self.handle_sse_response(res, uri:, status:, on_sse_events:)
          parser = SSEParser.new
          events = parser.feed(res.body)
          events.concat(parser.flush)
          assembled = on_sse_events.call(events) if on_sse_events && !events.empty?
          return assembled unless assembled.nil?

          raise ClientError.new(
            "Unexpected SSE response from #{uri.host} (HTTP #{status})",
            transient: true, request_id: request_id_for(res)
          )
        end

        def self.parse_json_response(res, uri:, status:, on_sse_events: nil)
          unless status >= 200 && status < 300
            raise ClientError.new(
              "HTTP Request failed with code #{res.code}: #{error_body_detail(res.body)}",
              transient: status >= 500, request_id: request_id_for(res)
            )
          end

          begin
            JSON.parse(res.body)
          rescue JSON::ParserError => e
            return handle_sse_response(res, uri: uri, status: status, on_sse_events: on_sse_events) if sse_response?(res, res.body)

            raise ClientError.new(
              "Invalid JSON response from #{uri.host} (HTTP #{status}): #{e.message}",
              request_id: request_id_for(res)
            )
          end
        end
      end
    end
  end
end
