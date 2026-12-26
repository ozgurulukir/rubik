# frozen_string_literal: true

require_relative "context/scanner"
require_relative "context/index"
require_relative "context/root_heuristics"
require_relative "git_info"
require_relative "repo_context_reader"

module Rubik
  module Context
    GitInfo = Rubik::GitInfo unless const_defined?(:GitInfo, false)
  end
end
