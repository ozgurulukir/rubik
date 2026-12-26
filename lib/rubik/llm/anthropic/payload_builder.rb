# frozen_string_literal: true

require_relative "../provider"
require_relative "../client/errors"
require_relative "../../text/message_shapes"

module Rubik
  module LLM
    class AnthropicProvider < BaseProvider
      # Request payload, thinking, tool-choice, and cache-breakpoint seam
      # extracted from AnthropicProvider (issue #1246).
      class PayloadBuilder
        def initialize(formatter:, capabilities_for:, prompt_caching_enabled:,
                       assert_structured_output_supported:, response_schema_parts:)
          @formatter = formatter
          @capabilities_for = capabilities_for
          @prompt_caching_enabled = prompt_caching_enabled
          @assert_structured_output_supported = assert_structured_output_supported
          @response_schema_parts = response_schema_parts
        end

        def build(target_model, user_msgs, system_text, opts, stream: false, capabilities: nil)
          caps = capabilities || @capabilities_for.call(target_model, opts)
          max_tokens = (opts[:max_tokens] || opts[:max_output_tokens] || 1024).to_i
          caching = @prompt_caching_enabled.call(opts, caps)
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
          attach_tools!(payload, opts, caching)
          attach_tool_choice!(payload, opts, caps)
          attach_response_schema!(payload, opts, caps)

          # Incremental breakpoint on the newest turn so a retry reuses the
          # cached conversation prefix instead of re-billing full history.
          stamp_last_message_cache_control!(payload[:messages]) if caching

          attach_thinking!(payload, user_msgs, opts, caps, max_tokens)
          attach_temperature!(payload, opts)

          payload
        end

        def format_messages(messages, capabilities: nil)
          @formatter.format_messages(messages, capabilities: capabilities)
        end

        def format_tools(tools)
          @formatter.format_tools(tools)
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

        private

        def attach_tools!(payload, opts, caching)
          return unless opts[:tools] && !opts[:tools].empty?

          formatted_tools = format_tools(opts[:tools])
          return if formatted_tools.empty?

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

        # Issue #889: tool_choice control, sent only when the profile
        # supports it AND tools are present. Anthropic has no
        # parallel_tool_calls equivalent, so none is ever emitted. The
        # choice is validated whenever supplied (fail loud on bad values).
        def attach_tool_choice!(payload, opts, caps)
          return unless opts.key?(:tool_choice) && !opts[:tool_choice].nil?

          normalized_choice = anthropic_tool_choice(opts[:tool_choice])
          payload[:tool_choice] = normalized_choice if caps.tool_choice && payload[:tools] && !payload[:tools].empty?
        end

        # Issue #889: structured output via output_config.format (merged
        # here and in the thinking branch so effort/format coexist).
        def attach_response_schema!(payload, opts, caps)
          return unless opts[:response_schema]

          @assert_structured_output_supported.call(caps, opts)
          _name, schema, _strict = @response_schema_parts.call(opts[:response_schema])
          payload[:output_config] = (payload[:output_config] || {}).merge(format: { type: "json_schema", schema: schema })
        end

        def attach_thinking!(payload, user_msgs, opts, caps, max_tokens)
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
        end

        def attach_temperature!(payload, opts)
          if payload[:thinking]
            payload[:temperature] = 1.0 if opts.key?(:temperature)
          elsif opts.key?(:temperature)
            payload[:temperature] = opts[:temperature]
          end
        end
      end
    end
  end
end
