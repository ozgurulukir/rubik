# frozen_string_literal: true

require "json"

module Rubik
  module Tools
    # Validates synthesized tool parameter schemas before they enter
    # Declaration / provider serialization (issue #1156): requires a root
    # object schema, rejects $ref, and bounds nesting depth and JSON size.
    module SchemaValidator
      MAX_DEPTH = 10
      MAX_BYTES = 32_768

      module_function

      def validate(schema)
        return "params_schema must be a valid JSON object schema (got #{schema.class})" unless schema.is_a?(Hash)

        root_type = schema.key?("type") ? schema["type"] : schema[:type]
        return "params_schema root 'type' must be 'object' (got #{root_type.inspect})" unless root_type.to_s == "object"

        walk_error = check_node(schema, 0)
        return walk_error if walk_error

        encoded_size = JSON.generate(schema).bytesize
        return "params_schema exceeds maximum size of #{MAX_BYTES} bytes (got #{encoded_size})" if encoded_size > MAX_BYTES

        nil
      rescue JSON::GeneratorError => e
        "params_schema cannot be serialized as JSON: #{e.message}"
      end

      def check_node(node, depth)
        return "params_schema nesting depth exceeds maximum of #{MAX_DEPTH}" if depth > MAX_DEPTH

        if node.is_a?(Hash)
          node.each do |key, value|
            return "params_schema must not contain '$ref'" if key.to_s == "$ref"

            err = check_node(value, depth + 1)
            return err if err
          end
        elsif node.is_a?(Array)
          node.each do |item|
            err = check_node(item, depth + 1)
            return err if err
          end
        end

        nil
      end
      private_class_method :check_node
    end
  end
end
