# frozen_string_literal: true

require_relative "provider"
require_relative "client"
require_relative "formatter"
require_relative "profiles"
require_relative "provider_key"
require_relative "../log"
require_relative "anthropic/payload_builder"
require_relative "anthropic/response_builder"
require_relative "anthropic/request_prep"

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
        prep = request_prep.prepare(messages, opts, stream: false)
        payload = prep.payload

        # Issue #882: the cache_control fallback below must run at most once.
        # The flag lives outside the begin block so `retry` cannot reset it;
        # without it, an endpoint that keeps naming `cache_control` in a 4xx
        # (echoed field name, or a rejection independent of the payload)
        # loops forever, flooding the log with one warn line per attempt.
        cache_fallback_used = false
        begin
          res_json = HTTPClient.post_json(
            prep.endpoint,
            headers: prep.headers,
            payload: payload,
            timeout: prep.timeout,
            open_timeout: prep.open_timeout,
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
          raise if cache_fallback_used || !prompt_caching_enabled?(opts, prep.caps)
          raise unless cache_control_rejected?(e)

          cache_fallback_used = true
          log_cache_control_fallback(e)
          payload = build_payload(prep.target_model, prep.user_msgs, prep.system_text, opts.merge(prompt_caching: false), stream: false, capabilities: prep.caps)
          retry
        end

        ResponseBuilder.build(
          res_json,
          prep.messages,
          estimate_tokens: method(:estimate_tokens),
          history_text: method(:history_text),
          empty_response_context: empty_response_context(prep.messages, model_name: prep.target_model)
        )
      end

      # Streaming variant. Yields Chunks. Without a block, returns an
      # Enumerator (via `to_enum`) so the caller can chain `.each`.
      def stream_chat(messages, opts = {}, &block)
        prep = request_prep.prepare(messages, opts, stream: true)
        return to_enum(:stream_chat, messages, opts) unless block

        payload = prep.payload

        # Issue #882: bound the cache_control fallback to one attempt, same
        # as #complete — see the flag comment there. Outside the begin block
        # so `retry` cannot reset it.
        cache_fallback_used = false
        begin
          HTTPClient.post_stream_json(
            prep.endpoint,
            headers: prep.headers,
            payload: payload,
            timeout: prep.timeout,
            open_timeout: prep.open_timeout,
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
          raise if cache_fallback_used || !prompt_caching_enabled?(opts, prep.caps)
          raise unless cache_control_rejected?(e)

          cache_fallback_used = true
          log_cache_control_fallback(e)
          payload = build_payload(prep.target_model, prep.user_msgs, prep.system_text, opts.merge(prompt_caching: false), stream: true, capabilities: prep.caps)
          retry
        end
      end

      private

      def payload_builder
        @payload_builder ||= PayloadBuilder.new(
          formatter: @formatter || AnthropicFormatter.new,
          capabilities_for: method(:capabilities_for),
          prompt_caching_enabled: method(:prompt_caching_enabled?),
          assert_structured_output_supported: method(:assert_structured_output_supported!),
          response_schema_parts: method(:response_schema_parts)
        )
      end

      def request_prep
        @request_prep ||= RequestPrep.new(
          model: @model,
          endpoint: @endpoint,
          headers: @headers || {},
          resolve_api_key: method(:resolve_api_key),
          capabilities_for: method(:capabilities_for),
          log_capabilities: method(:log_capabilities),
          build_payload: method(:build_payload)
        )
      end

      def build_payload(target_model, user_msgs, system_text, opts, stream: false, capabilities: nil)
        payload_builder.build(target_model, user_msgs, system_text, opts, stream: stream, capabilities: capabilities)
      end

      def format_messages(messages, capabilities: nil)
        payload_builder.format_messages(messages, capabilities: capabilities)
      end

      def reasoning_replayable?(messages)
        payload_builder.reasoning_replayable?(messages)
      end

      def format_tools(tools)
        payload_builder.format_tools(tools)
      end

      def anthropic_tool_choice(choice)
        payload_builder.anthropic_tool_choice(choice)
      end

      def resolve_endpoint(opts)
        request_prep.resolve_endpoint(opts)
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

      def stamp_last_message_cache_control!(messages)
        payload_builder.stamp_last_message_cache_control!(messages)
      end
    end
  end
end
