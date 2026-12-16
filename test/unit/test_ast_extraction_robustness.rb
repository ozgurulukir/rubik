# frozen_string_literal: true

require_relative "../test_helper"

class TestASTExtractionRobustness < Minitest::Test
  def test_deeply_nested_ruby_source_returns_a_result_instead_of_raising
    # 6000 nested arrays can exhaust the smaller Windows native parser stack
    # before Ruby raises SystemStackError, killing the test process. The
    # rescue path itself is covered platform-independently by
    # test_ruby_extractor_reports_system_stack_error_as_failed.
    skip "6000-deep nesting is not safely testable on Windows" if Rubik::Platform.windows?

    source = ("[" * 6000) + ("]" * 6000)

    result = Rubik::AST::Extractor.extract_result("deep.rb", source)

    assert_instance_of Rubik::AST::ExtractionResult, result
    assert_empty result.symbols
  end

  def test_ruby_extractor_reports_system_stack_error_as_failed
    Rubik::AST::RubyExtractor.stub(:extract_result, ->(*) { raise SystemStackError, "stack level too deep" }) do
      result = Rubik::AST::Extractor.extract_result("deep.rb", "[]")
      assert_equal :failed, result.status
      assert_equal :none, result.source
    end
  end

  def test_warmup_marks_graph_failed_when_indexing_overflows_the_stack
    host = Class.new do
      include Rubik::REPL::AstWarmup

      attr_reader :ast_graph, :indexer_thread

      def initialize
        @ast_graph = Rubik::AST::Graph.new
        @indexer_stop_requested = false
        @indexer_thread = nil
        @runtime_manager = nil
        @cache_store = nil
      end

      def debug_warn(_message); end

      def perform_warm_ast_graph
        raise SystemStackError, "stack level too deep"
      end
    end.new

    host.warm_ast_graph(async: true)
    thread = host.indexer_thread
    thread.join(2)

    refute thread.alive?
    assert_equal :failed, host.ast_graph.warmup_status[:state]
  end

  def test_prism_names_separate_instance_and_singleton_methods
    skip "prism unavailable" unless Rubik::AST::RubyExtractor::PRISM_AVAILABLE

    code = <<~RUBY
      module M
        class Outer
          def build; end
          def self.build; end
          class << self
            def setup; end
          end
        end
      end
    RUBY

    names = Rubik::AST::Extractor.extract("nested.rb", code).map(&:name)

    assert_includes names, "M::Outer#build"
    assert_includes names, "M::Outer.build"
    assert_includes names, "M::Outer.setup"
    refute_includes names, "Outer#build"
  end

  def test_prism_deduplicates_definitions_sharing_a_name_and_line
    skip "prism unavailable" unless Rubik::AST::RubyExtractor::PRISM_AVAILABLE

    names = Rubik::AST::RubyExtractor.extract("dup.rb", "def foo; end; def foo; end\n").map(&:name)
    assert_equal ["foo"], names
  end

  def test_cpp_header_extension_uses_cpp_grammar
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    code = <<~CPP
      namespace app {
      class Box { public: int get() { return 1; } };
      }
    CPP

    result = Rubik::AST::Extractor.extract_result("header.h", code)

    assert_equal :ok, result.status
    assert_includes result.symbols.map(&:name), "app::Box"
    assert_includes result.symbols.map(&:name), "app::Box#get"
  end

  def test_rust_trait_union_and_type_aliases_are_extracted
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    code = <<~RUST
      trait Shape { fn area(&self) -> f64 { 0.0 } }
      union U { a: i32, b: f32 }
      type Alias = i32;
    RUST

    names = Rubik::AST::Extractor.extract("types.rs", code).map(&:name)

    assert_includes names, "Shape"
    assert_includes names, "Shape::area"
    assert_includes names, "U"
    assert_includes names, "Alias"
  end

  def test_typescript_default_class_and_nested_functions_are_extracted
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    code = <<~TS
      export default class { foo() { return 1; } }
      function outer() { function inner() {} }
    TS

    names = Rubik::AST::Extractor.extract("app.ts", code).map(&:name)

    assert_includes names, "default"
    assert_includes names, "default#foo"
    assert_includes names, "outer"
    assert_includes names, "inner"
  end

  def test_named_typescript_class_expression_is_extracted_once
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    symbols = Rubik::AST::Extractor.extract("app.ts", "const Foo = class Bar { baz() {} };\n")

    assert_equal 1, symbols.count { |s| s.name == "Bar" }, "a named class expression must not be visited twice"
    assert_includes symbols.map(&:name), "Bar#baz"
  end

  def test_preproc_include_ends_on_its_own_line
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    symbols = Rubik::AST::Extractor.extract("main.cpp", "#include <vector>\n")

    include_sym = symbols.find { |s| s.kind == :import }
    refute_nil include_sym
    assert_equal 1, include_sym.line_start
    assert_equal 1, include_sym.line_end
  end

  def test_leading_comment_becomes_a_docstring_for_c_symbols
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    symbols = Rubik::AST::Extractor.extract("answer.cpp", "// Returns the answer\nint answer() { return 42; }\n")

    answer = symbols.find { |s| s.name == "answer" }
    refute_nil answer
    assert_equal "// Returns the answer", answer.docstring
  end

  def test_extensionless_ruby_entry_points_are_supported_and_extracted
    assert Rubik::AST::Extractor.supports_path?("Rakefile")
    assert Rubik::AST::Extractor.supports_path?("Gemfile")
    refute Rubik::AST::Extractor.supports_path?("notes.txt")

    result = Rubik::AST::Extractor.extract_result("Rakefile", "def build_it; end\n")
    assert_equal :ok, result.status
    assert_equal :ruby, result.source
    assert_includes result.symbols.map(&:name), "build_it"
  end

  def test_extra_language_extensions_are_supported
    [".mjs", ".mts", ".cc", ".cxx", ".hxx", ".pyi"].each do |ext|
      assert_includes Rubik::AST::Extractor.supported_extensions, ext
    end
  end

  def test_parser_acquisition_failure_is_memoized_and_reports_unavailable
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    calls = 0
    Rubik::AST::TreeSitterExtractor.clear_parsers!
    begin
      # Issue #871: on 2.x per-language acquisition goes through the Pack
      # handle (`pack.parser`), so the failure is pinned at the factory.
      fake_pack = Object.new
      fake_pack.define_singleton_method(:parser) do |_lang|
        calls += 1
        raise TreeSitterLanguagePack::DownloadError, "offline"
      end
      TreeSitterLanguagePack.stub(:pack_with_config, ->(_config) { fake_pack }) do
        first = Rubik::AST::TreeSitterExtractor.extract_result("a.py", "def a(): pass\n")
        second = Rubik::AST::TreeSitterExtractor.extract_result("b.py", "def b(): pass\n")

        assert_equal 1, calls, "a failed parser acquisition must be memoized per language"
        assert_equal :unavailable, first.status
        assert_equal :fallback, first.source
        assert_equal :unavailable, second.status
      end

      fallback = Rubik::AST::Extractor.extract_result("a.py", "def a(): pass\n")
      # Issue #1005: the regex fallback symbols are still merged, but an
      # acquisition failure must never be promoted to an authoritative :ok.
      assert_equal :unavailable, fallback.status
      assert_equal :fallback, fallback.source
    ensure
      Rubik::AST::TreeSitterExtractor.clear_parsers!
    end
  end

  def test_regex_fallbacks_scrub_invalid_utf8_instead_of_raising
    cases = {
      Rubik::AST::PythonExtractor => ["bad.py", "def latin():\n  pass\n"],
      Rubik::AST::TypeScriptExtractor => ["bad.ts", "function latin() {}\n"],
      Rubik::AST::GoExtractor => ["bad.go", "func latin() {}\n"],
      Rubik::AST::RustExtractor => ["bad.rs", "fn latin() {}\n"],
      Rubik::AST::ZigExtractor => ["bad.zig", "fn latin() void {}\n"],
      Rubik::AST::CExtractor => ["bad.c", "int latin() { return 0; }\n"]
    }
    cases.each do |extractor, (file_path, source)|
      bad = "#{source}\xE9".force_encoding("UTF-8")
      names = extractor.extract(file_path, bad).map(&:name)
      assert_includes names, "latin", "#{extractor} must scrub invalid UTF-8"
    end
  end
end
