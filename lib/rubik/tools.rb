# frozen_string_literal: true

require_relative "text/fuzzy_matcher"
require_relative "text/truncator"
require_relative "tools/base"
require_relative "tools/output"
require_relative "tools/result"
require_relative "tools/registry"
require_relative "tools/builtins"
require_relative "tools/catalog"

module Rubik
  module Tools
    Truncator = Rubik::Text::Truncator
    FuzzyMatcher = Rubik::Text::FuzzyMatcher
  end
end
