# frozen_string_literal: true

require_relative "../test_helper"

# Issue #721: one containment contract governs model-facing writes and
# diagnostic ingestion. A directory granted with --rw must be writable through
# write_file/replace_file_content, and diagnostics from outside the primary
# root and every authorized root must never reach the prompt.
class TestWorkspaceContainmentContract < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik_ws_root")
    @allowed = Dir.mktmpdir("rubik_ws_allowed")
    @outside = Dir.mktmpdir("rubik_ws_outside")
    File.binwrite(File.join(@allowed, "scratch.rb"), "class Scratch\nend\n")
    File.binwrite(File.join(@outside, "stranger.rb"), "class Stranger\nend\n")
  end

  def teardown
    [@root, @allowed, @outside].each { |dir| remove_temp_dir(dir) }
  end

  # A persisted empty rw list is what a reload of a read-only grant sees;
  # without it the legacy default makes every allowed dir writable, which
  # would hide whether the explicit grant below is doing the work.
  def manager_with_read_only_allowed_dir
    Rubik::Buffer::Manager.new(
      root_dir: @root,
      allowed_external_dirs: [@allowed],
      config: { "workspace" => { "rw_allowed_dirs" => [] } }
    )
  end

  def rw_manager
    manager = manager_with_read_only_allowed_dir
    manager.add_allowed_dir(@allowed, rw: true)
    manager
  end

  # ---- write tools use the manager's authorization ----------------------

  def test_write_file_edits_a_rw_granted_external_file
    manager = rw_manager
    tool = Rubik::Tools::WriteFileTool.new(manager)
    target = File.join(@allowed, "scratch.rb")

    result = tool.execute("path" => target, "content" => "class Scratch\n  # edited\nend\n")

    refute_includes result.to_s, "Error", "a --rw granted path must be writable through write_file: #{result}"
    assert_equal "class Scratch\n  # edited\nend\n", manager.read(target)

    manager.apply!
    assert_includes File.read(target), "# edited"
  end

  def test_replace_file_content_edits_a_rw_granted_external_file
    manager = rw_manager
    tool = Rubik::Tools::ReplaceFileContentTool.new(manager)
    target = File.join(@allowed, "scratch.rb")

    result = tool.execute("path" => target, "target_content" => "class Scratch",
                          "replacement_content" => "class RenamedScratch")

    refute_includes result.to_s, "Error", "a --rw granted path must be editable through replace_file_content: #{result}"
    assert_includes manager.read(target), "class RenamedScratch"
  end

  def test_explicit_rw_grant_is_what_authorizes_the_external_write
    manager = manager_with_read_only_allowed_dir
    target = File.join(@allowed, "scratch.rb")
    tool = Rubik::Tools::WriteFileTool.new(manager)

    blocked = tool.execute("path" => target, "content" => "corrupted")
    refute_includes blocked.to_s, "Successfully", "a read-only grant must block writes before --rw is given"

    manager.add_allowed_dir(@allowed, rw: true)
    allowed = tool.execute("path" => target, "content" => "class Scratch\n")
    assert_includes allowed.to_s, "Successfully", "the explicit --rw grant must authorize the same path"
  end

  def test_unauthorized_absolute_path_is_refused_with_the_shared_remedy
    tool = Rubik::Tools::WriteFileTool.new(Rubik::Buffer::Manager.new(root_dir: @root))
    target = File.join(@outside, "stranger.rb")

    result = tool.execute("path" => target, "content" => "corrupted")

    refute_includes result.to_s, "Successfully"
    assert_includes result.to_s, "workspace.allow_external_writes: true"
    assert_includes result.to_s, "--rw"
  end

  def test_read_only_allowed_dir_still_blocks_writes_with_the_shared_remedy
    manager = Rubik::Buffer::Manager.new(root_dir: @root)
    manager.add_allowed_dir(@allowed, rw: false)
    tool = Rubik::Tools::WriteFileTool.new(manager)
    target = File.join(@allowed, "scratch.rb")

    result = tool.execute("path" => target, "content" => "corrupted")

    refute_includes result.to_s, "Successfully"
    assert_includes result.to_s, "workspace.allow_external_writes: true"
    assert_includes result.to_s, "!allow-dir"
  end

  # ---- the shared predicate ---------------------------------------------

  def test_contained_under_roots_accepts_primary_and_authorized_roots_only
    assert Rubik::Buffer::PathValidator.contained_under_roots?(File.join(@root, "a.rb"), [@root])
    assert Rubik::Buffer::PathValidator.contained_under_roots?(File.join(@allowed, "a.rb"), [@root, @allowed])
    refute Rubik::Buffer::PathValidator.contained_under_roots?(File.join(@outside, "a.rb"), [@root, @allowed])
    refute Rubik::Buffer::PathValidator.contained_under_roots?(File.join(@root, "a.rb"), []),
           "an empty root list must fail closed"
  end

  def test_contained_under_roots_collapses_dotdot_in_drive_shaped_paths
    root = "C:/Projects/Rubik"

    assert Rubik::Buffer::PathValidator.contained_under_roots?("C:/Projects/Rubik/lib/a.rb", [root])
    refute Rubik::Buffer::PathValidator.contained_under_roots?("C:/Projects/Rubik/../secret.rb", [root]),
           "a drive-shaped .. escape must not be treated as contained"
  end

  def test_containing_root_returns_the_matching_root_or_nil
    assert_equal @root, Rubik::Buffer::PathValidator.containing_root(File.join(@root, "a.rb"), [@root])
    assert_equal @allowed, Rubik::Buffer::PathValidator.containing_root(File.join(@allowed, "a.rb"), [@root, @allowed])
    assert_nil Rubik::Buffer::PathValidator.containing_root(File.join(@outside, "a.rb"), [@root, @allowed])
    assert_nil Rubik::Buffer::PathValidator.containing_root(File.join(@root, "a.rb"), []),
               "an empty root list must fail closed"
  end

  def test_containing_root_collapses_dotdot_in_drive_shaped_paths
    root = "C:/Projects/Rubik"

    assert_equal root, Rubik::Buffer::PathValidator.containing_root("C:/Projects/Rubik/lib/a.rb", [root])
    assert_nil Rubik::Buffer::PathValidator.containing_root("C:/Projects/Rubik/../secret.rb", [root]),
               "a drive-shaped .. escape must not resolve to the root"
  end

  def test_manager_containment_root_delegates_to_the_shared_predicate
    manager = Rubik::Buffer::Manager.new(root_dir: @root, allowed_external_dirs: [@allowed])

    assert_equal [:root, @root], manager.containment_root(File.join(@root, "a.rb"))
    assert_equal [:external, @allowed], manager.containment_root(File.join(@allowed, "a.rb"))
    assert_nil manager.containment_root(File.join(@outside, "a.rb"))
  end

  def test_containing_root_fails_closed_on_a_symlink_escape
    outside = Dir.mktmpdir("rubik_ws_link_outside")
    link = File.join(@root, "escape")
    try_symlink(outside, link)

    assert_nil Rubik::Buffer::PathValidator.containing_root(File.join(link, "a.rb"), [@root]),
               "a link inside the root must not authorize a path outside it"
  ensure
    remove_temp_dir(outside) if outside
  end

  # ---- diagnostic ingestion uses the same contract ----------------------

  def lsp_payload
    [{ "severity" => 1, "message" => "boom",
       "range" => { "start" => { "line" => 0, "character" => 0 } } }]
  end

  def test_collector_discards_paths_outside_every_authorized_root
    collector = Rubik::Diagnostics::Collector.new(root_dir: @root, allowed_external_dirs: [@allowed])

    collector.add_lsp_diagnostics(File.join(@outside, "stranger.rb"), lsp_payload)
    assert_empty collector.entries, "outside-root diagnostics must be discarded"

    collector.add_lsp_diagnostics(File.join(@allowed, "scratch.rb"), lsp_payload)
    assert_equal 1, collector.entries.size, "authorized external dirs still contribute diagnostics"
  end

  def fake_lsp_manager(diagnostics)
    fake = Object.new
    root = @root
    fake.define_singleton_method(:enabled?) { true }
    fake.define_singleton_method(:status_summary) { { servers: { "fake" => { running: true } } } }
    fake.define_singleton_method(:root_dir) { root }
    fake.define_singleton_method(:all_diagnostics) { diagnostics }
    fake
  end

  def test_context_builder_filters_outside_root_diagnostics_before_the_prompt
    inside = File.join(@root, "inside.rb")
    outside = File.join(@outside, "stranger.rb")
    manager = fake_lsp_manager(inside => lsp_payload, outside => lsp_payload)

    xml = Rubik::Prompt::ContextBuilder.build_lsp_xml(manager, allowed_roots: [@root])

    assert_includes xml, "inside.rb"
    refute_includes xml, "stranger.rb", "a scratch copy outside the workspace must not look like source"
  end

  def test_context_builder_drops_absolute_diagnostics_without_any_root_list
    outside = File.join(@outside, "stranger.rb")

    xml = Rubik::Prompt::ContextBuilder.build_lsp_xml(fake_lsp_manager(outside => lsp_payload))

    refute_includes xml, "stranger.rb", "without a root list, absolute paths must fail closed"
  end
end
