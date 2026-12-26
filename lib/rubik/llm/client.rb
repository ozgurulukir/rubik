# frozen_string_literal: true

require "net/http"
require_relative "../errors"
require_relative "../platform"
require_relative "backoff"
require_relative "sse_parser"
require_relative "connection_pool"
require_relative "client/errors"
require_relative "client/response_handling"
require_relative "client/streaming"

module Rubik
  module LLM
    class HTTPClient
      # Errors that are safe to retry with an idempotent bounded backoff:
      # connect-phase failures and transport resets. Net::ReadTimeout is
      # deliberately NOT here: a read timeout on a non-streaming LLM call
      # means the server is still generating, and re-sending the full payload
      # would silently duplicate work (the original 2-minute freeze).
      # The subagent retry plane classifies by name via
      # Rubik::LLM.transient_error? (llm/transient.rb) — a deliberate
      # superset of this list; add new classes to both, consciously.
      RETRYABLE_ERRORS = [
        Net::OpenTimeout,
        Errno::ECONNRESET, Errno::ECONNABORTED, Errno::ECONNREFUSED,
        Errno::ENETUNREACH, Errno::EHOSTUNREACH, Errno::ETIMEDOUT, Errno::EPIPE,
        SocketError,
        EOFError
      ].freeze

      RATE_LIMIT_MAX_DELAY_S = ResponseHandling::RATE_LIMIT_MAX_DELAY_S
      MAX_ERROR_BODY_CHARS = ResponseHandling::MAX_ERROR_BODY_CHARS
      MAX_ERROR_BODY_DRAIN_BYTES = Streaming::MAX_ERROR_BODY_DRAIN_BYTES
      USERINFO_IN_TEXT = ResponseHandling::USERINFO_IN_TEXT

      # Retry knobs that may be supplied per call (resolved from llm.* config
      # by the orchestrator seams) and forwarded to post_json. Only keys that
      # are explicitly present are forwarded: passing nil would break the
      # `retries < max_retries` comparisons in the retry loop.
      RETRY_OPTION_KEYS = [
        :max_retries, :max_429_retries, :backoff_base, :max_wall_clock, :rate_limit_max_delay
      ].freeze

      def self.retry_opts_from(opts)
        RETRY_OPTION_KEYS.each_with_object({}) do |key, out|
          value = opts[key]
          out[key] = value unless value.nil?
        end
      end

      def self.request_id_for(res)
        ResponseHandling.request_id_for(res)
      end

      def self.header_value(res, name)
        ResponseHandling.header_value(res, name)
      end

      def self.parse_retry_after(value)
        ResponseHandling.parse_retry_after(value)
      end

      def self.retry_delay_after(res, retries, backoff_base, max_delay: RATE_LIMIT_MAX_DELAY_S)
        ResponseHandling.retry_delay_after(res, retries, backoff_base, max_delay: max_delay)
      end

      def self.error_body_detail(body)
        ResponseHandling.error_body_detail(body)
      end

      def self.rate_limit_error(res, retries, body = nil)
        ResponseHandling.rate_limit_error(res, retries, body)
      end

      def self.redact_userinfo(text)
        ResponseHandling.redact_userinfo(text)
      end

      def self.parse_and_validate_uri(url_str)
        ResponseHandling.parse_and_validate_uri(url_str)
      end

      def self.sse_response?(res, body)
        ResponseHandling.sse_response?(res, body)
      end

      def self.handle_sse_response(res, uri:, status:, on_sse_events:)
        ResponseHandling.handle_sse_response(res, uri: uri, status: status, on_sse_events: on_sse_events)
      end

      def self.parse_json_response(res, uri:, status:, on_sse_events: nil)
        ResponseHandling.parse_json_response(res, uri: uri, status: status, on_sse_events: on_sse_events)
      end

      def self.perform_post_request(uri, headers, payload, timeout:, open_timeout:, http_factory:)
        if http_factory
          http = http_factory.call(uri)
          req = build_post_request(uri, headers, payload, accept: "application/json")
          http.request(req)
        else
          with_pooled_connection(uri, timeout: timeout, open_timeout: open_timeout) do |http|
            req = build_post_request(uri, headers, payload, accept: "application/json")
            http.request(req)
          end
        end
      end

      # Rate limiting is transitory and self-healing — it gets its own
      # larger budget (max_429_retries), a Retry-After-aware delay, and
      # a typed error when exhausted so callers can report "provider
      # throttled" distinctly. The generic 5xx budget is untouched, so
      # one 429 burst cannot exhaust the transport-failure budget.
      def self.handle_429_retry(res, rate_limit_retries:, max_429_retries:, start_time:, backoff_base:, max_wall_clock:, on_retry:,
                                rate_limit_max_delay: RATE_LIMIT_MAX_DELAY_S, body: nil)
        unless Backoff.attempts_exhausted?(retries: rate_limit_retries, max_retries: max_429_retries)
          elapsed = Backoff.elapsed_since(start_time)
          delay = retry_delay_after(res, rate_limit_retries + 1, backoff_base, max_delay: rate_limit_max_delay)
          unless Backoff.over_budget?(elapsed: elapsed, delay: delay, max_wall_clock: max_wall_clock)
            rate_limit_retries += 1
            on_retry&.call(rate_limit_retries, max_429_retries, "HTTP 429")
            sleep(delay)
            return rate_limit_retries
          end
        end
        raise rate_limit_error(res, rate_limit_retries, body)
      end

      # Transport-failure retry gate: one attempt budget (max_retries) plus
      # a monotonic wall-clock budget. Gating order is preserved through the
      # Backoff primitives (issue #810): attempts → elapsed → delay →
      # budget; the exponent stays the ZERO-based `2**retries` (unlike the
      # 429 path's one-based `2**(retries - 1)` — deliberate asymmetry).
      def self.attempt_backoff_retry(retries:, max_retries:, start_time:, backoff_base:, max_wall_clock:, reason:, on_retry:)
        return nil if Backoff.attempts_exhausted?(retries: retries, max_retries: max_retries)

        elapsed = Backoff.elapsed_since(start_time)
        delay = Backoff.delay(base: backoff_base, attempt: retries)
        return nil if Backoff.over_budget?(elapsed: elapsed, delay: delay, max_wall_clock: max_wall_clock)

        retries += 1
        on_retry&.call(retries, max_retries, reason)
        sleep(delay)
        retries
      end

      def self.post_json(url_str, headers: {}, payload: {}, timeout: 30, open_timeout: 10,
                         max_retries: 2, max_429_retries: 5, backoff_base: 0.2, max_wall_clock: 120,
                         rate_limit_max_delay: RATE_LIMIT_MAX_DELAY_S, on_retry: nil, on_sse_events: nil,
                         http_factory: nil)
        uri = parse_and_validate_uri(url_str)
        start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        retries = 0
        rate_limit_retries = 0

        loop do
          res = perform_post_request(uri, headers, payload, timeout: timeout, open_timeout: open_timeout, http_factory: http_factory)
          status = res.code.to_i

          if status == 429
            rate_limit_retries = handle_429_retry(
              res, rate_limit_retries: rate_limit_retries, max_429_retries: max_429_retries,
                   start_time: start_time, backoff_base: backoff_base, max_wall_clock: max_wall_clock,
                   rate_limit_max_delay: rate_limit_max_delay, on_retry: on_retry
            )
            next
          end

          if status >= 500
            new_retries = attempt_backoff_retry(
              retries: retries, max_retries: max_retries, start_time: start_time,
              backoff_base: backoff_base, max_wall_clock: max_wall_clock, reason: "HTTP #{status}",
              on_retry: on_retry
            )
            if new_retries
              retries = new_retries
              next
            end
          end

          return parse_json_response(res, uri: uri, status: status, on_sse_events: on_sse_events)
        rescue ClientError
          raise
        rescue Net::ReadTimeout
          # Server accepted the request and is still working. NEVER retry:
          raise ClientError, "read timeout after #{timeout}s calling #{uri.host} (model/server still working? request not retried)"
        rescue Interrupt
          raise # rubocop:disable Lint/DuplicateBranch -- Ctrl+C yayilimi bilinçli olarak ayri tutuldu, even mid-backoff
        rescue *RETRYABLE_ERRORS => e
          new_retries = attempt_backoff_retry(
            retries: retries, max_retries: max_retries, start_time: start_time,
            backoff_base: backoff_base, max_wall_clock: max_wall_clock, reason: e.class.name,
            on_retry: on_retry
          )
          if new_retries
            retries = new_retries
            next
          end
          raise ClientError.new(
            "Network error calling #{uri.host}: #{e.class} #{e.message} (gave up after #{retries} retr#{retries == 1 ? 'y' : 'ies'})",
            transient: true
          )
        rescue StandardError => e
          raise ClientError, "Network error calling #{uri.host}: #{e.class} #{e.message}"
        end
      end

      def self.default_http(uri, timeout:, open_timeout:)
        ConnectionPool.default_http(uri, timeout: timeout, open_timeout: open_timeout)
      end

      def self.with_pooled_connection(uri, timeout:, open_timeout:, &)
        ConnectionPool.with_connection(uri, timeout: timeout, open_timeout: open_timeout, &)
      end

      def self.build_post_request(uri, headers, payload, accept: nil)
        req = Net::HTTP::Post.new(uri.request_uri)
        headers.each { |k, v| req[k] = v }
        req["Content-Type"] = "application/json"
        req["Accept"] = accept if accept
        req["User-Agent"] ||= "Rubik/1.0 (Windows; x64; Agentic CLI)"
        req.body = Rubik::Platform.safe_json_dump(payload)
        req
      end

      def self.post_stream_json(url_str, **, &)
        Streaming.post_stream_json(url_str, **, &)
      end

      def self.stream_attempt(http, uri, req, terminator:, state:, &)
        Streaming.stream_attempt(http, uri, req, terminator: terminator, state: state, &)
      end
    end
  end
end
