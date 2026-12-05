# frozen_string_literal: true

require_relative "../test_helper"

class TestCommandParser < Minitest::Test
  def test_parse_empty_input
    parsed = Rubik::REPL::CommandParser.parse("")
    assert_equal :empty, parsed.type
  end

  def test_parse_free_text_prompt
    parsed = Rubik::REPL::CommandParser.parse("Hello Rubik, fix this bug")
    assert_equal :prompt, parsed.type
    assert_equal "Hello Rubik, fix this bug", parsed.raw
  end

  def test_parse_bang_command
    parsed = Rubik::REPL::CommandParser.parse("!help status")
    assert_equal :command, parsed.type
    assert_equal "help", parsed.command_name
    assert_equal ["status"], parsed.args
  end

  def test_parse_quoted_arguments
    parsed = Rubik::REPL::CommandParser.parse('!context add "./my dir/path" "second file.txt"')
    assert_equal :command, parsed.type
    assert_equal "context", parsed.command_name
    assert_equal ["add", "./my dir/path", "second file.txt"], parsed.args
  end

  # Issue #755: a pasted block joined with newlines parses as ONE command
  # (parse inspects only the first character), so the input loop needs to
  # classify blocks before dispatching.

  def test_bang_command_block_detected_for_all_bang_lines
    assert Rubik::REPL::CommandParser.bang_command_block?("!sh a\n!sh b")
    assert Rubik::REPL::CommandParser.bang_command_block?("!status\n\n!history")
  end

  def test_bang_command_block_rejects_prompt_first_and_single_lines
    refute Rubik::REPL::CommandParser.bang_command_block?("def foo\n  1 + 1\nend"),
           "prompt-first pastes keep the single-turn design"
    refute Rubik::REPL::CommandParser.bang_command_block?("!status"),
           "a lone command is not a block"
    refute Rubik::REPL::CommandParser.bang_command_block?("")
  end

  def test_bang_mixed_block_detected_only_for_bang_first_prose_mix
    assert Rubik::REPL::CommandParser.bang_mixed_block?("!sh a\njust prose")
    assert Rubik::REPL::CommandParser.bang_mixed_block?("!sh a\nprose\n!sh b")
    refute Rubik::REPL::CommandParser.bang_mixed_block?("!sh a\n!sh b"),
           "all-command blocks dispatch instead of refusing"
    refute Rubik::REPL::CommandParser.bang_mixed_block?("prose\n!sh a"),
           "prompt-first blocks are never mixed-bang"
  end
end
