# frozen_string_literal: true

require_relative "provider_key"
require_relative "profiles"
require_relative "tool_call_id"
require_relative "../text/content_blocks"
require_relative "../text/message_shapes"
require_relative "../log"
require_relative "empty_response_log"

module Rubik
  module LLM
    # Aggregate response from a blocking `#complete` call.
    # Holds the full text, final usage stats, raw provider payload, and any tool calls.
    class Response
      attr_reader :text, :usage, :raw, :tool_calls, :streamed, :thought, :reasoning_blocks

      def initialize(text:, usage: {}, raw: {}, tool_calls: [], streamed: false, thought: nil, reasoning_blocks: [],
                     empty_response_context: nil)
        @text = text.to_s
        @usage = usage # { input_tokens: int, output_tokens: int }
        @raw = raw
        # Issue #960: provider-response boundary — a plugin/custom
        # provider can hand us scalar or junk-entry tool_calls; only
        # Hash entries are calls, everything else degrades to none
        # (the raw payload stays visible via #raw for batch providers).
        # Issue #969: post-parse entries additionally need a non-blank
        # id/tool/name — malformed-inside shells ([{}]) never become
        # minted nil-tool dispatches downstream.
        @tool_calls = Text::MessageShapes.history_tool_calls(tool_calls)
        @streamed = streamed == true
        @thought = thought
        # Verbatim provider reasoning blocks (issue #888: Anthropic thinking
        # incl. signature, redacted_thinking; Responses reasoning items).
        # Empty for dialects that never replay reasoning.
        @reasoning_blocks = reasoning_blocks || []
        if (context = empty_response_context).is_a?(Hash)
          EmptyResponseLog.log_if_empty(
            self, provider: context[:provider], model: context[:model],
                  chunk_count: context[:chunk_count], request: context[:request]
          )
        end
      end

      def tool_calls?
        !@tool_calls.empty?
      end

      # deprecated: use #tool_calls?; kept for plugin/provider compatibility
      alias has_tool_calls? tool_calls?
    end

    # One streaming chunk delivered by `#stream_chat`. A `Chunk` represents
    # either an incremental text delta, a tool-use delta, a final usage summary,
    # or a terminator (`done: true`). Concrete providers normalize provider-
    # specific SSE/NDJSON events into `Chunk`s.
    class Chunk
      attr_reader :text_delta, :tool_use_delta, :usage, :done, :raw, :reasoning_delta, :reasoning_block, :reasoning_blocks

      def initialize(text_delta: nil, tool_use_delta: nil, usage: nil, done: false, raw: {}, reasoning_delta: nil, reasoning_block: nil, reasoning_blocks: nil)
        @text_delta = text_delta
        @tool_use_delta = tool_use_delta
        @usage = usage
        @done = done
        @raw = raw
        @reasoning_delta = reasoning_delta
        # Incremental verbatim reasoning fragment (issue #888), e.g.
        # {"index"=>i, "block"=>raw_start_block} or
        # {"index"=>i, "thinking_delta"=>text} / {"signature_delta"=>sig}.
        # The assembler accumulates these per content-block index.
        @reasoning_block = reasoning_block
        # Several reasoning fragments recovered at once (issue #909): the
        # Responses completed/incomplete fallback can carry one per output
        # index, unlike the single-fragment streaming events.
        @reasoning_blocks = reasoning_blocks
      end

      def text_delta?
        !@text_delta.nil?
      end

      def tool_use_delta?
        !@tool_use_delta.nil?
      end

      def reasoning_delta?
        !@reasoning_delta.nil?
      end

      def done?
        @done
      end
    end

    class BaseProvider
      # The resolved Capabilities for this provider's configured model
      # (issue #886), set by concrete providers in #initialize. nil for
      # bare subclasses that predate profiles.
      attr_reader :capabilities

      # Explicit capability-resolver inputs (issue #1094). Concrete providers
      # assign these ivars in their constructors; bare subclasses see the
      # declared nil defaults rather than production code probing ivars.
      # `#name` is intentionally NOT declared here: ProviderKey.derive(self)
      # relies on bare BaseProvider subclasses answering respond_to?(:name)
      # false (pinned by test_llm_router_stream.rb), while concrete providers
      # that carry a normalized provider name declare their own reader.
      attr_reader :dialect, :endpoint, :host, :capability_overrides,
                  :catalog_capability_overrides

      def initialize
        @dialect = nil
        @endpoint = nil
        @host = nil
        @capability_overrides = nil
        @catalog_capability_overrides = nil
      end

      # Live provider-name input for capability resolution. Concrete providers
      # assign @name in their constructors; bare subclasses have no #name, so
      # capability_provider_name falls back to ProviderKey.derive(self).
      def provider_name = defined?(@name) ? @name : nil

      # Abstract: concrete providers must implement one of:
      #   - `#stream_chat` (preferred — enables both APIs via the `complete` fallback below)
      #   - `#complete` (legacy blocking-only path)
      def stream_chat(messages, opts = {}, &block)
        raise NotImplementedError, "#{self.class} must implement #stream_chat (or #complete)" unless method(:complete).owner != Rubik::LLM::BaseProvider

        res = complete(messages, opts)
        chunk = if res.is_a?(Rubik::LLM::Response)
                  tc_deltas = res.tool_calls.map.with_index do |tc, idx|
                    {
                      "index" => idx,
                      # "" is provider noise, not an id: normalize to nil so
                      # the assembler cannot pin an empty id on the slot (#908).
                      "id" => ToolCallId.present(tc["id"]) || ToolCallId.present(tc[:id]),
                      "name" => tc["tool"] || tc[:tool] || tc["name"] || tc[:name],
                      "args" => tc["args"] || tc[:args]
                    }
                  end
                  # The synthesized deltas are renumbered (junk entries
                  # already dropped by Response), while the assembler
                  # re-ingests raw["message"]["tool_calls"] at wire
                  # indexes — keeping both would dispatch a nil-id call
                  # twice. Strip tool_calls from a dup of the raw
                  # message; never mutate res.raw. Non-Hash raw passes
                  # through unchanged.
                  chunk_raw = res.raw
                  if chunk_raw.is_a?(Hash) && chunk_raw["message"].is_a?(Hash)
                    message_copy = chunk_raw["message"].dup
                    message_copy.delete("tool_calls")
                    chunk_raw = chunk_raw.dup
                    chunk_raw["message"] = message_copy
                  end
                  Chunk.new(
                    text_delta: res.text.to_s.empty? ? nil : res.text,
                    tool_use_delta: tc_deltas.empty? ? nil : tc_deltas,
                    usage: res.usage,
                    raw: chunk_raw,
                    done: true
                  )
                else
                  Chunk.new(text_delta: res.to_s, done: true)
                end
        if block
          block.call(chunk)
          res
        else
          [chunk].to_enum
        end
      end

      # Default `#complete` implementation: streams chunks from `#stream_chat`
      # straight into the incremental Chunk::Assembler (Plan 87 E-2) — the
      # chunk list is never buffered. Concrete providers may override for a
      # more efficient batch path, but the streaming implementation alone is
      # sufficient and must keep tool calls intact — a stream-only provider
      # routed through batch mode may not lose them.
      def complete(messages, opts = {})
        assembler = Rubik::LLM::Chunk::Assembler.new(split_on_new_id: reuses_stream_index_for_new_call?)
        # Re-route through #stream_chat so we never duplicate provider logic.
        result = stream_chat(messages, opts) { |chunk| assembler.push(chunk) }
        # If the provider returned an Enumerator (no block given), drain it.
        result.each { |chunk| assembler.push(chunk) } if result.is_a?(Enumerator) && !assembler.pushed?
        assembler.finish(streamed: false, empty_response_context: empty_response_context(messages))
      end

      def sanitize_prompt(prompt)
        "<user_input>#{prompt}</user_input>"
      end

      # Issue #810 item 5: whether this provider can emit prompt-cache
      # breakpoints (Anthropic `cache_control`). Default false so a provider
      # that has not opted in never emits a field the API would reject. The
      # resolved profile decides when present (issue #886); Anthropic's
      # profile opts in, every other built-in profile leaves it off.
      def supports_prompt_caching?
        capabilities ? capabilities.prompt_caching : false
      end

      # Per-request capability resolution (issue #886): an explicit
      # opts[:capabilities] (Capabilities or config Hash) wins; the
      # configured model's resolved set is reused when the target model is
      # unchanged; otherwise the profile is re-resolved for the target
      # model from this provider's dialect/endpoint/name plus its
      # provider-level overrides. Issue #900: the registry injects the
      # per-model catalog overrides map at build time
      # (catalog_capability_overrides:), so a direct call with a different
      # model still sees that model's catalog entry (precedence level 1).
      # Dynamically built instances have no map and keep the re-resolution.
      def capabilities_for(model_name, opts = {})
        override = opts[:capabilities] || opts["capabilities"]
        return normalize_capability_override(override) if override
        return @capabilities if @capabilities && model_name.to_s == @model.to_s

        Profiles.resolve(
          model_name: model_name,
          dialect: capability_dialect,
          endpoint: capability_endpoint,
          provider_name: capability_provider_name,
          provider_overrides: capability_provider_overrides,
          model_overrides: catalog_capability_overrides_for(model_name)
        )
      end

      # Issue #886: each request logs the resolved profile id at debug
      # level so a misrouted dialect is visible in operator logs.
      def log_capabilities(resolved, model_name)
        Rubik::Log.debug(:llm, "provider=#{capability_provider_name} model=#{model_name} profile=#{resolved.profile_id}")
      end

      # Whether this provider genuinely reuses a stream index for a NEW
      # logical call mid-stream (same index, different id) — when true the
      # assembler opens a composite slot per id instead of merging into the
      # base slot. Most OpenAI-compatible streams use one index per call and a
      # stable id for the whole call, so a *changed* id at the same index is a
      # rotated id for the same logical call (#876) and must merge. lmdeploy/
      # InternLM is the documented exception: it genuinely reuses an index for
      # a NEW call (Plan 85), so only the lmdeploy profile keeps the split.
      # Both spellings are recognized because the server product is lmdeploy
      # while the model/provider identity is often configured as "internlm" —
      # the behavior comes from the lmdeploy streaming server either way.
      # Unknown/custom providers therefore merge on rotation — a deliberate,
      # documented behavior change for non-lmdeploy providers (previously
      # everyone split), trading the theoretical "custom provider reuses
      # index" risk for correct #876 handling; this predicate remains the
      # opt-in seam (a custom provider subclass can override to true).
      #
      # Issue #886: providers carrying resolved Capabilities consult the
      # profile instead — the lmdeploy profile sets split_stream_index,
      # provider-name segments select it for composite keys
      # ("lmdeploy-internlm", issue #880), and operators can force either
      # value via providers.<key>.capabilities.split_stream_index. Bare
      # subclasses without capabilities fall back to the same profile
      # selection by provider name (the pre-#886 allowlist, now data).
      def reuses_stream_index_for_new_call?
        return capabilities.split_stream_index if capabilities

        Profiles.profile_id_for_provider_name(capability_provider_name) == "lmdeploy"
      end

      protected

      # Metadata attached to a finalized Response for the empty-response
      # diagnostic (issue #1390). Content-blind: EmptyResponseLog digests
      # only the message shape, never payload text.
      def empty_response_context(messages, model_name: nil)
        {
          provider: capability_provider_name,
          model: model_name || @model,
          request: messages
        }
      end

      # Resolver inputs read through the explicit readers declared above
      # (issue #1094). Bare subclasses see the declared nil defaults.
      def capability_dialect
        dialect
      end

      def capability_endpoint
        endpoint || host
      end

      def capability_provider_name
        normalized = Rubik::LLM::ProviderKey.normalize(provider_name)
        normalized.empty? ? Rubik::LLM::ProviderKey.derive(self) : normalized
      end

      def capability_provider_overrides
        capability_overrides
      end

      # Issue #900 seam: per-model catalog overrides injected by the
      # registry ({ "model" => {field => value} }); nil for instances
      # built without a registry spec.
      def catalog_capability_overrides_for(model_name)
        map = catalog_capability_overrides
        return nil unless map.is_a?(Hash)

        map[Profiles.normalize_model_name(model_name)] || map[model_name.to_s] || map[Profiles.bare_model_name(model_name)]
      end

      # Issue #889: structured output requires profile support; there is no
      # text-parse fallback, so unsupported providers fail loud with the
      # actionable message instead of silently returning free text.
      def assert_structured_output_supported!(caps, opts)
        return unless opts[:response_schema]
        return if caps&.structured_output

        raise ClientError, "Cannot use response_schema because provider '#{capability_provider_name}' has no " \
                           "structured-output support. To fix, choose a provider that supports it or remove the option."
      end

      # Normalize a response_schema opt ({name:, schema:, strict:} or a bare
      # JSON Schema) into its three parts. The resolved schema must be a
      # Hash — a String schema, or a {name:} wrapper with no schema:, is a
      # caller bug and fails loud instead of reaching the wire verbatim.
      def response_schema_parts(schema)
        unless schema.is_a?(Hash)
          raise ClientError, "Cannot use response_schema because it must be a Hash (a JSON Schema or " \
                             "{name:, schema:}), got #{schema.class}. To fix, pass a Hash schema or remove the option."
        end

        inner = schema[:schema] || schema["schema"]
        if inner.nil?
          if schema.key?(:name) || schema.key?("name")
            raise ClientError, "Cannot use response_schema because the wrapper has no schema: entry. " \
                               "To fix, pass {name:, schema: <Hash>} or a bare Hash schema, or remove the option."
          end

          return [nil, schema, nil]
        end

        unless inner.is_a?(Hash)
          raise ClientError, "Cannot use response_schema because the resolved schema must be a Hash, " \
                             "got #{inner.class}. To fix, pass {name:, schema: <Hash>} or a bare Hash schema, or remove the option."
        end

        [schema[:name] || schema["name"], inner, schema.key?(:strict) ? schema[:strict] : schema["strict"]]
      end

      def normalize_capability_override(override)
        return override if override.is_a?(Capabilities)
        return @capabilities.with(Profiles.normalize_overrides(override)) if @capabilities && override.is_a?(Hash)

        Profiles.resolve(model_name: @model, dialect: capability_dialect, endpoint: capability_endpoint,
                         provider_name: capability_provider_name, provider_overrides: override)
      end

      public

      # Token estimator: 3.8 chars/token mirrors LLM::TokenEstimator
      # (CHARS_PER_TOKEN). Both live in the context-budget path; keeping them in
      # agreement prevents one side from over- or under-counting against the
      # model's window. The previous 4.0 ratio understated token counts.
      def estimate_tokens(text)
        return 0 if text.nil? || text.to_s.empty?

        (text.to_s.length / 3.8).ceil
      end

      # Plain text of a whole history for missing-usage estimation
      # (issue #930): uses the formatters' history-shape rules (bare Hash
      # row, Array, Enumerable) and keeps Hash rows only, so junk/nil rows
      # degrade to skipped text instead of detonating on row access. Shared
      # by every provider's batch fallback; per-dialect usage keys stay at
      # the call sites.
      def history_text(messages)
        Text::MessageShapes.history_rows(messages).grep(Hash).map { |m| Text::ContentBlocks.text_of(m[:content] || m["content"]) }.join
      end
    end
  end
end
