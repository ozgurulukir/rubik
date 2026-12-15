# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

# Issue #990: the agent exec path must resolve plugin aliases before
# the session-control / redirect / nested / audience checks, exactly
# like the human dispatch path (REPL::InputExecution#execute_command)
# — an alias to "quit" must be refused like the direct spelling.
# Also pins the #991 exec.rb slice: invalid UTF-8 refuses cleanly
# instead of raising before the normalized checks.
class TestExecAliasIssue990 < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_exec_alias_990")
    @temp_home = Dir.mktmpdir("rubik_exec_alias_990_home")
    @config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    @output = StringIO.new
    @shell = Rubik::REPL::Shell.new(config: @config, output: @output, root_dir: @temp_dir)
    @tool = Rubik::Tools::ExecReplCommandTool.new(@shell)
    @plugin_manager = Rubik::REPL::CommandContext.new(@shell).plugin_manager
    @quit_ran = false
    @shell.commands["quit"][:handler] = ->(_args, _ctx) { @quit_ran = true }
  end

  def teardown
    @shell&.stop
    remove_temp_dir(@temp_dir)
    remove_temp_dir(@temp_home)
  end

  def test_alias_to_quit_is_blocked_and_handler_never_runs
    assert @plugin_manager.register_alias("status", "quit")

    direct = @tool.execute("command" => "!quit")
    via_alias = @tool.execute("command" => "!status")

    assert_includes direct.to_s, "Blocked: '!quit'"
    assert_equal direct.to_s, via_alias.to_s, "alias spelling must be refused exactly like the direct spelling"
    refute @quit_ran, "quit handler must not run through the agent alias path"
  end

  def test_alias_chain_to_quit_is_blocked
    assert @plugin_manager.register_alias("q990", "quit")
    assert @plugin_manager.register_alias("qq990", "q990")

    assert_includes @tool.execute("command" => "!qq990").to_s, "Blocked: '!quit'"
    refute @quit_ran
  end

  def test_padded_alias_spelling_to_quit_is_blocked
    assert @plugin_manager.register_alias("status", "quit")

    assert_includes @tool.execute("command" => "!STATUS\u00A0").to_s, "Blocked: '!quit'"
    refute @quit_ran
  end

  def test_alias_to_redirect_target_gets_redirect_notice
    assert @plugin_manager.register_alias("mytest990", "test")

    result = @tool.execute("command" => "!mytest990")

    assert_includes result.to_s, "Notice: Please use native tool 'run_tests' directly"
  end

  def test_alias_to_human_only_command_gets_reserved_notice
    assert @plugin_manager.register_alias("myprov990", "provider")
    assert_equal :human, @shell.commands["provider"][:audience]

    result = @tool.execute("command" => "!myprov990")

    assert_includes result.to_s, "Notice: '!provider' is reserved for the human operator"
  end

  def test_alias_to_plan_is_blocked_as_nested
    assert @plugin_manager.register_alias("myplan990", "plan")

    result = @tool.execute("command" => "!myplan990 something")

    assert_includes result.to_s, "Nested !myplan990 invocation inside tool call is blocked."
  end

  def test_alias_to_agent_command_still_runs
    @shell.register_command("fakeboth990", description: "fake", custom: true, audience: :both) do |_args, ctx|
      ctx.out.puts "fake ran"
    end
    assert @plugin_manager.register_alias("fb990", "fakeboth990")

    result = @tool.execute("command" => "!fb990")

    assert_includes result.to_s, "fake ran"
  end

  def test_alias_to_unknown_target_reports_resolved_name
    assert @plugin_manager.register_alias("ghost990", "nosuchcmd990")

    result = @tool.execute("command" => "!ghost990")

    assert_includes result.to_s, "Unknown REPL command '!nosuchcmd990'"
  end

  def test_invalid_utf8_command_refuses_without_raising
    invalid = "!st\xFFtus".dup.force_encoding("UTF-8")

    result = @tool.execute("command" => invalid)

    assert_includes result.to_s, "No command provided."
  end

  def test_shell_without_command_context_seam_keeps_unresolved_spelling
    ran = []
    fake_meta = { audience: :both, description: "fake" }
    fake = Object.new
    fake.define_singleton_method(:commands) { { "fakecmd" => fake_meta } }
    fake.define_singleton_method(:capture_output) do |&blk|
      blk.call
      "fake output"
    end
    fake.define_singleton_method(:execute_input) do |cmd|
      ran << cmd
      nil
    end
    tool = Rubik::Tools::ExecReplCommandTool.new(fake)

    assert_includes tool.execute("command" => "!fakecmd").to_s, "fake output"
    assert_equal ["!fakecmd"], ran
  end

  def test_nil_plugin_manager_falls_through_to_command_context_alias
    assert @plugin_manager.register_alias("status990", "quit")
    manager = @plugin_manager
    ran = []
    ctx = Object.new
    ctx.define_singleton_method(:plugin_manager) { manager }
    fake = Object.new
    fake.define_singleton_method(:plugin_manager) { nil }
    fake.define_singleton_method(:command_context) { ctx }
    fake.define_singleton_method(:commands) { { "quit" => { audience: :both, description: "fake" } } }
    fake.define_singleton_method(:execute_input) { |cmd| ran << cmd }
    tool = Rubik::Tools::ExecReplCommandTool.new(fake)

    direct = tool.execute("command" => "!quit")
    via_alias = tool.execute("command" => "!status990")

    assert_includes direct.to_s, "Blocked: '!quit'"
    assert_equal direct.to_s, via_alias.to_s, "alias must resolve via command_context when plugin_manager is nil"
    assert_empty ran, "quit handler must not run through the agent alias path"
  end
end
