# frozen_string_literal: true

require_relative "../provider"
require_relative "../client/errors"

module Rubik
  module LLM
    class OpenAICompatibleProvider < BaseProvider
      # Request header, payload, and formatter dispatch seam extracted from
      # OpenAICompatibleProvider (issue #1242).
      class PayloadBuilder
        def initialize(formatter:, headers:, api_key:, api_key_env:, capabilities_for:,
                       assert_structured_output_supported:, response_schema_parts:)
          @formatter = formatter
          @headers = headers
          @api_key = api_key
          @api_key_env = api_key_env
          @capabilities_for = capabilities_for
          @assert_structured_output_supported = assert_structured_output_supported
          @response_schema_parts = response_schema_parts
        end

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

        def build_payload(target_model, formatted_msgs, opts, stream: false, capabilities: nil)
          caps = capabilities || @capabilities_for.call(target_model, opts)
          payload = {
            model: target_model,
            messages: formatted_msgs
          }
          payload[:stream] = true if stream
          payload[:stream_options] = { include_usage: true } if stream && stream_usage_enabled?(caps, opts)
          if opts[:tools] && !opts[:tools].empty?
            formatted_tools = format_tools(opts[:tools])
            payload[:tools] = formatted_tools unless formatted_tools.empty?
          end
          # Issue #889: tool-call controls, sent only when the profile supports
          # them AND tools are present. The choice itself is validated whenever
          # supplied, so an invalid value fails loud instead of reaching the wire.
          if opts.key?(:tool_choice) && !opts[:tool_choice].nil?
            normalized_choice = openai_tool_choice(opts[:tool_choice])
            payload[:tool_choice] = normalized_choice if caps.tool_choice && payload[:tools] && !payload[:tools].empty?
          end
          if opts.key?(:parallel_tool_calls) && caps.parallel_tool_calls && payload[:tools] && !payload[:tools].empty?
            payload[:parallel_tool_calls] = opts[:parallel_tool_calls] == true
          end
          # Issue #889: structured output via response_format json_schema.
          if opts[:response_schema]
            @assert_structured_output_supported.call(caps, opts)
            name, schema, strict = @response_schema_parts.call(opts[:response_schema])
            json_schema = { name: (name || "response").to_s, schema: schema }
            json_schema[:strict] = true if strict == true
            payload[:response_format] = { type: "json_schema", json_schema: json_schema }
          end

          if caps.reasoning != :none || opts.key?(:reasoning_effort)
            # An explicit limit may already be keyed for the target wire (#1008).
            tokens = opts[caps.token_param.to_sym] || opts[:max_completion_tokens] || opts[:max_tokens] || opts[:max_output_tokens]
            payload[caps.token_param.to_sym] = tokens.to_i if tokens
            payload[:reasoning_effort] = opts[:reasoning_effort].to_s if opts[:reasoning_effort]
          else
            payload[:temperature] = opts[:temperature] if opts.key?(:temperature) && caps.supports_temperature
            if opts.key?(:max_completion_tokens)
              payload[:max_completion_tokens] = opts[:max_completion_tokens].to_i
            elsif opts.key?(:max_tokens)
              payload[caps.token_param.to_sym] = opts[:max_tokens].to_i
            elsif opts[:max_output_tokens]
              payload[caps.token_param.to_sym] = opts[:max_output_tokens].to_i
            end
          end

          payload
        end

        # Issue #889: normalize a tool_choice opt (auto|required|none|{name:})
        # to the OpenAI wire shape. Anything else (including non-String/Hash
        # values such as Integer or Array) raises ClientError, never TypeError.
        def openai_tool_choice(choice)
          return choice.to_s if (choice.is_a?(String) || choice.is_a?(Symbol)) && ["auto", "required", "none"].include?(choice.to_s)

          if choice.is_a?(Hash)
            name = choice[:name] || choice["name"] || choice[:function] || choice["function"]
            name = name[:name] || name["name"] if name.is_a?(Hash)
            return { "type" => "function", "function" => { "name" => name.to_s } } unless name.nil? || name.to_s.strip.empty?
          end

          raise ClientError, "Cannot use tool_choice #{choice.inspect} because it is not a supported value. " \
                             "To fix, pass 'auto', 'required', 'none', or a hash with a non-empty :name (e.g. {name: 'calc'})."
        end

        # Explicit per-call include_usage wins both ways; otherwise the
        # profile decides (generic/openai profiles keep today's default-on).
        def stream_usage_enabled?(caps, opts)
          return true if opts[:include_usage] == true
          return false if opts[:include_usage] == false

          caps.stream_usage
        end

        def format_messages(messages, capabilities: nil)
          if formatter_accepts_capabilities?
            @formatter.format_messages(messages, capabilities: capabilities)
          else
            @formatter.format_messages(messages)
          end
        end

        # Custom formatters injected by plugins may still use the legacy
        # one-argument signature; only pass the kwarg when accepted.
        def formatter_accepts_capabilities?
          @formatter.method(:format_messages).parameters.any? { |type, _name| [:key, :keyreq, :keyrest].include?(type) }
        rescue NameError
          false
        end

        def format_tools(tools)
          @formatter.format_tools(tools)
        end
      end
    end
  end
end
