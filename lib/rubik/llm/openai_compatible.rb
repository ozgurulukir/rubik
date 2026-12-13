# frozen_string_literal: true

require_relative "provider"
require_relative "client"
require_relative "formatter"
require_relative "message_sanitizer"
require "json"

module Rubik
  module LLM
    class OpenAICompatibleProvider < BaseProvider
      attr_reader :name, :endpoint, :api_key, :api_key_env, :headers, :model, :default_context_limit, :default_max_output_tokens, :formatter

      # Decide on the PATH only, then re-attach the original query/fragment.
      # Appending to the raw string corrupts Azure-style URLs whose api-version
      # lives in the query (issue #675). Valid HTTP(S) URLs are rebuilt through
      # URI; anything else keeps the historical string behavior.
      def self.normalize_endpoint(url)
        raw = url.to_s.strip
        return raw if raw.empty?

        parsed = begin
          URI.parse(raw)
        rescue URI::Error
          nil
        end
        return legacy_normalize_endpoint(raw) unless parsed.is_a?(URI::HTTP) && parsed.host

        path = parsed.path.to_s
        path = path.chomp("/") while path.end_with?("/") && path != "/"
        path = "" if path == "/"

        normalized_path = if path.end_with?("/chat/completions") || path.end_with?("/completions")
                            path
                          elsif parsed.host == "api.deepseek.com" && path.empty?
                            "/chat/completions"
                          elsif ["openrouter.ai", "www.openrouter.ai", "api.cline.bot"].include?(parsed.host) &&
                                (path.empty? || path == "/api")
                            "/api/v1/chat/completions"
                          elsif parsed.host == "api.openai.com" && path.empty?
                            "/v1/chat/completions"
                          elsif path.match?(%r{/v\d+\z}i) || path.end_with?("/api") || path.end_with?("/openai")
                            "#{path}/chat/completions"
                          elsif path.end_with?("/chat")
                            "#{path}/completions"
                          else
                            "#{path}/v1/chat/completions"
                          end

        rebuilt = parsed.dup
        rebuilt.path = normalized_path
        rebuilt.to_s
      end

      def self.legacy_normalize_endpoint(raw)
        clean = raw
        clean = clean.delete_suffix("/") while clean.end_with?("/")
        return clean if clean.end_with?("/chat/completions") || clean.end_with?("/completions")

        if clean.match?(%r{/v\d+\z}i) || clean.end_with?("/api") || clean.end_with?("/openai")
          "#{clean}/chat/completions"
        else
          "#{clean}/v1/chat/completions"
        end
      end
      private_class_method :legacy_normalize_endpoint

      def initialize(name: "openai_compatible", endpoint: "https://api.openai.com/v1/chat/completions", api_key: nil, api_key_env: nil, headers: {},
                     model: "gpt-4o", default_context_limit: 32_768, default_max_output_tokens: nil, tool_native: true, formatter: nil)
        super()
        @name = name.to_s.downcase
        @endpoint = self.class.normalize_endpoint(endpoint)
        @api_key = api_key
        @api_key_env = api_key_env
        @headers = headers || {}
        @model = model.to_s
        @default_context_limit = default_context_limit.to_i
        @default_max_output_tokens = default_max_output_tokens&.to_i
        # Plan 85 D-5: config'ten tool_native:false verilirse prefix'li user mesajı kullanılır.
        @formatter = formatter || OpenAIFormatter.new(tool_native: tool_native)
      end

      def complete(messages, opts = {})
        target_model = opts[:model] || @model
        target_endpoint = self.class.normalize_endpoint(opts[:endpoint] || @endpoint)
        messages = Rubik::LLM::MessageSanitizer.normalize(messages)

        req_headers = build_headers(opts)
        formatted_msgs = format_messages(messages)
        payload = build_payload(target_model, formatted_msgs, opts, stream: false)

        timeout = opts[:timeout] || opts[:stream_timeout] || 120
        open_timeout = opts[:open_timeout] || 15

        res_json = HTTPClient.post_json(
          target_endpoint,
          headers: req_headers,
          payload: payload,
          timeout: timeout,
          open_timeout: open_timeout,
          on_retry: opts[:on_retry],
          **HTTPClient.retry_opts_from(opts)
        )

        if (error = in_band_error(res_json))
          raise ClientError, BaseFormatter.in_band_error_message(error, fallback: "OpenAI response error")
        end

        build_response(res_json, messages)
      end

      # Streaming variant. Yields Chunks. Without a block, returns an
      # Enumerator (via `to_enum`) so the caller can chain `.each`.
      def stream_chat(messages, opts = {}, &block)
        target_model = opts[:model] || @model
        target_endpoint = self.class.normalize_endpoint(opts[:endpoint] || @endpoint)
        messages = Rubik::LLM::MessageSanitizer.normalize(messages)

        req_headers = build_headers(opts)

        formatted_msgs = format_messages(messages)
        payload = build_payload(target_model, formatted_msgs, opts, stream: true)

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

      def build_headers(opts = {})
        resolved_key = opts[:api_key] || @api_key || (ENV.fetch(@api_key_env, nil) if @api_key_env)
        req_headers = { "Content-Type" => "application/json" }
        req_headers["Authorization"] = "Bearer #{resolved_key}" if resolved_key && !resolved_key.empty?

        # Merge custom headers (e.g. OpenRouter HTTP-Referer, X-Title)
        @headers.each do |k, v|
          req_headers[k.to_s] = v.to_s
        end
        req_headers.merge!(opts[:headers]) if opts[:headers].is_a?(Hash)
        req_headers
      end

      # Some gateways return an HTTP 200 with an in-band error object instead
      # of failing the request. The stream path raises for that shape; the
      # batch path must not degrade it into an empty response (issue #744).
      def in_band_error(res_json)
        return nil unless res_json.is_a?(Hash)

        error = res_json["error"] || (res_json["data"].is_a?(Hash) ? res_json["data"]["error"] : nil)
        # An empty body (""/{}/[]) is not an error signal; only raise when
        # the provider actually attached a message (#744).
        error = nil if error.respond_to?(:empty?) && error.empty?
        error
      end

      def build_response(res_json, messages)
        root_json = res_json["data"].is_a?(Hash) && res_json["data"]["choices"] ? res_json["data"] : res_json
        msg = root_json.dig("choices", 0, "message") || {}
        text = msg["content"] || ""
        thought = msg["reasoning_content"] || msg["reasoning"] || msg["thought"]
        thought = nil if thought.to_s.empty?
        usage = root_json["usage"] || res_json["usage"] || {}

        parsed_tool_calls = parse_tool_calls(msg["tool_calls"] || [])
        in_tokens, out_tokens = calculate_usage(usage, messages, text)

        Response.new(
          text: text,
          usage: {
            input_tokens: in_tokens,
            output_tokens: out_tokens
          },
          raw: res_json,
          tool_calls: parsed_tool_calls,
          thought: thought
        )
      end

      def parse_tool_calls(raw_tool_calls)
        raw_tool_calls.map do |tc|
          fn = tc["function"] || {}
          args, malformed = parse_tool_args(fn["arguments"])
          row = {
            # No provider id → nil (issue #885); orchestrator mints ids.
            "id" => tc["id"],
            "tool" => fn["name"],
            "args" => args || {}
          }
          row["malformed_args"] = malformed if malformed
          row
        end
      end

      def parse_tool_args(args)
        malformed = nil
        if args.is_a?(String)
          begin
            parsed = JSON.parse(args)
            if parsed.is_a?(Hash)
              args = parsed
            else
              malformed = args
              args = {}
            end
          rescue JSON::ParserError
            # Issue #55 3.4: the degrade carries the rejected payload so
            # the executor can echo it back to the model in the error row.
            malformed = args
            args = {}
          end
        elsif !args.is_a?(Hash) && !args.nil?
          malformed = args.to_s
          args = {}
        end
        [args, malformed]
      end

      def calculate_usage(usage, messages, text)
        in_tokens = usage["prompt_tokens"] || usage["input_tokens"] || estimate_tokens(messages.map { |m| m[:content] || m["content"] }.join)
        out_tokens = usage["completion_tokens"] || usage["output_tokens"] || estimate_tokens(text)
        [in_tokens, out_tokens]
      end

      def reasoning_model?(model_name, opts)
        return true if opts.key?(:reasoning_effort)
        return true if model_name.to_s.match?(/\A(o[134](-[a-z0-9]+)?|o1|o3|o4)\b/i)

        false
      end

      def build_payload(target_model, formatted_msgs, opts, stream: false)
        payload = {
          model: target_model,
          messages: formatted_msgs
        }
        payload[:stream] = true if stream
        payload[:stream_options] = { include_usage: true } if stream && opts[:include_usage] != false
        payload[:tools] = format_tools(opts[:tools]) if opts[:tools] && !opts[:tools].empty?

        if reasoning_model?(target_model, opts)
          tokens = opts[:max_completion_tokens] || opts[:max_tokens]
          payload[:max_completion_tokens] = tokens.to_i if tokens
          payload[:reasoning_effort] = opts[:reasoning_effort].to_s if opts[:reasoning_effort]
        else
          payload[:temperature] = opts[:temperature] if opts.key?(:temperature)
          if opts.key?(:max_completion_tokens)
            payload[:max_completion_tokens] = opts[:max_completion_tokens].to_i
          elsif opts.key?(:max_tokens)
            payload[:max_tokens] = opts[:max_tokens].to_i
          end
        end

        payload
      end

      def format_messages(messages)
        @formatter.format_messages(messages)
      end

      def format_tools(tools)
        @formatter.format_tools(tools)
      end
    end
  end
end
