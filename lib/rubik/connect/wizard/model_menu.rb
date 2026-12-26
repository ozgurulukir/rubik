# frozen_string_literal: true

require_relative "../models_dev"
require_relative "../../ui/capability"

module Rubik
  module Connect
    class Wizard
      # Step 4 of Connect::Wizard: model menu construction (live probe list
      # with catalog annotation, Ollama /api/tags fetch, and manual entry).
      class ModelMenu
        MANUAL_MODEL_LABEL = "✎ Enter manually"
        S_MODEL = "Pick a model (recommended first):"

        def initialize(ui:, probe:, catalog:, note: nil)
          @ui = ui
          @probe = probe
          @catalog = catalog
          @note = note
        end

        def ask_model(plan)
          menu = build_model_menu(plan)
          chosen = @ui.select(S_MODEL, menu[:choices], default: menu[:default])
          return :cancelled unless chosen.is_a?(String)

          if chosen == MANUAL_MODEL_LABEL
            name = @ui.ask("Model name:")
            return :cancelled unless name.is_a?(String) && !name.strip.empty?

            limit = @ui.ask("Context limit (tokens):", default: ModelsDev::DEFAULT_CONTEXT_LIMIT.to_s)
            return :cancelled unless limit.is_a?(String)

            plan[:model] = { name: name.strip, context_limit: parse_limit(limit) || ModelsDev::DEFAULT_CONTEXT_LIMIT,
                             output_limit: nil, tool_call: nil }
          else
            picked = menu[:lookup][chosen]
            # Issue #886: carry the catalog's per-model facts (output limit,
            # explicit tool_call) into the plan; build_spec writes them as
            # max_output_tokens / capabilities.tool_native.
            plan[:model] = { name: picked[:id], context_limit: picked[:context_limit] || ModelsDev::DEFAULT_CONTEXT_LIMIT,
                             output_limit: picked[:output_limit], tool_call: picked[:tool_call] }
          end
          plan
        end

        private

        # "200k" / "1M" suffixes are how users type context windows; bare
        # integers pass through, junk returns nil (caller falls back to the
        # default limit).
        def parse_limit(raw)
          match = raw.to_s.strip.downcase.match(/\A(\d+(?:\.\d+)?)\s*(k|m)?\z/)
          return nil unless match

          value = match[1].to_f
          value *= 1000 if match[2] == "k"
          value *= 1_000_000 if match[2] == "m"
          value.to_i.positive? ? value.to_i : nil
        end

        # Live model ids from the probes win (they are what the endpoint
        # actually serves); the catalog list is the fallback, annotated with
        # context limits and tool support. Manual entry is always available —
        # it is the whole flow when catalog AND live listing are absent. For
        # ollama the /api/tags listing doubles as the liveness probe and is
        # fetched here (there is no credential step to hang it on).
        def build_model_menu(plan)
          lookup = {}
          fetch_live_models(plan)
          live = plan[:live_models].is_a?(Array) && plan[:live_models].any?
          catalog_models = ModelsDev.models_for(@catalog, plan[:catalog_id])
          if live
            by_id = catalog_models.to_h { |m| [m[:id], m] }
            live_entries = plan[:live_models].map { |id| by_id[id.to_s] || { id: id.to_s, context_limit: nil, tool_call: nil } }
            live_entries.each do |m|
              safe_id = Rubik::UI::Capability.strip_ansi(m[:id].to_s)
              label = m[:context_limit] ? "#{safe_id} · #{compact_ctx(m[:context_limit])}#{' · tools' if m[:tool_call]}" : safe_id
              lookup[label] = m
            end
            recommended = ModelsDev.default_model(live_entries.select { |m| m[:context_limit] }) || live_entries.first
          else
            catalog_models.each do |m|
              safe_id = Rubik::UI::Capability.strip_ansi(m[:id].to_s)
              label = "#{safe_id} · #{compact_ctx(m[:context_limit])}#{' · tools' if m[:tool_call]}"
              lookup[label] = m
            end
            recommended = ModelsDev.default_model(catalog_models)
          end
          lookup[MANUAL_MODEL_LABEL] = nil
          # The pre-highlighted choice: best catalog-matched live model (or
          # first live id), or the catalog's recommended model mapped back to
          # its label.
          default_label = recommended && lookup.key(recommended) ? lookup.key(recommended).to_s : MANUAL_MODEL_LABEL
          { choices: lookup.keys, lookup: lookup, default: default_label }
        end

        def fetch_live_models(plan)
          return unless plan[:type] == "ollama"

          result = @ui.spinner("Fetching Ollama models…") { @probe.ollama(plan[:base_url]) }
          if result[:ok]
            plan[:live_models] = result[:models]
          else
            @note&.call(result[:note].to_s)
          end
        end

        def compact_ctx(limit)
          return "?" if limit.nil?

          "#{(limit.to_f / 1000).round}k"
        end
      end
    end
  end
end
