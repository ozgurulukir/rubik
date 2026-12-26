# frozen_string_literal: true

require_relative "../provider"
require_relative "../client/errors"
require_relative "../message_sanitizer"
require_relative "../../text/content_blocks"

module Rubik
  module LLM
    class AnthropicProvider < BaseProvider
      # Shared request preparation seam for both #complete and #stream_chat
      # extracted from AnthropicProvider (issue #1246).
      class RequestPrep
        PreparedRequest = Data.define(
          :endpoint,
          :headers,
          :messages,
          :system_text,
          :user_msgs,
          :target_model,
          :caps,
          :payload,
          :timeout,
          :open_timeout
        )

        def initialize(model:, endpoint:, headers:, resolve_api_key:, capabilities_for:,
                       log_capabilities:, build_payload:)
          @model = model
          @endpoint = endpoint
          @headers = headers
          @resolve_api_key = resolve_api_key
          @capabilities_for = capabilities_for
          @log_capabilities = log_capabilities
          @build_payload = build_payload
        end

        def prepare(messages, opts, stream: false)
          api_key = @resolve_api_key.call(opts)
          unless api_key && !api_key.to_s.empty?
            raise ClientError, "No Anthropic API key available: set ANTHROPIC_API_KEY, pass api_key in config, " \
                               "or configure api_key_env for the 'anthropic' provider."
          end

          normalized_messages = Rubik::LLM::MessageSanitizer.normalize(messages)
          target_model = opts[:model] || @model
          endpoint = resolve_endpoint(opts)
          headers = build_headers(api_key, opts)

          # Messages API contract: exactly one top-level `system` field is
          # allowed, so multiple system messages are deliberately joined here,
          # never sent inline.
          system_msgs, user_msgs = normalized_messages.partition { |m| m[:role] == "system" || m["role"] == "system" }
          system_text = system_msgs.map { |m| Text::ContentBlocks.text_of(m[:content] || m["content"]) }.join("\n\n")

          caps = @capabilities_for.call(target_model, opts)
          @log_capabilities.call(caps, target_model)
          payload = @build_payload.call(target_model, user_msgs, system_text, opts, stream: stream, capabilities: caps)

          timeout = if stream
                      opts[:idle_timeout] || opts[:timeout] || opts[:stream_timeout] || 120
                    else
                      opts[:timeout] || opts[:stream_timeout] || 120
                    end
          open_timeout = opts[:open_timeout] || 15

          PreparedRequest.new(
            endpoint: endpoint,
            headers: headers,
            messages: normalized_messages,
            system_text: system_text,
            user_msgs: user_msgs,
            target_model: target_model,
            caps: caps,
            payload: payload,
            timeout: timeout,
            open_timeout: open_timeout
          )
        end

        # An explicit per-call opts[:endpoint] (tests/proxies) wins over the
        # instance endpoint; blank values are treated as absent so an empty
        # string never reaches the HTTP client.
        def resolve_endpoint(opts)
          ep = opts[:endpoint].to_s.strip
          return ep unless ep.empty?

          @endpoint
        end

        private

        def build_headers(api_key, opts)
          headers = {
            "x-api-key" => api_key,
            "anthropic-version" => "2023-06-01"
          }
          @headers.each { |k, v| headers[k.to_s] = v.to_s }
          headers.merge!(opts[:headers]) if opts[:headers].is_a?(Hash)
          headers
        end
      end
    end
  end
end
