# frozen_string_literal: true

module Rubik
  class EventBus
    # Listener bookkeeping for dispatcher hot swaps (#1010).
    module ListenerMigration
      module_function

      # A block already registered for the event gets its own token so each
      # registration can be removed on its own.
      def registration_token(dispatcher, event_name, block)
        return block unless dispatcher.respond_to?(:subscribers) && dispatcher.subscribers(event_name).include?(block)
        return proc { block.call } if block.arity.zero?

        proc { |payload| block.call(payload) }
      end

      # A failed swap leaves the new dispatcher empty so a retry cannot
      # register a listener twice.
      def migrate(old_dispatcher, new_dispatcher)
        return unless old_dispatcher.respond_to?(:all_subscribers)

        migrated = []
        begin
          old_dispatcher.all_subscribers.each do |event_name, listeners|
            listeners.each do |listener|
              new_dispatcher.subscribe(event_name, &listener)
              migrated << [event_name, listener]
            end
          end
        rescue StandardError
          migrated.each { |event_name, listener| new_dispatcher.unsubscribe(event_name, listener) }
          raise
        end
      end
    end
  end
end
