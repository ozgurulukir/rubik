# frozen_string_literal: true

require_relative "provider"
require_relative "client"
require_relative "formatter"
require_relative "message_sanitizer"
require_relative "../text/message_shapes"
require_relative "profiles"
require_relative "provider_key"
require_relative "../text/content_blocks"
require_relative "chunk_assembler"
require "json"

module Rubik
  module LLM
    class OpenAICompatibleProvider < BaseProvider
      attr_reader :name, :endpoint, :api_key, :api_key_env, :headers, :model, :default_context_limit, :default_max_output_tokens, :formatter,
                  :dialect, :capability_overrides, :catalog_capability_overrides

      # Decide on the PATH only, then re-attach the original query/fragment.
      # Appending to the raw string corrupts Azure-style URLs whose api-version
      # lives in the query (issue #675). Valid HTTP(S) URLs are rebuilt through
      # URI; anything else keeps the historical string behavior.
      def self.normalize_endpoint(url, capabilities: nil)
        raw = url.to_s.strip
        return raw if raw.empty?

        parsed = begin
          URI.parse(raw)
        rescue URI::Error
          nil
        end
        return legacy_normalize_endpoint(raw, capabilities: capabilities) unless parsed.is_a?(URI::HTTP) && parsed.host

        path = parsed.path.to_s
        path = path.chomp("/") while path.end_with?("/") && path != "/"
        path = "" if path == "/"

        # Issue #886: the host-specific bare-root paths (deepseek,
        # openrouter/cline, openai) live in the profile table now; the
        # generic suffix rules below are dialect-neutral.
        # Issue #901: a resolved endpoint_path (dialect/vendor/host/name
        # selection or an explicit capabilities override) also drives
        # bare-root endpoints on unknown hosts, and the /api exception for
        # openrouter/cline profiles. Versioned/non-empty paths keep the
        # generic rules so existing golden endpoints are unchanged. The
        # Anthropic profile's endpoint_path stays informational (#884).
        # Only chat-completions-shaped profiles may drive the wire path here:
        # anthropic ("/v1/messages") and ollama ("/api/chat") speak different
        # wire formats, so an OpenAI-compatible provider resolving to either
        # profile must keep the generic chat-completions rules. A profile
        # path without a leading "/" (direct Capabilities construction
        # bypassing normalize_overrides) is likewise ignored instead of
        # crashing the URI rebuild below.
        raw_profile_path = capabilities&.endpoint_path
        profile_id = capabilities&.profile_id
        profile_path = raw_profile_path if raw_profile_path&.start_with?("/") && !["anthropic", "ollama"].include?(profile_id)
        host_path = Profiles.host_endpoint_path(parsed.host, path)
        host_path = nil if ["anthropic", "ollama"].include?(profile_id)
        # Already-complete paths stay verbatim, including an already
        # normalized custom profile path (init ran, then complete/stream
        # re-normalize @endpoint): never append another suffix to either.
        already_complete = path.end_with?("/chat/completions") || path.end_with?("/completions") ||
                           (profile_path && path.end_with?(profile_path))
        normalized_path = if already_complete
                            path
                          elsif profile_path && (path.empty? || (path == "/api" && ["openrouter", "cline"].include?(profile_id)))
                            profile_path
                          elsif host_path
                            host_path
                          elsif path.match?(%r{/v\d+\z}i) || path.end_with?("/api") || path.end_with?("/openai")
                            "#{path}/chat/completions"
                          elsif path.end_with?("/chat")
                            "#{path}/completions"
                          else
                            "#{path}/v1/chat/completions"
                          end

        normalized_path = "/#{normalized_path}" unless normalized_path.empty? || normalized_path.start_with?("/")

        rebuilt = parsed.dup
        rebuilt.path = normalized_path
        rebuilt.to_s
      end

      def self.legacy_normalize_endpoint(raw, capabilities: nil)
        # Issue #919: decide on the bare base, then reattach any
        # query/fragment — appending to the raw string corrupts
        # Azure-style URLs and double-suffixes already-complete ones
        # whose query hides the /chat/completions tail.
        base, suffix = split_endpoint_suffix(raw)
        clean = base
        clean = clean.delete_suffix("/") while clean.end_with?("/")
        profile_path = legacy_profile_path(capabilities)
        profile_id = capabilities&.profile_id
        return "#{clean}#{suffix}" if clean.end_with?("/chat/completions") || clean.end_with?("/completions")
        return "#{clean}#{suffix}" if profile_path && clean.end_with?(profile_path)

        # Issue #912: mirror the parseable branch's decision tree on the
        # unparseable-URL path. The resolved profile path drives a bare base
        # (empty path) and openrouter/cline's /api root; a versioned or
        # otherwise non-empty path keeps the generic suffix rules so the
        # profile path is never appended twice.
        path = legacy_path(clean)
        host_base = clean[0, clean.length - path.length]
        if profile_path
          return "#{host_base}#{profile_path}#{suffix}" if path.empty?
          return "#{host_base}#{profile_path}#{suffix}" if path == "/api" && ["openrouter", "cline"].include?(profile_id)
        end

        # Issue #919: mirror the parseable branch's host rule so a
        # schemeless known host (api.deepseek.com, api.cline.bot/api)
        # resolves like its https:// form instead of the generic suffix.
        host_path = Profiles.host_endpoint_path(legacy_host(clean), path)
        host_path = nil if ["anthropic", "ollama"].include?(profile_id)
        return "#{host_base}#{host_path}#{suffix}" if host_path

        if path.match?(%r{/v\d+\z}i) || path.end_with?("/api") || path.end_with?("/openai")
          "#{clean}/chat/completions#{suffix}"
        elsif path.end_with?("/chat")
          "#{clean}/completions#{suffix}"
        else
          "#{clean}/v1/chat/completions#{suffix}"
        end
      end
      private_class_method :legacy_normalize_endpoint

      # [base, suffix] split at the first query/fragment marker.
      def self.split_endpoint_suffix(raw)
        str = raw.to_s
        idx = str.index(/[?#]/)
        return [str, ""] unless idx

        [str[0...idx], str[idx..]]
      end
      private_class_method :split_endpoint_suffix

      # Host portion of a legacy (unparseable) endpoint. Delegates to
      # Profiles.host_for (issue #925) so the schemeless authority rules
      # live in exactly one place.
      def self.legacy_host(clean)
        Profiles.host_for(clean).to_s
      end
      private_class_method :legacy_host

      # Only chat-completions-shaped profiles may drive the legacy wire path
      # (mirrors the parseable branch): anthropic/ollama speak different wire
      # formats, and a path without a leading "/" is not a request path.
      def self.legacy_profile_path(capabilities)
        path = capabilities&.endpoint_path
        return nil unless path&.start_with?("/")
        return nil if ["anthropic", "ollama"].include?(capabilities&.profile_id)

        path
      end
      private_class_method :legacy_profile_path

      # Path portion of a legacy endpoint string ("" when the base has no
      # path), ignoring any scheme://host or bare host:port prefix.
      def self.legacy_path(clean)
        return "" unless clean.include?("/")

        clean.sub(%r{\A(?:[a-z][a-z0-9+.-]*://[^/]+|[^/]+)}, "")
      end
      private_class_method :legacy_path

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

        build_response(res_json, messages)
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

      # Issue #1107: reconstruct an OpenAI completion payload hash from SSE
      # events when a gateway ignores stream: false on an HTTP 200 response.
      # Returns nil if no event yielded a valid chunk so HTTPClient treats the
      # malformed SSE body as a transient ClientError.
      def assemble_sse_response(events)
        assembler = Chunk::Assembler.new
        any_chunk = false
        events.each do |event|
          chunk = @formatter.parse_stream_event(event)
          next if chunk.nil?

          assembler.push(chunk)
          any_chunk = true
        end
        return nil unless any_chunk

        response = assembler.finish(streamed: false)
        message = { "content" => response.text }
        message["reasoning_content"] = response.thought if response.thought && !response.thought.empty?
        unless response.tool_calls.empty?
          message["tool_calls"] = response.tool_calls.map do |tc|
            args = tc["malformed_args"] || Rubik::Platform.safe_json_generate(tc["args"] || {})
            {
              "id" => tc["id"],
              "type" => "function",
              "function" => { "name" => tc["tool"], "arguments" => args }
            }
          end
        end
        usage = {}
        if response.usage.is_a?(Hash)
          usage["prompt_tokens"] = response.usage[:input_tokens] if response.usage.key?(:input_tokens)
          usage["completion_tokens"] = response.usage[:output_tokens] if response.usage.key?(:output_tokens)
        end
        { "choices" => [{ "message" => message }], "usage" => usage }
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
        # Issue #968: a non-Hash top level, scalar choices/choice/message,
        # or scalar usage from the wire degrades to an empty response
        # instead of crashing on dig/Integer#[]. Parsing reads from the
        # safe root; #raw keeps the original payload verbatim.
        root = res_json.is_a?(Hash) ? res_json : {}
        root_json = root["data"].is_a?(Hash) && root["data"]["choices"] ? root["data"] : root
        choices = root_json["choices"].is_a?(Array) ? root_json["choices"] : []
        choice = choices[0].is_a?(Hash) ? choices[0] : {}
        msg = choice["message"].is_a?(Hash) ? choice["message"] : {}
        text = Text::ContentBlocks.text_of(msg["content"])
        thought = msg["reasoning_content"] || msg["reasoning"] || msg["thought"]
        thought = nil if thought.to_s.empty?
        usage = root_json["usage"]
        usage = root["usage"] unless usage.is_a?(Hash)
        usage = {} unless usage.is_a?(Hash)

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
        # Issue #960: scalar/junk-entry tool_calls from the wire degrade
        # to no calls instead of crashing the batch turn.
        Text::MessageShapes.valid_tool_calls(raw_tool_calls).map do |tc|
          fn = tc["function"].is_a?(Hash) ? tc["function"] : {}
          args, malformed = parse_tool_args(fn["arguments"])
          row = {
            # No provider id → nil (issue #885); orchestrator mints ids.
            "id" => ToolCallId.present(tc["id"]),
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
        in_tokens = usage["prompt_tokens"] || usage["input_tokens"] || estimate_tokens(history_text(messages))
        out_tokens = usage["completion_tokens"] || usage["output_tokens"] || estimate_tokens(text)
        [in_tokens, out_tokens]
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
        caps = capabilities || capabilities_for(target_model, opts)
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
          assert_structured_output_supported!(caps, opts)
          name, schema, strict = response_schema_parts(opts[:response_schema])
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
