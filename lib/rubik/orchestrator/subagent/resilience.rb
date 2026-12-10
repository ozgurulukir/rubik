# frozen_string_literal: true

require_relative "../../llm/backoff"
require_relative "../../llm/transient"
require_relative "../../storage/layout"

module Rubik
  module Orchestrator
    module Subagent
      # Transient network/provider error detection, backoff retries, and
      # pause-on-error coordination for autonomous subagents (Plan 101).
      module Resilience
        DEFAULT_NETWORK_RETRIES = 3
        DEFAULT_BACKOFF_BASE = 0.5
        DEFAULT_ERROR_WAIT_TIMEOUT = 300

        # A bare 5\d{2} matched any number in the 500s ("512 tokens",
        # "line 550", "claude-500"); a bare `timeout` matched paths like
        # timeout.conf. Anchor both to real error shapes and let the typed
        # exception classes below carry the rest (#681). The widened arms
        # (#799) stay unambiguous the same way: a bare 5xx number is only
        # transient next to a 5xx reason phrase ("502 Bad Gateway"), never
        # next to an unrelated noun ("512 tokens"), and the new word arms
        # name provider-side conditions a caller cannot mean literally.
        TRANSIENT_PATTERN = Regexp.union(
          /\b(?:status|code|http)[^0-9]{0,10}5\d{2}\b/i,
          /\b5\d{2}\s*[:\- ]?\s*(?:bad gateway|gateway (?:timeout|timed out))\b/i,
          /server_error|engine[-_]core error|rate[-_]limit|too many requests|service unavailable|internal server error|overload(?:ed|ing)?|\bthrottl/i,
          /upstream\b.*(?:disconnect|reset before headers)/i,
          /empty stream/i,
          /\b(?:read|open|write|connect|connection|request|network)\s+timeout\b/i,
          /\btimeout\s+(?:after|of|while|during)\b/i,
          /Net::(?:Read|Open|Write)?Timeout/i,
          /closed stream|closed socket/i,
          /connection reset|connection refused|broken pipe/i
        )

        module_function

        def transient_error?(err)
          return false unless err.is_a?(StandardError)

          msg = err.message.to_s
          return true if defined?(Rubik::LLM::RateLimitError) && err.is_a?(Rubik::LLM::RateLimitError)
          # An error that explicitly declares itself permanent wins over the
          # typed flag and the status-shaped fallback ("exit code 502 not
          # transient", #681).
          return false if msg.match?(/\bnot transient\b/i)
          # Typed-flag parity (issue #799): the LLM client decides
          # transient-vs-permanent AT THE RAISE POINT (ClientError#transient?,
          # set by RateLimitError and the network-exhaustion paths). The goal
          # session already consumes the flag (goal_session.rb), so the
          # subagent plane must not downgrade a typed-transient error back to
          # permanent just because its wording misses the message regex.
          return true if err.respond_to?(:transient?) && err.transient?
          return true if msg.match?(TRANSIENT_PATTERN)
          return true if defined?(Rubik::LLM::ClientError) && err.is_a?(Rubik::LLM::ClientError) && msg.match?(TRANSIENT_PATTERN)

          transient_exception_class?(err)
        end

        # Class-shape matching lives in one home now (llm/transient.rb):
        # Rubik::LLM.transient_error? is a superset of the client's
        # RETRYABLE_ERRORS rescue list, so a network flap the client would
        # retry (ECONNABORTED / ENETUNREACH / EHOSTUNREACH / ETIMEDOUT)
        # no longer prematurely fails the whole subagent step.
        def transient_exception_class?(err)
          Rubik::LLM.transient_error?(err)
        end

        def retry_transient(config: nil, gate: nil, max_retries: nil, backoff_base: nil, on_retry: nil, &block)
          retries_limit = max_retries ||
                          Rubik::Storage::Layout.config_get(config, "subagents.network_retry_count", nil) ||
                          DEFAULT_NETWORK_RETRIES
          base_delay = backoff_base ||
                       Rubik::Storage::Layout.config_get(config, "subagents.network_backoff_base", nil) ||
                       DEFAULT_BACKOFF_BASE

          attempt = 0
          begin
            attempt += 1
            if gate
              gate.synchronize(&block)
            else
              block.call
            end
          rescue StandardError => e
            raise e unless attempt <= retries_limit.to_i && transient_error?(e)

            delay = Rubik::LLM::Backoff.delay(base: base_delay.to_f, attempt: attempt - 1)
            on_retry&.call(attempt, retries_limit.to_i, delay, e)
            sleep(delay)
            retry
          end
        end
      end
    end
  end
end
