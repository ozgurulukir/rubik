# frozen_string_literal: true

require_relative "../test_helper"

# Issue #821: branch merge must be conflict-aware, not blind last-writer-wins.
# Two subagents touching one path must surface a structured conflict instead of
# silently dropping one side's work; the happy path (disjoint files) stays
# byte-identical to the old merge.
class TestBranchMerge < Minitest::Test
  BM = Rubik::Buffer::Manager
  BranchMerge = Rubik::Orchestrator::Subagent::BranchMerge

  def setup
    @root = Dir.mktmpdir("rubik_branch_merge")
    @manager = BM.new(root_dir: @root)
  end

  def teardown
    remove_temp_dir(@root) if @root
  end

  def write_disk(path, content)
    full = File.join(@root, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.binwrite(full, content)
  end

  # A branch buffer whose `path` is dirty with `content` (original hash = disk).
  def branch_with(path, content)
    BM.new(root_dir: @root).tap { |b| b.write(path, content) }
  end

  def test_branch_only_moved_writes
    write_disk("a.rb", "base")
    branch = branch_with("a.rb", "branch edit")

    result = BranchMerge.merge(branch, @manager)

    assert_equal ["a.rb"], result.written
    assert_empty result.conflicts
    assert_equal "branch edit", @manager.read("a.rb")
  end

  def test_manager_only_moved_keeps_manager_content
    write_disk("a.rb", "base")
    branch = branch_with("a.rb", "base") # dirty but unchanged vs ancestor
    @manager.write("a.rb", "manager edit")

    result = BranchMerge.merge(branch, @manager)

    assert_empty result.written
    assert_equal ["a.rb"], result.superseded
    assert_equal "manager edit", @manager.read("a.rb")
  end

  def test_both_moved_differently_is_a_conflict
    write_disk("a.rb", "base")
    branch = branch_with("a.rb", "branch edit")
    @manager.write("a.rb", "manager edit")

    result = BranchMerge.merge(branch, @manager)

    assert_empty result.written
    assert_equal 1, result.conflicts.size
    conflict = result.conflicts.first
    assert_equal "a.rb", conflict.path
    refute_equal conflict.branch_digest, conflict.manager_digest
    assert_equal "manager edit", @manager.read("a.rb"), "the manager content is not clobbered"
  end

  def test_two_subagents_one_path_reports_a_conflict
    write_disk("a.rb", "base")
    branch1 = branch_with("a.rb", "first agent")
    branch2 = branch_with("a.rb", "second agent")

    BranchMerge.merge(branch1, @manager)
    result = BranchMerge.merge(branch2, @manager)

    assert_equal 1, result.conflicts.size, "the second agent's divergent edit is reported"
    assert_equal "first agent", @manager.read("a.rb"),
                 "the first agent's work is not silently lost; the second is reported as a conflict"
  end

  def test_converged_both_sides_same_content_writes
    write_disk("a.rb", "base")
    branch = branch_with("a.rb", "same")
    @manager.write("a.rb", "same")

    result = BranchMerge.merge(branch, @manager)

    assert_empty result.conflicts
    assert_equal ["a.rb"], result.written
    assert_equal "same", @manager.read("a.rb")
  end

  def test_disjoint_files_are_byte_identical_to_the_old_merge
    write_disk("a.rb", "base-a")
    write_disk("b.rb", "base-b")
    branch = branch_with("a.rb", "branch-a")
    @manager.write("b.rb", "manager-b")

    result = BranchMerge.merge(branch, @manager)

    assert_equal ["a.rb"], result.written
    assert_empty result.conflicts
    assert_equal "branch-a", @manager.read("a.rb")
    assert_equal "manager-b", @manager.read("b.rb"), "the manager's own dirty file is untouched"
  end
end
