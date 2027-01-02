# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/connect/prompt_ui"

class TestConnectPromptUI < Minitest::Test
  # IO double that records the terminal-mode calls made by the Reline-
  # independent console restore (issue #1025). tty? -> true so the cursor-
  # show sequence is emitted too.
  class ConsoleSpyIO < StringIO
    attr_reader :calls

    def initialize
      super
      @calls = []
    end

    def tty? = true

    def cooked!
      @calls << :cooked
    end

    def echo=(value)
      @calls << [:echo, value]
    end
  end

  class ExplodingPrompt
    def select(*_args, **_kwargs)
      raise ArgumentError, "prompt exploded"
    end
  end

  def setup
    @env_snapshot = snapshot_env("RUBIK_LOG_LEVEL")
    @adapter_snapshot = Rubik::UI::InterruptHandler.console_adapter
  end

  def teardown
    restore_env(@env_snapshot)
    Rubik::UI::InterruptHandler.console_adapter = @adapter_snapshot
  end

  # TTY-shaped spy: #mask exists (so PromptUI#secret routes to it like it
  # does on a real TTY::Prompt) and #select mirrors tty-prompt's own
  # 1-based default validation — a 0 default raises ConfigurationError,
  # exactly what the gem does on a real terminal.
  class TtySpy
    attr_reader :select_kwargs

    def initialize
      @select_kwargs = {}
    end

    def select(_question, choices, **kwargs)
      @select_kwargs = kwargs
      default = kwargs[:default]
      raise TTY::Prompt::ConfigurationError, "default index `#{default.inspect}` out of range" if !default.is_a?(Integer) || default < 1 || default > choices.size

      choices[default - 1]
    end

    def mask(_question, **_kwargs)
      "masked-secret"
    end

    def ask(question, **_kwargs)
      question.reverse
    end

    def yes?(_question, **_kwargs)
      true
    end
  end

  def test_select_default_is_one_based_for_real_tty_prompts
    spy = TtySpy.new
    ui = Rubik::Connect::PromptUI.new(input: StringIO.new, output: StringIO.new, prompt: spy)

    chosen = ui.select("Pick:", ["a", "b", "c"], default: "b")

    assert_equal "b", chosen
    assert_equal 2, spy.select_kwargs[:default], "tty-prompt defaults are 1-based"
  end

  def test_select_without_default_preselects_first
    spy = TtySpy.new
    ui = Rubik::Connect::PromptUI.new(input: StringIO.new, output: StringIO.new, prompt: spy)

    chosen = ui.select("Pick:", ["a", "b", "c"])

    assert_equal "a", chosen
    assert_equal 1, spy.select_kwargs[:default]
  end

  def test_secret_routes_to_mask_on_tty_shaped_targets
    spy = TtySpy.new
    ui = Rubik::Connect::PromptUI.new(input: StringIO.new, output: StringIO.new, prompt: spy)

    assert_equal "masked-secret", ui.secret("Key:")
  end

  def test_non_interactive_without_injected_prompt
    ui = Rubik::Connect::PromptUI.new(input: StringIO.new, output: StringIO.new)

    assert_equal :non_interactive, ui.select("Pick:", ["a"])
    assert_equal :non_interactive, ui.ask("Q:")
    assert_equal :non_interactive, ui.secret("K:")
    assert_equal :non_interactive, ui.yes?("Y?")
  end

  # Issue #1025: console restore must not depend on Reline — a shell-less
  # `rubik connect` still needs cooked mode, echo and a visible cursor.
  def test_restore_console_resets_io_independently_of_reline
    input = ConsoleSpyIO.new
    output = ConsoleSpyIO.new
    ui = Rubik::Connect::PromptUI.new(input: input, output: output, prompt: Object.new)

    ui.send(:restore_console)

    assert_includes input.calls, :cooked
    assert_includes input.calls, [:echo, true]
    assert_includes output.calls, :cooked
    assert_includes output.calls, [:echo, true]
    assert_includes output.string, "\e[?25h"
  end

  # Shell-less `rubik connect` registers a console-restore adapter in bin/rubik
  # before wizard prompts; PromptUI's restore_console must delegate to it so the
  # line editor state is reset in addition to the IO best-effort resets.
  def test_restore_console_delegates_to_registered_adapter
    require "rubik/repl/reline_adapter"
    resets = 0
    editor = Object.new
    editor.define_singleton_method(:reset_line) { resets += 1 }
    impl = Module.new
    impl.define_singleton_method(:line_editor) { editor }
    # Simulate the shell-less connect process before bin/rubik's registration.
    Rubik::UI::InterruptHandler.console_adapter = nil
    Rubik::REPL::RelineAdapter.register_if_unset(impl)

    input = ConsoleSpyIO.new
    output = ConsoleSpyIO.new
    ui = Rubik::Connect::PromptUI.new(input: input, output: output, prompt: Object.new)
    ui.send(:restore_console)

    assert_equal 1, resets
    assert_includes input.calls, :cooked
    assert_includes output.calls, [:echo, true]
  end

  # Issue #1025: an unexpected prompt error is a bug, not a user cancel —
  # it must surface at the normal log level, not only under RUBIK_DEBUG.
  def test_unexpected_prompt_error_is_logged_not_silently_swallowed
    ENV["RUBIK_LOG_LEVEL"] = "warn"
    ui = Rubik::Connect::PromptUI.new(input: StringIO.new, output: StringIO.new, prompt: ExplodingPrompt.new)

    captured = RubikTestStderrSafety.wrap(StringIO.new)
    result = RubikTestStderrSafety.swap(captured) do
      ui.select("Pick:", ["a"])
    end

    assert_equal :cancelled, result
    assert_includes captured.string, "[rubik] warn connect:"
    assert_includes captured.string, "prompt exploded"
  end
end
