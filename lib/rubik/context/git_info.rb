# frozen_string_literal: true

require_relative "../git_info"

module Rubik
  module Context
    GitInfo = Rubik::GitInfo unless const_defined?(:GitInfo, false)
  end
end
