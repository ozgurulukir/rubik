# frozen_string_literal: true

require_relative "../test_helper"

class TestFileToolBoundaries < Minitest::Test
  class NativeAutoConfig
    def fetch(_key, _default = nil)
      "auto"
    end
  end

  class NativeOffConfig
    def fetch(_key, _default = nil)
      "off"
    end
  end

  def setup
    @temp_dir = Dir.mktmpdir("rubik_tool_boundaries")
    File.write(File.join(@temp_dir, "needle.txt"), "needle here\n")
    @manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    @index = Rubik::Context::Index.new(root_dir: @temp_dir, native: "off")
    @index.full_scan
  end

  def teardown
    remove_temp_dir(@temp_dir)
  end

  def test_replace_file_content_rejects_invalid_path_before_buffering
    tool = Rubik::Tools::ReplaceFileContentTool.new(@manager)

    result = tool.execute("path" => "a?b.txt", "target_content" => "a", "replacement_content" => "b")

    assert_includes result, "Invalid file path"
    refute @manager.dirty?, "an invalid edit must not enter the buffer to be purged later"
  end

  def test_mixed_line_ending_file_keeps_untouched_lines_byte_identical
    @manager.write("mixed.txt", "a\r\nb\nc\r\n")
    tool = Rubik::Tools::ReplaceFileContentTool.new(@manager)

    result = tool.execute("path" => "mixed.txt", "target_content" => "b", "replacement_content" => "B")

    assert_includes result, "Successfully replaced"
    assert_equal "a\r\nB\nc\r\n", @manager.read("mixed.txt")
  end

  def test_multiline_replacement_adopts_first_line_ending_in_mixed_file
    @manager.write("mixed.txt", "a\r\nb\nc\r\n")
    tool = Rubik::Tools::ReplaceFileContentTool.new(@manager)

    tool.execute("path" => "mixed.txt", "target_content" => "b", "replacement_content" => "X\nY")

    assert_equal "a\r\nX\r\nY\nc\r\n", @manager.read("mixed.txt")
  end

  def test_scoped_replace_preserves_mixed_line_endings
    @manager.write("mixed.txt", "a\r\nb\nc\r\n")
    tool = Rubik::Tools::ReplaceFileContentTool.new(@manager)

    tool.execute("path" => "mixed.txt", "target_content" => "b", "replacement_content" => "B", "start_line" => 2, "end_line" => 2)

    assert_equal "a\r\nB\nc\r\n", @manager.read("mixed.txt")
  end

  def test_write_file_rejects_non_string_content
    tool = Rubik::Tools::WriteFileTool.new(@manager)

    [{ "a" => 1 }, 42].each do |content|
      result = tool.execute("path" => "bad.txt", "content" => content)
      assert_includes result, "must be a string"
    end
    refute @manager.dirty?
  end

  def test_write_file_rejects_oversized_content
    tool = Rubik::Tools::WriteFileTool.new(@manager)
    content = "x" * (Rubik::Tools::WriteFileTool::MAX_CONTENT_BYTES + 1)

    result = tool.execute("path" => "big.txt", "content" => content)

    assert_includes result, "exceeds"
    refute @manager.dirty?
  end

  def test_buffer_manager_write_rejects_oversized_content
    content = "x" * (Rubik::Buffer::Manager::MAX_FILE_BYTES + 1)
    assert_raises(Rubik::Buffer::FileTooLargeError) { @manager.write("big.txt", content) }
  end

  def test_buffer_manager_and_read_file_reject_oversized_disk_file
    big_path = File.join(@temp_dir, "huge.bin")
    File.binwrite(big_path, "")
    File.truncate(big_path, Rubik::Buffer::Manager::MAX_FILE_BYTES + 1)

    assert_raises(Rubik::Buffer::FileTooLargeError) { @manager.read("huge.bin") }
    result = Rubik::Tools::ReadFileTool.new(@manager).execute("path" => "huge.bin")
    assert_includes result, "exceeds"
  end

  def test_replace_file_content_rejects_oversized_replacement_and_result
    tool = Rubik::Tools::ReplaceFileContentTool.new(@manager)
    oversized = "x" * (Rubik::Tools::WriteFileTool::MAX_CONTENT_BYTES + 1)
    res = tool.execute("path" => "needle.txt", "target_content" => "needle", "replacement_content" => oversized)
    assert_includes res, "exceeds"

    File.binwrite(File.join(@temp_dir, "almost.txt"), "needle#{'a' * (Rubik::Tools::WriteFileTool::MAX_CONTENT_BYTES - 6)}")
    res2 = tool.execute("path" => "almost.txt", "target_content" => "needle", "replacement_content" => "1234567890")
    assert_includes res2, "exceeds"
  end

  def test_replace_file_content_coerces_non_numeric_line_bounds_safely
    @manager.write("lines.txt", "one\ntwo\nthree\n")
    tool = Rubik::Tools::ReplaceFileContentTool.new(@manager)
    res = tool.execute("path" => "lines.txt", "target_content" => "two", "replacement_content" => "TWO",
                       "start_line" => { "bad" => 1 }, "end_line" => true)
    assert_includes res, "Successfully replaced"
    assert_equal "one\nTWO\nthree\n", @manager.read("lines.txt")
  end

  def test_read_file_pages_with_each_line_streaming
    @manager.write("paged.txt", "l1\nl2\nl3\nl4\n")
    result = Rubik::Tools::ReadFileTool.new(@manager).execute("path" => "paged.txt", "offset" => 2, "limit" => 2)
    assert_equal "[lines 2-3 of 4 total]\n2: l2\n3: l3\n", result
  end

  def test_native_search_places_path_after_option_terminator
    captured = nil
    runner = lambda do |argv, _root|
      captured = argv
      []
    end

    Rubik::Tools::NativeSearch.search("needle", root_dir: @temp_dir, path: "--pre=/bin/touch /tmp/OWNED", runner: runner)

    assert_equal "--", captured[-2]
    assert_equal "--pre=/bin/touch /tmp/OWNED", captured.last
  end

  def test_path_filter_rejects_nul_bytes
    filter, error = Rubik::Tools::BaseTool.normalize_path_filter("bad\0name", @temp_dir)

    assert_nil filter
    assert_includes error, "null byte"
  end

  def test_read_file_renders_directory_error_without_leaking_exception
    result = Rubik::Tools::ReadFileTool.new(@manager).execute("path" => ".")

    assert_includes result, "FILE ACCESS ERROR"
    assert_includes result, "Actionable Next Steps"
    refute_includes result, "in `read'"
  end

  def test_read_file_renders_nul_path_error_without_leaking_exception
    result = Rubik::Tools::ReadFileTool.new(@manager).execute("path" => "bad\0name.txt")

    assert_includes result, "FILE ACCESS ERROR"
    assert_includes result, "Actionable Next Steps"
    refute_includes result, "in `read'"
  end

  def test_grep_search_renders_nul_path_error_without_leaking_exception
    tool = Rubik::Tools::GrepSearchTool.new(@manager, @index, root_dir: @temp_dir, config: NativeOffConfig.new)

    result = tool.execute("query" => "needle", "path" => "bad\0name")

    assert_includes result, "PATH ACCESS RESTRICTED"
    refute_includes result, "ArgumentError"
  end

  def test_native_search_clamps_unbounded_result_cap
    lines = (1..(Rubik::Tools::NativeSearch::MAX_RESULTS_CAP + 5)).map { |i| "needle #{i}" }
    File.write(File.join(@temp_dir, "many.txt"), lines.join("\n"))

    result = Rubik::Tools::NativeSearch.search("needle", root_dir: @temp_dir, max_results: 10**9)

    skip "rg not installed" if result.nil?
    assert_equal Rubik::Tools::NativeSearch::MAX_RESULTS_CAP, result.size
  end

  def test_grep_search_clamps_max_results_upper_bound
    captured = []
    tool = Rubik::Tools::GrepSearchTool.new(@manager, @index, root_dir: @temp_dir, config: NativeAutoConfig.new)
    search = lambda do |*_args, **kwargs|
      captured << kwargs[:max_results]
      []
    end

    Rubik::Tools::NativeSearch.stub(:available?, true) do
      Rubik::Tools::NativeSearch.stub(:search, search) do
        tool.execute("query" => "needle", "max_results" => 10**9)
      end
    end

    assert_equal [Rubik::Tools::NativeSearch::MAX_RESULTS_CAP], captured
  end

  def test_grep_search_keeps_the_default_for_non_positive_max_results
    captured = []
    tool = Rubik::Tools::GrepSearchTool.new(@manager, @index, root_dir: @temp_dir, config: NativeAutoConfig.new)
    search = lambda do |*_args, **kwargs|
      captured << kwargs[:max_results]
      []
    end

    Rubik::Tools::NativeSearch.stub(:available?, true) do
      Rubik::Tools::NativeSearch.stub(:search, search) do
        tool.execute("query" => "needle", "max_results" => 0)
      end
    end

    assert_equal [50], captured
  end

  def test_parse_line_prefers_the_longest_existing_file_path
    skip "colons are not valid in Windows filenames" if File::ALT_SEPARATOR

    File.write(File.join(@temp_dir, "x.rb"), "needle\n")
    File.write(File.join(@temp_dir, "x.rb:1:fake"), "needle\n")

    match = Rubik::Tools::NativeSearch.parse_line("x.rb:1:fake:1: needle", root_dir: @temp_dir)

    assert_equal "x.rb:1:fake", match[:file]
    assert_equal 1, match[:line]
    assert_equal " needle", match[:content]
  end
end
