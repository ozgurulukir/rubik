# frozen_string_literal: true

require_relative "../test_helper"
require "minitest/mock"
require "rubik/benchmark/synth_repo"
require "rubik/benchmark/runner"

class TestSynthRepo < Minitest::Test
  def setup
    @tmp = Dir.mktmpdir("rubik_test_synth_repo")
  end

  def teardown
    remove_temp_dir(@tmp)
  end

  def test_refuses_to_overwrite_unmarked_non_empty_directory
    victim = File.join(@tmp, "victim")
    FileUtils.mkdir_p(victim)
    precious = File.join(victim, "precious.txt")
    File.binwrite(precious, "keep me\n")

    err = assert_raises(ArgumentError) do
      Rubik::Benchmark::SynthRepo.generate(victim, count: 1)
    end

    assert_includes err.message, "Cannot overwrite"
    assert File.file?(precious), "existing file must survive rejected generate"
    assert_equal "keep me\n", File.binread(precious)
  end

  def test_generates_marker_and_allows_regenerating_marked_repo
    target = File.join(@tmp, "synth")
    assert_equal 3, Rubik::Benchmark::SynthRepo.generate(target, count: 3)
    assert File.file?(File.join(target, Rubik::Benchmark::SynthRepo::MARKER_FILE))

    assert_equal 2, Rubik::Benchmark::SynthRepo.generate(target, count: 2)
    assert File.file?(File.join(target, Rubik::Benchmark::SynthRepo::MARKER_FILE))
  end

  def test_allows_empty_directory_and_force_overwrite
    empty_dir = File.join(@tmp, "empty")
    FileUtils.mkdir_p(empty_dir)
    assert_equal 1, Rubik::Benchmark::SynthRepo.generate(empty_dir, count: 1)

    victim = File.join(@tmp, "forced")
    FileUtils.mkdir_p(victim)
    File.binwrite(File.join(victim, "scratch.txt"), "ok\n")
    assert_equal 1, Rubik::Benchmark::SynthRepo.generate(victim, count: 1, force: true)
    assert File.file?(File.join(victim, Rubik::Benchmark::SynthRepo::MARKER_FILE))
  end

  def test_refuses_filesystem_root_even_with_force
    root = File.dirname(File.expand_path(@tmp))
    root = File.dirname(root) until File.dirname(root) == root

    assert_raises(ArgumentError) do
      Rubik::Benchmark::SynthRepo.generate(root, count: 1, force: true)
    end
  end

  def test_runner_safe_ratio_guards_zero_and_non_positive_denominators
    runner = Rubik::Benchmark::Runner.new

    assert_nil runner.send(:safe_ratio, 1.0, 0.0)
    assert_nil runner.send(:safe_ratio, 0.0, 0.0)
    assert_nil runner.send(:safe_ratio, 1.0, -0.5)
    assert_nil runner.send(:safe_ratio, Float::INFINITY, 1.0)
    assert_equal 2.5, runner.send(:safe_ratio, 5.0, 2.0)
  end

  def test_runner_bench_grep_and_cold_scan_handle_zero_denominator
    repo = File.join(@tmp, "bench_repo")
    Rubik::Benchmark::SynthRepo.generate(repo, count: 5)
    runner = Rubik::Benchmark::Runner.new

    runner.define_singleton_method(:grep_once) { |_dir, native:| native == "on" ? 0.0 : 0.01 }
    runner.define_singleton_method(:scan_once) { |_dir, native:| native == "on" ? 0.0 : 0.01 }

    Rubik::Tools::NativeSearch.stub(:available?, true) do
      res = runner.send(:bench_grep_tool, repo)
      assert res.passed
      assert_includes res.measured, "n/a (10ms / 0ms)"
      refute_includes res.measured, "Infinity"
      refute_includes res.measured, "NaN"
    end

    Rubik::Context::GitLister.stub(:files, ["a.rb"]) do
      res = runner.send(:bench_cold_scan, repo)
      assert res.passed
      assert_includes res.measured, "n/a (10ms / 0ms)"
      refute_includes res.measured, "Infinity"
      refute_includes res.measured, "NaN"
    end
  end
end
