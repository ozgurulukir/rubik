# frozen_string_literal: true

require_relative "../test_helper"

# Regressions for terminal sanitization and frame layout in issue #700:
# escape families that used to reach the terminal, invalid UTF-8, grapheme
# width, embedded newlines, oversized titles and grapheme-safe truncation.
class TestUIIssue700Hardening < Minitest::Test
  def theme
    Rubik::UI::Theme.new(enabled: false)
  end

  # --- 1. strip_ansi --------------------------------------------------------

  def test_strip_ansi_removes_all_escape_families
    sample = "a\e[31mb\e[0m" \
             "\e]0;title\a" \
             "\ec" \
             "\e(0" \
             "\e=" \
             "\e>" \
             "\e7\e8" \
             "\eP1;2qDATA\e\\" \
             "\e_some-data\e\\" \
             "\u009b31m"

    assert_equal "ab", Rubik::UI::Capability.strip_ansi(sample)
  end

  def test_strip_ansi_survives_invalid_utf8_next_to_an_escape
    text = "a\e[\xffm".b

    cleaned = Rubik::UI::Capability.strip_ansi(text)

    assert_kind_of String, cleaned
    refute_includes cleaned, "\e"
    assert cleaned.valid_encoding?
  end

  def test_renderer_survives_invalid_utf8_tool_output
    renderer = Rubik::UI::Renderer.new(output: StringIO.new)
    step = { type: :tool_result, status: :error, output: "bad\e[\xff".b, error: "" }

    assert_kind_of String, renderer.render(step)
  end

  # --- 2. frame layout ------------------------------------------------------

  def test_display_width_counts_grapheme_clusters_not_codepoints
    assert_equal 2, Rubik::UI::Frame.display_width("🛠️")
    assert_equal 2, Rubik::UI::Frame.display_width("👩‍💻")
    assert_equal 2, Rubik::UI::Frame.display_width("🙂")
  end

  def test_draw_splits_embedded_newlines_into_separate_rows
    card = Rubik::UI::Frame.draw(["first\nsecond"], theme: theme, width: 40, title: "Q")

    widths = card.lines.map { |line| Rubik::UI::Frame.display_width(line.chomp) }
    assert_equal 4, card.lines.size, "top + two content rows + bottom"
    assert widths.uniq.one?, "every row must keep the same width, got #{widths.inspect}"
    assert_includes card.lines[1], "first"
    assert_includes card.lines[2], "second"
  end

  def test_long_title_does_not_overflow_the_border
    width = 40
    top = Rubik::UI::Frame.top_border(theme, width: width, title: "T" * 100)
    bottom = Rubik::UI::Frame.bottom_border(theme, width: width)

    assert_equal Rubik::UI::Frame.display_width(bottom.chomp),
                 Rubik::UI::Frame.display_width(top.chomp)
  end

  def test_truncate_plain_never_splits_a_grapheme_cluster
    text = "👩‍💻" * 10

    truncated = Rubik::UI::Frame.truncate_plain(theme, text, 7)

    assert_operator Rubik::UI::Frame.display_width(truncated), :<=, 7
    assert truncated.count("👩") == truncated.count("💻"),
           "ZWJ sequence must be kept whole or dropped entirely"
  end
end
