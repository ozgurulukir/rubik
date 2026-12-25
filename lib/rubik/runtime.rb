# frozen_string_literal: true

require_relative "runtime/kernel"
require_relative "runtime/synthesized_command_context"
require_relative "runtime/synthesized_tool_context"
require_relative "runtime/service_definition"
require_relative "service_registration"
require_relative "runtime/manifest_store"
require_relative "runtime/overlay_storage"
require_relative "runtime/discovery"
require_relative "runtime/diagnostic_engine"
require_relative "runtime/ast_service"
require_relative "runtime/index_service"
require_relative "runtime/loop_service"
require_relative "runtime/task_manager"

module Rubik
  module Runtime
    ServiceRegistration = Rubik::ServiceRegistration
  end
end
