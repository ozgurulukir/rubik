# frozen_string_literal: true

require_relative "../../errors"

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
  end
end
