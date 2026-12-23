# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/ast/body_loader"
require "rubik/ast/brace_scanner"

class TestAstLineAndBraceSupport < Minitest::Test
  class IvarExtractor
    include Rubik::AST::BodyLoader
    include Rubik::AST::BraceScanner

    def initialize(content)
      @lines = content.lines
    end
  end

  class LazyExtractor
    include Rubik::AST::BodyLoader

    def initialize(content)
      @content = content
      @lines = nil
    end

    def lines
      @lines ||= @content.lines
    end
  end

  def test_extract_lines_supports_ivar_and_lazy_lines_with_bounds_clamping
    src = "line1\nline2\nline3\n"
    ivar_ext = IvarExtractor.new(src)
    lazy_ext = LazyExtractor.new(src)

    assert_equal "line1\nline2\n", ivar_ext.extract_lines(1, 2)
    assert_equal "line2\nline3\n", lazy_ext.extract_lines(2, 99)
    assert_equal "", ivar_ext.extract_lines(1, 0)
    assert_equal "", ivar_ext.extract_lines(3, 1)
    assert_equal "", IvarExtractor.new("").extract_lines(1, 5)
  end

  def test_find_closing_brace_tracks_nesting_and_respects_fallback
    src = "fn foo() {\n  if (x) {\n    bar();\n  }\n}\n"
    ext = IvarExtractor.new(src)

    assert_equal 5, ext.find_closing_brace(0)

    unclosed = IvarExtractor.new("fn broken() {\n  bar();\n")
    assert_equal 1, unclosed.find_closing_brace(0)
    assert_equal 2, unclosed.find_closing_brace(0, fallback: 2)
  end

  def test_find_closing_brace_ignores_strings_and_comments
    src = <<~CODE
      fn foo() {
        const s = "}}}}{{{";
        // }
        /* }}} */
        const t = '\\}';
        # }
        return 1;
      }
    CODE
    ext = IvarExtractor.new(src)
    assert_equal 8, ext.find_closing_brace(0)
  end
end
