# frozen_string_literal: true

require_relative "rubik/version"
require_relative "rubik/update_checker"
require_relative "rubik/errors"
require_relative "rubik/log"
require_relative "rubik/platform"
require_relative "rubik/shell_sync"
require_relative "rubik/concurrency"
require_relative "rubik/uris"
require_relative "rubik/events"
require_relative "rubik/config"
require_relative "rubik/composition_wiring"
require_relative "rubik/workspace/scratch_root"
require_relative "rubik/workspace/temp_dir_boundary"
require_relative "rubik/event_bus"
require_relative "rubik/repl"
require_relative "rubik/repl/terminal_guard"
require_relative "rubik/ui"
require_relative "rubik/buffer"
require_relative "rubik/session"
require_relative "rubik/context"
require_relative "rubik/storage"
require_relative "rubik/ast"
require_relative "rubik/llm"
require_relative "rubik/adapter"
require_relative "rubik/diagnostics"
require_relative "rubik/tools"
require_relative "rubik/orchestrator"
require_relative "rubik/repair"
require_relative "rubik/security"
require_relative "rubik/sandbox"
require_relative "rubik/plugin"
require_relative "rubik/benchmark"
require_relative "rubik/lsp"
require_relative "rubik/mcp"
require_relative "rubik/runtime"
require_relative "rubik/skills"
require_relative "rubik/prompt"
require_relative "rubik/kernel/record"
require_relative "rubik/kernel/dmesg"
require_relative "rubik/kernel/dispatcher"
require_relative "rubik/kernel/unit"
require_relative "rubik/kernel/init"
Rubik::CompositionWiring.configure!(
  loop_builder: ->(**kwargs) { Rubik::Orchestrator::Loop.new(**kwargs) },
  generic_adapter_factory: lambda { |lang, guard: nil, **options|
    Rubik::Adapter::GenericAdapter.new(lang, **options, guard: guard)
  }
)

module Rubik
  class << self
    attr_accessor :current_shell, :runtime_manager

    # Deprecated read bridge (review Öneri 4 sunset): resolves the runtime
    # manager from the ambient root. New code must go through the context:
    # the 'shell' coeffect (Rubik::Coeffects::SHELL) via ctx.require or
    # Manager#context. Warns once per process.
    def runtime
      warn_ambient_read_once
      runtime_manager || current_shell&.runtime_manager
    end

    private

    def warn_ambient_read_once
      return if defined?(@ambient_warned) && @ambient_warned

      @ambient_warned = true
      Rubik::Log.warn(:core, "[DEPRECATION] Rubik.runtime is deprecated (sunset). Inject the " \
                             "'shell' coeffect (Rubik::Coeffects::SHELL) or read the manager " \
                             "from the owning Shell instead.")
    end
  end
end
