# frozen_string_literal: true

require_relative "../config/secret_policy"

module Rubik
  module Kernel
    # Event-to-dmesg projection shared by the dispatcher worker (#1010).
    module EventLogging
      module_function

      def payload_data(event)
        data = event.payload.is_a?(Hash) ? event.payload.dup : { value: event.payload }
        facility = data.delete(:facility_id) || event.facility_id
        [data, facility]
      end

      def safe_data(data)
        secret = Rubik::Config::SecretPolicy.secret_key?(data[:key] || data["key"])
        data.each_with_object({}) do |(key, value), out|
          symbol = key.to_sym
          redact = (secret && [:value, :old_val, :new_val, :error].include?(symbol)) ||
                   Rubik::Config::SecretPolicy.secret_key?(key)
          out[symbol] = redact ? Rubik::Config::SecretPolicy::REDACTED_VALUE : value
        rescue StandardError
          nil
        end
      end

      # Defense in depth (#622): never copy a raw secret into dmesg.
      def log_event(dmesg, event, logger)
        return unless dmesg

        data, facility = payload_data(event)
        dmesg.log(event.subsystem, event.level, "event:#{event.name}",
                  facility_id: facility, **safe_data(data))
      rescue StandardError => e
        logger&.error("Dispatcher dmesg logging error: #{e.class}: #{e.message}")
      end
    end
  end
end
