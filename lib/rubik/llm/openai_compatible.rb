# frozen_string_literal: true

require_relative "provider"
require_relative "client"
require_relative "formatter"
require_relative "message_sanitizer"
require_relative "profiles"
require_relative "provider_key"
require_relative "openai_compatible/endpoint_normalizer"
require_relative "openai_compatible/payload_builder"
require_relative "openai_compatible/response_parser"

module Rubik
  module LLM
    class OpenAICompatibleProvider < BaseProvider
      attr_reader :name, :endpoint, :api_key, :api_key_env, :headers, :model, :default_context_limit, :default_max_output_tokens, :formatter,
                  :dialect, :capability_overrides, :catalog_capability_overrides

      def self.normalize_endpoint(url, capabilities: nil)
        EndpointNormalizer.normalize(url, capabilities: capabilities)
      end

      # Issue #886: +dialect:+ / +capabilities:+ / +capability_overrides:+
      # carry the config-driven profile selection. A pre-resolved
      # +capabilities:+ wins over +tool_native:+ (the registry merges the
      # legacy tool_native key into the resolved set); per-request model
      # changes re-resolve from dialect + provider overrides.
      def initialize(name: "openai_compatible", endpoint: "https://api.openai.com/v1/chat/completions", api_key: nil, api_key_env: nil, headers: {},
                     model: Profiles::DEFAULT_MODELS["openai"], default_context_limit: nil, default_max_output_tokens: nil, tool_native: nil, formatter: nil,
                     dialect: nil, capabilities: nil, capability_overrides: nil, catalog_capability_overrides: nil)
        super()
        @name = ProviderKey.normalize(name)
        @catalog_capability_overrides = catalog_capability_overrides.is_a?(Hash) ? catalog_capability_overrides.dup.freeze : catalog_capability_overrides
        @api_key = api_key
        @api_key_env = api_key_env
        @headers = headers || {}
        @model = model.to_s
        @dialect = Profiles.normalize_identifier(dialect)
        # Legacy constructor knobs (tool_native:, default_context_limit:,
        # default_max_output_tokens:, a custom formatter's tool_native) are
        # level-2 capability overrides when explicitly given; the nil
        # defaults leave the resolved profile in charge. An explicit
        # capability_overrides hash wins over the legacy knobs, and a
        # pre-resolved capabilities: set wins over both for the initial
        # model (per-request re-resolution uses the merged overrides).
        merged_overrides = {}
        merged_overrides["tool_native"] = formatter.tool_native if formatter.respond_to?(:tool_native)
        merged_overrides["tool_native"] = tool_native unless tool_native.nil?
        merged_overrides["context_limit"] = default_context_limit unless default_context_limit.nil?
        merged_overrides["max_output_tokens"] = default_max_output_tokens unless default_max_output_tokens.nil?
        merged_overrides.merge!(capability_overrides.transform_keys(&:to_s)) if capability_overrides.is_a?(Hash)
        @capability_overrides = merged_overrides.empty? ? capability_overrides : merged_overrides
        @default_context_limit = default_context_limit&.to_i
        @default_max_output_tokens = default_max_output_tokens&.to_i
        @capabilities = capabilities || Profiles.resolve(
          model_name: @model, dialect: @dialect, endpoint: endpoint,
          provider_name: @name, provider_overrides: @capability_overrides
        )
        # Issue #901: resolve capabilities first (host extraction works on
        # the raw URL) so the profile endpoint_path can drive bare roots.
        @endpoint = self.class.normalize_endpoint(endpoint, capabilities: @capabilities)
        @default_context_limit ||= @capabilities.context_limit || 32_768
        # Plan 85 D-5: config'ten tool_native:false verilirse prefix'li user mesajı kullanılır.
        @formatter = formatter || OpenAIFormatter.new(tool_native: @capabilities.tool_native, capabilities: @capabilities)
        @payload_builder = PayloadBuilder.new(
          formatter: @formatter,
          headers: @headers,
          api_key: @api_key,
          api_key_env: @api_key_env,
          capabilities_for: method(:capabilities_for),
          assert_structured_output_supported: method(:assert_structured_output_supported!),
          response_schema_parts: method(:response_schema_parts)
        )
        @response_parser = ResponseParser.new(
          formatter: @formatter,
          estimate_tokens: method(:estimate_tokens),
          history_text: method(:history_text)
        )
      end

      def complete(messages, opts = {})
        target_model = opts[:model] || @model
        caps = capabilities_for(target_model, opts)
        target_endpoint = self.class.normalize_endpoint(opts[:endpoint] || @endpoint, capabilities: caps)
        messages = Rubik::LLM::MessageSanitizer.normalize(messages)

        req_headers = build_headers(opts)
        log_capabilities(caps, target_model)
        formatted_msgs = format_messages(messages, capabilities: caps)
        payload = build_payload(target_model, formatted_msgs, opts, stream: false, capabilities: caps)

        timeout = opts[:timeout] || opts[:stream_timeout] || 120
        open_timeout = opts[:open_timeout] || 15

        res_json = HTTPClient.post_json(
          target_endpoint,
          headers: req_headers,
          payload: payload,
          timeout: timeout,
          open_timeout: open_timeout,
          on_retry: opts[:on_retry],
          on_sse_events: method(:assemble_sse_response),
          **HTTPClient.retry_opts_from(opts)
        )

        if (error = in_band_error(res_json))
          raise ClientError.new(
            BaseFormatter.in_band_error_message(error, fallback: "OpenAI response error"),
            transient: BaseFormatter.in_band_error_transient?(error)
          )
        end

        build_response(res_json, messages, empty_response_context: empty_response_context(messages, model_name: target_model))
      end

      # Streaming variant. Yields Chunks. Without a block, returns an
      # Enumerator (via `to_enum`) so the caller can chain `.each`.
      def stream_chat(messages, opts = {}, &block)
        target_model = opts[:model] || @model
        caps = capabilities_for(target_model, opts)
        target_endpoint = self.class.normalize_endpoint(opts[:endpoint] || @endpoint, capabilities: caps)
        messages = Rubik::LLM::MessageSanitizer.normalize(messages)

        req_headers = build_headers(opts)
        log_capabilities(caps, target_model)
        formatted_msgs = format_messages(messages, capabilities: caps)
        payload = build_payload(target_model, formatted_msgs, opts, stream: true, capabilities: caps)

        return to_enum(:stream_chat, messages, opts) unless block

        timeout = opts[:idle_timeout] || opts[:timeout] || opts[:stream_timeout] || 120
        open_timeout = opts[:open_timeout] || 15

        HTTPClient.post_stream_json(
          target_endpoint,
          headers: req_headers,
          payload: payload,
          timeout: timeout,
          open_timeout: open_timeout,
          idle_timeout: opts[:idle_timeout],
          on_retry: opts[:on_retry],
          **HTTPClient.retry_opts_from(opts)
        ) do |event|
          chunk = @formatter.parse_stream_event(event)
          next if chunk.nil?

          block.call(chunk)
        end
      end

      private

      def assemble_sse_response(events)
        @response_parser.assemble_sse_response(events)
      end

      def build_headers(opts = {})
        @payload_builder.build_headers(opts)
      end

      def in_band_error(res_json)
        @response_parser.in_band_error(res_json)
      end

      def build_response(res_json, messages, empty_response_context: nil)
        @response_parser.build_response(res_json, messages, empty_response_context: empty_response_context)
      end

      def parse_tool_calls(raw_tool_calls)
        @response_parser.parse_tool_calls(raw_tool_calls)
      end

      def parse_tool_args(args)
        @response_parser.parse_tool_args(args)
      end

      def calculate_usage(usage, messages, text)
        @response_parser.calculate_usage(usage, messages, text)
      end

      # Issue #886: reasoning detection is profile data now (the openai
      # profile's gpt-5*/o* patterns, vendor prefix stripped); an explicit
      # reasoning_effort opt still flips any model into the reasoning
      # payload shape. Kept as a seam for callers that probe it directly.
      def reasoning_model?(model_name, opts)
        return true if opts.key?(:reasoning_effort)

        capabilities_for(model_name, opts).reasoning != :none
      end

      def build_payload(target_model, formatted_msgs, opts, stream: false, capabilities: nil)
        @payload_builder.build_payload(target_model, formatted_msgs, opts, stream: stream, capabilities: capabilities)
      end

      def openai_tool_choice(choice)
        @payload_builder.openai_tool_choice(choice)
      end

      def stream_usage_enabled?(caps, opts)
        @payload_builder.stream_usage_enabled?(caps, opts)
      end

      def format_messages(messages, capabilities: nil)
        @payload_builder.format_messages(messages, capabilities: capabilities)
      end

      def formatter_accepts_capabilities?
        @payload_builder.formatter_accepts_capabilities?
      end

      def format_tools(tools)
        @payload_builder.format_tools(tools)
      end
    end
  end
end
