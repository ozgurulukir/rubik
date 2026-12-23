# frozen_string_literal: true

require_relative "../test_helper"
require "benchmark"
require "rubik/security/ansi_c_decoder"

class TestAnsiCDecoder < Minitest::Test
  def test_decode_hex_and_octal_escapes
    assert_equal "/etc/passwd", Rubik::Security::AnsiCDecoder.decode('\x2fetc/\160asswd')
  end

  def test_decode_unicode_escapes
    assert_equal "/etc/a", Rubik::Security::AnsiCDecoder.decode('\u002fetc/\U00000061')
  end

  def test_decode_invalid_unicode_codepoints_collapse_to_replacement_char
    assert_equal "\uFFFD", Rubik::Security::AnsiCDecoder.decode('\uD800')
    assert_equal "\uFFFD", Rubik::Security::AnsiCDecoder.decode('\U00110000')
  end

  def test_decode_control_and_quote_escapes
    assert_equal "\a\b\f\n\r\t\v\\'\"", Rubik::Security::AnsiCDecoder.decode('\a\b\f\n\r\t\v\\\\\\\'\\"')
  end

  def test_decode_token_strips_ansi_c_wrapper_and_decodes_bare_escapes
    assert_equal "/etc/passwd", Rubik::Security::AnsiCDecoder.decode_token("$'\\x2fetc/passwd'")
    assert_equal "/etc/passwd", Rubik::Security::AnsiCDecoder.decode_token('\x2fetc/passwd')
    assert_equal "", Rubik::Security::AnsiCDecoder.decode_token("$''")
    assert_equal "$'", Rubik::Security::AnsiCDecoder.decode_token("$'")
    assert_equal "plain/path", Rubik::Security::AnsiCDecoder.decode_token("plain/path")
  end

  def test_decode_token_decodes_embedded_ansi_c_segments_without_double_decoding
    assert_equal ".git/config", Rubik::Security::AnsiCDecoder.decode_token("$'\\x2e'git/config")
    assert_equal "/etc/passwd", Rubik::Security::AnsiCDecoder.decode_token("$'\\x2fetc'/passwd")
    assert_equal ".git/config", Rubik::Security::AnsiCDecoder.decode_token("$'\\x2e'$'\\x67'it/config")
    assert_equal '\x2egit/config', Rubik::Security::AnsiCDecoder.decode_token("$'\\x5cx2e'git/config")
  end

  def test_decode_token_handles_escaped_quotes_and_backslashes
    assert_equal "'", Rubik::Security::AnsiCDecoder.decode_token("$'\\''")
    assert_equal "\\", Rubik::Security::AnsiCDecoder.decode_token("$'\\\\'")
  end

  def test_decode_token_resists_redos_on_unterminated_escape_runs
    payload = "$'#{'\\&' * 500}X"
    elapsed = Benchmark.realtime { Rubik::Security::AnsiCDecoder.decode_token(payload) }
    assert_operator elapsed, :<, 0.1, "ANSI-C regex backtracked exponentially (#{elapsed.round(3)}s)"
  end
end
