# frozen_string_literal: true

require_relative "provider"
require_relative "provider_key"
require_relative "client"
require_relative "transient"
require_relative "../log"

module Rubik
  module LLM
    # Provider failover decorator (issue #890): tries the primary, then
    # each fallback, but only on transient errors (after the provider's
    # own retry budget is exhausted) or when a provider's circuit
    # breaker is open. Transient means a transient ClientError (or one
    # whose cause chain holds a transient error / a transient_error?
    # transport hiccup, #1381) or a StandardError transient_error?
    # classifies as a transport hiccup; permanent errors (4xx, non-transient
    # StandardErrors) never fail over from the primary, but a permanent
    # error from a *fallback* continues to the next fallback (#910). A
    # failure after any chunk was delivered never switches — the
    # consumer already saw part of a response, so restarting on another
    # provider would duplicate tool execution. Interrupt/SystemExit are
    # not StandardErrors and always propagate untouched. A consumer chunk
    # callback failure (StreamCallbackError, #587) is never attributed to
    # the provider; an unrecorded half-open trial is released on every exit
    # (#1382). Every switch is logged.
    #
    # Identity (name/model/capabilities and unknown methods) always
    # delegates to the primary: a fallback success must not rescope
    # the long-lived wrapper's knobs mid-session.
    #
    # Per-attempt opts are dup'd so a provider mutating its opts cannot
    # poison later attempts, and fallback attempts drop the primary's
    # routed model/limits/connection opts (:model, :context_limit,
    # :max_tokens, :max_output_tokens, :num_ctx, :endpoint, :api_key,
    # :capabilities, :headers) so the fallback instance's own model,
    # credentials, and defaults apply instead of the primary's.
    #
    # An explicit per-call output limit crosses into the fallback re-keyed to
    # the target's token_param; routed model/limit defaults do not (#1008).
    class FailoverProvider
      FALLBACK_OPTS_TO_DROP = [
        :model, :context_limit, :max_tokens, :max_output_tokens, :num_ctx,
        :endpoint, :api_key, :capabilities, :headers
      ].freeze
      # Explicit per-call limit keys re-keyed to the target's token_param (#1008).
      NORMALIZED_OUTPUT_LIMIT_KEYS = [:max_completion_tokens].freeze

      attr_reader :primary_key, :fallback_keys, :circuit_breaker

      def initialize(primary:, primary_key:, circuit_breaker:, fallbacks: [])
        @primary = primary
        @primary_key = ProviderKey.normalize(primary_key)
        @fallbacks = fallbacks.map { |key, provider| [ProviderKey.normalize(key), provider] } # [[key, provider], ...]
        @fallback_keys = @fallbacks.map(&:first)
        @circuit_breaker = circuit_breaker
      end

      def stream_chat(messages, opts = {}, &block)
        return Enumerator.new { |y| stream_chat(messages, opts) { |chunk| y << chunk } } unless block

        last_error = nil
        attempts.each_with_index do |(key, provider), idx|
          trial_token = nil
          if @circuit_breaker.open?(key) { |token| trial_token = token }
            Rubik::Log.warn(:llm, "failover: provider '#{key}' circuit is open, skipping")
            next
          end

          delivered = false
          outcome_recorded = false
          begin
            result = provider.stream_chat(messages, attempt_opts(opts, primary: idx.zero?, provider: provider)) do |chunk|
              delivered = true
              block.call(chunk)
            end
            if result.is_a?(Enumerator) && !delivered
              result.each do |chunk|
                delivered = true
                begin
                  block.call(chunk)
                rescue StandardError => e
                  # Only the consumer callback is wrapped: provider errors from
                  # result.each iteration above must keep their class (#587).
                  raise if e.is_a?(StreamCallbackError)

                  raise StreamCallbackError, "Streaming callback failed: #{e.class}: #{e.message}"
                end
              end
            end
            @circuit_breaker.record_success(key)
            outcome_recorded = true
            return result
          rescue StandardError => e
            # A chunk callback raised (#587): the provider behaved correctly,
            # so neither fail over nor attribute the fault to its breaker.
            raise if e.is_a?(StreamCallbackError)

            transient = transient_failure?(e)
            if transient
              @circuit_breaker.record_failure(key)
            else
              record_permanent_failure(key)
            end
            outcome_recorded = true
            last_error = e
            log_request_id(key, e)
            raise if delivered

            next_key = attempts[idx + 1]&.first
            # A permanent error from a *fallback* does not stop the chain:
            # the next fallback may still serve the turn. A permanent error
            # from the primary stays a caller bug (bad request/auth) and
            # never fails over (#890/#910).
            raise if !transient && (idx.zero? || next_key.nil?)

            log_switch(key, next_key, e, transient: transient)
          ensure
            @circuit_breaker.release_trial(key, trial_token) if trial_token && !outcome_recorded
          end
        end
        raise last_error if last_error

        raise ClientError, "Cannot reach any provider because all circuits are open. " \
                           "To fix, wait for a breaker cooldown or check provider configuration."
      end

      def complete(messages, opts = {})
        last_error = nil
        attempts.each_with_index do |(key, provider), idx|
          trial_token = nil
          if @circuit_breaker.open?(key) { |token| trial_token = token }
            Rubik::Log.warn(:llm, "failover: provider '#{key}' circuit is open, skipping")
            next
          end

          outcome_recorded = false
          begin
            result = provider.complete(messages, attempt_opts(opts, primary: idx.zero?, provider: provider))
            @circuit_breaker.record_success(key)
            outcome_recorded = true
            return result
          rescue StandardError => e
            # BaseProvider#complete routes through stream_chat, so a callback
            # fault can surface here too; never attribute it to the provider.
            raise if e.is_a?(StreamCallbackError)

            transient = transient_failure?(e)
            if transient
              @circuit_breaker.record_failure(key)
            else
              record_permanent_failure(key)
            end
            outcome_recorded = true
            last_error = e
            log_request_id(key, e)
            next_key = attempts[idx + 1]&.first
            # See #stream_chat: a permanent fallback error tries the next
            # fallback; a permanent primary error propagates.
            raise if !transient && (idx.zero? || next_key.nil?)

            log_switch(key, next_key, e, transient: transient)
          ensure
            @circuit_breaker.release_trial(key, trial_token) if trial_token && !outcome_recorded
          end
        end
        raise last_error if last_error

        raise ClientError, "Cannot reach any provider because all circuits are open. " \
                           "To fix, wait for a breaker cooldown or check provider configuration."
      end

      def name
        # Issue #973: normalize the primary's name through the canonical
        # spelling so a padded/invalid-encoding name cannot shadow the
        # already-normalized primary_key with a raw spelling.
        normalized = @primary.respond_to?(:name) ? ProviderKey.normalize(@primary.name) : ""
        normalized.empty? ? @primary_key : normalized
      end

      def model
        @primary.model if @primary.respond_to?(:model)
      end

      def capabilities
        @primary.capabilities if @primary.respond_to?(:capabilities)
      end

      def reuses_stream_index_for_new_call?
        @primary.respond_to?(:reuses_stream_index_for_new_call?) && @primary.reuses_stream_index_for_new_call? == true
      end

      def method_missing(method_name, ...)
        return @primary.public_send(method_name, ...) if @primary.respond_to?(method_name)

        super
      end

      def respond_to_missing?(method_name, include_private = false)
        @primary.respond_to?(method_name, include_private) || super
      end

      private

      def attempts
        [[@primary_key, @primary]] + @fallbacks
      end

      # A definitive non-transient failure reopens a half-open circuit (#1008).
      def record_permanent_failure(key)
        @circuit_breaker.record_permanent_failure(key)
      end

      # Fallbacks shed the primary's routed model/limit keys (both spellings);
      # an explicit output limit is re-keyed to the target's token_param (#1008).
      def attempt_opts(opts, primary:, provider: nil)
        copy = (opts || {}).dup
        return copy if primary

        explicit_limit = NORMALIZED_OUTPUT_LIMIT_KEYS.filter_map do |key|
          symbol_value = copy.delete(key)
          string_value = copy.delete(key.to_s)
          symbol_value || string_value
        end.first
        FALLBACK_OPTS_TO_DROP.each do |key|
          copy.delete(key)
          copy.delete(key.to_s)
        end
        return copy if explicit_limit.nil?

        param = provider_token_param(provider)
        copy[param.to_sym] = explicit_limit
        copy
      end

      # Capabilities are the single source of truth for the wire name.
      # A duck-typed fallback without capabilities uses max_tokens.
      def provider_token_param(provider)
        capabilities = provider.respond_to?(:capabilities) ? provider.capabilities : nil
        param = capabilities.respond_to?(:token_param) ? capabilities.token_param : nil
        param.to_s.empty? ? "max_tokens" : param.to_s
      end

      # Issue #1381: the streaming client wraps a Net::ReadTimeout (and TLS
      # failures) in a non-transient ClientError on purpose -- resending to
      # the same provider could duplicate work -- but the timeout is still
      # a transport hiccup, so inspect the cause chain here. Failing over
      # is safe before any chunk is delivered (the `delivered` guard in
      # stream_chat refuses to switch afterwards); the client's retry
      # policy is untouched.
      def transient_failure?(error)
        current = error
        seen = {}.compare_by_identity
        until current.nil? || seen.key?(current)
          seen[current] = true
          return true if (current.is_a?(ClientError) && current.transient?) || Rubik::LLM.transient_error?(current)

          current = current.respond_to?(:cause) ? current.cause : nil
        end
        false
      end

      def log_switch(from_key, to_key, error, transient: true)
        return unless to_key

        kind = transient ? "failed transiently" : "returned a permanent error"
        Rubik::Log.warn(:llm, "failover: provider '#{from_key}' #{kind} (#{error.class}: #{error.message.to_s[0, 160]}); " \
                              "following attempt in chain: '#{to_key}' (skipped if its circuit is open)")
      end

      # #910: the vendor request id is already appended to the ClientError
      # message; surface it on its own debug line so an operator can grep it
      # without parsing a warn line (and it appears even when no switch
      # happens, e.g. a mid-stream abort).
      def log_request_id(key, error)
        return unless error.respond_to?(:request_id)

        request_id = error.request_id
        return if request_id.nil? || request_id.to_s.empty?

        Rubik::Log.debug(:llm, "failover: provider '#{key}' request-id=#{request_id}")
      end
    end
  end
end
