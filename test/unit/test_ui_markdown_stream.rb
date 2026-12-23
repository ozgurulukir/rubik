# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

class TestUIMarkdownStream < Minitest::Test
  def plain_theme
    Rubik::UI::Theme.new(enabled: false)
  end

  def color_theme
    Rubik::UI::Theme.new(enabled: true)
  end

  def collect_segments(stream, deltas)
    segments = []
    deltas.each { |d| stream.push(d) { |seg| segments << seg } }
    stream.finish { |seg| segments << seg }
    segments
  end

  def test_disabled_mode_passes_bytes_verbatim
    stream = Rubik::UI::MarkdownStream.new(plain_theme, enabled: true)
    segments = collect_segments(stream, ["**bold** ", "line\n", "tail"])
    refute_includes segments.join, "\e["
    assert_equal "**bold** line\ntail\n", segments.join
  end

  def test_enabled_mode_styles_bold_and_inline_code
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    segments = collect_segments(stream, ["**bold** and `code`\n"])
    joined = segments.join
    assert_includes joined, "\e[" # ANSI styling applied
    assert_includes joined, "bold"
    assert_includes joined, "`code`"
  end

  def test_heading_rendered_bold
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    segments = collect_segments(stream, ["## Title\n"])
    assert_includes segments.join, "## Title"
    assert_includes segments.join, "\e[" # bold style
  end

  def test_fence_toggle_prefixes_rail_inside_code_blocks
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    segments = collect_segments(stream, ["```ruby\n", "puts 1\n", "```\n"])
    plain = Rubik::UI::Capability.strip_ansi(segments.join)
    assert_includes plain, "│ puts 1"
    assert_includes plain, "```ruby"
  end

  def test_finish_flushes_pending_tail_with_newline
    stream = Rubik::UI::MarkdownStream.new(plain_theme, enabled: true)
    segments = collect_segments(stream, ["abc"])
    assert_equal ["abc\n"], segments
  end

  def test_finish_without_pending_emits_nothing
    stream = Rubik::UI::MarkdownStream.new(plain_theme, enabled: true)
    segments = collect_segments(stream, ["line\n"])
    assert_equal ["line\n"], segments
  end

  def test_leading_blank_lines_suppressed_until_first_content
    # Spinner-erase + the model's habitual leading "\n\n" otherwise stack
    # 2-3 visible blank rows at every step boundary.
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    segments = collect_segments(stream, ["\n\n", "Cevap metni.\n"])
    assert_equal ["Cevap metni.\n"], segments
  end

  def test_finish_rearms_leading_blank_suppression_for_next_step
    # Shell calls finish on :chunk_end — one streamed step ends there and
    # the next step's leading blanks must be suppressed again.
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    segments = []
    stream.push("Birinci adım.\n") { |seg| segments << seg }
    stream.finish { |seg| segments << seg }
    stream.push("\n\nİkinci adım.\n") { |seg| segments << seg }
    stream.finish { |seg| segments << seg }
    assert_equal ["Birinci adım.\n", "İkinci adım.\n"], segments
  end

  def test_paragraph_blank_lines_after_content_are_kept
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    segments = collect_segments(stream, ["Paragraf bir.\n", "\n\n", "Paragraf iki.\n"])
    assert_equal ["Paragraf bir.\n", "\n", "\n", "Paragraf iki.\n"], segments
  end

  def test_whitespace_only_lines_suppressed_until_content
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    segments = collect_segments(stream, ["   \n", "\n", "içerik\n"])
    assert_equal ["içerik\n"], segments
  end

  def test_suppression_off_when_styling_disabled
    # Piped output keeps its byte-identical contract — no visual polish.
    stream = Rubik::UI::MarkdownStream.new(plain_theme, enabled: true)
    segments = collect_segments(stream, ["\n\n", "text\n"])
    assert_equal ["\n", "\n", "text\n"], segments
  end

  def test_render_document_plain_when_disabled
    assert_equal "**x**", Rubik::UI::MarkdownStream.render_document("**x**", plain_theme, enabled: true)
  end

  def test_render_document_markdown_when_enabled
    out = Rubik::UI::MarkdownStream.render_document("**x**", color_theme, enabled: true)
    assert_includes out, "\e["
  end

  def test_strips_osc_and_csi_escapes_while_preserving_theme_sgr
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    segments = collect_segments(stream, ["\e]0;PWNED\a**hi** \e[2Jworld \e]52;c;YQ==\a\n"])
    joined = segments.join
    refute_includes joined, "\e]0;"
    refute_includes joined, "\e]52;"
    refute_includes joined, "\e[2J"
    assert_includes joined, "\e[1mhi\e[0m"
    assert_includes joined, "world"
  end

  def test_render_document_strips_escapes_when_styling_disabled
    dirty = "plain \e]52;c;YQ==\a\e[2Jtext"
    out = Rubik::UI::MarkdownStream.render_document(dirty, plain_theme, enabled: true)
    refute_includes out, "\e]52;"
    refute_includes out, "\e[2J"
    assert_equal "plain text", out
  end

  def test_render_document_strips_escapes_before_markdown_parsing
    dirty = "**bo\e]52;c;YQ==\ald** \e[2Jtext"
    out = Rubik::UI::MarkdownStream.render_document(dirty, color_theme, enabled: true)
    refute_includes out, "\e]52;"
    refute_includes out, "\e[2J"
    assert_includes out, "bold"
    assert_includes out, "text"
  end

  # --- live list rendering (D5 "liste mermisi") ---------------------------

  def test_unordered_list_bullet_rendered
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(collect_segments(stream, ["- madde bir\n"]).join)
    assert_includes plain, "● madde bir"
    refute_includes plain, "- madde"
  end

  def test_nested_list_indentation_preserved
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(collect_segments(stream, ["  - alt madde\n"]).join)
    assert_includes plain, "  ● alt madde"
  end

  def test_ordered_list_number_preserved
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(collect_segments(stream, ["1. birincisi\n"]).join)
    assert_includes plain, "1. birincisi"
  end

  def test_ascii_glyph_set_uses_star_bullet
    ascii_theme = Rubik::UI::Theme.new(enabled: true, glyph_set: :ascii, spinner_verbs: nil)
    stream = Rubik::UI::MarkdownStream.new(ascii_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(collect_segments(stream, ["- madde\n"]).join)
    assert_includes plain, "* madde"
  end

  def test_horizontal_rule_not_treated_as_list
    # The \s+ requirement after the marker keeps `---` (and `***`,
    # `*emphasis*`) out of the list branch.
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(collect_segments(stream, ["---\n"]).join)
    assert_includes plain, "---"
    refute_includes plain, "●"

    # `***`/`___` rules must not flip the cross-line bold state either (the
    # "**" pair would otherwise leak bold onto the following line).
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    segments = collect_segments(stream, ["***\n", "vurgu metin\n"])
    assert_equal ["***\n", "vurgu metin\n"], segments
  end

  # --- cross-line **bold** ------------------------------------------------

  def test_bold_spanning_newline_is_styled_and_markers_removed
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    joined = collect_segments(stream, ["Bu **iki satıra\n", "yayılan kalın** metin.\n"]).join
    plain = Rubik::UI::Capability.strip_ansi(joined)
    refute_includes plain, "**"
    assert_includes plain, "iki satıra"
    assert_includes joined, "\e[1miki satıra"
  end

  def test_unterminated_bold_resets_at_finish
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    first = []
    stream.push("**açık\n") { |seg| first << seg }
    stream.finish { |seg| first << seg }

    second = []
    stream.push("sonraki\n") { |seg| second << seg }
    stream.finish { |seg| second << seg }

    assert_includes Rubik::UI::Capability.strip_ansi(second.join), "sonraki"
    refute_includes second.join, "\e[1m", "an unterminated span must not bleed into the next streamed step"
  end

  def test_list_marker_inside_fence_not_rendered
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(collect_segments(stream, ["```\n", "- x\n", "```\n"]).join)
    assert_includes plain, "│ - x"
    refute_includes plain, "● x"
  end

  # Issue #1118: newline-free streams flush at MAX_PENDING_BYTES while
  # preserving @in_fence and @bold_open state.
  def test_max_pending_bytes_flushes_and_preserves_fence_state
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    out = []
    stream.push("```\n") { |seg| out << seg }
    big_chunk = "x" * Rubik::UI::MarkdownStream::MAX_PENDING_BYTES
    stream.push(big_chunk) { |seg| out << seg }
    assert_equal 2, out.size, "oversized newline-free chunk should flush immediately"
    assert_includes Rubik::UI::Capability.strip_ansi(out.last), "│ xxx"

    stream.push("after\n```\n") { |seg| out << seg }
    assert_includes Rubik::UI::Capability.strip_ansi(out[2]), "│ after"
  end

  def test_max_pending_bytes_flushes_and_preserves_bold_state
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    out = []
    big_chunk = "**#{'a' * Rubik::UI::MarkdownStream::MAX_PENDING_BYTES}"
    stream.push(big_chunk) { |seg| out << seg }
    assert_equal 1, out.size
    assert_includes out.first, "\e[1m"

    stream.push("tail**\n") { |seg| out << seg }
    assert_includes out.last, "\e[1m"
  end
end
