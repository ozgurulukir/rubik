# frozen_string_literal: true

require_relative "openai_compatible"

module Rubik
  module LLM
    class OpenAIProvider < OpenAICompatibleProvider
      def initialize(name: "openai", model: Profiles::DEFAULT_MODELS["openai"], api_key: nil, api_key_env: "OPENAI_API_KEY",
                     endpoint: "https://api.openai.com/v1/chat/completions", headers: {},
                     dialect: nil, capabilities: nil, capability_overrides: nil, catalog_capability_overrides: nil)
        super(
          name: name,
          endpoint: endpoint,
          api_key: api_key,
          api_key_env: api_key_env,
          headers: headers,
          model: model,
          default_context_limit: 128_000,
          dialect: dialect || "openai",
          capabilities: capabilities,
          capability_overrides: capability_overrides,
          catalog_capability_overrides: catalog_capability_overrides
        )
      end
    end
  end
end
