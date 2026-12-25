# frozen_string_literal: true

require_relative "../config/tool_call_id"

module Rubik
  module LLM
    # Compatibility alias: implementation lives in Rubik::Config::ToolCallId (issue #1187).
    ToolCallId = Rubik::Config::ToolCallId
  end
end
