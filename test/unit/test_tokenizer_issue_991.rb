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

end
