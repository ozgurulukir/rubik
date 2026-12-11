# frozen_string_literal: true

require_relative "../test_helper"

class TestBufferApplyConflict < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_conflict_test")
    @event_bus = Rubik::EventBus.new
  end

  def teardown
    FileUtils.remove_entry(@temp_dir)
  end

  def test_apply_detects_conflict_and_skips_by_default
    file_path = File.join(@temp_dir, "test.txt")
    File.binwrite(file_path, "initial content\n")

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir, event_bus: @event_bus)
    manager.read("test.txt")
    manager.write("test.txt", "buffered content\n")

    # External process modifies the file on disk
    File.binwrite(file_path, "external modified content\n")

    applied = manager.apply!

    assert_empty applied
    assert_equal ["test.txt"], manager.last_conflicts
    assert manager.dirty?("test.txt")
    assert_equal "external modified content\n", File.read(file_path)
    assert_equal "buffered content\n", manager.read("test.txt")
  end

  def test_apply_conflict_with_overwrite_policy
    file_path = File.join(@temp_dir, "test.txt")
    File.binwrite(file_path, "initial content\n")

    config = { "buffer" => { "on_external_modification" => "overwrite" } }
    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir, config: config, event_bus: @event_bus)
    manager.read("test.txt")
    manager.write("test.txt", "buffered content\n")

    # External modification
    File.binwrite(file_path, "external modified content\n")

    applied = manager.apply!

    assert_equal ["test.txt"], applied
    assert_empty manager.last_conflicts
    refute manager.dirty?("test.txt")
    assert_equal "buffered content\n", File.read(file_path)
  end

  def test_external_modification_policy_reads_flat_dotted_keys
    file_path = File.join(@temp_dir, "test.txt")
    File.binwrite(file_path, "initial content\n")

    config = { "buffer.on_external_modification" => "overwrite" }
    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir, config: config, event_bus: @event_bus)
    manager.read("test.txt")
    manager.write("test.txt", "buffered content\n")
    File.binwrite(file_path, "external modified content\n")

    assert_equal ["test.txt"], manager.apply!,
                 "a flat dotted config key must resolve like the nested shape"
  end

  def test_external_modification_policy_defaults_to_skip_without_config
    file_path = File.join(@temp_dir, "test.txt")
    File.binwrite(file_path, "initial content\n")

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir, config: nil, event_bus: @event_bus)
    manager.read("test.txt")
    manager.write("test.txt", "buffered content\n")
    File.binwrite(file_path, "external modified content\n")

    applied = manager.apply!

    assert_empty applied, "a nil config must fall back to the skip policy"
    assert_equal ["test.txt"], manager.last_conflicts
  end

  def test_apply_emits_buffer_apply_conflict_event
    file_path = File.join(@temp_dir, "conflict.txt")
    File.binwrite(file_path, "version 1\n")

    conflict_events = []
    @event_bus.subscribe(:buffer_apply_conflict) do |payload|
      conflict_events << payload
    end

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir, event_bus: @event_bus)
    manager.read("conflict.txt")
    manager.write("conflict.txt", "version buffer\n")

    # External modification
    File.binwrite(file_path, "version external\n")

    manager.apply!

    assert_equal 1, conflict_events.size
    assert_equal "conflict.txt", conflict_events.first[:path]
    assert_equal ["conflict.txt"], conflict_events.first[:paths]
    assert conflict_events.first[:paths].frozen?, "Event paths array must be frozen"
    assert manager.last_conflicts.frozen?, "last_conflicts must be frozen"
  end

  def test_apply_conflict_when_new_file_created_on_disk_externally
    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir, event_bus: @event_bus)
    manager.write("new_file.txt", "buffered new file\n")

    # External actor created the file before apply
    File.binwrite(File.join(@temp_dir, "new_file.txt"), "external unexpected file\n")

    applied = manager.apply!

    assert_empty applied
    assert_equal ["new_file.txt"], manager.last_conflicts
    assert_equal "external unexpected file\n", File.read(File.join(@temp_dir, "new_file.txt"))
  end

  def test_apply_clean_write_no_conflict
    file_path = File.join(@temp_dir, "clean.txt")
    File.binwrite(file_path, "clean baseline\n")

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir, event_bus: @event_bus)
    manager.read("clean.txt")
    manager.write("clean.txt", "clean modification\n")

    applied = manager.apply!

    assert_equal ["clean.txt"], applied
    assert_empty manager.last_conflicts
    assert_equal "clean modification\n", File.read(file_path)
  end

  def test_apply_partial_success_with_mixed_conflict_and_clean
    f1 = File.join(@temp_dir, "f1.txt")
    f2 = File.join(@temp_dir, "f2.txt")
    File.binwrite(f1, "f1 init\n")
    File.binwrite(f2, "f2 init\n")

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir, event_bus: @event_bus)
    manager.read("f1.txt")
    manager.read("f2.txt")
    manager.write("f1.txt", "f1 buffer\n")
    manager.write("f2.txt", "f2 buffer\n")

    # Modify f1 on disk, leave f2 unchanged
    File.binwrite(f1, "f1 external\n")

    applied = manager.apply!

    assert_equal ["f2.txt"], applied
    assert_equal ["f1.txt"], manager.last_conflicts
    assert_equal "f1 external\n", File.read(f1)
    assert_equal "f2 buffer\n", File.read(f2)
  end

  def test_reset_clears_last_conflicts
    f1 = File.join(@temp_dir, "f1.txt")
    File.binwrite(f1, "init\n")

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir, event_bus: @event_bus)
    manager.read("f1.txt")
    manager.write("f1.txt", "buffer\n")
    File.binwrite(f1, "external\n")

    manager.apply!
    assert_equal ["f1.txt"], manager.last_conflicts

    manager.reset!
    assert_empty manager.last_conflicts
  end

  def test_apply_buffer_tool_output_includes_conflict_warning
    f1 = File.join(@temp_dir, "test.txt")
    File.binwrite(f1, "init\n")

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    manager.read("test.txt")
    manager.write("test.txt", "buffer mod\n")
    File.binwrite(f1, "ext mod\n")

    tool = Rubik::Tools::ApplyBufferTool.new(manager)
    result = tool.execute

    assert_includes result, "[CONFLICT] test.txt:"
    assert_includes result, "disk content changed since last read — skipped to prevent data loss."
    assert_includes result, 'Call read_file(path: "test.txt", reload: true)'
  end

  def test_apply_buffer_tool_reports_mixed_conflict_as_error
    clean = File.join(@temp_dir, "clean.txt")
    conflicted = File.join(@temp_dir, "conflict.txt")
    File.binwrite(clean, "clean init\n")
    File.binwrite(conflicted, "conflict init\n")

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    manager.read("clean.txt")
    manager.read("conflict.txt")
    manager.write("clean.txt", "clean buffer\n")
    manager.write("conflict.txt", "conflict buffer\n")
    File.binwrite(conflicted, "external change\n")

    result = Rubik::Tools::ApplyBufferTool.new(manager).execute

    assert_predicate result, :error?, "a mixed apply must not be reported as success"
    assert result.start_with?("Successfully applied 1 modified file(s) to disk: clean.txt"),
           "the applied line stays first for the model's retry reasoning"
    assert_includes result, "[CONFLICT] conflict.txt:"

    normalized = Rubik::Tools::ResultNormalizer.normalize(result, tool_name: "apply_buffer")
    assert_equal :error, normalized.status
  end

  def test_read_file_tool_supports_reload_param
    file_path = File.join(@temp_dir, "test.txt")
    File.binwrite(file_path, "initial content\n")

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    tool = Rubik::Tools::ReadFileTool.new(manager)

    # Schema exposes reload and from_disk
    assert_equal "boolean", tool.params_schema.dig(:properties, :reload, :type)
    assert_equal "boolean", tool.params_schema.dig(:properties, :from_disk, :type)

    manager.read("test.txt")
    manager.write("test.txt", "dirty buffer content\n")

    # External modification
    File.binwrite(file_path, "fresh external content\n")

    # Standard read_file returns dirty buffer
    buffered = tool.execute("path" => "test.txt")
    assert_includes buffered, "dirty buffer content"
    assert manager.dirty?("test.txt")

    # read_file with from_disk: true reads disk without modifying dirty buffer
    from_disk_content = tool.execute("path" => "test.txt", "from_disk" => true)
    assert_includes from_disk_content, "fresh external content"
    assert manager.dirty?("test.txt")
    assert_equal "dirty buffer content\n", manager.read("test.txt")

    # read_file with reload: true fetches from disk and clears dirty buffer
    reloaded = tool.execute("path" => "test.txt", "reload" => true)
    assert_includes reloaded, "fresh external content"
    refute manager.dirty?("test.txt")
  end

  def test_read_with_from_disk_inspects_disk_without_modifying_dirty_buffer
    file_path = File.join(@temp_dir, "from_disk_test.txt")
    File.binwrite(file_path, "original disk 1\n")

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    manager.read("from_disk_test.txt")
    manager.write("from_disk_test.txt", "uncommitted edit\n")

    File.binwrite(file_path, "external disk 2\n")

    # from_disk: true returns external disk content without touching buffer
    disk_val = manager.read("from_disk_test.txt", from_disk: true)
    assert_equal "external disk 2\n", disk_val
    assert manager.dirty?("from_disk_test.txt")
    assert_equal "uncommitted edit\n", manager.read("from_disk_test.txt")
  end

  def test_read_with_reload_and_from_disk_clears_buffer_and_returns_disk
    file_path = File.join(@temp_dir, "combo_test.txt")
    File.binwrite(file_path, "original disk 1\n")

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    manager.read("combo_test.txt")
    manager.write("combo_test.txt", "uncommitted edit\n")

    File.binwrite(file_path, "external disk 2\n")

    # When both reload: true and from_disk: true are passed, reload clears dirty buffer
    val = manager.read("combo_test.txt", reload: true, from_disk: true)
    assert_equal "external disk 2\n", val
    refute manager.dirty?("combo_test.txt")
  end

  def test_context_builder_renders_conflicts_in_buffer_xml
    file_path = File.join(@temp_dir, "conflict_file.rb")
    File.binwrite(file_path, "disk 1\n")

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    manager.read("conflict_file.rb")
    manager.write("conflict_file.rb", "buf 1\n")
    File.binwrite(file_path, "disk 2\n")

    manager.apply!
    assert_equal ["conflict_file.rb"], manager.last_conflicts

    xml = Rubik::Prompt::ContextBuilder.build_buffer_xml(manager)
    assert_includes xml, '<conflicts count="1">'
    assert_includes xml, '<conflict path="conflict_file.rb" reason="externally modified on disk" />'
    assert_includes xml, "Conflict: 1 file(s) had external disk modifications"
  end

  def test_context_builder_operational_rules_includes_conflict_guidance
    xml = Rubik::Prompt::Doctrine.operational_rules_xml
    assert_includes xml, "read_file(path: \"...\", reload: true)"
  end

  def test_read_with_reload_resolves_conflict_by_syncing_with_disk
    file_path = File.join(@temp_dir, "test.txt")
    File.binwrite(file_path, "initial content\n")

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    manager.read("test.txt")
    manager.write("test.txt", "buffered content\n")

    # External modification
    File.binwrite(file_path, "external modified content\n")

    # Before reload, normal read returns dirty buffer
    assert_equal "buffered content\n", manager.read("test.txt")
    assert manager.dirty?("test.txt")

    # Re-reading with reload: true fetches fresh disk content and clears dirty buffer & conflicts
    fresh = manager.read("test.txt", reload: true)
    assert_equal "external modified content\n", fresh
    refute manager.dirty?("test.txt")
    assert_empty manager.last_conflicts
  end

  def test_discard_clears_dirty_buffer_and_conflicts
    file_path = File.join(@temp_dir, "test.txt")
    File.binwrite(file_path, "initial content\n")

    manager = Rubik::Buffer::Manager.new(root_dir: @temp_dir)
    manager.read("test.txt")
    manager.write("test.txt", "buffered content\n")

    assert manager.dirty?("test.txt")
    manager.discard("test.txt")
    refute manager.dirty?("test.txt")
    assert_equal "initial content\n", manager.read("test.txt")
  end
end
