# frozen_string_literal: true

require_relative "../tool_call_id"

module Rubik
  class Config
    # Compatibility alias: implementation lives in Rubik::ToolCallId (issue #1202).
    ToolCallId = Rubik::ToolCallId
  end
end
