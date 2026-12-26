# frozen_string_literal: true

require_relative "provider"
require_relative "client"
require_relative "formatter"
require_relative "../text/message_shapes"
require_relative "profiles"
require_relative "provider_key"
require_relative "../text/content_blocks"
require "json"

module Rubik
  module LLM
    class OllamaProvider < BaseProvider
      attr_reader :name, :endpoint, :model, :num_ctx, :formatter, :headers, :dialect, :capability_overrides, :catalog_capability_overrides
      alias host endpoint

      def initialize(name: nil, endpoint: nil, host: nil, model: "llama3", num_ctx: nil, formatter: OllamaFormatter.new, headers: {},
                     dialect: nil, capabilities: nil, capability_overrides: nil, catalog_capability_overrides: nil)
        super()
        @catalog_capability_overrides = catalog_capability_overrides.is_a?(Hash) ? catalog_capability_overrides.dup.freeze : catalog_capability_overrides
        @name = ProviderKey.normalize(name)
        @endpoint = endpoint || host || "http://localhost:11434"
        @model = model
        @num_ctx = num_ctx
        @formatter = formatter || OllamaFormatter.new
        @headers = headers || {}
        @dialect = Profiles.normalize_identifier(dialect) || "ollama"
        @capability_overrides = capability_overrides
        @capabilities = capabilities || Profiles.resolve(
          model_name: @model, dialect: @dialect, endpoint: @endpoint,
          provider_name: @name, provider_overrides: @capability_overrides
        )
      end

      def complete(messages, opts = {})
        target_model = opts[:model] || @model
        caps = capabilities_for(target_model, opts)
        assert_structured_output_unsupported!(opts)
        log_capabilities(caps, target_model)
        chat_endpoint = chat_endpoint_for(caps)

        req_headers = {}
        @headers.each { |k, v| req_headers[k.to_s] = v.to_s }
        req_headers.merge!(opts[:headers]) if opts[:headers].is_a?(Hash)

        payload = {
          model: target_model,
          messages: format_messages(messages),
          stream: false
        }
        apply_num_ctx!(payload, opts)

        if opts[:tools] && !opts[:tools].empty?
          formatted_tools = format_tools(opts[:tools])
          payload[:tools] = formatted_tools unless formatted_tools.empty?
        end

        timeout = opts[:timeout] || opts[:stream_timeout] || 120
        open_timeout = opts[:open_timeout] || 15

        res_json = HTTPClient.post_json(
          chat_endpoint,
          headers: req_headers,
          payload: payload,
          timeout: timeout,
          open_timeout: open_timeout,
          on_retry: opts[:on_retry],
          **HTTPClient.retry_opts_from(opts)
        )

        # Issue #968: a non-Hash top level or scalar "message" from the
        # wire degrades to an empty response instead of crashing on
        # dig/String#[] before the tool_calls guard runs. Parsing reads
        # from the safe root; #raw keeps the original payload verbatim.
        root = res_json.is_a?(Hash) ? res_json : {}

        # Ollama reports failures inside an HTTP 200 body (both /api/chat and
        # legacy /api/generate). The stream path raises for the same shape;
        # the batch path must not degrade it into an empty response (#744).
        error = root["error"]
        error = nil if error.respond_to?(:empty?) && error.empty?
        if error
          raise ClientError.new(
            BaseFormatter.in_band_error_message(error, fallback: "Ollama response error"),
            transient: BaseFormatter.in_band_error_transient?(error)
          )
        end

        msg = root["message"].is_a?(Hash) ? root["message"] : {}
        msg_content = msg["content"] || ""
        in_tokens = root["prompt_eval_count"] || estimate_tokens(history_text(messages))
        out_tokens = root["eval_count"] || estimate_tokens(msg_content)

        # Issue #960: scalar/junk-entry tool_calls from the wire degrade
        # to no calls instead of crashing the batch turn.
        raw_tool_calls = Text::MessageShapes.valid_tool_calls(msg["tool_calls"])
        parsed_tool_calls = raw_tool_calls.map do |tc|
          fn = tc["function"].is_a?(Hash) ? tc["function"] : {}
          args = fn["arguments"]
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
          row = {
            # No provider id → nil (issue #885); orchestrator mints ids.
            "id" => ToolCallId.present(tc["id"]),
            "tool" => fn["name"],
            "args" => args || {}
          }
          row["malformed_args"] = malformed if malformed
          row
        end

        Response.new(
          text: msg_content,
          usage: { input_tokens: in_tokens, output_tokens: out_tokens },
          raw: res_json,
          tool_calls: parsed_tool_calls
        )
      end

      # Streaming variant. Ollama uses NDJSON — one JSON object per line.
      # The provider's HTTPClient call already speaks NDJSON (we just don't
      # frame events into \n\n blocks on the client side); each line is fed
      # to the formatter via the same `{ type:, data: }` event shape, which
      # the OllamaFormatter normalizes into a Chunk.
      def stream_chat(messages, opts = {}, &block)
        target_model = opts[:model] || @model
        caps = capabilities_for(target_model, opts)
        assert_structured_output_unsupported!(opts)
        log_capabilities(caps, target_model)
        chat_endpoint = chat_endpoint_for(caps)

        payload = {
          model: target_model,
          messages: format_messages(messages),
          stream: true
        }
        apply_num_ctx!(payload, opts)
        if opts[:tools] && !opts[:tools].empty?
          formatted_tools = format_tools(opts[:tools])
          payload[:tools] = formatted_tools unless formatted_tools.empty?
        end

        return to_enum(:stream_chat, messages, opts) unless block

        req_headers = {}
        @headers.each { |k, v| req_headers[k.to_s] = v.to_s }
        req_headers.merge!(opts[:headers]) if opts[:headers].is_a?(Hash)

        timeout = opts[:timeout] || opts[:stream_timeout] || 120
        open_timeout = opts[:open_timeout] || 15

        HTTPClient.post_stream_json(
          chat_endpoint,
          headers: req_headers,
          payload: payload,
          timeout: timeout,
          open_timeout: open_timeout,
          terminator: SSEParser::NDJSON_TERMINATOR,
          on_retry: opts[:on_retry],
          **HTTPClient.retry_opts_from(opts)
        ) do |event|
          # Ollama's NDJSON may not include event types. The `data` field
          # carries the full JSON line, and `type` is empty. Forward both
          # shapes — the formatter ignores `type` and parses `data`.
          chunk = @formatter.parse_stream_event(event)
          next if chunk.nil?

          block.call(chunk)
        end
      end

      private

      # Ollama has no structured-output mapping at all, so response_schema
      # always fails loud here — even if a capability override claims
      # support, silently returning free text would be a forbidden fallback.
      def assert_structured_output_unsupported!(opts)
        return unless opts[:response_schema]

        raise ClientError, "Cannot use response_schema because provider '#{capability_provider_name}' has no " \
                           "structured-output support. To fix, choose a provider that supports it or remove the option."
      end

      # Issue #886: the chat path is the profile's endpoint_path
      # ("/api/chat" for ollama); a pre-suffixed endpoint is used verbatim.
      def chat_endpoint_for(caps)
        path = caps.endpoint_path.to_s
        path = "/api/chat" if path.empty?
        @endpoint.end_with?(path) ? @endpoint : "#{@endpoint}#{path}"
      end

      # Plan 61 D-1: without num_ctx the Ollama server silently clips the
      # prompt head to its own default window (~2-4k tokens) — the model
      # never sees the system prompt or earlier turns. Precedence: explicit
      # request opt > provider-level config (providers.<name>.num_ctx) >
      # the orchestrator's compaction target (opts[:context_limit]).
      def apply_num_ctx!(payload, opts)
        num_ctx = opts[:num_ctx] || @num_ctx || opts[:context_limit]
        max_tokens = opts[:max_tokens] || opts[:max_output_tokens]
        opts_hash = {}
        opts_hash[:num_ctx] = num_ctx.to_i if num_ctx&.to_i&.positive?
        opts_hash[:num_predict] = max_tokens.to_i if max_tokens&.to_i&.positive?
        payload[:options] = opts_hash unless opts_hash.empty?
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
