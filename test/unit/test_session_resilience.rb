# frozen_string_literal: true

require_relative "../test_helper"

# Session I/O robustness: an unwritable sessions directory, a corrupt line,
# or a legacy content shape must not make recording or restore fail.
class TestSessionResilience < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("rubik-session-resilience-")
    @sessions_dir = File.join(@dir, "sessions")
    FileUtils.mkdir_p(@sessions_dir)
  end

  def teardown
    remove_temp_dir(@dir)
  end

  def test_recorder_keeps_events_when_the_sessions_directory_is_unwritable
    blocker = File.join(@dir, "blocker")
    File.write(blocker, "not a directory")
    recorder = Rubik::Session::Recorder.new(sessions_dir: File.join(blocker, "sessions"), session_name: "s.jsonl")

    event = recorder.record("input", { "raw" => "hello" })

    assert_equal "input", event["type"]
    assert_equal 1, recorder.events.size
    assert_equal "hello", recorder.events.first.dig("payload", "raw")
  end

  def test_session_listing_and_restore_skip_invalid_utf8_lines
    file = File.join(@sessions_dir, "corrupt.jsonl")
    File.binwrite(file,
                  "#{JSON.dump('type' => 'user_turn', 'payload' => { 'content' => 'ok' })}\n\xFF\xFE garbage\n")

    meta = Rubik::Session::Manager.parse_session_file(file, :project)
    result = Rubik::Session::Manager.restore_session(shell_double, file)

    refute_nil meta, "one corrupt line must not hide the session from listings"
    assert_equal 2, meta[:event_count]
    assert_equal "ok", meta[:last_prompt]
    assert result[:ok], "expected restore to succeed: #{result.inspect}"
    assert_equal 1, result[:turns_hydrated]
  end

  def test_restore_coerces_content_block_arrays
    file = File.join(@sessions_dir, "blocks.jsonl")
    File.write(file, "#{JSON.dump('type' => 'user_turn',
                                  'payload' => { 'content' => [{ 'type' => 'text', 'text' => 'hi' }] })}\n")

    result = Rubik::Session::Manager.restore_session(shell_double, file)

    assert result[:ok], "expected restore to succeed: #{result.inspect}"
    assert_equal "hi", result[:last_prompt]
  end

  def test_restore_skips_null_and_array_lines_and_hydrates_the_surrounding_turns
    file = File.join(@sessions_dir, "non-objects.jsonl")
    lines = [
      JSON.dump("type" => "user_turn", "payload" => { "content" => "first prompt" }),
      "null",
      "[1, 2]",
      JSON.dump("type" => "assistant_response", "payload" => { "content" => "answer" }),
      JSON.dump("type" => "user_turn", "payload" => { "content" => "second prompt" })
    ]
    File.write(file, lines.join("\n"))

    result = nil
    _out, err = capture_io { result = Rubik::Session::Manager.restore_session(shell_double, file) }

    assert result[:ok], "a non-object line must not fail the whole restore: #{result.inspect}"
    assert_equal 3, result[:turns_hydrated], "the good lines around the non-object ones must still hydrate"
    assert_equal "second prompt", result[:last_prompt]
    assert_includes err, "non-object line", "the skip is logged (class only, never the content)"
    refute_includes err, "first prompt", "the log must never quote session content"
  end

  def test_listing_survives_non_object_lines
    first_array = File.join(@sessions_dir, "first-array.jsonl")
    File.write(first_array, "[1, 2]\n#{JSON.dump('type' => 'user_turn', 'payload' => { 'content' => 'hello' })}\n")
    tail_array = File.join(@sessions_dir, "tail-array.jsonl")
    File.write(tail_array,
               "#{JSON.dump('type' => 'assistant_response', 'payload' => { 'content' => 'answer' })}\n" \
               "#{JSON.dump('type' => 'user_turn', 'payload' => { 'content' => 'hello' })}\n[1, 2]\n")

    first_meta = Rubik::Session::Manager.parse_session_file(first_array, :project)
    tail_meta = Rubik::Session::Manager.parse_session_file(tail_array, :project)

    refute_nil first_meta, "a non-object first line must not hide the session from listings"
    assert_equal "hello", first_meta[:last_prompt]
    refute_nil tail_meta, "a non-object tail line must not hide the session from listings"
    assert_equal "hello", tail_meta[:last_prompt]
  end

  def test_recorder_switch_onto_non_object_lines_keeps_read_history_working
    file = File.join(@sessions_dir, "switch-target.jsonl")
    lines = [
      JSON.dump("type" => "user_turn", "payload" => { "content" => "hello" }),
      "null",
      "[1]",
      JSON.dump("type" => "user_turn", "payload" => { "content" => "again" })
    ]
    File.write(file, lines.join("\n"))
    recorder = Rubik::Session::Recorder.new(sessions_dir: @sessions_dir, session_name: "fresh.jsonl")

    recorder.switch_session_file(file)

    assert_equal 2, recorder.read_history.size,
                 "non-object lines must not enter @events — read_history keeps working after the switch"
  end

  def test_replay_skips_non_object_lines
    file = File.join(@sessions_dir, "replay-non-objects.jsonl")
    lines = ["null", "[1, 2]", JSON.dump("type" => "repl_command", "payload" => { "command" => "!status" })]
    File.write(file, lines.join("\n"))
    executed = []
    shell = Object.new
    shell.define_singleton_method(:execute_input) { |text| executed << text }
    shell.define_singleton_method(:instance_variable_set) { |_name, _value| nil }
    replayer = Rubik::Session::Replayer.new(shell)

    assert replayer.replay_file(file), "a non-object line must not abort the replay"

    assert_equal ["!status"], executed
  end

  def test_replay_skips_mutating_commands_and_continues_after_a_failure
    executed = []
    shell = Object.new
    shell.define_singleton_method(:execute_input) do |text|
      raise "boom" if text == "!status"

      executed << text
    end
    shell.define_singleton_method(:instance_variable_set) { |_name, _value| nil }
    replayer = Rubik::Session::Replayer.new(shell)
    file = File.join(@sessions_dir, "replay.jsonl")
    commands = ["!session prune 1 --apply", "!provider set openai key secret", "!git checkout main",
                "!status", "!config get ui.verbosity"]
    File.write(file, commands.map { |c| JSON.dump("type" => "repl_command", "payload" => { "command" => c }) }.join("\n"))

    assert replayer.replay_file(file)

    assert_equal ["!config get ui.verbosity"], executed
    assert_equal 4, replayer.skipped_events.size
  end

  def test_replay_rejects_a_directory
    replayer = Rubik::Session::Replayer.new(shell_double)

    refute replayer.replay_file(@sessions_dir)
  end

  def test_recorder_sanitizes_a_traversing_session_name
    recorder = Rubik::Session::Recorder.new(sessions_dir: @sessions_dir, session_name: "../../escaped.jsonl")

    assert_equal File.join(@sessions_dir, "escaped.jsonl"), recorder.session_file
    assert_equal "escaped", recorder.session_id
  end

  private

  def shell_double
    Struct.new(:recorder).new(nil)
  end
end
