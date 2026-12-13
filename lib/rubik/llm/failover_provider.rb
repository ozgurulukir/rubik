# frozen_string_literal: true

require_relative "provider"
require_relative "../log"

module Rubik
  module LLM
    # Provider failover decorator (issue #890): tries the primary, then
    # each fallback, but only on transient ClientErrors (after the
    # provider's own retry budget is exhausted) or when a provider's
    # circuit breaker is open. Permanent errors (4xx) never fail over,
    # and a failure after any chunk was delivered never switches — the
    # consumer already saw part of a response, so restarting on another
    # provider would duplicate tool execution. Every switch is logged.
    #
    # Unknown methods delegate to the last successful provider (primary
    # until a fallback succeeds), so capability/predicate readers keep
    # working through the decorator.
    class FailoverProvider
      attr_reader :primary_key, :fallback_keys, :circuit_breaker

      def initialize(primary:, primary_key:, circuit_breaker:, fallbacks: [])
        @primary = primary
        @primary_key = primary_key.to_s.downcase
        @fallbacks = fallbacks # [[key, provider], ...]
        @fallback_keys = @fallbacks.map(&:first)
        @circuit_breaker = circuit_breaker
        @current = primary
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
            result = provider.stream_chat(messages, opts) do |chunk|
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
            @current = provider
            return result
          rescue ClientError => e
            @circuit_breaker.record_failure(key) if e.transient?
            last_error = e
            raise if delivered || !e.transient?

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
            result = provider.complete(messages, opts)
            @circuit_breaker.record_success(key)
            @current = provider
            return result
          rescue ClientError => e
            @circuit_breaker.record_failure(key) if e.transient?
            last_error = e
            raise unless e.transient?

            log_switch(key, attempts[idx + 1]&.first, e)
          end
        end
        raise last_error if last_error

        raise ClientError, "Cannot reach any provider because all circuits are open. " \
                           "To fix, wait for a breaker cooldown or check provider configuration."
      end

      def name
        @current.respond_to?(:name) && @current.name && !@current.name.to_s.empty? ? @current.name : @primary_key
      end

      def model
        @current.model if @current.respond_to?(:model)
      end

      def capabilities
        @current.capabilities if @current.respond_to?(:capabilities)
      end

      def reuses_stream_index_for_new_call?
        @current.respond_to?(:reuses_stream_index_for_new_call?) && @current.reuses_stream_index_for_new_call? == true
      end

      def method_missing(method_name, ...)
        return @current.public_send(method_name, ...) if @current.respond_to?(method_name)

        super
      end

      def respond_to_missing?(method_name, include_private = false)
        @current.respond_to?(method_name, include_private) || super
      end

      private

      def attempts
        [[@primary_key, @primary]] + @fallbacks
      end

      def log_switch(from_key, to_key, error)
        return unless to_key

        Rubik::Log.warn(:llm, "failover: provider '#{from_key}' failed transiently (#{error.class}: #{error.message.to_s[0, 160]}); " \
                              "trying '#{to_key}'")
      end
    end
  end
end
