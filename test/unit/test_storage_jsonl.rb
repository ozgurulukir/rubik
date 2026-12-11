# frozen_string_literal: true

require_relative "../test_helper"

class TestStorageJsonl < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_jsonl")
  end

  def teardown
    remove_temp_dir(@temp_dir) if @temp_dir && File.directory?(@temp_dir)
  end

  def test_yields_parsed_object_rows_and_returns_zero_skipped
    path = File.join(@temp_dir, "rows.jsonl")
    File.write(path, "{\"a\": 1}\n{\"b\": 2}\n")

    rows = []
    skipped = Rubik::Storage::Jsonl.each_row(path) { |row, _raw| rows << row }

    assert_equal [{ "a" => 1 }, { "b" => 2 }], rows
    assert_equal 0, skipped
  end

  def test_skips_blank_lines_and_counts_malformed_rows
    path = File.join(@temp_dir, "rows.jsonl")
    File.write(path, "{\"a\": 1}\n\nnot json\n{\"b\": 2}\n")

    seen = []
    skipped = Rubik::Storage::Jsonl.each_row(path) { |row, raw| seen << [row, raw] }

    assert_equal [{ "a" => 1 }, nil, { "b" => 2 }], seen.map(&:first)
    assert_equal "not json", seen[1][1], "the raw stripped line is yielded for caller quarantine"
    assert_equal 1, skipped
  end

  def test_non_object_json_yields_nil_and_counts_as_skipped
    path = File.join(@temp_dir, "rows.jsonl")
    File.write(path, "[1, 2]\n\"bare\"\n")

    rows = []
    skipped = Rubik::Storage::Jsonl.each_row(path) { |row, _raw| rows << row }

    assert_equal [nil, nil], rows
    assert_equal 2, skipped, "non-object rows are skipped like malformed ones"
  end

  def test_invalid_utf8_garbage_is_scrubbed_and_skipped_without_raising
    path = File.join(@temp_dir, "rows.jsonl")
    File.binwrite(path, "{\"a\": 1}\n\xFF\xFE\xFF\n")

    rows = []
    raws = []
    skipped = Rubik::Storage::Jsonl.each_row(path) do |row, raw|
      rows << row
      raws << raw
    end

    assert_equal({ "a" => 1 }, rows[0])
    assert_nil rows[1], "binary garbage does not parse — and does not crash the reader"
    assert raws[1].valid_encoding?, "the yielded raw line is scrubbed into valid UTF-8"
    assert_equal 1, skipped
  end

  def test_io_errors_propagate_to_the_caller
    path = File.join(@temp_dir, "missing.jsonl")
    assert_raises(Errno::ENOENT) do
      Rubik::Storage::Jsonl.each_row(path) { |_row, _raw| }
    end
  end
end
