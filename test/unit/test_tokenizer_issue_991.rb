# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "tmpdir"

# Issue #991 residuals: (a) tokenizer NBSP — a leading-NBSP line
# classifies as a command and an NBSP between command name and args
# splits like ASCII whitespace; (b) minor note B — the Unicode trim
# leaf now trims NUL edges like Ruby's String#strip always did, so
# NUL-padded scalars/commands parse like their pre-#985 spellings;
# (c) subagents.rb split — renderers live in SubagentsRender.
class TestTokenizerIssue991 < Minitest::Test
  def parse(text)
    Rubik::REPL::CommandParser.parse(text)
  end

  # ── Tokenizer NBSP ───────────────────────────────────────────────────
  def test_leading_nbsp_bang_line_classifies_as_command
    parsed = parse("\u00A0!help")

    assert_equal :command, parsed.type
    assert_equal "help", parsed.command_name
  end

  def test_nbsp_between_name_and_args_splits_token
    parsed = parse("!help\u00A0status")

    assert_equal :command, parsed.type
    assert_equal "help", parsed.command_name
    assert_equal ["status"], parsed.args
  end

  def test_nbsp_only_line_is_empty_not_prompt
    assert_equal :empty, parse("\u00A0").type
  end

  def test_prompt_raw_is_leaf_trimmed
    assert_equal "hello", parse("\u00A0hello\u00A0").raw
  end

  def test_space_after_bang_still_parses_like_before
    parsed = parse("! help")

    assert_equal :command, parsed.type
    assert_equal "help", parsed.command_name
  end

  def test_ascii_controls_unchanged
    parsed = parse("!help  status")

    assert_equal "help", parsed.command_name
    assert_equal ["status"], parsed.args
    assert_equal "help", parse("!HELP\u00A0").command_name
  end

  def test_invalid_utf8_still_fails_safe_without_raising
    parsed = parse("!he\xFFlp".dup.force_encoding("UTF-8"))

    assert_equal :command, parsed.type
    assert_equal "", parsed.command_name
    assert_equal :empty, parse("x\xFF".dup.force_encoding("UTF-8")).type
  end

  def test_bang_block_classification_sees_nbsp_leading_lines
    assert Rubik::REPL::CommandParser.bang_command_block?("\u00A0!help\n!status")
    assert Rubik::REPL::CommandParser.bang_mixed_block?("\u00A0!help\njust prose")
    assert_equal ["!help", "!status"], Rubik::REPL::CommandParser.command_block_lines("\u00A0!help\n!status\u00A0")
  end

  def test_invalid_utf8_block_fails_safe_without_raising
    block = "!help\nbad\xFFline\n!status".dup.force_encoding("UTF-8")

    assert_equal [], Rubik::REPL::CommandParser.command_block_lines(block)
    refute Rubik::REPL::CommandParser.bang_command_block?(block)
    refute Rubik::REPL::CommandParser.bang_mixed_block?(block)
  end

  # ── Minor note B: NUL edges trim like String#strip ───────────────────
  def test_trim_leaf_trims_nul_edges
    assert_equal "true", Rubik::LLM::ToolCallId.trim_unicode_whitespace("\x00true\x00")
    assert_equal "abc", Rubik::LLM::ToolCallId.present("\x00abc\x00")
    assert_equal "quit", Rubik::LLM::ProviderKey.normalize("\x00QUIT\x00")
  end

  def test_nul_padded_scalar_parses_again
    root = Dir.mktmpdir("rubik-tokenizer991-")
    home = Dir.mktmpdir("rubik-tokenizer991-home-")
    begin
      config = Rubik::Config.new(root_dir: root, home_dir: home)
      assert_equal true, config.parse_scalar_value("\x00true\x00")
    ensure
      remove_temp_dir(root)
      remove_temp_dir(home)
    end
  end

  def test_nul_padded_command_name_normalizes_to_command
    parsed = parse("!\x00help\x00")

    assert_equal :command, parsed.type
    assert_equal "help", parsed.command_name
  end

  # ── SubagentsRender extraction smoke ─────────────────────────────────
  def test_subagents_render_list_empty_and_status_blank_id
    out = StringIO.new
    ctx = Object.new
    ctx.define_singleton_method(:out) { out }
    sup = Object.new
    sup.define_singleton_method(:list) { [] }
    sup.define_singleton_method(:active_count) { 0 }

    Rubik::REPL::Commands::SubagentsRender.render_list(ctx, sup)
    assert_includes out.string, "No subagents currently running or tracked."

    Rubik::REPL::Commands::SubagentsRender.render_status(ctx, sup, "  ")
    assert_includes out.string, "Usage: !subagents status <subagent_id>"
  end

  def test_subagents_render_types_header
    out = StringIO.new
    ctx = Object.new
    ctx.define_singleton_method(:out) { out }
    registry = Object.new
    registry.define_singleton_method(:list) { [] }
    sup = Object.new
    sup.define_singleton_method(:type_registry) { registry }

    Rubik::REPL::Commands::SubagentsRender.render_types(ctx, sup)

    assert_includes out.string, "Available Subagent Archetypes (0)"
  end
end
