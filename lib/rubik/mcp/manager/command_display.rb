# frozen_string_literal: true

require_relative "../../redactor"

module Rubik
  module MCP
    class Manager
      # Command-line credential masking for !mcp status / transcript display
      # (issues #676, #747). Included into Rubik::MCP::Manager.
      module CommandDisplay
        # Exact flag names only (issue #747): a name that merely CONTAINS one of
        # these words (`--secret-file`) is not a credential flag, and a bare
        # credential-bearing value (`Authorization: Bearer …`,
        # `{"api_key":"…"}`) is never one — both fall through to
        # Redactor.redact, which masks their value parts.
        CREDENTIAL_FLAGS = [
          "token", "access-token", "access_token", "api-key", "api_key", "apikey", "key",
          "secret", "password", "passwd", "auth", "authorization", "credential",
          "client-secret", "client_secret", "auth-token", "auth_token"
        ].freeze
        # Short flags have no word for the shared Redactor vocabulary to key on.
        CREDENTIAL_SHORT_FLAGS = ["k", "p"].freeze

        private

        # !mcp status is printed to the terminal and recorded in the transcript:
        # a token passed as a server argument must never appear verbatim
        # (issues #676, #747). Exact credential flags mask their value; every
        # other argument goes through Redactor.redact, which masks the value
        # part of credential-shaped `Key: value` arguments, inline JSON values
        # and any recognizable token shape.
        def mask_command_display(parts)
          masked = []
          mask_next = false
          parts.each do |part|
            token = part.to_s
            flag, separator, = token.partition("=")
            # A credential flag with no value must not swallow the next flag:
            # re-classify it so both values stay masked (issue #676).
            if mask_next && !(separator.empty? && flag.start_with?("-") && credential_flag?(flag))
              masked << Rubik::Redactor::MASK_STRING
              mask_next = false
              next
            end

            mask_next = false
            if credential_flag?(flag)
              if separator.empty?
                mask_next = true
                masked << flag
              else
                masked << "#{flag}=#{Rubik::Redactor::MASK_STRING}"
              end
            else
              masked << Rubik::Redactor.redact(token)
            end
          end
          masked.join(" ")
        end

        def credential_flag?(flag)
          token = flag.to_s
          return false unless token.start_with?("-")

          name = token.sub(/\A--?/, "").downcase
          return true if CREDENTIAL_FLAGS.include?(name)

          !token.start_with?("--") && CREDENTIAL_SHORT_FLAGS.include?(name)
        end
      end
    end
  end
end
