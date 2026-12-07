# frozen_string_literal: true

require_relative "../test_helper"

# Incident 2026-12-06: three concurrent coders shared ONE Manager under
# workspace "inherit"; agent B's auto-apply flushed agent A's staged-but-
# unfinished work to disk, and A then truthfully reported "the tree is
# unchanged" on 20-second-stale evidence. `apply!(scope:)` must only ever
# commit the paths its own owner staged.
class TestBufferApplyScopeOwnership < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("rubik_apply_scope")
    @manager = Rubik::Buffer::Manager.new(root_dir: @tmpdir)
  end

  def teardown
    remove_temp_dir(@tmpdir)
  end

  def test_an_agents_apply_must_never_flush_another_agents_staged_files
    @manager.staging_scope = "agent-a"
    @manager.write("a.rb", "a\n")
    @manager.staging_scope = "agent-b"
    @manager.write("b.rb", "b\n")

    applied = @manager.apply!(scope: "agent-b")

    assert_equal ["b.rb"], applied
    assert File.exist?(File.join(@tmpdir, "b.rb")), "scope B's path must reach disk"
    refute File.exist?(File.join(@tmpdir, "a.rb")), "scope A's path must NOT reach disk"
    assert @manager.dirty_files.key?("a.rb"), "scope A's path must STILL be dirty (not cleared, not reverted)"
    refute @manager.dirty_files.key?("b.rb")
    assert_equal ["a.rb"], @manager.last_scope_skipped
  end

  def test_an_unscoped_root_apply_still_flushes_every_scope
    @manager.staging_scope = "agent-a"
    @manager.write("a.rb", "a\n")
    @manager.staging_scope = "agent-b"
    @manager.write("b.rb", "b\n")

    applied = @manager.apply!

    assert_equal ["a.rb", "b.rb"], applied.sort
    assert File.exist?(File.join(@tmpdir, "a.rb"))
    assert File.exist?(File.join(@tmpdir, "b.rb"))
    assert_empty @manager.dirty_files
  end

  def test_a_scope_that_staged_nothing_flushes_nothing_and_loses_nothing
    @manager.staging_scope = "agent-a"
    @manager.write("a.rb", "a\n")

    applied = @manager.apply!(scope: "agent-c")

    assert_equal [], applied
    refute File.exist?(File.join(@tmpdir, "a.rb")), "an unrelated scope must not flush agent A's work"
    assert @manager.dirty_files.key?("a.rb")
    assert_equal "a\n", @manager.read("a.rb"), "the staged content must survive intact"
  end

  # The early return in AutoApply.apply_and_sync keys off dirty?(scope:) — if it
  # asked the un-scoped predicate, a foreign owner's dirt would send this scope
  # into an apply that has nothing of its own to flush.
  def test_dirty_predicate_is_scope_aware
    @manager.staging_scope = "agent-a"
    @manager.write("a.rb", "a\n")

    assert @manager.dirty?(scope: "agent-a")
    refute @manager.dirty?(scope: "agent-b")
    assert @manager.dirty?
    assert @manager.dirty?("a.rb")
  end

  def test_scoped_view_isolates_concurrent_writers_without_mutating_root_scope
    view_a = Rubik::Buffer::ScopedView.new(@manager, scope: "subagent:subagent-1")
    view_b = Rubik::Buffer::ScopedView.new(@manager, scope: "subagent:subagent-2")

    view_a.write("a.rb", "a\n")
    view_b.write("b.rb", "b\n")

    assert_nil @manager.staging_scope, "root manager staging_scope must remain nil"
    assert view_a.dirty?
    assert view_b.dirty?

    applied = view_b.apply!
    assert_equal ["b.rb"], applied
    assert File.exist?(File.join(@tmpdir, "b.rb"))
    refute File.exist?(File.join(@tmpdir, "a.rb")), "view B's apply! must not flush view A's file"
    assert view_a.dirty?
    refute view_b.dirty?
  end
end
