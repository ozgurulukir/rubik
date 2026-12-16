# frozen_string_literal: true

module Rubik
  module Kernel
    # Pure payload normalizer for Dispatcher#post (#1010 extraction).
    module EventPayload
      module_function

      def normalize(payload, kwargs)
        return payload || {} if kwargs.empty?
        return payload.merge(kwargs) if payload.is_a?(Hash)

        kwargs
      end
    end
  end
end
