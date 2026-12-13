# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

class TestNativeToolCallingAndRouter < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_proj")
    @temp_home = Dir.mktmpdir("rubik_home")
    @buffer_manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    @tool_reg = Rubik::Tools::Registry.build_default(buffer_manager: @buffer_manager, root_dir: @temp_dir)
  end

  def teardown
    FileUtils.remove_entry(@temp_dir)
    FileUtils.remove_entry(@temp_home)
  end

  def test_router_roles_and_tuning
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    config.set_model_spec(:fast, provider: "ollama", name: "qwen2.5-coder:7b")
    config.set_model_spec(:advanced, provider: "openai", name: "gpt-4o")
    router = Rubik::LLM::Router.new(config: config)

    fast_route = router.route(task_type: :fast)
    assert_equal :fast, fast_route[:role]
    assert_equal "qwen2.5-coder:7b", fast_route[:model]

    adv_route = router.route(task_type: :advanced)
    assert_equal :advanced, adv_route[:role]
    assert_equal "gpt-4o", adv_route[:model]

    auto_adv = router.route(task_type: :auto, prompt: "Refactor architecture and plan whole system")
    assert_equal :advanced, auto_adv[:role]

    auto_fast = router.route(task_type: :auto, prompt: "Fix syntax error on line 4")
    assert_equal :fast, auto_fast[:role]
  end

  # Issue #884: keyword classification matches whole words only — prompts
  # that merely contain a keyword as a substring ("explanation" ⊃ "plan",
  # "information" ⊃ "format", "checkpoint" ⊃ "check") stay :default, while
  # true positives and heavy-over-fast precedence are unchanged.
  def test_router_classify_prompt_matches_whole_words_only
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    config.set_model_spec(:fast, provider: "ollama", name: "fast-model")
    config.set_model_spec(:advanced, provider: "openai", name: "adv-model")
    config.set_model_spec(:default, provider: "ollama", name: "default-model")
    router = Rubik::LLM::Router.new(config: config)

    role_for = ->(prompt) { router.route(task_type: :auto, prompt: prompt)[:role] }

    assert_equal :default, role_for.call("explanation please")
    assert_equal :default, role_for.call("give me information")
    assert_equal :default, role_for.call("checkpoint the file")
    # Issue #896: inflections classify like their base, but a keyword buried
    # inside a longer word ("unplanned", "helperful") still stays :default.
    assert_equal :default, role_for.call("unplanned work")
    assert_equal :default, role_for.call("helperful output")
    assert_equal :advanced, role_for.call("planning the benchmarks and goals")
    assert_equal :advanced, role_for.call("my_plan for optimizing diagnoses")
    assert_equal :fast, role_for.call("formatted output, linting and quick checks")
    # Isolated one-word prompts pin each inflection on its own (no conjunctive
    # heavy+fast masking).
    assert_equal :advanced, role_for.call("my_plan")
    assert_equal :fast, role_for.call("diagnoses")
    assert_equal :advanced, role_for.call("benchmarks")
    assert_equal :fast, role_for.call("linting")

    assert_equal :advanced, role_for.call("please plan this refactor")
    assert_equal :advanced, role_for.call("PLAN the migration")
    assert_equal :advanced, role_for.call("re-plan the launch")
    assert_equal :fast, role_for.call("fix the syntax")
    assert_equal :fast, role_for.call("quick check, please")
    assert_equal :advanced, role_for.call("quick check and plan")
    assert_equal :default, role_for.call("")
  end

  def test_router_manual_mode
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    config.set_model_spec(:default, provider: "ollama", name: "default-model")
    config.set_model_spec(:advanced, provider: "openai", name: "gpt-4o")
    config.data["router"]["mode"] = "manual"
    router = Rubik::LLM::Router.new(config: config)

    routed = router.route(task_type: :auto, prompt: "Full architecture plan")
    assert_equal :default, routed[:role]
    assert_equal "default-model", routed[:model]
  end

  def test_orchestrator_native_tool_calling_flow
    native_mock_provider = Class.new(Rubik::LLM::BaseProvider) do
      def initialize
        super
        @called = false
      end

      def complete(_messages, opts = {})
        raise "Native tools schema should be passed" unless opts[:tools] && !opts[:tools].empty?

        if @called
          Rubik::LLM::Response.new(text: "Done", tool_calls: [])
        else
          @called = true
          Rubik::LLM::Response.new(
            text: "",
            tool_calls: [
              { "tool" => "write_file", "args" => { "path" => "native.rb", "content" => "NATIVE = true" } }
            ]
          )
        end
      end
    end.new

    # Plumbing test (native tool-calling transport, not maestro policy):
    # gate off via shell config — policy lives in test_maestro_gate.rb.
    gate_off_shell = Struct.new(:lsp_manager, :buffer_manager, :config, :snapshot_store, :context_index, :runtime_manager)
                           .new(nil, @buffer_manager, { "subagents" => { "maestro_gate" => false } }, nil, nil, nil)
    orchestrator = Rubik::Orchestrator::Loop.new(
      provider: native_mock_provider,
      tool_registry: @tool_reg,
      max_steps: 5,
      shell: gate_off_shell
    )

    res = orchestrator.run("Create native.rb file")
    assert res[:ok]
    assert @buffer_manager.dirty?
    assert_equal "NATIVE = true", @buffer_manager.read("native.rb")
  end

  def test_shell_model_set_and_route_commands
    output = StringIO.new
    cfg = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    shell = Rubik::REPL::Shell.new(config: cfg, buffer_manager: @buffer_manager, output: output)

    shell.execute_input("!model set fast ollama/fast-coder:3b")
    assert_includes output.string, "Set model role 'fast' to ollama/fast-coder:3b"

    output = StringIO.new
    shell.instance_variable_set(:@output, output)
    shell.execute_input("!model set advanced anthropic/claude-3-5-sonnet")
    assert_includes output.string, "Set model role 'advanced' to anthropic/claude-3-5-sonnet"

    output = StringIO.new
    shell.instance_variable_set(:@output, output)
    shell.execute_input("!model route manual")
    assert_includes output.string, "Router mode set to manual"

    output = StringIO.new
    shell.instance_variable_set(:@output, output)
    shell.execute_input("!model")
    assert_includes output.string, "Model Router Configuration (Mode: manual)"
    assert_includes output.string, "fast-coder:3b"
    assert_includes output.string, "claude-3-5-sonnet"
  end

  # Issue #588: router.mode fast/advanced are schema-valid but were silently
  # behaving as auto. They now map to the identically named forced role,
  # bypassing keyword classification.
  def test_router_forced_fast_and_advanced_modes
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    config.set_model_spec(:fast, provider: "ollama", name: "fast-model")
    config.set_model_spec(:advanced, provider: "openai", name: "adv-model")
    router = Rubik::LLM::Router.new(config: config)

    config.data["router"]["mode"] = "fast"
    routed = router.route(task_type: :auto, prompt: "Refactor architecture and plan whole system")
    assert_equal :fast, routed[:role]
    assert_equal "fast-model", routed[:model]

    config.data["router"]["mode"] = "advanced"
    routed = router.route(task_type: :auto, prompt: "Fix syntax error on line 4")
    assert_equal :advanced, routed[:role]
    assert_equal "adv-model", routed[:model]
  end
end
