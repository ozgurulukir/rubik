# frozen_string_literal: true

require "uri"
require_relative "../models_dev"
require_relative "../../llm/profiles"

module Rubik
  module Connect
    class Wizard
      # Step 1 of Connect::Wizard: provider selection across pinned presets,
      # custom endpoints, and the full models.dev catalog.
      class ProviderSelector
        CUSTOM_LABEL = "Custom endpoint"
        S_PROVIDER = "Choose a provider:"
        S_ALL_CATALOG = "All catalog providers:"

        def initialize(ui:, catalog:)
          @ui = ui
          @catalog = catalog
        end

        def select_provider
          choices = []
          lookup = {}
          ModelsDev::PINNED.each do |pin|
            entry = @catalog[pin[:catalog_id]].is_a?(Hash) ? @catalog[pin[:catalog_id]] : nil
            api = catalog_api_for(pin, entry)
            label = "#{pin[:label]}  ·  #{host_of(api)}"
            choices << label
            lookup[label] = { id: pin[:id], label: pin[:label], type: pin[:type], base_url: api,
                              catalog_id: pin[:catalog_id], catalog_entry: entry,
                              dialect: pin[:dialect], session_header: pin[:session_header] }.compact
          end
          choices << CUSTOM_LABEL
          lookup[CUSTOM_LABEL] = :custom

          compatible = ModelsDev.compatible_providers(@catalog)
          all_label = "All catalog (#{compatible.size})"
          if compatible.any?
            choices << all_label
            lookup[all_label] = :all
          end

          chosen = @ui.select(S_PROVIDER, choices, default: choices.first)
          return :cancelled unless chosen.is_a?(String)

          case lookup[chosen]
          when :custom then ask_custom_provider
          when :all then pick_from_catalog(compatible)
          else lookup[chosen]
          end
        end

        private

        # Online runs prefer the catalog's own api field (catalog updates win
        # over hardcoded bases); PINNED carries the offline fallback. Google's
        # catalog api is the native Gemini API rubik cannot speak, so that
        # pinned row opts out via use_catalog_api: false.
        def catalog_api_for(pin, entry)
          return pin[:api] if pin[:use_catalog_api] == false

          api = entry.is_a?(Hash) ? entry["api"] : nil
          api.is_a?(String) && !api.empty? ? api : pin[:api]
        end

        def ask_custom_provider
          # Re-ask on an unusable name like the other validated fields instead
          # of aborting the whole wizard with a misleading "cancelled" (#559).
          until (name = request_provider_name).is_a?(String) && !ModelsDev.provider_key(name).empty?
            return :cancelled unless name.is_a?(String)

            @ui.puts @ui.paint("⚠ Provider name must contain letters or digits", :error)
          end

          type = @ui.select("Type:", ["openai_compatible", "anthropic", "ollama"], default: "openai_compatible")
          return :cancelled unless type.is_a?(String)

          { id: ModelsDev.provider_key(name), label: name.strip, type: type,
            base_url: nil, catalog_id: nil, catalog_entry: nil }
        end

        def request_provider_name
          answer = @ui.ask("Provider name:")
          answer.is_a?(String) ? answer.strip : answer
        end

        def pick_from_catalog(compatible)
          choices = compatible.map { |p| "#{p[:name]} (#{p[:id]})" }
          lookup = compatible.zip(choices).to_h { |p, label| [label, p] }
          chosen = @ui.select(S_ALL_CATALOG, choices)
          return :cancelled unless chosen.is_a?(String)

          picked = lookup[chosen]
          # Issue #886: catalog providers whose id has a built-in profile
          # get its dialect written into the spec; unknown providers get
          # none and resolve by host, then generic.
          { id: ModelsDev.provider_key(picked[:id]), label: picked[:name], type: "openai_compatible",
            base_url: picked[:api], catalog_id: picked[:id], catalog_entry: picked[:entry],
            dialect: Rubik::LLM::Profiles.dialect_for_catalog_id(picked[:id]) }.compact
        end

        def host_of(url)
          URI.parse(url.to_s).host.to_s
        rescue URI::Error
          url.to_s
        end
      end
    end
  end
end
