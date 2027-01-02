# frozen_string_literal: true

require_relative "../llm/provider"

module Rubik
  module API
    # Wraps a caller-supplied provider so contract clients receive
    # assistant_delta / assistant_message events without the REPL's markdown
    # stream. Delegates both #stream_chat and #complete explicitly (avoiding
    # BaseProvider's reciprocal derivation loops) and forwards capability
    # readers such as #name / #estimate_tokens.
    #
    # Provider contract: #stream_chat either yields chunks via the block OR
    # returns an Enumerator (as in BaseProvider#stream_chat and
    # FailoverProvider#stream_chat), never both. The Enumerator is drained
    # only when no block chunks were yielded, to avoid duplicate emission.
    class EventedProvider < Rubik::LLM::BaseProvider
      def initialize(provider, emitter:)
        super()
        @provider = provider
        @emitter = emitter
      end

      def stream_chat(messages, opts = {}, &block)
        turn_id = Thread.current[:rubik_api_turn_id]
        text = +""
        yielded = false
        record = lambda do |chunk|
          delta = chunk.respond_to?(:text_delta?) && chunk.text_delta? ? chunk.text_delta.to_s : nil
          if delta && !delta.empty?
            yielded = true
            text << delta
            @emitter.call("assistant_delta", turn_id: turn_id, delta: delta)
          end
          block&.call(chunk)
        end

        result = @provider.stream_chat(messages, opts, &record)
        result.each { |chunk| record.call(chunk) } if result.is_a?(Enumerator) && !yielded
        @emitter.call("assistant_message", turn_id: turn_id, text: text) unless text.empty?
        result
      end

      def complete(messages, opts = {})
        turn_id = Thread.current[:rubik_api_turn_id]
        res = @provider.complete(messages, opts)
        text = res.respond_to?(:text) ? res.text.to_s : res.to_s
        @emitter.call("assistant_delta", turn_id: turn_id, delta: text) unless text.empty?
        @emitter.call("assistant_message", turn_id: turn_id, text: text) unless text.empty?
        res
      end

      def respond_to_missing?(name, include_private = false)
        @provider.respond_to?(name, include_private) || super
      end

      def method_missing(name, ...)
        return @provider.public_send(name, ...) if @provider.respond_to?(name)

        super
      end
    end
  end
end
