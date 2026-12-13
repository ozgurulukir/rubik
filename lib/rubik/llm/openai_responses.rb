# frozen_string_literal: true

require_relative "provider"
require_relative "client"
require_relative "message_sanitizer"
require_relative "profiles"
require_relative "responses_formatter"
require "json"
require "uri"

module Rubik
  module LLM
    # OpenAI Responses API provider (issue #887), selected only by explicit
    # `providers.<key>.dialect: openai_responses`. Stateless: full history
    # every request with store: false; reasoning items replay via #888.
    class OpenAIResponsesProvider < BaseProvider
      DEFAULT_ENDPOINT = "https://api.openai.com/v1/responses"

      attr_reader :name, :endpoint, :api_key, :api_key_env, :headers, :model, :formatter,
                  :dialect, :capability_overrides, :catalog_capability_overrides

      def self.normalize_endpoint(url)
        raw = url.to_s.strip
        return DEFAULT_ENDPOINT if raw.empty?

        parsed = begin
          URI.parse(raw)
        rescue URI::Error
          nil
        end
        return raw if parsed.nil? || !parsed.is_a?(URI::HTTP) || parsed.host.nil?
        return raw if parsed.path.to_s.end_with?("/responses")

        path = parsed.path.to_s.chomp("/")
        path = "" if path == "/"
        rebuilt = parsed.dup
        rebuilt.path = if path.empty?
                         "/v1/responses"
                       elsif path.end_with?("/chat/completions")
                         "#{path.sub(%r{/chat/completions\z}, '')}/responses"
                       else
                         "#{path}/responses"
                       end
        rebuilt.to_s
      end

      def initialize(name: "openai_responses", endpoint: DEFAULT_ENDPOINT, api_key: nil, api_key_env: nil, headers: {},
                     model: Profiles::DEFAULT_MODELS["openai"], formatter: nil,
                     dialect: nil, capabilities: nil, capability_overrides: nil, catalog_capability_overrides: nil)
        super()
        @name = name.to_s.downcase
        @catalog_capability_overrides = catalog_capability_overrides
        @api_key = api_key
        @api_key_env = api_key_env
        @headers = headers || {}
        @model = model.to_s
        @dialect = Profiles.normalize_identifier(dialect) || "openai_responses"
        @capability_overrides = capability_overrides
        @capabilities = capabilities || Profiles.resolve(
          model_name: @model, dialect: @dialect, endpoint: endpoint,
          provider_name: @name, provider_overrides: @capability_overrides
        )
        @endpoint = self.class.normalize_endpoint(endpoint)
        @formatter = formatter || ResponsesFormatter.new
      end

      def complete(messages, opts = {})
        target_model = opts[:model] || @model
        caps = capabilities_for(target_model, opts)
        log_capabilities(caps, target_model)
        payload = build_payload(target_model, messages, opts, stream: false, capabilities: caps)

        res_json = HTTPClient.post_json(
          endpoint_for(opts),
          headers: build_headers(opts),
          payload: payload,
          timeout: opts[:timeout] || opts[:stream_timeout] || 120,
          open_timeout: opts[:open_timeout] || 15,
          on_retry: opts[:on_retry],
          **HTTPClient.retry_opts_from(opts)
        )
        parts = @formatter.parse_response(res_json)
        Response.new(
          text: parts[:text],
          usage: parts[:usage],
          raw: res_json,
          tool_calls: parts[:tool_calls],
          thought: parts[:thought],
          reasoning_blocks: caps.replay_reasoning ? parts[:reasoning_blocks] : []
        )
      end

      def stream_chat(messages, opts = {}, &block)
        target_model = opts[:model] || @model
        caps = capabilities_for(target_model, opts)
        log_capabilities(caps, target_model)
        payload = build_payload(target_model, messages, opts, stream: true, capabilities: caps)

        return to_enum(:stream_chat, messages, opts) unless block

        # Fresh formatter per stream: parse_stream_event carries call-id
        # metadata across events of one response.
        formatter = @formatter.is_a?(ResponsesFormatter) ? ResponsesFormatter.new : @formatter
        HTTPClient.post_stream_json(
          endpoint_for(opts),
          headers: build_headers(opts),
          payload: payload,
          timeout: opts[:idle_timeout] || opts[:timeout] || opts[:stream_timeout] || 120,
          open_timeout: opts[:open_timeout] || 15,
          idle_timeout: opts[:idle_timeout],
          on_retry: opts[:on_retry],
          **HTTPClient.retry_opts_from(opts)
        ) do |event|
          chunk = formatter.parse_stream_event(event)
          next if chunk.nil?

          block.call(chunk)
        end
      end

      private

      def endpoint_for(opts)
        ep = opts[:endpoint].to_s.strip
        ep.empty? ? @endpoint : self.class.normalize_endpoint(ep)
      end

      def build_headers(opts)
        headers = {}
        @headers.each { |k, v| headers[k.to_s] = v.to_s }
        headers.merge!(opts[:headers]) if opts[:headers].is_a?(Hash)
        key = opts[:api_key] || @api_key || ENV.fetch(@api_key_env.to_s, nil) if @api_key_env
        key = opts[:api_key] || @api_key if key.nil?
        headers["Authorization"] = "Bearer #{key}" if key && !key.to_s.empty?
        headers
      end

      def build_payload(target_model, messages, opts, stream: false, capabilities: nil)
        caps = capabilities || capabilities_for(target_model, opts)
        normalized = Rubik::LLM::MessageSanitizer.normalize(messages)
        instructions, input = @formatter.format_input(normalized, capabilities: caps)
        payload = {
          model: target_model,
          input: input,
          store: false,
          include: ["reasoning.encrypted_content"]
        }
        payload[:instructions] = instructions if instructions && !instructions.empty?
        payload[:stream] = true if stream
        payload[:tools] = @formatter.format_tools(opts[:tools]) if opts[:tools] && !opts[:tools].empty?
        payload[:tool_choice] = responses_tool_choice(opts[:tool_choice]) if opts.key?(:tool_choice) && caps.tool_choice && !opts[:tool_choice].nil?
        payload[:parallel_tool_calls] = (opts[:parallel_tool_calls] == true) if opts.key?(:parallel_tool_calls) && caps.parallel_tool_calls

        tokens = opts[:max_output_tokens] || opts[:max_tokens] || opts[:max_completion_tokens]
        payload[:max_output_tokens] = tokens.to_i if tokens
        payload[:reasoning] = { effort: opts[:reasoning_effort].to_s } if opts[:reasoning_effort]
        if opts[:response_schema]
          assert_structured_output_supported!(caps, opts)
          name, schema, strict = response_schema_parts(opts[:response_schema])
          format = { type: "json_schema", name: (name || "response").to_s, schema: schema }
          format[:strict] = true if strict == true
          payload[:text] = { format: format }
        end
        payload
      end

      def responses_tool_choice(choice)
        return choice.to_s if choice.is_a?(String) || choice.is_a?(Symbol)

        name = choice[:name] || choice["name"] || choice[:function] || choice["function"]
        name = name[:name] || name["name"] if name.is_a?(Hash)
        { "type" => "function", "name" => name.to_s }
      end
    end
  end
end
