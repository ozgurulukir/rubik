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
    # breaker is open. Transient means a transient ClientError or a
    # StandardError Rubik::LLM.transient_error? classifies as a
    # transport hiccup; permanent errors (4xx, non-transient
    # StandardErrors) never fail over from the primary, but a permanent
    # error from a *fallback* continues to the next fallback (#910). A
    # failure after any chunk was delivered never switches — the
    # consumer already saw part of a response, so restarting on another
    # provider would duplicate tool execution. Interrupt/SystemExit are
    # not StandardErrors and always propagate untouched. Every switch
    # is logged.
    #
    # Identity (name/model/capabilities and unknown methods) always
    # delegates to the primary: a fallback success must not rescope
    # the long-lived wrapper's knobs mid-session.
    #
    # Per-attempt opts are dup'd so a provider mutating its opts cannot
    # poison later attempts, and fallback attempts drop the primary's
    # routed model/limits (:model, :context_limit, :max_tokens,
    # :max_output_tokens, :num_ctx) so the fallback instance's own
    # model and defaults apply instead of the primary's.
    #
    # Issue #1008: :max_completion_tokens is a per-target wire parameter
    # name (OpenAI reasoning models), not a routed model knob. A fallback
    # that speaks plain max_tokens must not receive the primary's spelling
    # verbatim; normalize the output-limit name to the target provider's
    # declared Capabilities#token_param (default max_tokens). :max_tokens
    # and :max_output_tokens are dropped as before so the fallback's own
    # defaults apply; only :max_completion_tokens carries an explicit
    # per-call limit across the boundary, under the target's name.
    class FailoverProvider
      FALLBACK_OPTS_TO_DROP = [:model, :context_limit, :max_tokens, :max_output_tokens, :num_ctx].freeze
      # Only :max_completion_tokens is an explicit per-call limit that must
      # cross the provider boundary under the target's wire name (#1008).
      # Plain :max_tokens/:max_output_tokens stay in FALLBACK_OPTS_TO_DROP:
      # they are the primary instance's routed defaults, not call limits.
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
          if @circuit_breaker.open?(key)
            Rubik::Log.warn(:llm, "failover: provider '#{key}' circuit is open, skipping")
            next
          end

          delivered = false
          begin
            result = provider.stream_chat(messages, attempt_opts(opts, primary: idx.zero?, provider: provider)) do |chunk|
              delivered = true
              block.call(chunk)
            end
            if result.is_a?(Enumerator) && !delivered
              result.each do |chunk|
                delivered = true
                block.call(chunk)
              end
            end
            @circuit_breaker.record_success(key)
            return result
          rescue StandardError => e
            transient = transient_failure?(e)
            @circuit_breaker.record_failure(key) if transient
            last_error = e
            log_request_id(key, e)
            # #1008: a permanent error is still a definitive outcome for a
            # half-open trial — record it so the breaker reopens now rather
            # than staying wedged for the full cooldown.
            @circuit_breaker.record_permanent_failure(key) if !transient && @circuit_breaker.respond_to?(:record_permanent_failure)
            raise if delivered

            next_key = attempts[idx + 1]&.first
            # A permanent error from a *fallback* does not stop the chain:
            # the next fallback may still serve the turn. A permanent error
            # from the primary stays a caller bug (bad request/auth) and
            # never fails over (#890/#910).
            raise if !transient && (idx.zero? || next_key.nil?)

            log_switch(key, next_key, e, transient: transient)
          end
        end
        raise last_error if last_error

        raise ClientError, "Cannot reach any provider because all circuits are open. " \
                           "To fix, wait for a breaker cooldown or check provider configuration."
      end

      def complete(messages, opts = {})
        last_error = nil
        attempts.each_with_index do |(key, provider), idx|
          if @circuit_breaker.open?(key)
            Rubik::Log.warn(:llm, "failover: provider '#{key}' circuit is open, skipping")
            next
          end

          begin
            result = provider.complete(messages, attempt_opts(opts, primary: idx.zero?, provider: provider))
            @circuit_breaker.record_success(key)
            return result
          rescue StandardError => e
            transient = transient_failure?(e)
            @circuit_breaker.record_failure(key) if transient
            last_error = e
            log_request_id(key, e)
            # #1008: same half-open bookkeeping as the streaming path.
            @circuit_breaker.record_permanent_failure(key) if !transient && @circuit_breaker.respond_to?(:record_permanent_failure)
            next_key = attempts[idx + 1]&.first
            # See #stream_chat: a permanent fallback error tries the next
            # fallback; a permanent primary error propagates.
            raise if !transient && (idx.zero? || next_key.nil?)

            log_switch(key, next_key, e, transient: transient)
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

      # Fresh hash per attempt; fallbacks shed the primary's routed
      # model/limit keys (symbol and string spellings) so their own
      # instance model/defaults apply, then re-express an explicit
      # output limit in the target's token_param spelling (#1008).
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

      def transient_failure?(error)
        (error.is_a?(ClientError) && error.transient?) || Rubik::LLM.transient_error?(error)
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
