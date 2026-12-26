# frozen_string_literal: true

require_relative "llm/transient"
require_relative "llm/provider"
require_relative "llm/formatter"
require_relative "llm/chunk_assembler"
require_relative "text/conversation_rows"
require_relative "llm/token_estimator"
require_relative "llm/input_budget"
require_relative "llm/message_sanitizer"
require_relative "llm/client"
require_relative "llm/openai_compatible"
require_relative "llm/ollama"
require_relative "llm/openai"
require_relative "llm/anthropic"
require_relative "llm/registry"
require_relative "llm/router"

module Rubik
  module LLM
    # Compatibility aliases: implementations live under Rubik::Text (issue #1203).
    MessageShapes = Rubik::Text::MessageShapes
    ConversationRows = Rubik::Text::ConversationRows
  end
end
