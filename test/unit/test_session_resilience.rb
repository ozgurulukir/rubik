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
