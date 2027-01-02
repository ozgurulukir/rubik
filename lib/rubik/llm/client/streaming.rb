# frozen_string_literal: true

require_relative "../sse_parser"
require_relative "errors"
require_relative "response_handling"

module Rubik
  module LLM
    module HTTPClient
      # Streaming transport seam extracted from HTTPClient (issue #1239).
      # Keeps `post_stream_json` and `stream_attempt` cohesive while delegating
      # retry/connection helpers back through HTTPClient so existing stubs and
      # public API remain unchanged.
      module Streaming
        # Issue #1124: bound error-body byte accumulation while draining the
        # socket so oversized non-2xx responses cannot grow memory unboundedly.
        MAX_ERROR_BODY_DRAIN_BYTES = 64 * 1024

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
                                  max_wall_clock: 120, rate_limit_max_delay: ResponseHandling::RATE_LIMIT_MAX_DELAY_S,
                                  on_retry: nil,
                                  terminator: SSEParser::SSE_TERMINATOR, http_factory: nil, &callback)
          uri = HTTPClient.parse_and_validate_uri(url_str)

          effective_timeout = idle_timeout || timeout
          state = { surfaced: false, events: 0, transport_retries: 0 }
          req = HTTPClient.build_post_request(uri, headers, payload, accept: "text/event-stream")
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
              HTTPClient.stream_attempt(http, uri, req, terminator: terminator, state: state, &deliver)
            else
              HTTPClient.with_pooled_connection(uri, timeout: effective_timeout, open_timeout: open_timeout) do |http|
                HTTPClient.stream_attempt(http, uri, req, terminator: terminator, state: state, &deliver)
              end
            end
          rescue RetryStreamRequest => e
            # 429/5xx before the first event: the caller has seen nothing, so
            # apply the same bounded drain/backoff/retry policy as post_json.
            if e.status == 429
              rate_limit_retries = HTTPClient.handle_429_retry(
                e.response, rate_limit_retries: rate_limit_retries, max_429_retries: max_429_retries,
                            start_time: start_time, backoff_base: backoff_base,
                            max_wall_clock: max_wall_clock, rate_limit_max_delay: rate_limit_max_delay,
                            on_retry: on_retry, body: e.body
              )
            else
              new_retries = HTTPClient.attempt_backoff_retry(
                retries: retries, max_retries: max_retries, start_time: start_time,
                backoff_base: backoff_base, max_wall_clock: max_wall_clock,
                reason: "HTTP #{e.status}", on_retry: on_retry
              )
              unless new_retries
                raise ClientError.new(
                  "HTTP Request failed with code #{e.status}: #{ResponseHandling.error_body_detail(e.body)}",
                  transient: e.status >= 500, request_id: ResponseHandling.request_id_for(e.response)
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
          rescue *HTTPClient::RETRYABLE_ERRORS, IOError => e
            # Transparent fresh-socket retry ONLY while literally nothing has
            # reached the caller: no headers, no events. A stale pooled idle
            # socket manifests exactly like this. The budget is one clean
            # retry per call, tracked separately from the HTTP-status retry
            # counters so an earlier 429/5xx does not spend it (issue #744).
            if !state[:surfaced] && state[:transport_retries].zero?
              state[:transport_retries] += 1
              retry
            end
            raise ClientError.new("Network error during stream from #{uri.host}: #{ResponseHandling.redact_userinfo(e.message)}", transient: true)
          rescue StandardError => e
            # Everything else is wrapped once without retrying. That includes
            # Net::ReadTimeout — same policy as post_json: the server may
            # already be generating, and re-sending would duplicate work while
            # doubling the user-visible freeze — and TLS handshake failures
            # raised by http.start inside the pool.
            raise ClientError, "Network error during stream from #{uri.host}: #{ResponseHandling.redact_userinfo(e.message)}"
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

                raise ResponseHandling.rate_limit_error(response, nil, body) if status_code == 429

                # Same status-decided split as the batch path (issue #106):
                # exhausted 5xx → transient, 4xx → permanent.
                raise ClientError.new(
                  "HTTP Request failed with code #{status_code}: #{ResponseHandling.error_body_detail(body)}",
                  transient: status_code >= 500, request_id: ResponseHandling.request_id_for(response)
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
            begin
              parser.flush.each(&callback)
            rescue Interrupt
              raise
            rescue ClientError => e
              # Typed errors from flush keep their class/transient flag.
              e.mark_stream_integrity_lost! if e.respond_to?(:mark_stream_integrity_lost!)
              raise
            rescue StandardError => e
              # A consumer failure during flush belongs to the caller, not the
              # transport: narrow it to StreamCallbackError (#587/#1382).
              raise Rubik::LLM::StreamCallbackError, "Streaming callback failed: #{e.class}: #{e.message}"
            end
          rescue ClientError, RetryStreamRequest,
                 *HTTPClient::RETRYABLE_ERRORS, IOError, Net::ReadTimeout
            # Propagate untouched so the pooled layer can drop a suspect session
            # and the caller decides on a transparent fresh-socket retry.
            raise
          rescue StandardError => e
            raise ClientError, "Network error during stream from #{uri.host}: #{ResponseHandling.redact_userinfo(e.message)}"
          end
        end
      end
    end
  end
end
