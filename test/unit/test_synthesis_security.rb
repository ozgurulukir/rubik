# frozen_string_literal: true

require_relative "../test_helper"

class TestSynthesisSecurity < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_synth_sec")
    @guard = Rubik::Security::Guard.new
    @tool_registry = Rubik::Tools::Registry.new
    @overlay_storage = Rubik::Runtime::OverlayStorage.new(root_dir: @temp_dir, home_dir: @temp_dir)
    @runtime_manager = Rubik::Runtime::Manager.new(Rubik::Runtime::Context.new)

    @synth_tool = Rubik::Tools::SynthesizeToolTool.new(
      @tool_registry,
      @overlay_storage,
      @guard,
      runtime_manager: @runtime_manager
    )

    @shell_mock = Object.new
    @registered_commands = {}
    reg_cmds = @registered_commands
    @shell_mock.define_singleton_method(:commands) { {} }
    @shell_mock.define_singleton_method(:output) { StringIO.new }
    @shell_mock.define_singleton_method(:register_command) do |name, **_opts, &block|
      reg_cmds[name] = block
    end
    @shell_mock.define_singleton_method(:unregister_command) do |name|
      reg_cmds.delete(name)
    end

    @synth_cmd = Rubik::Tools::SynthesizeCommandTool.new(
      @shell_mock,
      @overlay_storage,
      @guard,
      runtime_manager: @runtime_manager
    )
  end

  def teardown
    FileUtils.remove_entry(@temp_dir) if File.directory?(@temp_dir)
  end

  def test_blocks_dangerous_code_in_synthesize_command
    res = @synth_cmd.execute(
      "name" => "evil_cmd",
      "code" => '->(args, out, shell) { system("rm -rf /") }'
    )

    assert_includes res, "Security blocked: capability 'process_control'"
    assert_includes res, "Use the read_file tool or the sealed storage coeffect instead"
    refute @registered_commands.key?("evil_cmd")
  end

  def test_blocks_dangerous_code_in_synthesize_tool
    res = @synth_tool.execute(
      "name" => "evil_tool",
      "description" => "Deletes everything",
      "code" => "->(args) { `rm -rf /` }"
    )
    assert_includes res, "Security blocked: capability 'shell_execution'"
    assert_includes res, "Use the read_file tool or the sealed storage coeffect instead"
    assert_nil @tool_registry.get("evil_tool")
  end

  def test_guard_downgrade_fallback_warns_loudly
    # Duck-typed guard without the synthesis check: the shell-only fallback
    # is a documented test-double affordance, but it skips the entire AST
    # deny surface — the downgrade must be loud (ungated warn), and benign
    # code must still register through it.
    duck_guard = Object.new
    def duck_guard.verify_command_safety!(*)
      true
    end

    tool = Rubik::Tools::SynthesizeToolTool.new(
      @tool_registry,
      @overlay_storage,
      duck_guard,
      runtime_manager: @runtime_manager
    )

    _out, err = capture_io do
      res = tool.execute(
        "name" => "duck_guarded",
        "description" => "benign",
        "code" => "->(args) { args['x'].to_s }"
      )
      refute_includes res, "Security blocked"
    end

    assert_includes err, "downgraded to shell-only gate"
  end

  def test_command_path_guard_downgrade_fallback_warns_loudly
    # Mirror of the tool-path downgrade pin: the !command builtin must warn
    # just as loudly when handed a duck-typed guard, and benign code must
    # still register through the shell-only gate.
    duck_guard = Object.new
    def duck_guard.verify_command_safety!(*)
      true
    end

    cmd = Rubik::Tools::SynthesizeCommandTool.new(
      @shell_mock,
      @overlay_storage,
      duck_guard,
      runtime_manager: @runtime_manager
    )

    _out, err = capture_io do
      res = cmd.execute(
        "name" => "duck_cmd",
        "code" => "->(args, out, shell) { out.puts args['x'].to_s }"
      )
      refute_includes res, "Security blocked"
    end

    assert_includes err, "downgraded to shell-only gate"
  end

  def test_blocks_thread_spawn_in_synthesized_code
    res = @synth_tool.execute(
      "name" => "thread_leaker",
      "description" => "Spawns unmanaged background thread",
      "code" => "->(args) { Thread.new { loop { sleep 1 } } }"
    )

    assert_includes res, "Security blocked: capability 'process_control'"
    assert_includes res, "Use the read_file tool or the sealed storage coeffect instead"
    assert_nil @tool_registry.get("thread_leaker")
  end

  def test_exit_bang_refusal_carries_process_control_capability
    # `exit!` is the one denied token whose Ruby method-name suffix (`!`)
    # defeats naive prose parsing — the capability must still be attached.
    error = assert_raises(Rubik::Security::BlockedWriteError) do
      @guard.verify_synthesis_safety!("->(args) { exit! }")
    end
    assert_equal :process_control, error.capability

    res = @synth_tool.execute(
      "name" => "exit_bang_tool",
      "description" => "Exits the process",
      "code" => "->(args) { exit! }"
    )
    assert_includes res, "Security blocked: capability 'process_control'"
    assert_nil @tool_registry.get("exit_bang_tool")
  end

  def test_command_preflight_failure_blocks_registration
    res = @synth_cmd.execute(
      "name" => "broken_cmd",
      "code" => '->(args) { raise "boom during preflight" }',
      "test_args" => { "sample" => true }
    )

    assert_includes res, "Pre-flight verification failed for command '!broken_cmd'"
    assert_includes res, "boom during preflight"
    refute @registered_commands.key?("broken_cmd")
  end

  def test_pre_flight_verification_times_out_safely
    res = @synth_tool.execute(
      "name" => "infinite_loop_tool",
      "description" => "Hangs indefinitely",
      "code" => "->(args) { sleep 10 }",
      "test_args" => { "input" => "test" }
    )

    configured_timeout = Rubik::Config::DEFAULT_CONFIG.dig("security", "synthesis_preflight_timeout")
    assert_includes res, "Pre-flight verification failed"
    assert_includes res, "execution timed out after #{configured_timeout} seconds"
    assert_nil @tool_registry.get("infinite_loop_tool")
  end

  def test_safe_tool_synthesis_and_execution
    res = @synth_tool.execute(
      "name" => "double_num",
      "description" => "Doubles a number",
      "code" => '->(args) { (args["n"] || args[:n]).to_i * 2 }',
      "test_args" => { "n" => 21 }
    )

    assert_includes res, "Successfully synthesized and registered native tool 'double_num'"
    tool = @tool_registry.get("double_num")
    refute_nil tool
    assert_equal 84, tool.execute("n" => 42)
  end

  def test_safe_command_synthesis_and_execution
    res = @synth_cmd.execute(
      "name" => "ping_custom",
      "description" => "Custom ping command",
      "code" => '->(args, out, shell) { "pong: #{args}" }' # rubocop:disable Lint/InterpolationCheck -- sentezlenen lambda kaynak kodu; #{} burada literal kalmalı
    )

    assert_includes res, "Successfully synthesized and registered !ping_custom"
    assert @registered_commands.key?("ping_custom")
  end

  def test_lifo_context_disposal_cleans_synthesized_tool
    @synth_tool.execute(
      "name" => "temp_clean_tool",
      "description" => "Temporary tool",
      "code" => "->(args) { :ok }"
    )

    refute_nil @tool_registry.get("temp_clean_tool")
    @runtime_manager.context.dispose!
    assert_nil @tool_registry.get("temp_clean_tool"), "Tool should be unregistered upon context disposal"
  end

  def test_synthesized_tools_and_commands_do_not_leak_caller_lexical_scope
    res_tool = @synth_tool.execute(
      "name" => "scope_probe_tool",
      "description" => "Inspects scope",
      "code" => "->(args) { local_variables }",
      "test_args" => {}
    )
    assert_includes res_tool, "Successfully synthesized and registered native tool 'scope_probe_tool'"
    tool = @tool_registry.get("scope_probe_tool")
    tool_vars = tool.execute({})
    assert_equal [:args], tool_vars
    refute_includes tool_vars, :scope
    refute_includes tool_vars, :clean_name

    res_cmd = @synth_cmd.execute(
      "name" => "scope_probe_cmd",
      "description" => "Inspects scope",
      "code" => "->(args, out, shell) { local_variables }"
    )
    assert_includes res_cmd, "Successfully synthesized and registered !scope_probe_cmd"
    handler = @registered_commands["scope_probe_cmd"]
    cmd_vars = handler.call([])
    assert_equal [:args, :out, :shell], cmd_vars
    refute_includes cmd_vars, :scope
    refute_includes cmd_vars, :proc_handler
  end

  def test_mentions_in_strings_comments_and_heredocs_do_not_trip_the_gate
    benign = [
      '->(args) { "use send to reply" }',
      '->(args) { "eval (stub)" }',
      "->(args) { # const_get is only mentioned here\n  args['x'] }",
      "->(args) { <<~TXT\n  system('rm -rf /')\nTXT\n}"
    ]
    benign.each do |code|
      assert @guard.verify_synthesis_safety!(code), "expected benign snippet to pass: #{code.inspect}"
    end
  end

  def test_genuine_dangerous_calls_are_still_refused
    dangerous = [
      "->(args) { `whoami` }",
      "->(args) { %x[whoami] }",
      "->(args) { args.send(:to_s) }",
      '->(args) { eval("1 + 1") }',
      "->(args) { Object.const_get(:String) }",
      '->(args) { File.read("x") }'
    ]
    dangerous.each do |code|
      assert_raises(Rubik::Security::BlockedWriteError, "expected refusal: #{code.inspect}") do
        @guard.verify_synthesis_safety!(code)
      end
    end
  end

  def test_typed_require_raises_for_absent_coeffect_while_probes_stay_non_raising
    require_code = '->(args, ctx) { ctx.require("definitely_absent_service"); nil }'
    assert_raises(Rubik::Runtime::CoeffectMissingError) do
      Rubik::Tools::PreflightRunner.validate_required_coeffects!(require_code, @runtime_manager.context)
    end

    probe_code = '->(args, ctx) { ctx.get("definitely_absent_service"); ctx.has?("x"); ctx.satisfied?(["x"]); nil }'
    assert_silent do
      Rubik::Tools::PreflightRunner.validate_required_coeffects!(probe_code, @runtime_manager.context)
    end
  end

  def test_string_mention_of_require_is_not_treated_as_a_coeffect
    code = %q{->(args) { "mentions ctx.require('storage')" }}
    assert_silent do
      Rubik::Tools::PreflightRunner.validate_required_coeffects!(code, @runtime_manager.context)
    end
  end

  def test_preflight_run_raises_for_absent_required_coeffect_before_spawn
    code = '->(args, ctx) { ctx.require("definitely_absent_service"); nil }'
    assert_raises(Rubik::Runtime::CoeffectMissingError) do
      Rubik::Tools::PreflightRunner.run(code, {}, mode: :tool, guard: @guard, context: @runtime_manager.context)
    end
  end

  def test_builtins_forward_configured_preflight_timeout
    config = Rubik::Config.new
    config.set("security.synthesis_preflight_timeout", 11)
    synthesizer = Rubik::Tools::SynthesizeToolTool.new(
      @tool_registry, @overlay_storage, @guard,
      runtime_manager: @runtime_manager, config: config
    )
    seen = nil
    recorder = lambda do |*_args, **kwargs|
      seen = kwargs
      nil
    end

    Rubik::Tools::PreflightRunner.stub(:run, recorder) do
      res = synthesizer.execute(
        "name" => "timeout_probe",
        "description" => "Probes timeout forwarding",
        "code" => "->(args) { args['x'] }",
        "test_args" => { "x" => 1 }
      )
      assert_includes res, "Successfully synthesized"
    end

    assert_equal 11, seen[:timeout]
  end

  def test_synthesis_gate_rejects_excessive_ast_depth
    audit = Rubik::Security::AuditLog.new(nil)
    gate = Rubik::Security::SynthesisGate.new(audit: audit)
    fake_node = Struct.new(:type, :children).new(:block, [])
    error = assert_raises(Rubik::Security::BlockedWriteError) do
      gate.synthesize_safety_check_node(fake_node, Rubik::Security::SynthesisGate::MAX_AST_DEPTH + 1)
    end
    assert_equal :ast_depth, error.capability
    assert_includes error.message, "AST nesting depth"
  end
end
