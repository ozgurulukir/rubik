# frozen_string_literal: true

require_relative "../test_helper"

# Regression tests for the pasted-session findings: list_files/grep path
# filters silently failing on absolute paths, and the finish path double
# printing the final answer.
class TestPathFilterNormalization < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir
    FileUtils.mkdir_p(File.join(@temp_dir, "lib"))
    File.write(File.join(@temp_dir, "lib", "greeter.rb"), "class Greeter; end\n")
    # A sibling directory whose name merely starts with "lib" must not be
    # swept into a `path: "lib"` filter (directory-boundary matching).
    FileUtils.mkdir_p(File.join(@temp_dir, "libfoo"))
    File.write(File.join(@temp_dir, "libfoo", "decoy.rb"), "Greeter decoy\n")
    File.write(File.join(@temp_dir, "readme.md"), "hi\n")

    # An operator-granted additional root OUTSIDE the primary workspace
    # (issue #806): a sibling scratch tree the traversal tools must accept.
    @extra_dir = Dir.mktmpdir("rubik_granted_extra")
    FileUtils.mkdir_p(File.join(@extra_dir, "notes"))
    File.write(File.join(@extra_dir, "notes", "shared.md"), "Shared note\n")

    @index = Rubik::Context::Index.new(root_dir: @temp_dir, native: "off")
    @index.full_scan
    # Production wiring: Buffer::Manager and the context index receive the
    # SAME workspace.additional_roots (service_catalog), so the grep
    # memory-read path can resolve the index's dot-dot keys inside the
    # granted root.
    @buffer = Rubik::Buffer::Manager.new(root_dir: @temp_dir, additional_roots: [@extra_dir])
  end

  def teardown
    FileUtils.remove_entry(@temp_dir)
    FileUtils.remove_entry(@extra_dir)
  end

  # Builds an index that actually indexes the granted additional root
  # (the runtime wiring: workspace.auto_index_additional, issue #806).
  def granted_index
    index = Rubik::Context::Index.new(root_dir: @temp_dir, additional_roots: [@extra_dir], native: "off")
    index.full_scan
    index
  end

  def granted_extra_key(suffix)
    # The scanner keys unrelated additional roots relative to the primary
    # root (dot-dot climbing) — the same namespace the normalized filter
    # must use for downstream lookups.
    "../#{File.basename(@extra_dir)}#{suffix}"
  end

  def test_list_files_accepts_absolute_path_under_root
    tool = Rubik::Tools::ListFilesTool.new(@index, root_dir: @temp_dir)
    res = tool.execute({ "path" => File.join(@temp_dir, "lib") })
    assert_includes res, "lib/greeter.rb"
  end

  def test_list_files_accepts_backslash_absolute_path
    tool = Rubik::Tools::ListFilesTool.new(@index, root_dir: @temp_dir)
    res = tool.execute({ "path" => "#{@temp_dir.tr('/', '\\')}\\lib" })
    assert_includes res, "lib/greeter.rb"
  end

  def test_list_files_root_itself_lists_everything
    tool = Rubik::Tools::ListFilesTool.new(@index, root_dir: @temp_dir)
    res = tool.execute({ "path" => @temp_dir })
    assert_includes res, "lib/greeter.rb"
    assert_includes res, "readme.md"
  end

  def test_list_files_path_outside_root_is_a_helpful_error
    tool = Rubik::Tools::ListFilesTool.new(@index, root_dir: @temp_dir)
    res = tool.execute({ "path" => "C:/elsewhere/project" })
    assert_includes res, "outside the project workspace"
    assert_includes res, "relative to the project root"
  end

  def test_list_files_no_match_hints_relative_paths
    tool = Rubik::Tools::ListFilesTool.new(@index, root_dir: @temp_dir)
    res = tool.execute({ "path" => "nope" })
    assert_includes res, "No matching files found for 'nope'"
    assert_includes res, "relative to the project root"
  end

  def test_grep_accepts_absolute_path_filter
    tool = Rubik::Tools::GrepSearchTool.new(@buffer, @index, root_dir: @temp_dir, config: NativeOffConfig2.new)
    res = tool.execute({ "query" => "Greeter", "path" => File.join(@temp_dir, "lib") })
    assert_includes res, "lib/greeter.rb:1:"
  end

  def test_grep_path_outside_root_is_a_helpful_error
    tool = Rubik::Tools::GrepSearchTool.new(@buffer, @index, root_dir: @temp_dir, config: NativeOffConfig2.new)
    res = tool.execute({ "query" => "Greeter", "path" => "C:/elsewhere/other" })
    assert_includes res, "outside the project workspace"
  end

  def test_list_files_path_filter_respects_directory_boundary
    tool = Rubik::Tools::ListFilesTool.new(@index, root_dir: @temp_dir)
    res = tool.execute({ "path" => "lib" })
    assert_includes res, "lib/greeter.rb"
    refute_includes res, "libfoo/decoy.rb", "'lib' filter must not match 'libfoo/'"
  end

  def test_grep_path_filter_respects_directory_boundary
    tool = Rubik::Tools::GrepSearchTool.new(@buffer, @index, root_dir: @temp_dir, config: NativeOffConfig2.new)
    res = tool.execute({ "query" => "Greeter", "path" => "lib" })
    assert_includes res, "lib/greeter.rb:1:"
    refute_includes res, "libfoo/decoy.rb", "'lib' filter must not match 'libfoo/'"
  end

  def test_normalize_path_filter_cases
    root = "C:/work/proj"
    assert_equal ["", nil], Rubik::Tools::BaseTool.normalize_path_filter("", root)
    assert_equal ["", nil], Rubik::Tools::BaseTool.normalize_path_filter(".", root)
    assert_equal ["lib", nil], Rubik::Tools::BaseTool.normalize_path_filter("./lib", root)
    assert_equal ["lib/sub", nil], Rubik::Tools::BaseTool.normalize_path_filter("C:/work/proj/lib/sub", root)
    assert_equal ["lib/sub", nil], Rubik::Tools::BaseTool.normalize_path_filter("C:\\work\\proj\\lib\\sub", root)
    filter, error = Rubik::Tools::BaseTool.normalize_path_filter("C:/elsewhere", root)
    assert_nil filter
    assert_includes error, "outside the project workspace"
  end

  # Issue #806: an operator-granted additional root is accepted with the
  # SAME exact-or-prefix dialect as the primary root; the returned filter is
  # expressed in the scanner's key namespace for that root so downstream
  # index lookups keep working.
  def test_normalize_path_filter_matches_additional_roots
    root = "C:/work/proj"
    granted = "C:/work/shared"
    assert_equal ["../shared", nil], Rubik::Tools::BaseTool.normalize_path_filter(granted, root, additional_roots: [granted])
    assert_equal ["../shared/pkg/a.rb", nil],
                 Rubik::Tools::BaseTool.normalize_path_filter("C:/work/shared/pkg/a.rb", root, additional_roots: [granted])
    assert_equal ["../shared/pkg/a.rb", nil],
                 Rubik::Tools::BaseTool.normalize_path_filter("C:\\work\\shared\\pkg\\a.rb", root, additional_roots: [granted])
    assert_equal ["../shared/pkg/a.rb", nil],
                 Rubik::Tools::BaseTool.normalize_path_filter("C:\\work\\shared\\pkg\\a.rb", root,
                                                              additional_roots: ["C:\\work\\shared\\"])
    # Windows portability: root matching stays case-insensitive.
    assert_equal ["../shared", nil], Rubik::Tools::BaseTool.normalize_path_filter("C:/WORK/Shared", root, additional_roots: [granted])
  end

  def test_normalize_path_filter_primary_root_takes_precedence
    root = "C:/work/proj"
    granted = "C:/work/shared"
    assert_equal ["", nil], Rubik::Tools::BaseTool.normalize_path_filter(root, root, additional_roots: [granted])
    assert_equal ["lib/sub", nil], Rubik::Tools::BaseTool.normalize_path_filter("C:/work/proj/lib/sub", root, additional_roots: [granted])
  end

  def test_normalize_path_filter_still_rejects_ungranted_paths
    filter, error = Rubik::Tools::BaseTool.normalize_path_filter("C:/elsewhere", "C:/work/proj",
                                                                 additional_roots: ["C:/work/shared"])
    assert_nil filter
    assert_includes error, "outside the project workspace"
  end

  def test_list_files_accepts_directory_inside_additional_root
    tool = Rubik::Tools::ListFilesTool.new(granted_index, root_dir: @temp_dir)
    res = tool.execute({ "path" => File.join(@extra_dir, "notes") })
    assert_includes res, granted_extra_key("/notes/shared.md")
    refute_includes res, "lib/greeter.rb", "an additional-root filter must not leak primary-root files"
  end

  def test_list_files_accepts_the_additional_root_itself
    tool = Rubik::Tools::ListFilesTool.new(granted_index, root_dir: @temp_dir)
    res = tool.execute({ "path" => @extra_dir })
    assert_includes res, granted_extra_key("/notes/shared.md")
    refute_includes res, "readme.md", "listing a granted root must not sweep in the primary root"
  end

  def test_list_files_rejection_message_lists_granted_roots
    tool = Rubik::Tools::ListFilesTool.new(granted_index, root_dir: @temp_dir)
    res = tool.execute({ "path" => "/definitely/elsewhere" })
    assert_includes res, "outside the project workspace"
    assert_includes res, @extra_dir, "the honest-disclosure list must include the granted root"
  end

  def test_grep_accepts_file_inside_additional_root
    tool = Rubik::Tools::GrepSearchTool.new(@buffer, granted_index, root_dir: @temp_dir, config: NativeOffConfig2.new)
    res = tool.execute({ "query" => "Shared note", "path" => File.join(@extra_dir, "notes") })
    assert_includes res, "#{granted_extra_key('/notes/shared.md')}:1:"
  end

  def test_grep_still_rejects_paths_outside_every_granted_root
    tool = Rubik::Tools::GrepSearchTool.new(@buffer, granted_index, root_dir: @temp_dir, config: NativeOffConfig2.new)
    res = tool.execute({ "query" => "Shared note", "path" => "/definitely/elsewhere" })
    assert_includes res, "outside the project workspace"
    assert_includes res, @extra_dir
  end
end

class NativeOffConfig2
  def fetch(_key, _default = nil)
    "off"
  end
end
