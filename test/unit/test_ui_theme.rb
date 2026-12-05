# frozen_string_literal: true

require_relative "../test_helper"
require_relative "test_ui_capability"

class TestUITheme < Minitest::Test
  def plain_theme
    Rubik::UI::Theme.new(enabled: false)
  end

  def color_theme
    Rubik::UI::Theme.new(enabled: true)
  end

  def test_disabled_theme_returns_plain_text
    assert_equal "hello", plain_theme.paint("hello", :accent)
    assert_equal "hello", plain_theme.paint("hello", :error)
  end

  def test_enabled_theme_adds_ansi
    painted = color_theme.paint("hello", :error)
    assert_includes painted, "\e["
    assert_includes painted, "hello"
  end

  def test_unknown_style_renders_plain_and_warns_only_in_debug
    theme = color_theme

    # Silent by default: unknown styles must not pollute normal or piped runs.
    assert_equal "hello", theme.paint("hello", :does_not_exist)

    old_debug = ENV.fetch("RUBIK_DEBUG", nil)
    ENV["RUBIK_DEBUG"] = "1"
    begin
      _out, err = capture_io do
        assert_equal "hello", theme.paint("hello", :does_not_exist)
      end
    ensure
      old_debug ? ENV["RUBIK_DEBUG"] = old_debug : ENV.delete("RUBIK_DEBUG")
    end
    assert_includes err, "unknown style"
  end

  def test_paint_scrubs_invalid_utf8_when_color_is_enabled
    invalid = +"abc\xFF<script>"
    invalid.force_encoding(Encoding::UTF_8)

    painted = color_theme.paint(invalid, :bold)

    assert_includes painted, "\e["
    assert_includes painted, "<script>"
    assert painted.valid_encoding?, "decorated output must be valid UTF-8"
  end

  def test_paint_passes_invalid_utf8_through_when_color_is_disabled
    invalid = +"abc\xFF<script>"
    invalid.force_encoding(Encoding::UTF_8)

    out = plain_theme.paint(invalid, :bold)

    assert_equal invalid, out
    refute out.valid_encoding?, "plain path must not rewrite the caller's bytes"
  end

  def test_paint_converts_valid_non_utf8_encodings
    latin1 = "café".encode(Encoding::ISO_8859_1)

    painted = color_theme.paint(latin1, :bold)

    assert_includes painted, "café"
    assert painted.valid_encoding?
  end

  def test_default_palette_is_color_blind_safe
    styles = Rubik::UI::Theme::STYLES

    # Red-vs-green is the classic color-blind discrimination failure; the
    # palette must never rest a distinction on :green (positive states live
    # on the blue axis, negative on :red).
    refute_includes styles.values.flatten, :green

    assert_equal [:cyan], styles[:added]
    assert_equal [:cyan], styles[:success]
    assert_equal [:red], styles[:removed]
    assert_equal [:red, :bold], styles[:error]
    assert_equal [:blue], styles[:info]
  end

  def test_unicode_and_ascii_glyph_sets
    unicode = Rubik::UI::Theme.new(enabled: false, glyph_set: :unicode)
    assert_equal "⏺", unicode.glyph(:action)
    assert_equal "⎿", unicode.glyph(:branch)

    ascii = Rubik::UI::Theme.new(enabled: false, glyph_set: :ascii)
    assert_equal "*", ascii.glyph(:action)
    assert_equal "`", ascii.glyph(:branch)
  end

  def test_unknown_glyph_set_falls_back_to_unicode
    theme = Rubik::UI::Theme.new(enabled: false, glyph_set: :martian)
    assert_equal "⏺", theme.glyph(:action)
  end

  def test_default_spinner_verbs_present_and_custom_override
    assert Rubik::UI::Theme::DEFAULT_SPINNER_VERBS.include?("Thinking")

    custom = Rubik::UI::Theme.new(enabled: false, spinner_verbs: ["Küpüyor"])
    assert_equal ["Küpüyor"], custom.spinner_verbs

    empty = Rubik::UI::Theme.new(enabled: false, spinner_verbs: nil)
    assert_equal Rubik::UI::Theme::DEFAULT_SPINNER_VERBS.size, empty.spinner_verbs.size
  end
end
