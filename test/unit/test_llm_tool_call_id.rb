# frozen_string_literal: true

require_relative "../test_helper"

class TestLLMToolCallId < Minitest::Test
  def test_present_strips_surrounding_whitespace_from_a_real_id
    assert_equal "c1", Rubik::LLM::ToolCallId.present("  c1  ")
  end

  def test_present_returns_a_plain_id_unchanged
    assert_equal "c1", Rubik::LLM::ToolCallId.present("c1")
  end

  def test_present_treats_blank_and_non_scalar_values_as_missing
    assert_nil Rubik::LLM::ToolCallId.present("")
    assert_nil Rubik::LLM::ToolCallId.present("   ")
    assert_nil Rubik::LLM::ToolCallId.present(nil)
    assert_nil Rubik::LLM::ToolCallId.present(true)
    assert_nil Rubik::LLM::ToolCallId.present(false)
    assert_nil Rubik::LLM::ToolCallId.present(["x"])
    assert_nil Rubik::LLM::ToolCallId.present({ "id" => "x" })
  end

  def test_present_stringifies_numeric_and_symbol_ids
    assert_equal "0", Rubik::LLM::ToolCallId.present(0)
    assert_equal "123", Rubik::LLM::ToolCallId.present(123)
    assert_equal "c1", Rubik::LLM::ToolCallId.present(:c1)
  end

  def test_present_treats_unicode_whitespace_only_ids_as_missing
    assert_nil Rubik::LLM::ToolCallId.present("\u00A0")
    assert_nil Rubik::LLM::ToolCallId.present("\u2003")
    assert_nil Rubik::LLM::ToolCallId.present("\u3000")
    assert_nil Rubik::LLM::ToolCallId.present("\uFEFF")
    assert_nil Rubik::LLM::ToolCallId.present("\u0085")
    assert_nil Rubik::LLM::ToolCallId.present("\u2007")
  end

  def test_present_strips_unicode_whitespace_padding_from_a_real_id
    assert_equal "abc", Rubik::LLM::ToolCallId.present("\u2003abc\u2003")
    assert_equal "abc", Rubik::LLM::ToolCallId.present("\u00A0abc\u3000")
    assert_equal "a b", Rubik::LLM::ToolCallId.present("  a b  ")
  end

  def test_present_treats_invalid_encoding_ids_as_missing
    bad = "abc".dup.force_encoding("UTF-8")
    bad.setbyte(0, 0xFF)

    assert_nil Rubik::LLM::ToolCallId.present(bad)
    assert_equal "abc", Rubik::LLM::ToolCallId.present("  abc  ".b)
  end

  # Issue #979: an invalid byte in the interior survived the edge-only
  # trim scan and detonated the next downcase (ProviderKey.normalize).
  def test_present_treats_interior_invalid_encoding_as_missing
    bad = "a\xFF b".dup.force_encoding("UTF-8")

    assert_nil Rubik::LLM::ToolCallId.present(bad)
    assert_equal "", Rubik::LLM::ProviderKey.normalize(bad)
  end

  def test_present_preserves_and_trims_utf16le_ids
    assert_equal "call-1", Rubik::LLM::ToolCallId.present("  call-1  ".encode("UTF-16LE"))
    assert_equal "call-1", Rubik::LLM::ToolCallId.present("call-1".encode("UTF-16LE"))
  end

  def test_present_preserves_latin1_non_ascii_ids
    assert_equal "café", Rubik::LLM::ToolCallId.present("café".encode("ISO-8859-1"))
  end

  def test_present_preserves_zero_width_space
    # U+200B ZERO WIDTH SPACE is not Unicode White_Space, so it is kept:
    # the deliberate scope of the Unicode trim is White_Space + U+FEFF only.
    assert_equal "\u200B", Rubik::LLM::ToolCallId.present("\u200B")
  end

  def test_present_preserves_interior_unicode_whitespace
    assert_equal "a\u00A0b", Rubik::LLM::ToolCallId.present("a\u00A0b")
  end

  def test_present_returns_a_stripped_copy_of_a_frozen_id
    frozen = "  c1  " # frozen by the magic comment at the top of this file
    assert frozen.frozen?

    result = Rubik::LLM::ToolCallId.present(frozen)

    assert_equal "c1", result
    refute_same frozen, result, "stripping a frozen id must return a copy, not the frozen original"
    assert_equal "  c1  ", frozen
  end
end
