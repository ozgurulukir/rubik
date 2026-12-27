# frozen_string_literal: true

require_relative "../test_helper"

class TestSessionRecorder < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir
    @recorder = Rubik::Session::Recorder.new(sessions_dir: @temp_dir, session_name: "test_session.jsonl")
  end

  def teardown
    FileUtils.remove_entry(@temp_dir)
  end

  def test_records_jsonl_events
    @recorder.record("input", "hello world")
    @recorder.record("command", raw: "!status")

    lines = File.readlines(@recorder.session_file)
    assert_equal 2, lines.size

    e1 = JSON.parse(lines[0])
    assert_equal "input", e1["type"]
    assert_equal "hello world", e1["payload"]
  end

  def test_masks_api_key_patterns
    fake_key = "sk-proj-123456789012345678901234"
    fake_aws = "AKIAIOSFODNN7EXAMPLE"

    @recorder.record("input", "api key is #{fake_key} and aws key is #{fake_aws}")

    lines = File.readlines(@recorder.session_file)
    content = lines.first
    refute_includes content, fake_key
    refute_includes content, fake_aws
    assert_includes content, "***MASKED***"
  end

  def test_read_history
    15.times do |i|
      @recorder.record("input", "cmd #{i}")
    end

    history = @recorder.read_history(5)
    assert_equal 5, history.size
    assert_equal "cmd 14", history.last["payload"]
  end

  def test_events_capped_at_max_recent_events
    600.times do |i|
      @recorder.record("input", "event #{i}")
    end

    assert_equal Rubik::Session::Recorder::MAX_RECENT_EVENTS, @recorder.events.size
    assert_equal "event 599", @recorder.events.last["payload"]
    assert_equal "event 100", @recorder.events.first["payload"]

    # File on disk still holds all 600 events
    assert_equal 600, File.readlines(@recorder.session_file).size
  end

  def test_switch_session_file_capped_at_max_recent_events
    large_file = File.join(@temp_dir, "large_session.jsonl")
    File.open(large_file, "w") do |f|
      600.times do |i|
        f.puts(JSON.dump({ "ts" => Time.now.iso8601, "type" => "input", "payload" => "history #{i}" }))
      end
    end

    @recorder.switch_session_file(large_file, cleanup_empty_current: false)
    # 500 loaded from file, plus 1 session_resumed event, capped at 500
    assert_equal Rubik::Session::Recorder::MAX_RECENT_EVENTS, @recorder.events.size
    assert_equal "session_resumed", @recorder.events.last["type"]
  end
  # ── Issue #598: save provenance + durability barrier ──

  def test_switch_session_file_records_pre_save_session_id_as_parent
    @recorder.record("input", "before switch")
    pre_save_id = @recorder.session_id

    target = File.join(@temp_dir, "saved_copy.jsonl")
    @recorder.switch_session_file(target, cleanup_empty_current: false, parent_session_id: pre_save_id)

    resumed = @recorder.events.last
    assert_equal "session_resumed", resumed["type"]
    assert_equal pre_save_id, resumed["payload"]["parent_session_id"]
    refute_equal File.basename(target, ".jsonl"), resumed["payload"]["parent_session_id"]
  end

  def test_flush_is_safe_without_a_file
    recorder = Rubik::Session::Recorder.new(sessions_dir: @temp_dir, session_name: "never_recorded.jsonl")
    recorder.flush # no exception, no file created
    refute File.exist?(recorder.session_file)
  end

  def test_flush_after_record_keeps_file_consistent
    @recorder.record("input", "x")
    @recorder.flush
    assert_equal 1, File.readlines(@recorder.session_file).size
  end

  # Issue #1136: size-based rotation keeps a .1 backup and owner-only mode.
  def test_write_event_rotates_when_exceeding_max_file_bytes
    recorder = Rubik::Session::Recorder.new(
      sessions_dir: @temp_dir,
      session_name: "rotate.jsonl",
      max_file_bytes: 120
    )
    recorder.record("input", "a" * 150)
    recorder.record("input", "after-rotate")

    backup = "#{recorder.session_file}.1"
    assert File.exist?(backup), "expected rotated backup file #{backup}"
    assert_includes File.read(backup), "a" * 150
    assert_includes File.read(recorder.session_file), "after-rotate"
    refute_includes File.read(recorder.session_file), "a" * 150
    return if Gem.win_platform?

    assert_equal 0o600, File.stat(backup).mode & 0o777
    assert_equal 0o600, File.stat(recorder.session_file).mode & 0o777
  end

  def test_write_event_rotates_again_when_backup_already_exists
    recorder = Rubik::Session::Recorder.new(
      sessions_dir: @temp_dir,
      session_name: "rotate_twice.jsonl",
      max_file_bytes: 120
    )
    backup = "#{recorder.session_file}.1"
    real_rename = File.method(:rename)
    windows_rename = lambda { |src, dst|
      raise Errno::EEXIST, "stubbed Windows rename failure" if File.exist?(dst)

      real_rename.call(src, dst)
    }

    File.stub(:rename, windows_rename) do
      recorder.record("input", "a" * 150)
      recorder.record("input", "b" * 150)
      recorder.record("input", "after-second-rotate")
    end

    assert File.exist?(backup)
    assert_includes File.read(backup), "b" * 150
    refute_includes File.read(backup), "a" * 150
    assert_includes File.read(recorder.session_file), "after-second-rotate"
    refute_includes File.read(recorder.session_file), "b" * 150
  end

  # ── Issue #1256: quit-only session discard ──

  def test_discard_if_empty_deletes_quit_only_file
    @recorder.record("command", "!quit")

    assert File.exist?(@recorder.session_file)
    assert @recorder.discard_if_empty!
    refute File.exist?(@recorder.session_file)
    assert_empty @recorder.events
  end

  def test_discard_if_empty_deletes_exit_and_resumed_only_file
    @recorder.record("command", "!exit")
    @recorder.record("session_resumed", { "parent_session_id" => "session_parent" })

    assert @recorder.discard_if_empty!
    refute File.exist?(@recorder.session_file)
  end

  def test_discard_if_empty_deletes_zero_byte_file
    File.binwrite(@recorder.session_file, "")

    assert @recorder.discard_if_empty!
    refute File.exist?(@recorder.session_file)
  end

  def test_discard_if_empty_is_noop_without_a_file
    refute @recorder.discard_if_empty!
    refute File.exist?(@recorder.session_file)
  end

  def test_discard_if_empty_keeps_repl_command_file
    @recorder.record_repl_command("!status", "some output")

    refute @recorder.discard_if_empty!
    assert File.exist?(@recorder.session_file)
  end

  def test_discard_if_empty_keeps_user_turn_file
    @recorder.record_user_turn("hello")

    refute @recorder.discard_if_empty!
    assert File.exist?(@recorder.session_file)
  end

  def test_discard_if_empty_keeps_non_quit_command_file
    @recorder.record("command", "!status")

    refute @recorder.discard_if_empty!
    assert File.exist?(@recorder.session_file)
  end

  def test_discard_if_empty_keeps_quit_with_extra_args
    @recorder.record("command", "!quit now")

    refute @recorder.discard_if_empty!
    assert File.exist?(@recorder.session_file)
  end

  def test_discard_if_empty_keeps_hash_payload_command
    @recorder.record("command", { "raw" => "!quit" })

    refute @recorder.discard_if_empty!
    assert File.exist?(@recorder.session_file)
  end

  def test_discard_if_empty_keeps_malformed_line
    @recorder.record("command", "!quit")
    File.open(@recorder.session_file, "a") { |f| f.puts("not json") }

    refute @recorder.discard_if_empty!
    assert File.exist?(@recorder.session_file)
  end

  def test_discard_if_empty_keeps_non_object_line
    @recorder.record("command", "!quit")
    File.open(@recorder.session_file, "a") { |f| f.puts("[1, 2]") }

    refute @recorder.discard_if_empty!
    assert File.exist?(@recorder.session_file)
  end

  def test_discard_if_empty_keeps_symlinked_file
    skip "symlinks unavailable on this platform" if Gem.win_platform?

    target = File.join(@temp_dir, "target.jsonl")
    File.binwrite(target, "#{JSON.dump({ 'type' => 'command', 'payload' => '!quit' })}\n")
    link = File.join(@temp_dir, "link.jsonl")
    begin
      File.symlink(target, link)
    rescue SystemCallError
      skip "symlink creation unavailable"
    end
    @recorder.instance_variable_set(:@session_file, link)

    refute @recorder.discard_if_empty!
    assert File.exist?(target)
    assert File.symlink?(link)
  end
end
