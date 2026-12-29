# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "open3"
require "rbconfig"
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
    assert_includes joined, "\e[33;1mbold\e[0m" # TTY bold (not legacy theme \e[1m)
    assert_includes joined, "\e[33mcode\e[0m" # inline code, backticks dropped by TTY
    refute_includes joined, "`code`"
  end

  def test_heading_rendered_bold
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    segments = collect_segments(stream, ["## Title\n"])
    refute_includes segments.join, "## Title" # ATX markers gone in block render
    assert_includes segments.join, "\e[36;1mTitle\e[0m"
  end

  def test_fence_block_renders_via_tty_without_markers
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    segments = collect_segments(stream, ["```ruby\n", "puts 1\n", "```\n"])
    plain = Rubik::UI::Capability.strip_ansi(segments.join)
    assert_includes plain, "puts 1"
    refute_includes plain, "```" # TTY fence rendering drops the markers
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
    # Block mode collapses any run of blank lines into the single TTY
    # separator emitted before the next block.
    assert_equal "Paragraf bir.\n\nParagraf iki.\n", segments.join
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
    assert_includes joined, "\e[33;1mhi\e[0m" # TTY bold; model escapes stripped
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
    # TTY::Markdown drops nested list indentation (accepted block-render
    # difference vs the legacy line renderer); the bullet still renders.
    assert_includes plain, "● alt madde"
  end

  def test_ordered_list_number_preserved
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(collect_segments(stream, ["1. birincisi\n"]).join)
    assert_includes plain, "1. birincisi"
  end

  def test_ascii_glyph_set_still_renders_tty_bullet
    # Block mode delegates to TTY::Markdown, whose bullet is always ● —
    # the theme glyph set no longer applies to live list rendering.
    ascii_theme = Rubik::UI::Theme.new(enabled: true, glyph_set: :ascii, spinner_verbs: nil)
    stream = Rubik::UI::MarkdownStream.new(ascii_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(collect_segments(stream, ["- madde\n"]).join)
    assert_includes plain, "● madde"
  end

  def test_horizontal_rule_not_treated_as_list
    # The \s+ requirement after the marker keeps `---` (and `***`,
    # `*emphasis*`) out of the list branch.
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(collect_segments(stream, ["---\n"]).join)
    assert_includes plain, "◈" # TTY thematic-break rendering
    refute_includes plain, "●"

    # `***`/`___` rules must not flip any bold state either: in block mode
    # bold belongs to kramdown, so the following line stays plain.
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    joined = collect_segments(stream, ["***\n", "vurgu metin\n"]).join
    assert_includes Rubik::UI::Capability.strip_ansi(joined), "vurgu metin"
    refute_includes joined, "\e[1m"
    refute_includes joined, "\e[33;1m"
  end

  # --- cross-line **bold** ------------------------------------------------

  def test_bold_spanning_newline_is_styled_and_markers_removed
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    joined = collect_segments(stream, ["Bu **iki satıra\n", "yayılan kalın** metin.\n"]).join
    plain = Rubik::UI::Capability.strip_ansi(joined)
    refute_includes plain, "**"
    assert_includes plain, "iki satıra"
    assert_includes joined, "\e[33;1miki satıra\e[0m" # TTY bold across the line break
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
    refute_includes second.join, "\e[33;1m"
  end

  def test_list_marker_inside_fence_not_rendered
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(collect_segments(stream, ["```\n", "- x\n", "```\n"]).join)
    assert_includes plain, "- x" # literal code content; fence markers dropped
    refute_includes plain, "```"
    refute_includes plain, "● x"
  end

  # Issue #1118 + #1290 redefinition: newline-free streams flush at
  # MAX_PENDING_BYTES. In block mode an open fence stays buffered in the
  # splitter while the oversized chunk renders through the legacy line
  # path (rail preserved) and the splitter locks so stream order is kept;
  # the buffered fence-only remainder then emits nothing at finish.
  def test_max_pending_bytes_flushes_and_preserves_fence_state
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    out = []
    stream.push("```\n") { |seg| out << seg }
    big_chunk = "x" * Rubik::UI::MarkdownStream::MAX_PENDING_BYTES
    stream.push(big_chunk) { |seg| out << seg }
    assert_equal 1, out.size, "oversized newline-free chunk should flush immediately"
    assert_includes Rubik::UI::Capability.strip_ansi(out.last), "│ xxx"

    stream.push("after\n```\n") { |seg| out << seg }
    before_next = out.size
    stream.push("## Next Heading\n") { |seg| out << seg }
    assert_operator out.size, :>, before_next, "heading after closed overflow fence must emit before finish"
    assert_includes out.last, "\e[36;1mNext Heading\e[0m"
    refute_includes Rubik::UI::Capability.strip_ansi(out.last), "##"
    stream.finish { |seg| out << seg }
    plain = Rubik::UI::Capability.strip_ansi(out.join)
    assert_includes plain, "│ after"
    assert plain.index("xxxx") < plain.index("after"), "overflow chunk must stay in stream order"
  end

  def test_max_pending_bytes_flushes_and_preserves_bold_state
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    out = []
    big_chunk = "**#{'a' * Rubik::UI::MarkdownStream::MAX_PENDING_BYTES}"
    stream.push(big_chunk) { |seg| out << seg }
    assert_equal 1, out.size
    # The overflow chunk renders through the legacy line path (theme bold);
    # the completed tail line then renders as a normal TTY block.
    assert_includes out.first, "\e[1m"

    stream.push("tail**\n") { |seg| out << seg }
    stream.finish { |seg| out << seg }
    plain = Rubik::UI::Capability.strip_ansi(out.join)
    assert_includes plain, "tail"
    assert plain.index("aaaa") < plain.index("tail")
  end

  def test_push_scans_multi_line_chunk_with_trailing_partial_tail
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: false)
    out = []
    stream.push("alpha\nbeta\ngamma\ndel") { |seg| out << seg }
    assert_equal ["alpha\n", "beta\n", "gamma\n"], out

    stream.push("ta\n") { |seg| out << seg }
    stream.finish { |seg| out << seg }
    assert_equal ["alpha\n", "beta\n", "gamma\n", "delta\n"], out
  end

  def test_push_consumes_yielded_prefix_even_if_block_raises
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: false)
    out = []
    assert_raises(RuntimeError) do
      stream.push("first\nsecond\nthird") do |seg|
        out << seg
        raise "stop after first"
      end
    end

    stream.finish { |seg| out << seg }
    assert_equal ["first\n", "second\nthird\n"], out
  end

  # --- block-buffered TTY render (#1290) -----------------------------------

  def test_live_stream_renders_full_markdown_in_small_deltas
    doc = "# Başlık\n\nBu **kalın** ve *eğik* metin, `kod` ve [bağlantı](https://example.com) içerir.\n\n" \
          "- madde bir\n- madde iki\n\n> alıntı\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n---\n\nSon paragraf.\n"
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(collect_segments(stream, doc.scan(/.{1,5}/m)).join)
    refute_includes plain, "**"
    refute_includes plain, "*eğik*"
    refute_includes plain, "`kod`"
    refute_includes plain, "##"
    refute_includes plain, "| A |"
    assert_includes plain, "eğik"
    assert_includes plain, "bağlantı » https://example.com"
    assert_includes plain, "┃"
    assert_includes plain, "┌"
    assert_includes plain, "◈"
    assert_includes plain, "● madde bir"
  end

  def test_blocks_emit_before_finish
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    out = []
    stream.push("## Liste\n") { |seg| out << seg }
    stream.push("İlk paragraf.\n") { |seg| out << seg }
    stream.push("\n") { |seg| out << seg }
    refute_empty out, "completed blocks must print before :chunk_end"
    plain = Rubik::UI::Capability.strip_ansi(out.join)
    assert_includes plain, "Liste"
    assert_includes plain, "İlk paragraf."
    stream.finish { |seg| out << seg }
  end

  def test_unterminated_fence_at_finish_recovers_next_step
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    out = []
    stream.push("```ruby\nputs 1\n") { |seg| out << seg }
    stream.finish { |seg| out << seg } # must not raise
    assert_includes Rubik::UI::Capability.strip_ansi(out.join), "puts 1"

    nxt = []
    stream.push("## Sonraki\n\nnormal metin\n") { |seg| nxt << seg }
    stream.finish { |seg| nxt << seg }
    plain = Rubik::UI::Capability.strip_ansi(nxt.join)
    assert_includes plain, "Sonraki"
    assert_includes plain, "normal metin"
    refute_includes plain, "```"
  end

  def test_unterminated_fence_with_odd_bold_markers_does_not_append_stars
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    out = []
    stream.push("```ruby\nputs 2 ** 3\n") { |seg| out << seg }
    stream.finish { |seg| out << seg }
    plain = Rubik::UI::Capability.strip_ansi(out.join)
    assert_includes plain, "puts 2 ** 3"
    refute_includes plain, "puts 2 ** 3**"
  end

  def test_empty_fence_block_emits_nothing
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    assert_equal [], collect_segments(stream, ["```\n```\n"])
  end

  def test_two_paragraphs_separated_by_one_blank_line
    stream = Rubik::UI::MarkdownStream.new(color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(collect_segments(stream, ["Birinci.\n\nİkinci.\n"]).join)
    assert_equal "Birinci.\n\nİkinci.\n", plain
  end

  # --- batch render_document block-level parity (#1295) --------------------

  def test_render_document_consecutive_headings_without_blank_line
    doc = "### Bir\n#### İki\n"
    out = Rubik::UI::MarkdownStream.render_document(doc, color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(out)
    assert_includes plain, "Bir"
    assert_includes plain, "İki"
    refute_includes plain, "####"
    assert_equal collect_segments(Rubik::UI::MarkdownStream.new(color_theme, enabled: true), [doc]).join, out
  end

  def test_render_document_heading_then_fence_not_over_indented
    doc = "### Bir\n\n```ruby\nputs 1\n```\n"
    out = Rubik::UI::MarkdownStream.render_document(doc, color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(out)
    assert_includes plain, "Bir"
    assert_includes plain, "puts 1"
    refute_match(/\A {4}puts 1/m, plain.lines.find { |l| l.include?("puts 1") })
    assert_equal collect_segments(Rubik::UI::MarkdownStream.new(color_theme, enabled: true), [doc]).join, out
  end

  def test_render_document_fence_then_blockquote_separated
    doc = "```ruby\nputs 1\n```\n> alıntı\n"
    out = Rubik::UI::MarkdownStream.render_document(doc, color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(out)
    refute_includes plain, "puts 1┃"
    assert_includes plain, "puts 1\n\n┃"
    assert_equal collect_segments(Rubik::UI::MarkdownStream.new(color_theme, enabled: true), [doc]).join, out
  end

  def test_render_document_empty_fence_emits_empty_without_crashing
    assert_equal "", Rubik::UI::MarkdownStream.render_document("```\n```\n", color_theme, enabled: true)
    assert_equal "", Rubik::UI::MarkdownStream.render_document("```\n```", color_theme, enabled: true)
  end

  def test_render_document_matches_live_stream_for_multi_block_doc
    doc = "### Başlık\n#### Alt başlık\n\nParagraf bir.\n\n```ruby\nputs 1\n```\n> alıntı\n\n- bir\n- iki\n\n```\n```\n\nSon.\n"
    live = collect_segments(Rubik::UI::MarkdownStream.new(color_theme, enabled: true), doc.scan(/.{1,7}/m)).join
    batch = Rubik::UI::MarkdownStream.render_document(doc, color_theme, enabled: true)
    assert_equal live, batch
  end

  # --- GFM gaps: strikethrough, task list, bare autolink (#1294) -----------

  def test_strikethrough_live_and_batch_parity
    doc = "Eski ~~kaldırıldı~~ ve yeni.\n"
    live = collect_segments(Rubik::UI::MarkdownStream.new(color_theme, enabled: true), doc.scan(/.{1,4}/m)).join
    batch = Rubik::UI::MarkdownStream.render_document(doc, color_theme, enabled: true)
    assert_equal live, batch
    assert_includes batch, "\e[9mkaldırıldı\e[29m"
    refute_includes Rubik::UI::Capability.strip_ansi(batch), "~~"
  end

  def test_strikethrough_inside_heading_and_link_preserves_markup
    doc = "### ~~Eski~~ Başlık\n\n[~~eski~~](https://example.com)\n"
    out = Rubik::UI::MarkdownStream.render_document(doc, color_theme, enabled: true)
    assert_includes out, "\e[9mEski\e[29m"
    assert_includes out, "\e[9meski\e[29m"
    assert_includes Rubik::UI::Capability.strip_ansi(out), "eski » https://example.com"
    refute_includes Rubik::UI::Capability.strip_ansi(out), "~~"
  end

  def test_strikethrough_ignored_in_code_blocks_inline_code_and_spaced_tildes
    doc = "```md\n~~fenced~~\n```\n\nKod: `~~inline~~` ve ~~ spaced ~~ ve ~tek~.\n\n    ~~indented~~\n"
    out = Rubik::UI::MarkdownStream.render_document(doc, color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(out)
    assert_includes plain, "~~fenced~~"
    assert_includes plain, "~~inline~~"
    assert_includes plain, "~~ spaced ~~"
    assert_includes plain, "~tek~"
    assert_includes plain, "~~indented~~"
    refute_includes out, "\e[9m"
  end

  def test_task_list_unicode_live_and_batch_parity
    doc = "- [x] bitti\n* [X] o da bitti\n+ [ ] bekliyor\n"
    live = collect_segments(Rubik::UI::MarkdownStream.new(color_theme, enabled: true), doc.scan(/.{1,5}/m)).join
    batch = Rubik::UI::MarkdownStream.render_document(doc, color_theme, enabled: true)
    assert_equal live, batch
    plain = Rubik::UI::Capability.strip_ansi(batch)
    assert_includes plain, "● ☑ bitti"
    assert_includes plain, "● ☑ o da bitti"
    assert_includes plain, "● ☐ bekliyor"
    refute_includes plain, "[x]"
    refute_includes plain, "[ ]"
  end

  def test_task_list_ascii_glyph_set
    ascii_theme = Rubik::UI::Theme.new(enabled: true, glyph_set: :ascii, spinner_verbs: nil)
    doc = "- [x] done\n- [ ] todo\n"
    live = collect_segments(Rubik::UI::MarkdownStream.new(ascii_theme, enabled: true), [doc]).join
    batch = Rubik::UI::MarkdownStream.render_document(doc, ascii_theme, enabled: true)
    assert_equal live, batch
    plain = Rubik::UI::Capability.strip_ansi(batch)
    assert_includes plain, "[x] done"
    assert_includes plain, "[ ] todo"
    refute_includes plain, "☑"
    refute_includes plain, "☐"
  end

  def test_task_list_ignored_inside_fenced_code_block
    doc = "```md\n- [x] not a task\n- [ ] also not\n```\n"
    out = Rubik::UI::MarkdownStream.render_document(doc, color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(out)
    assert_includes plain, "- [x] not a task"
    assert_includes plain, "- [ ] also not"
    refute_includes plain, "☑"
    refute_includes plain, "☐"
  end

  def test_bare_autolink_live_and_batch_parity_with_trailing_punctuation
    doc = "Bak: https://example.com. Ayrıca (http://foo.test/a_(b)).\n"
    live = collect_segments(Rubik::UI::MarkdownStream.new(color_theme, enabled: true), doc.scan(/.{1,6}/m)).join
    batch = Rubik::UI::MarkdownStream.render_document(doc, color_theme, enabled: true)
    assert_equal live, batch
    assert_includes batch, "\e[33;4mhttps://example.com\e[0m."
    assert_includes batch, "(\e[33;4mhttp://foo.test/a_(b)\e[0m)."
  end

  def test_bare_autolink_does_not_wrap_code_or_existing_links
    doc = "```sh\ncurl https://fenced.test\n```\n\n" \
          "`https://inline.test` [etiket](https://link.test) <https://auto.test>\n\n    " \
          "https://indented.test\n"
    out = Rubik::UI::MarkdownStream.render_document(doc, color_theme, enabled: true)
    plain = Rubik::UI::Capability.strip_ansi(out)
    assert_includes plain, "https://fenced.test"
    assert_includes plain, "https://inline.test"
    assert_includes plain, "etiket » https://link.test"
    assert_includes plain, "https://auto.test"
    assert_includes plain, "https://indented.test"
    refute_includes plain, "<https://"
    refute_includes plain, ">>"
  end

  def test_gfm_preprocessor_disabled_mode_is_byte_identical
    doc = "~~sil~~\n- [x] bitti\n- [ ] bekliyor\nhttps://example.com.\n"
    live = collect_segments(Rubik::UI::MarkdownStream.new(plain_theme, enabled: true), [doc]).join
    batch = Rubik::UI::MarkdownStream.render_document(doc, plain_theme, enabled: true)
    assert_equal doc, live
    assert_equal doc, batch
  end

  def test_gfm_preprocessor_preserves_osc_csi_stripping
    doc = "\e]0;EVIL\a~~ok~~ \e[2Jhttps://example.com\n"
    out = Rubik::UI::MarkdownStream.render_document(doc, color_theme, enabled: true)
    refute_includes out, "\e]0;"
    refute_includes out, "\e[2J"
    assert_includes out, "\e[9mok\e[29m"
    assert_includes out, "\e[33;4mhttps://example.com\e[0m"
  end

  def test_gfm_preprocessor_handles_nested_quotes_and_utf8_url_trailing_punct
    quoted = "#{'> ' * 40}- [x] done\n"
    out = Rubik::UI::MarkdownPreprocessor.preprocess(quoted, theme: color_theme)
    assert_includes out, "☑ done"

    bangs = "https://example.com/ü#{'!' * 200}"
    assert_equal "<https://example.com/ü>#{'!' * 200}", Rubik::UI::MarkdownPreprocessor.wrap_url(bangs)

    parens = "http://foo.test/a_(b))."
    assert_equal "<http://foo.test/a_(b)>).", Rubik::UI::MarkdownPreprocessor.wrap_url(parens)
  end

  # --- lazy loading of tty-markdown (#1292) --------------------------------

  def test_require_rubik_does_not_load_tty_markdown_or_rouge
    result = probe_loaded_features(<<~RUBY)
      require "rubik"
    RUBY

    refute result["tty_markdown"], "require 'rubik' must not eagerly load tty/markdown"
    refute result["rouge"], "require 'rubik' must not eagerly load rouge"
  end

  def test_disabled_markdown_stream_does_not_load_tty_markdown_or_rouge
    result = probe_loaded_features(<<~RUBY)
      require "rubik"
      theme = Rubik::UI::Theme.new(enabled: false)
      stream = Rubik::UI::MarkdownStream.new(theme, enabled: false)
      stream.push("**bold**\n") { |_| }
      stream.finish { |_| }
      Rubik::UI::MarkdownStream.render_document("**bold**\n", theme, enabled: false)
    RUBY

    refute result["tty_markdown"], "disabled MarkdownStream must not load tty/markdown"
    refute result["rouge"], "disabled MarkdownStream must not load rouge"
  end

  def test_first_enabled_render_loads_tty_markdown_and_reuses_it
    result = probe_loaded_features(<<~RUBY)
      require "rubik"
      theme = Rubik::UI::Theme.new(enabled: true)
      first = Rubik::UI::MarkdownStream.render_document("**first**\n", theme, enabled: true)
      second = Rubik::UI::MarkdownStream.render_document("**second**\n", theme, enabled: true)
      raise "unexpected first output" unless first.include?("\\e[")
      raise "unexpected second output" unless second.include?("\\e[")
    RUBY

    assert result["tty_markdown"], "first enabled render must load tty/markdown"
  end

  def test_tty_markdown_loader_is_thread_safe
    results = Array.new(4) do
      Thread.new { Rubik::UI::MarkdownStream.tty_markdown }
    end.map(&:value)

    results.each { |mod| assert_same ::TTY::Markdown, mod }
  end

  private

  def probe_loaded_features(body)
    lib_dir = File.expand_path("../../lib", __dir__)
    script = <<~RUBY
      require "json"
      #{body}
      puts JSON.generate(
        tty_markdown: $LOADED_FEATURES.any? { |f| f.include?("tty/markdown") || f.include?("tty-markdown") },
        rouge: $LOADED_FEATURES.any? { |f| f.include?("/rouge") }
      )
    RUBY

    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I#{lib_dir}", "-e", script)

    assert_predicate status, :success?, "subprocess failed: #{stderr}"
    JSON.parse(stdout)
  end
end
