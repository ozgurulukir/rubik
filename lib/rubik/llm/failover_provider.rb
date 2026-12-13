# frozen_string_literal: true

require_relative "provider"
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
    # StandardErrors) never fail over, and a failure after any chunk
    # was delivered never switches — the consumer already saw part of
    # a response, so restarting on another provider would duplicate
    # tool execution. Interrupt/SystemExit are not StandardErrors and
    # always propagate untouched. Every switch is logged.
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
    class FailoverProvider
      FALLBACK_OPTS_TO_DROP = [:model, :context_limit, :max_tokens, :max_output_tokens, :num_ctx].freeze

      attr_reader :primary_key, :fallback_keys, :circuit_breaker

      def initialize(primary:, primary_key:, circuit_breaker:, fallbacks: [])
        @primary = primary
        @primary_key = primary_key.to_s.downcase
        @fallbacks = fallbacks # [[key, provider], ...]
        @fallback_keys = @fallbacks.map(&:first)
        @circuit_breaker = circuit_breaker
      end

      def stream_chat(messages, opts = {}, &block)
        return to_enum { |y| stream_chat(messages, opts) { |chunk| y << chunk } } unless block

        last_error = nil
        attempts.each_with_index do |(key, provider), idx|
          if @circuit_breaker.open?(key)
            Rubik::Log.warn(:llm, "failover: provider '#{key}' circuit is open, skipping")
            next
          end

          delivered = false
          begin
            result = provider.stream_chat(messages, attempt_opts(opts, primary: idx.zero?)) do |chunk|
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
            raise if delivered || !transient

            log_switch(key, attempts[idx + 1]&.first, e)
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
            result = provider.complete(messages, attempt_opts(opts, primary: idx.zero?))
            @circuit_breaker.record_success(key)
            return result
          rescue StandardError => e
            transient = transient_failure?(e)
            @circuit_breaker.record_failure(key) if transient
            last_error = e
            raise unless transient

            log_switch(key, attempts[idx + 1]&.first, e)
          end
        end
        raise last_error if last_error

        raise ClientError, "Cannot reach any provider because all circuits are open. " \
                           "To fix, wait for a breaker cooldown or check provider configuration."
      end

      def name
        @primary.respond_to?(:name) && @primary.name && !@primary.name.to_s.empty? ? @primary.name : @primary_key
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
      # instance model/defaults apply.
      def attempt_opts(opts, primary:)
        copy = (opts || {}).dup
        return copy if primary

        FALLBACK_OPTS_TO_DROP.each do |key|
          copy.delete(key)
          copy.delete(key.to_s)
        end
        copy
      end

      def transient_failure?(error)
        (error.is_a?(ClientError) && error.transient?) || Rubik::LLM.transient_error?(error)
      end

      def log_switch(from_key, to_key, error)
        return unless to_key

        Rubik::Log.warn(:llm, "failover: provider '#{from_key}' failed transiently (#{error.class}: #{error.message.to_s[0, 160]}); " \
                              "trying '#{to_key}'")
      end
    end
  end
end
