# frozen_string_literal: true

require_relative "../test_helper"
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
end
