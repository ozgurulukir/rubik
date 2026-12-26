# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/ansi_sanitizer"

class TestAnsiSanitizer < Minitest::Test
  def test_leaves_plain_text_unchanged
    assert_equal "hello world", Rubik::AnsiSanitizer.strip("hello world")
  end

  def test_returns_non_string_inputs_unchanged
    assert_nil Rubik::AnsiSanitizer.strip(nil)
    assert_equal 42, Rubik::AnsiSanitizer.strip(42)
    assert_equal :sym, Rubik::AnsiSanitizer.strip(:sym)
  end

  def test_strips_csi_and_sgr_sequences
    assert_equal "red plain bold", Rubik::AnsiSanitizer.strip("\e[31mred\e[0m plain \e[1;33mbold\e[0m")
    assert_equal "8bit", Rubik::AnsiSanitizer.strip("\u009b31m8bit\u009b0m")
  end

  def test_strips_osc_sequences_with_all_terminators
    assert_equal "", Rubik::AnsiSanitizer.strip("\e]52;c;abc\e")
    assert_equal "", Rubik::AnsiSanitizer.strip("\e]52;c;abc\e\\")
    assert_equal "", Rubik::AnsiSanitizer.strip("\e]52;c;abc\a")
    assert_equal "hello", Rubik::AnsiSanitizer.strip("\e]0;title\ahello")
    assert_equal "red", Rubik::AnsiSanitizer.strip("\e]52;c;abc\e[31mred\e[0m")
    assert_equal "ok", Rubik::AnsiSanitizer.strip("\u009d0;title\u009cok")
  end

  def test_strips_dcs_sos_pm_apc_and_c1_controls
    sample = "a\eP1;2qDATA\e\\b\eXignored\e\\c\e^pm\e\\d\e_apc\e\\e\u0090dcs\u009cf\u0085g"
    assert_equal "abcdefg", Rubik::AnsiSanitizer.strip(sample)
  end

  def test_strips_charset_and_two_byte_escape_controls
    sample = "a\ec\e(0\e=\e>\e7\e8b"
    assert_equal "ab", Rubik::AnsiSanitizer.strip(sample)
  end

  def test_strips_c0_and_del_control_bytes
    cleaned = Rubik::AnsiSanitizer.strip("safe\b\b\brm -rf")
    refute_includes cleaned, "\b"
    assert_equal "saferm -rf", cleaned
    assert_equal "ab", Rubik::AnsiSanitizer.strip("a\x00\a\v\f\x7fb")
  end

  def test_preserves_layout_whitespace
    assert_equal "a\tb\nc\r", Rubik::AnsiSanitizer.strip("a\tb\nc\r")
  end

  def test_handles_invalid_utf8_and_binary_without_raising
    text = "a\e[\xffm\xfe".b
    cleaned = Rubik::AnsiSanitizer.strip(text)

    assert_kind_of String, cleaned
    refute_includes cleaned, "\e"
    assert cleaned.valid_encoding?
  end
end
