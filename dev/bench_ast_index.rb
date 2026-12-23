# frozen_string_literal: true

# AST semantic-index load benchmark (G14): builds the AST::Graph over a tree,
# then measures index build and repeated lookups. Complements
# bench_ast_extractors.rb (per-file cost decomposition) with an index-level
# view. Usage: ruby dev/bench_ast_index.rb [root_dir]

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "rubik"
require "benchmark"

root = File.expand_path(ARGV[0] || File.expand_path("..", __dir__))
graph = Rubik::AST::Graph.new

scanner = Rubik::Context::Scanner.new(root_dir: root, native: "off")
files = scanner.scan
supported = Rubik::AST::Extractor.supported_extensions
targets = files.keys.select { |k| supported.include?(File.extname(k).downcase) }
puts "== semantic-index load: #{targets.size} supported files under #{root} =="

build_t = Benchmark.realtime do
  targets.each do |rel|
    graph.index_file(File.join(root, rel), File.read(File.join(root, rel)))
  rescue StandardError
    # benchmark keeps going on individual parse failures
  end
end
puts format("index build          %<ms>8.1f ms (%<symbols>d symbols)", ms: build_t * 1000, symbols: graph.symbols.size)

# Sample from the keys actually in the map: index_file keys @file_symbols by
# the absolute path it was given, so a relative-path lookup here would hit the
# Hash default proc every time and measure a guaranteed miss (vacuous metric).
indexed = graph.file_symbols.keys
abort "no files indexed under #{root} — check the path or parse failures" if indexed.empty?
lookup_t = Benchmark.realtime do
  100.times { graph.file_symbols[indexed.sample] }
end
puts format("100 indexed file lookups %<ms>8.2f ms", ms: lookup_t * 1000)

search_t = Benchmark.realtime do
  100.times { graph.search_symbols("test") }
end
puts format("100 substring searches  %<ms>8.1f ms", ms: search_t * 1000)
