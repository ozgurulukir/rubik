# frozen_string_literal: true

require_relative "../text/message_sanitizer"

module Rubik
  module LLM
    # Compatibility alias: implementation lives in Rubik::Text::MessageSanitizer (issue #1211).
    MessageSanitizer = Rubik::Text::MessageSanitizer
  end
end
