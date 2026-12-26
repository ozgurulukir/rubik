# frozen_string_literal: true

require_relative "../runtime/context"

module Rubik
  module LSP
    class ContextBinding
      attr_reader :registered_disposable_langs

      def initialize(context_provider:, state_lock:, clients:, disposal_generation:, stop_client:)
        @context_provider = context_provider
        @state_lock = state_lock
        @clients = clients
        @disposal_generation = disposal_generation
        @stop_client = stop_client
        @registered_disposable_langs = {}
        @client_inverses = {}
      end

      # Caller holds the language lock (start/stop for this language are
      # serialised). Context calls run outside @monitor so the context's own
      # disposal monitor can never invert the lock order.
      def register_client(lang, client)
        lang_str = lang.to_s.downcase
        effective_ctx = effective_context
        return unless effective_ctx

        effective_ctx.provide("lsp:#{lang_str}", client)
        return if @state_lock.synchronize { @registered_disposable_langs[lang_str] == effective_ctx.object_id }

        # Latch-free disposal: a sealed context may run this inverse on the
        # very thread that already holds this language's lock mid-start, so it
        # must not take the language lock (Ruby Mutex is not reentrant).
        inverse = effective_ctx.register_disposable { dispose_client(lang_str) }
        @state_lock.synchronize do
          @registered_disposable_langs[lang_str] = effective_ctx.object_id
          @client_inverses[lang_str] = inverse
        end
      end

      def unregister_client(lang)
        lang_str = lang.to_s.downcase
        inverse = @state_lock.synchronize do
          @registered_disposable_langs.delete(lang_str)
          @client_inverses.delete(lang_str)
        end
        effective_ctx = effective_context
        return unless effective_ctx

        effective_ctx.unprovide("lsp:#{lang_str}") if effective_ctx.respond_to?(:unprovide)
        effective_ctx.unregister_disposable(inverse) if inverse && effective_ctx.respond_to?(:unregister_disposable)
      end

      # Context-disposal teardown. Deliberately does NOT take the language lock
      # (see the registration site): bumping the generation makes an in-flight
      # start detect the disposal and stop its own late client.
      def dispose_client(lang)
        lang_str = lang.to_s.downcase
        client = @state_lock.synchronize do
          current = @clients[lang_str]
          @disposal_generation[lang_str] += 1
          @clients.delete(lang_str) if current
          # The whole context is being disposed; do not call back into it.
          @registered_disposable_langs.delete(lang_str)
          @client_inverses.delete(lang_str)
          current
        end
        @stop_client.call(client) if client
      end

      def effective_context
        @context_provider.call
      end

      # Covers the window before register_client installs the permanent
      # context inverse: a disposal during the very first handshake must stop
      # the child process instead of orphaning it. Removed after start.
      def register_start_disposable(_lang, client)
        effective_context&.on_dispose { @stop_client.call(client) }
      end

      def unregister_start_disposable(inverse)
        effective_context&.unregister_disposable(inverse) if inverse
      end

      def register_client_guarded(lang, client)
        register_client(lang, client)
      rescue Rubik::Runtime::ContextDisposedError
        drop_client(lang, client)
        @stop_client.call(client)
        raise
      end

      def drop_client(lang, client)
        @state_lock.synchronize { @clients.delete(lang) if @clients[lang].equal?(client) }
      end
    end
  end
end
