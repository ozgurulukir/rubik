# frozen_string_literal: true

require "net/http"
require "json"
require "time"
require "uri"
require_relative "../errors"
require_relative "../platform"
require_relative "../security/redactor"
require_relative "backoff"
require_relative "sse_parser"
require_relative "connection_pool"

module Rubik
  module LLM
    # Transport failure classification (issue #106): the client raises
    # message-string ClientErrors, so callers cannot read the message to
    # tell a transient transport failure (DNS, connection reset, exhausted
    # 5xx, rate limit) from a permanent one (4xx content/auth/moderation,
    # read timeout, malformed response). The flag is decided AT THE RAISE
    # POINT — precedent: RateLimitError's retry_after: kwarg. Default is
    # permanent (false); only the raise sites that provably saw a
    # transport-class failure opt into transient.
    class ClientError < Rubik::Error
      attr_reader :transient, :request_id

      # Issue #890: the provider request id (x-request-id / request-id) is
      # appended to the message so errors can be quoted to vendor support.
      def initialize(message, transient: false, request_id: nil)
        @request_id = request_id && !request_id.to_s.empty? ? request_id.to_s : nil
        super(@request_id ? "#{message} (request-id: #{@request_id})" : message)
        @transient = transient == true
      end

      def transient? = @transient

      # A ClientError raised from inside a streaming body read leaves the
      # pooled socket's framing state unknown. Marking it lets the pool drop
      # that session while keeping the original error object (and therefore
      # its class, transient flag and redaction) intact.
      attr_reader :stream_integrity_lost

      def mark_stream_integrity_lost!
        @stream_integrity_lost = true
        self
      end

      def stream_integrity_lost? = @stream_integrity_lost == true
    end

    # HTTP 429 (rate limited), carrying the parsed Retry-After hint when the
    # server advertised one. Subclass of ClientError so every existing
    # `rescue ClientError` site keeps working; the typed class lets callers
    # distinguish "provider throttled us" from every other failure without
    # parsing message strings. Rate limiting is transient by nature — the
    # subclass answers transient? true without a kwarg at every raise site.
    class RateLimitError < ClientError
      attr_reader :retry_after

      def initialize(message, retry_after: nil, request_id: nil)
        super(message, transient: true, request_id: request_id)
        @retry_after = retry_after
      end
    end

    # An error raised from inside the streaming body read (issue #587): the
    # consumer's chunk callback blew up mid-stream. Unlike a status-decided
    # ClientError (raised after a full drain, socket intact), the SSE body
    # here was cut part-way through, so the pooled session's framing state is
    # unknown — the connection pool must discard it or the next request on
    # that socket desynchronizes against the server's remaining stream bytes.
    # Subclass of ClientError so every existing `rescue ClientError` site
    # keeps working.
    class StreamCallbackError < ClientError; end

    # Internal signal, never surfaced to callers: an HTTP 429/5xx arrived
    # before any event reached the consumer, so `post_stream_json` may apply
    # the same bounded drain/backoff/retry policy as `post_json`. After the
    # first event, errors propagate untouched instead (issue #674 finding 5).
    class RetryStreamRequest < Rubik::Error
      attr_reader :response, :body, :status

      def initialize(response, body, status)
        @response = response
        @body = body
        @status = status
        super("HTTP #{status} before first stream event")
      end
    end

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

      # Issue #1124: bound error-body byte accumulation while draining the
      # socket so oversized non-2xx responses cannot grow memory unboundedly.
      MAX_ERROR_BODY_DRAIN_BYTES = 64 * 1024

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

        redacted = Rubik::Security::Redactor.redact(text)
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

      # Userinfo is a credential. A malformed URL can embed it in URI's own
      # exception text too, so both the URL and the exception message are
      # scrubbed before they reach an error message (issue #674 finding 7).
      # One possessive run up to the `@` covers both `user@` and `user:pass@`.
      # `@` is excluded from the class, so nothing is lost by refusing to
      # backtrack; the earlier nested-quantifier form was a polynomial ReDoS
      # (and a plain greedy `+` still re-scans from every `gsub` start offset).
      USERINFO_IN_TEXT = %r{[^/\s@]++@}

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

      # Streaming variant of `post_json`. Yields each SSE event (as a Hash
      # `{ type:, data: }`) to the block. Retries 429/5xx only while NO event
      # has been delivered to the caller, using the batch path's bounded
      # drain/backoff budgets; after the first event, errors propagate
      # untouched because replaying a partially consumed stream would
      # duplicate work. A transport failure before any byte arrived (a stale
      # pooled socket hit at connect/request time) is likewise retried once
      # on a fresh connection.
      #
      # The transport uses `Net::HTTP`'s block form of `#request`, which
      # gives access to streaming response bytes. We feed them to an
      # `SSEParser` and yield complete events as they emerge.
      #
      # `open_timeout` bounds only the TCP/TLS connect phase and is therefore
      # deliberately LOW and independent of the (long) read timeout — same
      # rationale as in `default_http`: waiting out a 60 s open window after
      # e.g. a DNS failure is exactly the multi-second freeze users see as
      # "the app hangs".
      #
      # If the response is not an SSE event stream (no events arrive before
      # EOF), the full body is still yielded as a single `{ type: "message",
      # data: <body> }` event, so NDJSON-style consumers can read the
      # last "chunk" via `flush`.
      def self.post_stream_json(url_str, headers: {}, payload: {}, timeout: 120, open_timeout: 15,
                                idle_timeout: nil,
                                max_retries: 2, max_429_retries: 5, backoff_base: 0.2,
                                max_wall_clock: 120, rate_limit_max_delay: RATE_LIMIT_MAX_DELAY_S,
                                on_retry: nil,
                                terminator: SSEParser::SSE_TERMINATOR, http_factory: nil, &callback)
        uri = parse_and_validate_uri(url_str)

        effective_timeout = idle_timeout || timeout
        state = { surfaced: false, events: 0, transport_retries: 0 }
        req = build_post_request(uri, headers, payload, accept: "text/event-stream")
        retries = 0
        rate_limit_retries = 0
        start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        deliver = lambda do |event|
          state[:events] += 1
          callback&.call(event)
        end

        begin
          if http_factory
            http = http_factory.call(uri)
            http.read_timeout = effective_timeout if http.respond_to?(:read_timeout=)
            http.open_timeout = open_timeout if http.respond_to?(:open_timeout=)
            stream_attempt(http, uri, req, terminator: terminator, state: state, &deliver)
          else
            with_pooled_connection(uri, timeout: effective_timeout, open_timeout: open_timeout) do |http|
              stream_attempt(http, uri, req, terminator: terminator, state: state, &deliver)
            end
          end
        rescue RetryStreamRequest => e
          # 429/5xx before the first event: the caller has seen nothing, so
          # apply the same bounded drain/backoff/retry policy as post_json.
          if e.status == 429
            rate_limit_retries = handle_429_retry(
              e.response, rate_limit_retries: rate_limit_retries, max_429_retries: max_429_retries,
                          start_time: start_time, backoff_base: backoff_base,
                          max_wall_clock: max_wall_clock, rate_limit_max_delay: rate_limit_max_delay,
                          on_retry: on_retry, body: e.body
            )
          else
            new_retries = attempt_backoff_retry(
              retries: retries, max_retries: max_retries, start_time: start_time,
              backoff_base: backoff_base, max_wall_clock: max_wall_clock,
              reason: "HTTP #{e.status}", on_retry: on_retry
            )
            unless new_retries
              raise ClientError.new(
                "HTTP Request failed with code #{e.status}: #{error_body_detail(e.body)}",
                transient: e.status >= 500, request_id: request_id_for(e.response)
              )
            end

            retries = new_retries
          end
          # The failed attempt reached response headers, but no event was
          # delivered. Clear the flag so a transport reset on the retry is
          # still eligible for its one clean fresh-socket retry (issue #744).
          state[:surfaced] = false
          retry
        rescue ClientError
          raise
        rescue *RETRYABLE_ERRORS, IOError => e
          # Transparent fresh-socket retry ONLY while literally nothing has
          # reached the caller: no headers, no events. A stale pooled idle
          # socket manifests exactly like this. The budget is one clean
          # retry per call, tracked separately from the HTTP-status retry
          # counters so an earlier 429/5xx does not spend it (issue #744).
          if !state[:surfaced] && state[:transport_retries].zero?
            state[:transport_retries] += 1
            retry
          end
          raise ClientError.new("Network error during stream from #{uri.host}: #{e.message}", transient: true)
        rescue StandardError => e
          # Everything else is wrapped once without retrying. That includes
          # Net::ReadTimeout — same policy as post_json: the server may
          # already be generating, and re-sending would duplicate work while
          # doubling the user-visible freeze — and TLS handshake failures
          # raised by http.start inside the pool.
          raise ClientError, "Network error during stream from #{uri.host}: #{e.message}"
        end

        :ok
      end

      # A single streaming request over an established connection. Sets
      # `state[:surfaced]` once response headers arrive; from that point on
      # the caller may already have consumed events.
      def self.stream_attempt(http, uri, req, terminator:, state:, &callback)
        parser = SSEParser.new(terminator: terminator)

        begin
          http.request(req) do |response|
            state[:surfaced] = true
            status_code = response.code.to_i

            unless status_code >= 200 && status_code < 300
              # Drain the body so the connection can be released, while
              # bounding retained bytes (issue #1124). In block form res.body
              # is a Net::ReadAdapter sink, so the drained bytes are the real
              # body (fresh-eye R7).
              body_buf = String.new(encoding: Encoding::ASCII_8BIT)
              truncated = false
              response.read_body do |chunk|
                next if truncated || chunk.nil?

                bytes = chunk.to_s.b
                remaining = MAX_ERROR_BODY_DRAIN_BYTES - body_buf.bytesize
                if bytes.bytesize <= remaining
                  body_buf << bytes
                else
                  body_buf << bytes.byteslice(0, remaining) if remaining.positive?
                  truncated = true
                end
              end
              body = body_buf

              # Retry only while literally no event reached the consumer.
              raise RetryStreamRequest.new(response, body, status_code) if state[:events].zero? && (status_code == 429 || status_code >= 500)

              raise rate_limit_error(response, nil, body) if status_code == 429

              # Same status-decided split as the batch path (issue #106):
              # exhausted 5xx → transient, 4xx → permanent.
              raise ClientError.new(
                "HTTP Request failed with code #{status_code}: #{error_body_detail(body)}",
                transient: status_code >= 500, request_id: request_id_for(response)
              )
            end

            response.read_body do |chunk|
              parser.feed(chunk).each(&callback)
            rescue Interrupt
              raise
            rescue ClientError => e
              # Typed provider errors (Anthropic event:error, Ollama in-band
              # error, OpenAI error objects) must keep their class, transient
              # flag and redaction. Only mark the socket as suspect so the
              # pool discards it; never re-wrap the error (issue #674 #2).
              e.mark_stream_integrity_lost! if e.respond_to?(:mark_stream_integrity_lost!)
              raise
            rescue StandardError => e
              # A plain consumer/parse failure still becomes the narrow
              # StreamCallbackError so the pool drops the half-read session
              # (issue #587).
              raise Rubik::LLM::StreamCallbackError, "Streaming callback failed: #{e.class}: #{e.message}"
            end
          end

          # After the connection closes, flush any trailing event.
          parser.flush.each(&callback)
        rescue ClientError, RetryStreamRequest,
               *RETRYABLE_ERRORS, IOError, Net::ReadTimeout
          # Propagate untouched so the pooled layer can drop a suspect session
          # and the caller decides on a transparent fresh-socket retry.
          raise
        rescue StandardError => e
          raise ClientError, "Network error during stream from #{uri.host}: #{e.message}"
        end
      end
    end
  end
end
