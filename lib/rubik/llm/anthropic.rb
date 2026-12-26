# frozen_string_literal: true

require_relative "provider"
require_relative "client"
require_relative "../text/content_blocks"
require_relative "formatter"
require_relative "message_sanitizer"
require_relative "../text/message_shapes"
require_relative "profiles"
require_relative "provider_key"
require_relative "../log"

module Rubik
  module LLM
    class AnthropicProvider < BaseProvider
      DEFAULT_ENDPOINT = "https://api.anthropic.com/v1/messages"

      attr_reader :name, :model, :endpoint, :formatter, :headers, :api_key, :api_key_env, :dialect, :capability_overrides, :catalog_capability_overrides

      # Extended-thinking support by model line (Anthropic docs, 2026-10):
      #   :adaptive — 4.6+ and the 5.x/Fable lines: `thinking: {type: "adaptive"}`
      #     with an `output_config` effort; the legacy budget_tokens form is
      #     REJECTED with a 400 from 4.7 onward.
      #   :legacy   — claude-3-7-sonnet through the 4.5 line: the manual
      #     `thinking: {type: "enabled", budget_tokens: N}` form is the only
      #     accepted mode.
      #   nil       — 3.5-and-earlier lines accept no thinking at all, and
      #     unrecognized names (custom aliases/proxies) get no auto thinking.
      # Issue #886: the model-line table lives in the anthropic profile's
      # patterns (reasoning: :budget / :adaptive / :none); this seam maps
      # the resolved profile field back to the historical vocabulary.
      def self.thinking_mode_for(model_name)
        case Profiles.resolve(model_name: model_name, dialect: "anthropic").reasoning
        when :adaptive then :adaptive
        when :budget then :legacy
        end
      end

      def initialize(name: nil, model: Profiles::DEFAULT_MODELS["anthropic"], endpoint: DEFAULT_ENDPOINT, formatter: AnthropicFormatter.new, headers: {},
                     api_key: nil, api_key_env: nil, dialect: nil, capabilities: nil, capability_overrides: nil, catalog_capability_overrides: nil)
        super()
        @catalog_capability_overrides = catalog_capability_overrides.is_a?(Hash) ? catalog_capability_overrides.dup.freeze : catalog_capability_overrides
        @name = ProviderKey.normalize(name)
        @model = model
        # The endpoint is the full Messages URL, used verbatim (no path
        # appending, unlike the OpenAI-compatible providers). Blank values
        # from config forwarding fall back to the public endpoint; surrounding
        # whitespace is stripped, mirroring normalize_endpoint.
        cleaned_endpoint = endpoint.to_s.strip
        @endpoint = cleaned_endpoint.empty? ? DEFAULT_ENDPOINT : cleaned_endpoint
        @formatter = formatter || AnthropicFormatter.new
        @headers = headers || {}
        @dialect = Profiles.normalize_identifier(dialect) || "anthropic"
        @capability_overrides = capability_overrides
        @capabilities = capabilities || Profiles.resolve(
          model_name: @model, dialect: @dialect, endpoint: @endpoint,
          provider_name: @name, provider_overrides: @capability_overrides
        )
        # Plan: Anthropic api_key / api_key_env were silently dropped from the
        # provider spec, so every Anthropic deployment (custom or registered
        # via config) failed auth with no diagnostic. Both a direct api_key and
        # an env-var source are honored, mirroring OpenAICompatibleProvider.
        @api_key = api_key
        @api_key_env = api_key_env
      end

      # Resolve the Anthropic key from (in order of precedence): an explicit
      # per-call opts[:api_key], the provider-level @api_key, and finally the
      # environment variable named by @api_key_env (default ANTHROPIC_API_KEY).
      def resolve_api_key(opts = {})
        return opts[:api_key] if opts.key?(:api_key) && !opts[:api_key].nil?
        return @api_key if @api_key && !@api_key.to_s.empty?

        env_name = opts[:api_key_env]
        env_name = @api_key_env if env_name.nil? || env_name.to_s.empty?
        env_name = "ANTHROPIC_API_KEY" if env_name.nil? || env_name.to_s.empty?

        ENV.fetch(env_name.to_s, nil)
      end

      # Anthropic supports `cache_control` breakpoints (issue #810 item 5).
      # Issue #886: the profile opts in; a config override can turn it off.
      # The true fallback preserves pre-profile behavior for instances
      # that never ran initialize (allocated test doubles).
      def supports_prompt_caching?
        capabilities ? capabilities.prompt_caching : true
      end

      def complete(messages, opts = {})
        api_key = resolve_api_key(opts)
        unless api_key && !api_key.to_s.empty?
          raise ClientError, "No Anthropic API key available: set ANTHROPIC_API_KEY, pass api_key in config, " \
                             "or configure api_key_env for the 'anthropic' provider."
        end

        messages = Rubik::LLM::MessageSanitizer.normalize(messages)
        target_model = opts[:model] || @model
        endpoint = resolve_endpoint(opts)

        headers = {
          "x-api-key" => api_key,
          "anthropic-version" => "2023-06-01"
        }
        @headers.each { |k, v| headers[k.to_s] = v.to_s }
        headers.merge!(opts[:headers]) if opts[:headers].is_a?(Hash)

        # Messages API contract: exactly one top-level `system` field is
        # allowed, so multiple system messages are deliberately joined here,
        # never sent inline.
        system_msgs, user_msgs = messages.partition { |m| m[:role] == "system" || m["role"] == "system" }

        system_text = system_msgs.map { |m| Text::ContentBlocks.text_of(m[:content] || m["content"]) }.join("\n\n")
        caps = capabilities_for(target_model, opts)
        log_capabilities(caps, target_model)
        payload = build_payload(target_model, user_msgs, system_text, opts, stream: false, capabilities: caps)

        timeout = opts[:timeout] || opts[:stream_timeout] || 120
        open_timeout = opts[:open_timeout] || 15

        # Issue #882: the cache_control fallback below must run at most once.
        # The flag lives outside the begin block so `retry` cannot reset it;
        # without it, an endpoint that keeps naming `cache_control` in a 4xx
        # (echoed field name, or a rejection independent of the payload)
        # loops forever, flooding the log with one warn line per attempt.
        cache_fallback_used = false
        begin
          res_json = HTTPClient.post_json(
            endpoint,
            headers: headers,
            payload: payload,
            timeout: timeout,
            open_timeout: open_timeout,
            on_retry: opts[:on_retry],
            **HTTPClient.retry_opts_from(opts)
          )
        rescue ClientError => e
          # Issue #827 item 1: a gateway/proxy endpoint that does not
          # implement Anthropic's `cache_control` field rejects the whole
          # request with a 4xx naming the field, losing the turn. First-party
          # requests never hit this path (the field is accepted), so the
          # fallback rebuilds the payload once without the breakpoints and
          # resends — caching stays on for endpoints that support it.
          # Issue #882: never fall back twice, and never fall back when the
          # payload carried no breakpoints to drop (prompt_caching: false);
          # a rebuild would drop no breakpoint and cannot fix the rejection.
          raise if cache_fallback_used || !prompt_caching_enabled?(opts, caps)
          raise unless cache_control_rejected?(e)

          cache_fallback_used = true
          log_cache_control_fallback(e)
          payload = build_payload(target_model, user_msgs, system_text, opts.merge(prompt_caching: false), stream: false, capabilities: caps)
          retry
        end

        # Issue #968: post_json returns the parsed body verbatim — a
        # non-Hash top level (Array/scalar/null) degrades to an empty
        # response instead of crashing on res_json["error"]. Parsing
        # reads from the safe root; #raw keeps the original payload.
        root = res_json.is_a?(Hash) ? res_json : {}

        # Anthropic gateways can report failures inside an HTTP 200 body
        # ({"type":"error","error":{...}}); the stream path raises for the
        # same shape, so the batch path must not degrade it into an empty
        # response or failover never engages.
        error = root["error"]
        error = nil if error.respond_to?(:empty?) && error.empty?
        if error
          raise ClientError.new(
            BaseFormatter.in_band_error_message(error, fallback: "Anthropic response error"),
            transient: BaseFormatter.in_band_error_transient?(error)
          )
        end

        # Issue #960 (same family, found in validation): a scalar content
        # or junk content-block entries must degrade to no blocks instead
        # of crashing the batch turn on b["type"].
        raw_content = root["content"]
        content_blocks = raw_content.is_a?(Array) ? raw_content.grep(Hash) : []
        text_blocks = content_blocks.select { |b| b["type"] == "text" }.map { |b| b["text"] }
        text = text_blocks.join("\n")

        thought_blocks = content_blocks.select { |b| b["type"] == "thinking" }.map { |b| b["thinking"] }
        thought = thought_blocks.empty? ? nil : thought_blocks.join("\n")
        # Issue #888: keep thinking (with signature) and redacted_thinking
        # blocks verbatim for replay on the next tool-bearing request.
        reasoning_blocks = content_blocks.select { |b| ["thinking", "redacted_thinking"].include?(b["type"]) }

        tool_blocks = content_blocks.select { |b| b["type"] == "tool_use" }
        parsed_tool_calls = tool_blocks.map do |b|
          {
            # No provider id → nil (issue #885); orchestrator mints ids.
            "id" => ToolCallId.present(b["id"]),
            "tool" => b["name"],
            "args" => b["input"] || {}
          }
        end

        usage = root["usage"].is_a?(Hash) ? root["usage"] : {}
        # Issue #923: a missing usage field estimates from content like
        # the Ollama/OpenAI-compatible dialects instead of reporting 0,
        # which silently undercounts budget accounting.
        usage_tokens = {
          input_tokens: usage["input_tokens"] || estimate_tokens(history_text(messages)),
          output_tokens: usage["output_tokens"] || estimate_tokens(text)
        }
        # Prompt caching reports cached prompt tokens separately; keep them so
        # budget accounting does not undercount a cached Anthropic response.
        usage_tokens[:cache_read_input_tokens] = usage["cache_read_input_tokens"] if usage["cache_read_input_tokens"]
        usage_tokens[:cache_creation_input_tokens] = usage["cache_creation_input_tokens"] if usage["cache_creation_input_tokens"]

        Response.new(
          text: text,
          usage: usage_tokens,
          raw: res_json,
          tool_calls: parsed_tool_calls,
          thought: thought,
          reasoning_blocks: reasoning_blocks
        )
      end

      # Streaming variant. Yields Chunks. Without a block, returns an
      # Enumerator (via `to_enum`) so the caller can chain `.each`.
      def stream_chat(messages, opts = {}, &block)
        api_key = resolve_api_key(opts)
        unless api_key && !api_key.to_s.empty?
          raise ClientError, "No Anthropic API key available: set ANTHROPIC_API_KEY, pass api_key in config, " \
                             "or configure api_key_env for the 'anthropic' provider."
        end

        messages = Rubik::LLM::MessageSanitizer.normalize(messages)
        target_model = opts[:model] || @model
        endpoint = resolve_endpoint(opts)

        headers = {
          "x-api-key" => api_key,
          "anthropic-version" => "2023-06-01"
        }
        @headers.each { |k, v| headers[k.to_s] = v.to_s }
        headers.merge!(opts[:headers]) if opts[:headers].is_a?(Hash)

        # Same Messages API contract as #complete: exactly one top-level
        # `system` field is allowed, so multiple system messages are
        # deliberately joined here rather than passed inline.
        system_msgs, user_msgs = messages.partition { |m| m[:role] == "system" || m["role"] == "system" }
        system_text = system_msgs.map { |m| Text::ContentBlocks.text_of(m[:content] || m["content"]) }.join("\n\n")

        caps = capabilities_for(target_model, opts)
        log_capabilities(caps, target_model)
        payload = build_payload(target_model, user_msgs, system_text, opts, stream: true, capabilities: caps)

        return to_enum(:stream_chat, messages, opts) unless block

        timeout = opts[:idle_timeout] || opts[:timeout] || opts[:stream_timeout] || 120
        open_timeout = opts[:open_timeout] || 15

        # Issue #882: bound the cache_control fallback to one attempt, same
        # as #complete — see the flag comment there. Outside the begin block
        # so `retry` cannot reset it.
        cache_fallback_used = false
        begin
          HTTPClient.post_stream_json(
            endpoint,
            headers: headers,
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
        rescue ClientError => e
          # Stream parity with #complete (issue #827 item 1): a 4xx arrives
          # before the first event (nothing has reached the consumer yet), so
          # the same one-shot fallback is safe and keeps proxied streams alive.
          # Issue #882: the fallback runs at most once (and never when the
          # payload had no breakpoints to drop), then the error propagates.
          raise if cache_fallback_used || !prompt_caching_enabled?(opts, caps)
          raise unless cache_control_rejected?(e)

          cache_fallback_used = true
          log_cache_control_fallback(e)
          payload = build_payload(target_model, user_msgs, system_text, opts.merge(prompt_caching: false), stream: true, capabilities: caps)
          retry
        end
      end

      private

      def build_payload(target_model, user_msgs, system_text, opts, stream: false, capabilities: nil)
        caps = capabilities || capabilities_for(target_model, opts)
        max_tokens = (opts[:max_tokens] || opts[:max_output_tokens] || 1024).to_i
        caching = prompt_caching_enabled?(opts, caps)
        payload = {
          model: target_model,
          messages: format_messages(user_msgs, capabilities: caps),
          max_tokens: max_tokens
        }
        payload[:stream] = true if stream
        unless system_text.to_s.empty?
          # Issue #810 item 5: a cache breakpoint on the system prompt turns
          # the stable prefix into a content block; the bare string form is
          # kept when caching is off so non-caching requests are byte-identical.
          payload[:system] = caching ? [{ type: "text", text: system_text, cache_control: { type: "ephemeral" } }] : system_text
        end
        if opts[:tools] && !opts[:tools].empty?
          formatted_tools = format_tools(opts[:tools])
          unless formatted_tools.empty?
            # Cache the tool definitions (a large, stable prefix) via a
            # breakpoint on the LAST tool — Anthropic's documented position.
            # Dup before stamping: format_tools may return the caller's own
            # tool hashes, and mutating them would leak cache_control into the
            # shared tool registry schemas.
            tools = formatted_tools
            if caching
              tools = formatted_tools.dup
              tools[-1] = tools.last.dup
              tools[-1][:cache_control] = { type: "ephemeral" }
            end
            payload[:tools] = tools
          end
        end
        # Issue #889: tool_choice control, sent only when the profile
        # supports it AND tools are present. Anthropic has no
        # parallel_tool_calls equivalent, so none is ever emitted. The
        # choice is validated whenever supplied (fail loud on bad values).
        if opts.key?(:tool_choice) && !opts[:tool_choice].nil?
          normalized_choice = anthropic_tool_choice(opts[:tool_choice])
          payload[:tool_choice] = normalized_choice if caps.tool_choice && payload[:tools] && !payload[:tools].empty?
        end
        # Issue #889: structured output via output_config.format (merged
        # here and in the thinking branch so effort/format coexist).
        if opts[:response_schema]
          assert_structured_output_supported!(caps, opts)
          _name, schema, _strict = response_schema_parts(opts[:response_schema])
          payload[:output_config] = (payload[:output_config] || {}).merge(format: { type: "json_schema", schema: schema })
        end

        # Incremental breakpoint on the newest turn so a retry reuses the
        # cached conversation prefix instead of re-billing full history.
        stamp_last_message_cache_control!(payload[:messages]) if caching

        thinking_opt = opts[:thinking]
        thinking_disabled = [false, :disabled].include?(thinking_opt)
        # The Messages API requires the prior turn's thinking/redacted_thinking
        # blocks whenever a replayed assistant turn carries tool_use, and it
        # verifies their signatures verbatim. Issue #888 replay rule (fixed):
        # on a tool-bearing request thinking stays enabled only when the
        # profile replays reasoning AND every assistant row carrying tool
        # calls carries at least one valid reasoning block. When that fails
        # only the thinking parameter is disabled — the formatter still
        # emits whatever valid blocks each row carries, so blocks replay
        # per row even on a mixed history. Rows persisted before #888 have
        # no blocks and fall back to disabled, exactly as before. A first
        # tool request (no prior tool rows) is vacuously replayable.
        thinking_disabled = true if payload[:tools] && !payload[:tools].empty? && !(caps.replay_reasoning && reasoning_replayable?(user_msgs))
        ratio = (opts[:thinking_budget_ratio] || 0.5).to_f
        # Thinking is on for every model line that supports it unless
        # explicitly disabled; thinking_budget_ratio only shapes the legacy
        # budget form — adaptive models reason as they see fit.
        # Issue #886: the mode comes from the resolved profile field
        # (budget -> legacy form, adaptive -> adaptive form, else none);
        # a config capabilities.reasoning override therefore wins over
        # the model-line patterns.
        mode = case caps.reasoning
               when :adaptive then :adaptive
               when :budget then :legacy
               end

        if thinking_disabled
          # Explicit Hash configs are skipped too: a tool loop cannot replay
          # thinking blocks Rubik never stored.
          nil
        elsif thinking_opt.is_a?(Hash)
          payload[:thinking] = thinking_opt
        elsif thinking_opt == true || mode
          if mode == :legacy
            if max_tokens > 2048
              budget = [(max_tokens * ratio).to_i, 1024].max
              budget = [budget, max_tokens - 1024].min
              payload[:thinking] = { type: "enabled", budget_tokens: budget } if budget >= 1024
            end
          else
            # Adaptive models reject the legacy form outright, and for
            # unrecognized names adaptive is the modern-generation default.
            payload[:thinking] = { type: "adaptive" }
            payload[:output_config] = (payload[:output_config] || {}).merge(effort: "high")
          end
        end

        if payload[:thinking]
          payload[:temperature] = 1.0 if opts.key?(:temperature)
        elsif opts.key?(:temperature)
          payload[:temperature] = opts[:temperature]
        end

        payload
      end

      def format_messages(messages, capabilities: nil)
        @formatter.format_messages(messages, capabilities: capabilities)
      end

      # Issue #888: true when every tool-bearing assistant row in history
      # carries at least one valid reasoning block (vacuously true with
      # none). Validity is the canonical MessageShapes rule, shared with
      # formatter extraction; session-restore sanitizing uses the wider
      # restorable_reasoning_blocks union (issue #919). Issue #959: a
      # junk-only tool_calls array carries no calls, so it is not
      # tool-bearing here either.
      def reasoning_replayable?(messages)
        Array(messages).all? do |m|
          next true unless m.is_a?(Hash)
          next true unless (m[:role] || m["role"]).to_s == "assistant"

          tcs = m[:tool_calls] || m["tool_calls"]
          next true if Text::MessageShapes.history_tool_calls(tcs).empty?

          blocks = m[:reasoning_blocks] || m["reasoning_blocks"]
          !Text::MessageShapes.valid_reasoning_blocks(blocks).empty?
        end
      end

      def format_tools(tools)
        @formatter.format_tools(tools)
      end

      # Issue #889: normalize a tool_choice opt (auto|required|any|none|{name:})
      # to the Anthropic wire shape. Anything else (including non-String/Hash
      # values such as Integer or Array) raises ClientError, never TypeError.
      def anthropic_tool_choice(choice)
        if choice.is_a?(Hash)
          name = choice[:name] || choice["name"]
          return { type: "tool", name: name.to_s } unless name.nil? || name.to_s.strip.empty?
        elsif choice.is_a?(String) || choice.is_a?(Symbol)
          case choice.to_s
          when "required", "any" then return { type: "any" }
          when "none" then return { type: "none" }
          when "auto" then return { type: "auto" }
          end
        end

        raise ClientError, "Cannot use tool_choice #{choice.inspect} because it is not a supported value. " \
                           "To fix, pass 'auto', 'required', 'any', 'none', or a hash with a non-empty :name (e.g. {name: 'calc'})."
      end

      # An explicit per-call opts[:endpoint] (tests/proxies) wins over the
      # instance endpoint; blank values are treated as absent so an empty
      # string never reaches the HTTP client.
      def resolve_endpoint(opts)
        ep = opts[:endpoint].to_s.strip
        return ep unless ep.empty?

        @endpoint
      end

      # Issue #810 item 5: caching is on when the provider supports it and the
      # caller has not explicitly disabled it (opts[:prompt_caching] == false).
      # Issue #886: support is the resolved profile's prompt_caching field
      # when a per-request capability set is supplied.
      def prompt_caching_enabled?(opts, caps = nil)
        supported = caps ? caps.prompt_caching : supports_prompt_caching?
        return false unless supported

        opts[:prompt_caching] != false
      end

      # Issue #827 item 1: detect the one 4xx shape that a payload change can
      # fix — a gateway/proxy endpoint that does not implement Anthropic's
      # `cache_control` field, rejecting the request while naming the field.
      # Tight on purpose: the surfaced 4xx message shape is exactly
      # "HTTP Request failed with code NNN: <body detail>" (client.rb
      # parse_json_response), the error must be permanent-class (transient
      # errors go through the transport retry budget), and the body must name
      # the offending field. Mid-stream errors, JSON parse failures and
      # unrelated 4xxs never match, so they keep failing loud instead of
      # silently dropping caching.
      def cache_control_rejected?(error)
        return false unless error.is_a?(ClientError) && !error.transient?

        error.message.match?(/\AHTTP Request failed with code 4\d\d: /m) && error.message.include?("cache_control")
      end

      # The fallback must be observable: an operator pointing a provider at a
      # caching-incapable gateway should learn from the log (or console
      # message) that every request costs one rejected attempt, rather than
      # silently eating a 4xx on every turn.
      def log_cache_control_fallback(error)
        detail = Rubik::Platform.safe_utf8(error.message.to_s)[0, 160]
        Rubik::Log.warn(:llm, "[rubik] endpoint rejected cache_control (#{detail}); retrying once without prompt caching")
      end

      # Stamp a single ephemeral cache breakpoint on the last content block of
      # the newest message. A plain-string body is promoted to a one-block
      # array; an array body gets the flag on its last block.
      def stamp_last_message_cache_control!(messages)
        last = messages.last
        return unless last.is_a?(Hash)

        content = last["content"]
        case content
        when Array
          return if content.empty?

          last_block = content.last
          last_block["cache_control"] = { "type" => "ephemeral" } if last_block.is_a?(Hash)
        when String
          return if content.empty?

          last["content"] = [{ "type" => "text", "text" => content, "cache_control" => { "type" => "ephemeral" } }]
        end
      end
    end
  end
end
