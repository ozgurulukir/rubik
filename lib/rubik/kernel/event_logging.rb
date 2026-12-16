# frozen_string_literal: true

require_relative "../config/secret_policy"

module Rubik
  module Kernel
    # Pure event-to-dmesg projection extracted from Dispatcher (#1010).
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
    end
  end
end
