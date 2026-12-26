# frozen_string_literal: true

require_relative "../text/history_window"

module Rubik
  module LLM
    # Compatibility alias: implementation lives in Rubik::Text::HistoryWindow (issue #1211).
    HistoryWindow = Rubik::Text::HistoryWindow
  end
end
