# frozen_string_literal: true

# Issue #717 lookup benchmark: builds a synthetic 300-file / ~30k-symbol
# graph and measures the O(N)-prone lookups. Run from the worktree:
#
#   bundle exec ruby dev/bench_ast_lookup_indexes.rb
#
# For a pristine baseline, point RUBIK_BENCH_LIB at another checkout's lib:
#
#   RUBIK_BENCH_LIB=/path/to/main/lib bundle exec ruby dev/bench_ast_lookup_indexes.rb

lib = ENV.fetch("RUBIK_BENCH_LIB", nil)
if lib && !lib.empty?
  $LOAD_PATH.unshift lib
else
  $LOAD_PATH.unshift File.expand_path("../lib", __dir__)
end

require "rubik"
require "tmpdir"
require "fileutils"

FILES = Integer(ENV["RUBIK_BENCH_FILES"] || 300)
METHODS = Integer(ENV["RUBIK_BENCH_METHODS"] || 100)
ITERATIONS = Integer(ENV["RUBIK_BENCH_ITERATIONS"] || 20)

def median(values)
  sorted = values.sort
  mid = sorted.length / 2
  sorted.length.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
end

def measure(iterations)
  values = Array.new(iterations) do |index|
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield index
    (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0
  end
  median(values)
end

def file_content(index)
  body = "class C#{index}\n"
  METHODS.times do |method_index|
    body << "  def m#{method_index}(value)\n    value + #{method_index}\n  end\n"
  end
  body << "  def render_#{index}\n    42\n  end\n"
  body << "  def caller_fn\n    m1(1)\n    m2(2)\n    m3(3)\n  end\nend\n"
  body
end

root = Dir.mktmpdir("rubik_ast_lookup_bench_")
begin
  graph = Rubik::AST::Graph.new
  build_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  FILES.times do |index|
    path = File.join(root, "file_#{index}.rb")
    content = file_content(index)
    File.write(path, content)
    graph.index_file(path, content)
  end
  build_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - build_started) * 1000.0

  symbol_count = graph.symbols.size
  file_count = graph.file_symbols.keys.length

  rows = []
  rows << ["outline_for(absent)", measure(ITERATIONS) { |i| graph.outline_for(File.join(root, "absent_#{i}.rb")) }]
  rows << ["extraction_status(absent)", measure(ITERATIONS) { |i| graph.extraction_status(File.join(root, "absent_#{i}.rb")) }]
  rows << ["remove_file(absent)", measure(ITERATIONS) { |i| graph.remove_file(File.join(root, "absent_#{i}.rb")) }]
  rows << ["search_symbols('render')", measure(ITERATIONS) { graph.search_symbols("render") }]
  rows << ["smart_context_for x3", measure(ITERATIONS) do
    graph.smart_context_for("C0#caller_fn")
    graph.smart_context_for("C1#caller_fn")
    graph.smart_context_for("C2#caller_fn")
  end]

  puts format("files=%<files>d symbols=%<symbols>d build=%<build>.0fms iterations=%<iterations>d",
              files: file_count, symbols: symbol_count, build: build_ms, iterations: ITERATIONS)
  puts "operation                             median ms"
  puts "-" * 48
  rows.each { |name, ms| puts format("%<name>-34s %<ms>12.3f", name: name, ms: ms) }
ensure
  FileUtils.rm_rf(root)
end
