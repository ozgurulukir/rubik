# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

# Issue #985 (dispatch): command-name lookup/registration/alias/exit/resume
# tokens route through Rubik::LLM::ProviderKey.normalize (Unicode trim +
# downcase, invalid UTF-8 counts as "") instead of bare ASCII
# strip/downcase, so NBSP-padded spellings dispatch like clean ones and
# invalid bytes never raise.
class TestDispatchIssueFixes985 < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_dispatch_985")
    @temp_home = Dir.mktmpdir("rubik_dispatch_985_home")
    @config = Rubik::Config.new(root_dir: @temp_dir, home_dir: @temp_home)
    @output = StringIO.new
    @shell = Rubik::REPL::Shell.new(config: @config, output: @output, root_dir: @temp_dir)
  end

  def teardown
    @shell&.stop
    remove_temp_dir(@temp_dir)
    remove_temp_dir(@temp_home)
  end

  def invalid_utf8
    "x\xFF".dup.force_encoding("UTF-8")
  end

  # ── CommandParser ────────────────────────────────────────────────────
  def test_parser_normalizes_nbsp_trailing_command_token
    parsed = Rubik::REPL::CommandParser.parse("!help\u00A0")
    assert_equal :command, parsed.type
    assert_equal "help", parsed.command_name

    assert_equal "help", Rubik::REPL::CommandParser.parse("!HELP\u00A0").command_name
  end

  def test_parser_invalid_utf8_command_name_yields_empty_name_without_raising
    parsed = Rubik::REPL::CommandParser.parse("!he\xFFlp".dup.force_encoding("UTF-8"))

    assert_equal :command, parsed.type
    assert_equal "", parsed.command_name
  end

  # ── Dispatch via execute_input / execute_command ─────────────────────
  def test_execute_input_nbsp_padded_command_reaches_handler
    @shell.execute_input("!help\u00A0")

    assert_includes @output.string, "Available commands:"
    refute_includes @output.string, "Unknown command"
  end

  def test_execute_command_normalizes_padded_name_before_lookup
    ran = false
    @shell.register_command("fakecmd985", description: "fake", custom: true, audience: :both) do |_args, ctx|
      ran = true
      ctx.out.puts "fake ran"
    end
    parsed = Struct.new(:command_name, :args, :raw).new("FAKECMD985\u00A0", [], "!FAKECMD985\u00A0")

    @shell.execute_command(parsed)

    assert ran, "padded/uppercased name must normalize before @commands lookup"
    assert_includes @output.string, "fake ran"
  end

  def test_execute_command_invalid_name_falls_to_unknown_without_raising
    parsed = Struct.new(:command_name, :args, :raw).new(invalid_utf8, [], "!#{invalid_utf8}")

    @shell.execute_command(parsed)

    assert_includes @output.string, "Unknown command:"
  end

  def test_execute_input_nbsp_padded_quit_takes_untracked_branch
    ran = false
    @shell.commands["quit"][:handler] = ->(_args, _ctx) { ran = true }

    @shell.execute_input("!quit\u00A0")

    assert ran, "untracked quit handler must still execute"
    assert_empty @shell.conversation_history
  end

  def test_execute_input_padded_alias_resolves_to_target
    @shell.register_command("aliastarget985", description: "fake", custom: true, audience: :both) do |_args, ctx|
      ctx.out.puts "alias target ran"
    end
    plugin_manager = Rubik::REPL::CommandContext.new(@shell).plugin_manager
    assert plugin_manager.register_alias("at985", "aliastarget985")

    @shell.execute_input("!AT985\u00A0")

    assert_includes @output.string, "alias target ran"
  end

  # ── Registration ─────────────────────────────────────────────────────
  def test_register_command_with_padded_name_then_lookup_and_unregister_hit
    @shell.register_command(" !PaddedCmd985\u00A0", description: "fake", custom: true, audience: :both) do |_args, ctx|
      ctx.out.puts "padded ran"
    end

    assert @shell.commands.key?("paddedcmd985"), "registration must store the normalized key"
    @shell.execute_input("!paddedcmd985")
    assert_includes @output.string, "padded ran"

    @shell.unregister_command("\u00A0!PADDEDCMD985 ")
    refute @shell.commands.key?("paddedcmd985"), "padded unregister must remove the normalized key"
  end

  # ── Plugin alias SSOT ────────────────────────────────────────────────
  def test_plugin_alias_resolves_nbsp_padded_input
    manager = Rubik::Plugin::Manager.new
    manager.register_alias("rt", "!test")

    assert_equal "test", manager.resolve_alias("\u00A0RT\u00A0")
    assert_equal "test", manager.resolve_alias(" !rt\u00A0")
    assert_equal "foo", manager.normalize_alias_key(" !Foo\u00A0")
    assert_equal "", manager.normalize_alias_key(invalid_utf8)
  end

  # ── Agent exec path ──────────────────────────────────────────────────
  def test_exec_repl_command_nbsp_padded_name_dispatches_like_clean
    tool = Rubik::Tools::ExecReplCommandTool.new(@shell)

    padded = tool.execute("command" => "!status\u00A0")

    refute_includes padded.to_s, "Unknown REPL command"
    refute_includes padded.to_s, "Notice: Please use native tool"
  end

  def test_exec_repl_command_nbsp_padded_quit_and_redirect_stay_blocked
    tool = Rubik::Tools::ExecReplCommandTool.new(@shell)

    assert_includes tool.execute("command" => "!quit\u00A0").to_s, "Blocked:"
    assert_includes tool.execute("command" => "!test\u00A0").to_s, "Notice: Please use native tool 'run_tests' directly"
  end

  # ── Resume intent ────────────────────────────────────────────────────
  def test_resume_intent_matches_nbsp_padded_phrases
    @shell.stash_resumable_turn!(fake_loop)

    assert @shell.resume_intent?("\u00A0devam et\u00A0")
    assert @shell.resume_intent?("continue\u00A0")
    assert @shell.resume_intent?("\u00A0Devam Et!!!\u00A0"), "trailing punctuation still strips after normalize"
    assert @shell.resume_intent?("sürdür…\u00A0")
    refute @shell.resume_intent?("\u00A0devam ediyoruz\u00A0")
  end

  def test_resume_intent_invalid_utf8_is_false_without_raising
    @shell.stash_resumable_turn!(fake_loop)

    refute @shell.resume_intent?(invalid_utf8)
    refute @shell.resume_intent?(nil)
  end

  # ── Interactive exit check ───────────────────────────────────────────
  def test_process_normal_line_nbsp_padded_exit_stops
    result = @shell.process_normal_line("\u00A0!exit\u00A0", [])

    assert_equal({ stop: true, buffer: [], delimiter: nil }, result)
  end

  # ── Synthesis ────────────────────────────────────────────────────────
  def test_synthesize_command_accepts_nbsp_padded_name
    tool = Rubik::Tools::SynthesizeCommandTool.new(@shell)
    res = tool.execute("name" => "\u00A0!MySynth985\u00A0",
                       "code" => "->(args, ctx) { ctx.out.puts 'synth ran' }",
                       "description" => "fake", "scope" => "session")

    assert_includes res.to_s, "Successfully synthesized and registered !mysynth985"
    assert @shell.commands.key?("mysynth985")

    @shell.execute_input("!mysynth985")
    assert_includes @output.string, "synth ran"
  end

  def test_unsynthesize_command_with_identical_nbsp_padded_spelling_deletes
    padded_name = "\u00A0!MySynth985\u00A0"
    Rubik::Tools::SynthesizeCommandTool.new(@shell).execute("name" => padded_name,
                                                            "code" => "->(args, ctx) { ctx.out.puts 'synth ran' }",
                                                            "description" => "fake", "scope" => "session")
    assert @shell.commands.key?("mysynth985")

    res = Rubik::Tools::UnsynthesizeTool.new(@shell).execute("name" => padded_name, "kind" => "command", "scope" => "session")

    assert_includes res.to_s, "Successfully deleted command '!mysynth985'"
    refute @shell.commands.key?("mysynth985")
  end

  def test_synthesize_command_invalid_name_refuses_without_raising
    tool = Rubik::Tools::SynthesizeCommandTool.new(@shell)
    res = tool.execute("name" => invalid_utf8, "code" => "->(args, ctx) {}",
                       "description" => "fake", "scope" => "session")

    assert_includes res.to_s, "Command name cannot be empty"
  end

  def test_synthesize_command_padded_builtin_name_still_blocked
    tool = Rubik::Tools::SynthesizeCommandTool.new(@shell)
    res = tool.execute("name" => "\u00A0HELP\u00A0", "code" => "->(args, ctx) {}",
                       "description" => "fake", "scope" => "session")

    assert_includes res.to_s, "Cannot overwrite reserved built-in command '!help'"
  end

  private

  def fake_loop
    obj = Object.new
    obj.define_singleton_method(:resume_turn!) do |_reason: nil, _on_step: nil|
      { ok: true, output: "resumed ok", steps: 1, tokens: { input: 1, output: 1 }, streamed: false }
    end
    obj.define_singleton_method(:step_count) { 1 }
    obj.define_singleton_method(:max_steps) { 10 }
    obj.define_singleton_method(:history) { [] }
    obj.define_singleton_method(:activity) { Rubik::Orchestrator::ActivityLog.new }
    obj.define_singleton_method(:buffer_manager) { nil }
    obj
  end
end
