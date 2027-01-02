# frozen_string_literal: true

require_relative "provider"
require_relative "client"
require_relative "../text/content_blocks"
require_relative "message_sanitizer"
require_relative "profiles"
require_relative "provider_key"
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

      def self.normalize_endpoint(url, capabilities: nil)
        raw = url.to_s.strip
        return DEFAULT_ENDPOINT if raw.empty?

        parsed = begin
          URI.parse(raw)
        rescue URI::Error
          nil
        end
        return raw if parsed.nil? || !parsed.is_a?(URI::HTTP) || parsed.host.nil?

        # Strip ALL trailing slashes first: a "/responses/" path must be
        # recognized as already-complete instead of earning a second
        # "/responses" suffix (mirrors OpenAICompatibleProvider).
        path = parsed.path.to_s
        path = path.chomp("/") while path.end_with?("/") && path != "/"
        path = "" if path == "/"

        profile_path = responses_profile_path(capabilities)
        # Already-complete paths stay verbatim, including an already
        # normalized custom profile path (init ran, then a later call
        # re-normalizes @endpoint): never append another suffix.
        already_complete = path.end_with?("/responses") || (profile_path && path.end_with?(profile_path))
        normalized_path = if already_complete
                            path
                          elsif profile_path && path.empty?
                            # Bare-root endpoints take the resolved
                            # profile's endpoint_path; an explicit
                            # non-bare endpoint path wins over it.
                            profile_path
                          elsif path.empty?
                            "/v1/responses"
                          elsif path.end_with?("/chat/completions")
                            "#{path.sub(%r{/chat/completions\z}, '')}/responses"
                          else
                            "#{path}/responses"
                          end
        rebuilt = parsed.dup
        rebuilt.path = normalized_path
        rebuilt.to_s
      end

      # The resolved endpoint_path worth honoring on the wire: a leading
      # "/" path from a Responses-shaped profile. Anthropic/Ollama
      # profile paths speak different wire formats and stay
      # informational here, and a bare "/" is no path at all.
      def self.responses_profile_path(capabilities)
        raw_path = capabilities&.endpoint_path
        return nil unless raw_path&.start_with?("/")
        return nil if ["anthropic", "ollama"].include?(capabilities&.profile_id)

        cleaned = raw_path.dup
        cleaned = cleaned.chomp("/") while cleaned.end_with?("/") && cleaned != "/"
        cleaned.empty? || cleaned == "/" ? nil : cleaned
      end
      private_class_method :responses_profile_path

      def initialize(name: "openai_responses", endpoint: DEFAULT_ENDPOINT, api_key: nil, api_key_env: nil, headers: {},
                     model: Profiles::DEFAULT_MODELS["openai"], formatter: nil,
                     dialect: nil, capabilities: nil, capability_overrides: nil, catalog_capability_overrides: nil)
        super()
        @name = ProviderKey.normalize(name)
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
        @endpoint = self.class.normalize_endpoint(endpoint, capabilities: @capabilities)
        @formatter = formatter || ResponsesFormatter.new
      end

      def complete(messages, opts = {})
        target_model = opts[:model] || @model
        caps = capabilities_for(target_model, opts)
        log_capabilities(caps, target_model)
        payload = build_payload(target_model, messages, opts, stream: false, capabilities: caps)

        res_json = HTTPClient.post_json(
          endpoint_for(opts, capabilities: caps),
          headers: build_headers(opts),
          payload: payload,
          timeout: opts[:timeout] || opts[:stream_timeout] || 120,
          open_timeout: opts[:open_timeout] || 15,
          on_retry: opts[:on_retry],
          **HTTPClient.retry_opts_from(opts)
        )
        parts = @formatter.parse_response(res_json)
        # Issue #923: the formatter is a pure wire parser and reports 0
        # when usage is absent; estimate here like the other dialects so
        # batch budget accounting does not undercount. An explicit 0 in
        # the body is truthy and preserved.
        raw_usage = res_json["usage"].is_a?(Hash) ? res_json["usage"] : {}
        usage = (parts[:usage] || {}).dup
        usage[:input_tokens] = estimate_tokens(history_text(messages)) unless raw_usage["input_tokens"]
        usage[:output_tokens] = estimate_tokens(parts[:text]) unless raw_usage["output_tokens"]
        Response.new(
          text: parts[:text],
          usage: usage,
          raw: res_json,
          tool_calls: parts[:tool_calls],
          thought: parts[:thought],
          reasoning_blocks: caps.replay_reasoning ? parts[:reasoning_blocks] : [],
          empty_response_context: empty_response_context(messages, model_name: target_model)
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
          endpoint_for(opts, capabilities: caps),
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

      def endpoint_for(opts, capabilities: nil)
        ep = opts[:endpoint].to_s.strip
        target = ep.empty? ? @endpoint : ep
        self.class.normalize_endpoint(target, capabilities: capabilities || @capabilities)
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
        if opts[:tools] && !opts[:tools].empty?
          formatted_tools = @formatter.format_tools(opts[:tools])
          payload[:tools] = formatted_tools unless formatted_tools.empty?
        end
        if opts.key?(:tool_choice) && !opts[:tool_choice].nil?
          normalized_choice = responses_tool_choice(opts[:tool_choice])
          payload[:tool_choice] = normalized_choice if caps.tool_choice && payload[:tools] && !payload[:tools].empty?
        end
        payload[:parallel_tool_calls] = (opts[:parallel_tool_calls] == true) if opts.key?(:parallel_tool_calls) && caps.parallel_tool_calls

        tokens = opts[:max_output_tokens] || opts[:max_tokens] || opts[:max_completion_tokens]
        payload[:max_output_tokens] = tokens.to_i if tokens
        # Issue #913: Responses accepts temperature when the resolved profile
        # supports it; the opt was previously dropped silently.
        if opts.key?(:temperature) && caps.supports_temperature
          temperature = Float(opts[:temperature], exception: false)
          payload[:temperature] = temperature unless temperature.nil?
        end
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

      # Validate and normalize tool_choice to the OpenAI Responses wire shape.
      # Anything other than auto|required|none or a hash with a non-empty :name
      # raises ClientError so invalid values flow through failover instead of
      # escaping as raw TypeError or emitting permanent 400s.
      def responses_tool_choice(choice)
        return choice.to_s if (choice.is_a?(String) || choice.is_a?(Symbol)) && ["auto", "required", "none"].include?(choice.to_s)

        if choice.is_a?(Hash)
          name = choice[:name] || choice["name"] || choice[:function] || choice["function"]
          name = name[:name] || name["name"] if name.is_a?(Hash)
          return { "type" => "function", "name" => name.to_s } unless name.nil? || name.to_s.strip.empty?
        end

        raise ClientError, "Cannot use tool_choice #{choice.inspect} because it is not a supported value. " \
                           "To fix, pass 'auto', 'required', 'none', or a hash with a non-empty :name (e.g. {name: 'calc'})."
      end
    end
  end
end
