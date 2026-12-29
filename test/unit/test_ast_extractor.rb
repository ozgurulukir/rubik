# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "open3"
require "rbconfig"

class TestASTExtractor < Minitest::Test
  def test_supported_extensions
    exts = Rubik::AST::Extractor.supported_extensions
    assert_includes exts, ".rb"
    assert_includes exts, ".py"
    assert_includes exts, ".go"
    assert_includes exts, ".rs"
    assert_includes exts, ".c"
    assert_includes exts, ".ts"
    assert_includes exts, ".tsx"
    assert_includes exts, ".js"
    assert_includes exts, ".jsx"
  end

  def test_extract_ruby_content
    code = <<~RUBY
      class Calculator
        def add(a, b)
          a + b
        end
      end
    RUBY

    symbols = Rubik::AST::Extractor.extract("calculator.rb", code)
    refute_empty symbols
    names = symbols.map(&:name)
    assert_includes names, "Calculator"
  end

  def test_extract_python_content
    code = <<~PYTHON
      class User:
          def get_name(self):
              return "Alice"
    PYTHON

    symbols = Rubik::AST::Extractor.extract("user.py", code)
    refute_empty symbols
    names = symbols.map(&:name)
    assert_includes names, "User"
  end

  def test_extract_go_content
    code = <<~GO
      package main

      type Server struct{}

      func StartServer() {}
    GO

    symbols = Rubik::AST::Extractor.extract("server.go", code)
    refute_empty symbols
    names = symbols.map(&:name)
    assert(names.any? { |n| n.include?("Server") || n.include?("StartServer") })
  end

  def test_extract_reading_file_from_disk_when_content_nil
    Dir.mktmpdir("ast_extractor_test") do |dir|
      file_path = File.join(dir, "sample.rb")
      File.write(file_path, "class SampleDisk; def run; end; end")

      symbols = Rubik::AST::Extractor.extract(file_path, nil)
      refute_empty symbols
      assert_equal "SampleDisk", symbols.first.name
    end
  end

  def test_extract_case_insensitivity
    code = "class UpperExt; end"
    symbols = Rubik::AST::Extractor.extract("UPPER.RB", code)
    refute_empty symbols
    assert_equal "UpperExt", symbols.first.name
  end

  def test_extract_fallback_for_unknown_extension
    code = "class DefaultFallback; end"
    symbols = Rubik::AST::Extractor.extract("script.unknown", code)
    refute_empty symbols
    assert_equal "DefaultFallback", symbols.first.name
  end

  def test_extract_treesitter_fallback_when_treesitter_returns_nil
    code = "func Helper() {}"
    failed = Rubik::AST::ExtractionResult.new(symbols: [], status: :failed,
                                              source: :none, detail: "simulated parser failure")

    # Tree-Sitter claims the file but fails -> regex fallback takes over
    Rubik::AST::TreeSitterExtractor.stub(:available?, true) do
      Rubik::AST::TreeSitterExtractor.stub(:supports?, true) do
        Rubik::AST::TreeSitterExtractor.stub(:extract_result, failed) do
          symbols = Rubik::AST::Extractor.extract("helper.go", code)
          refute_empty symbols
          names = symbols.map(&:name)
          assert(names.any? { |n| n.include?("Helper") })
        end
      end
    end
  end

  def test_broken_ruby_parse_is_reported_as_failed_not_ok
    skip "prism unavailable" unless Rubik::AST::RubyExtractor::PRISM_AVAILABLE

    broken = "class Foo\n  def ok; end\nend\ndef baz(; end\n"
    result = Rubik::AST::Extractor.extract_result("broken.rb", broken)

    assert_equal :failed, result.status
    assert_equal :ruby, result.source
    refute result.trustworthy?
    assert_match(/Prism/, result.detail.to_s)
  end

  def test_binary_tagged_source_with_invalid_bytes_is_not_a_syntax_error
    skip "prism unavailable" unless Rubik::AST::RubyExtractor::PRISM_AVAILABLE

    source = "class Foo\n  def \xFF; end\nend".b
    result = Rubik::AST::Extractor.extract_result("binary.rb", source)

    assert_equal :ok, result.status
    assert_equal :ruby, result.source
  end

  def test_broken_ruby_file_is_not_cached_or_indexed_as_valid
    skip "prism unavailable" unless Rubik::AST::RubyExtractor::PRISM_AVAILABLE

    Dir.mktmpdir("ast_broken_ruby") do |dir|
      FileUtils.mkdir_p(File.join(dir, ".rubik"))
      path = File.join(dir, "broken.rb")
      File.write(path, "class Foo\n  def ok; end\nend\ndef baz(; end\n")

      graph = Rubik::AST::Graph.new
      graph.index_file(path)
      assert_equal :failed, graph.extraction_status(path)

      store = Rubik::AST::CacheStore.new(root_dir: dir)
      assert graph.save_to_cache(store)
      assert_empty store.load, "a failed extraction must not be persisted as a valid cache entry"
    end
  end

  def test_extract_graceful_rescue_on_exception
    Rubik::AST::RubyExtractor.stub(:extract_result, ->(*_args) { raise StandardError, "Parse error" }) do
      symbols = Rubik::AST::Extractor.extract("broken.rb", "class Broken")
      assert_equal [], symbols
    end
  end

  # Issue #871: tree_sitter_language_pack 2.x removed the process-global
  # `get_parser`; the grammar-pack resolver must treat either API generation
  # as capable.
  def test_available_accepts_either_grammar_pack_api
    get_parser_only = Module.new do
      def self.get_parser(_lang) = nil
    end
    assert Rubik::AST::GrammarPack.available?(get_parser_only),
           "a 1.x-only grammar pack (get_parser) must count as available"

    pack_only = Module.new do
      def self.pack_with_config(_config) = nil
    end
    assert Rubik::AST::GrammarPack.available?(pack_only),
           "a 2.x-only grammar pack (pack_with_config) must count as available"
  end

  def test_available_fails_when_neither_api_exposed
    refute Rubik::AST::GrammarPack.available?(Module.new),
           "a grammar pack exposing neither API must not count as available"
    refute Rubik::AST::GrammarPack.available?(nil)
  end

  def test_extractor_available_gates_on_grammar_pack_availability
    return skip "tree_sitter_language_pack not loaded" unless Rubik::AST::GrammarPack.available?

    Rubik::AST::GrammarPack.stub(:available?, false) do
      refute Rubik::AST::TreeSitterExtractor.available?,
             "the extractor must defer the API-capability decision to GrammarPack"
    end
    assert Rubik::AST::TreeSitterExtractor.available?
  end

  def test_parser_for_resolves_via_pack_api_and_memoizes_per_thread
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    Rubik::AST::TreeSitterExtractor.clear_parsers!
    begin
      parser = Rubik::AST::TreeSitterExtractor.parser_for("bash")
      refute_nil parser
      assert_same parser, Rubik::AST::TreeSitterExtractor.parser_for("bash"),
                  "parser_for must memoize the parser instance per thread"

      tree = parser.parse("echo hello")
      refute_nil tree&.root_node
      refute tree.root_node.has_error, "a trivial bash snippet must parse without errors"
    ensure
      Rubik::AST::TreeSitterExtractor.clear_parsers!
    end
  end

  def test_parser_for_memoizes_acquisition_failure
    skip "tree-sitter unavailable" unless Rubik::AST::TreeSitterExtractor.available?

    Rubik::AST::TreeSitterExtractor.clear_parsers!
    begin
      first = Rubik::AST::TreeSitterExtractor.parser_for("definitely_not_a_language")
      second = Rubik::AST::TreeSitterExtractor.parser_for("definitely_not_a_language")

      assert_nil first, "an unknown language must resolve to nil, not raise"
      assert_nil second
    ensure
      Rubik::AST::TreeSitterExtractor.clear_parsers!
    end
  end

  # --- lazy loading of tree_sitter_language_pack (#1301) -------------------

  def test_require_rubik_does_not_load_tree_sitter_language_pack
    result = probe_tree_sitter_loaded('require "rubik"')

    refute result["tree_sitter_language_pack"], "require 'rubik' must not eagerly load tree_sitter_language_pack"
    refute result["sorbet_runtime"], "require 'rubik' must not eagerly load transitive sorbet-runtime"
    refute result["tree_sitter_const"], "require 'rubik' must not eagerly define TREE_SITTER_AVAILABLE"
  end

  def test_require_entrypoints_do_not_load_tree_sitter_language_pack
    ["rubik/ast/grammar_pack", "rubik/ast", "rubik/security"].each do |entrypoint|
      result = probe_tree_sitter_loaded(%(require "#{entrypoint}"))

      refute result["tree_sitter_language_pack"], "require '#{entrypoint}' must not eagerly load tree_sitter_language_pack"
      refute result["sorbet_runtime"], "require '#{entrypoint}' must not eagerly load transitive sorbet-runtime"
    end
  end

  def test_explicit_available_and_non_polyglot_extraction_stay_lazy
    result = probe_tree_sitter_loaded(<<~RUBY)
      require "rubik/ast"
      raise "expected nil pack to be unavailable" if Rubik::AST::GrammarPack.available?(nil)
      Rubik::AST::Extractor.extract_result("app.rb", "class App; end\\n")
      Rubik::AST::Extractor.extract_result("notes.xyz", "def note; end\\n")
    RUBY

    refute result["tree_sitter_language_pack"], "ruby/unsupported extraction must not load tree_sitter_language_pack"
  end

  def test_first_parser_and_availability_use_load_tree_sitter_lazily
    ast_result = probe_tree_sitter_loaded(<<~RUBY)
      require "rubik/ast"
      raise "expected tree-sitter available" unless Rubik::AST::GrammarPack.available?
      first = Rubik::AST::TreeSitterExtractor.extract_result("app.py", "def greet():\\n    return 1\\n")
      raise "expected :ok, got \#{first.status}" unless first.status == :ok
    RUBY
    assert ast_result["tree_sitter_language_pack"], "first polyglot availability/extraction must load tree_sitter_language_pack"

    sec_result = probe_tree_sitter_loaded(<<~RUBY)
      require "rubik/security"
      invocations, = Rubik::Security::Classifier::Parser.parse("echo hello", shell: "bash")
      raise "expected echo invocation" unless invocations.any? { |i| i.argv.first == "echo" }
    RUBY
    assert sec_result["tree_sitter_language_pack"], "first security parser use must load tree_sitter_language_pack"
  end

  def test_grammar_pack_load_error_is_cached_and_degrades_gracefully
    result = probe_tree_sitter_loaded(<<~RUBY)
      require "rubik/ast"
      attempts = 0
      Rubik::AST::GrammarPack.define_singleton_method(:require) do |name|
        if name == "tree_sitter_language_pack"
          attempts += 1
          raise LoadError, "missing grammar pack"
        end
        super(name)
      end

      raise "expected false on first load" if Rubik::AST::GrammarPack.load_gem
      raise "expected false on second load" if Rubik::AST::GrammarPack.load_gem
      raise "expected 1 attempt, got \#{attempts}" unless attempts == 1
      raise "expected unavailable" if Rubik::AST::TreeSitterExtractor.available?

      extracted = Rubik::AST::TreeSitterExtractor.extract_result("a.py", "def a(): pass\\n")
      raise "expected :unavailable, got \#{extracted.status}" unless extracted.status == :unavailable

      fp = Rubik::AST::CacheStore.extractor_fingerprint
      raise "expected no-ts fingerprint, got \#{fp}" unless fp.end_with?("|no-ts|none")
    RUBY

    refute result["tree_sitter_language_pack"], "missing grammar pack must not be loaded"
  end

  def test_grammar_pack_loader_is_thread_safe
    result = probe_tree_sitter_loaded(<<~RUBY)
      require "rubik/ast/grammar_pack"
      entered = Queue.new
      release = Queue.new
      attempts = 0
      init_done = false

      Rubik::AST::GrammarPack.define_singleton_method(:require) do |name|
        if name == "tree_sitter_language_pack"
          attempts += 1
          Object.const_set(:TreeSitterLanguagePack, Module.new do
            def self.pack_with_config(_cfg) = :partial_pack
          end)
          entered << true
          release.pop
          init_done = true
          true
        else
          super(name)
        end
      end

      t1 = Thread.new { Rubik::AST::GrammarPack.available? }
      entered.pop

      waiter_saw_init = nil
      t2 = Thread.new do
        avail = Rubik::AST::GrammarPack.available?
        waiter_saw_init = init_done
        avail
      end
      Thread.pass until t2.status == "sleep" || !t2.alive?
      release << true

      raise "expected both threads true" unless t1.value && t2.value
      raise "waiter bypassed load mutex before require finished" unless waiter_saw_init
      raise "expected 1 require attempt, got \#{attempts}" unless attempts == 1
    RUBY

    refute result["tree_sitter_language_pack"], "stubbed require must not load real gem"
  end

  private

  def probe_tree_sitter_loaded(body)
    lib_dir = File.expand_path("../../lib", __dir__)
    script = <<~RUBY
      require "json"
      #{body}
      puts JSON.generate(
        tree_sitter_language_pack: $LOADED_FEATURES.any? { |f| f.include?("tree_sitter_language_pack") || f.include?("ts_pack_core_rb") },
        sorbet_runtime: $LOADED_FEATURES.any? { |f| f.include?("sorbet-runtime") },
        tree_sitter_const: Object.const_defined?(:TREE_SITTER_AVAILABLE)
      )
    RUBY

    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I#{lib_dir}", "-e", script)

    assert_predicate status, :success?, "subprocess failed: #{stderr}"
    JSON.parse(stdout)
  end
end
