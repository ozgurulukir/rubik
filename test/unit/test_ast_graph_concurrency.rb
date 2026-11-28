# frozen_string_literal: true

require_relative "../test_helper"

class TestASTGraphConcurrency < Minitest::Test
  def test_index_file_parses_before_acquiring_the_graph_mutex
    graph = Rubik::AST::Graph.new
    mutex = graph.instance_variable_get(:@mutex)
    started = Queue.new
    release = Queue.new
    result = Rubik::AST::ExtractionResult.new(symbols: [], status: :ok, source: :ruby)

    Rubik::AST::Extractor.stub(:extract_result, lambda { |*_args|
      started << true
      release.pop
      result
    }) do
      worker = Thread.new { graph.index_file("app.rb") }
      started.pop

      acquired = mutex.try_lock
      release << true
      mutex.unlock if acquired
      worker.join(2)

      refute worker.alive?, "index_file must finish after the lock is released"
      assert acquired, "the graph mutex must be free while extraction runs"
    end
  end

  def test_indexed_symbols_do_not_retain_their_extractor
    graph = Rubik::AST::Graph.new
    graph.index_file("app.rb", "def answer; 42; end\n")

    symbol = graph.symbols["answer"]
    refute_nil symbol
    loader = symbol.instance_variable_get(:@body_loader)
    refute_kind_of Rubik::AST::RubyExtractor, loader.binding.receiver,
                   "the body loader must not capture the extractor and its full source"
    assert_includes symbol.body, "def answer"
  end

  def test_indexed_checks_membership_without_snapshotting_symbols
    graph = Rubik::AST::Graph.new
    graph.index_file("app.rb", "def app_fn; end\n")

    assert graph.indexed?("app.rb")
    refute graph.indexed?("missing.rb")
  end

  def test_body_loader_still_serves_in_memory_source
    graph = Rubik::AST::Graph.new
    graph.index_file("virtual.rb", "def virtual_fn; 1; end\n")

    symbol = graph.symbols["virtual_fn"]
    assert_equal "def virtual_fn; 1; end\n", symbol.body
  end
end
