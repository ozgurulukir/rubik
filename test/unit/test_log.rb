# frozen_string_literal: true

require_relative "../test_helper"

# G6 structured logging core: level filtering, env override, single-line
# format, and emit error-isolation.
class TestLog < Minitest::Test
  def with_log_level(level)
    old = ENV.fetch("RUBIK_LOG_LEVEL", nil)
    ENV["RUBIK_LOG_LEVEL"] = level
    yield
  ensure
    if old.nil?
      ENV.delete("RUBIK_LOG_LEVEL")
    else
      ENV["RUBIK_LOG_LEVEL"] = old
    end
  end

  def test_warn_and_error_emit_by_default
    out, err = capture_io do
      Rubik::Log.warn(:runtime, "beware")
      Rubik::Log.error(:runtime, "broken")
      Rubik::Log.info(:runtime, "quiet")
      Rubik::Log.debug(:runtime, "quieter")
    end

    assert_empty out
    assert_includes err, "[rubik] warn runtime: beware"
    assert_includes err, "[rubik] error runtime: broken"
    refute_includes err, "quiet"
  end

  def test_log_level_env_opens_info_and_debug
    with_log_level("info") do
      _out, err = capture_io do
        Rubik::Log.info(:test, "visible now")
        Rubik::Log.debug(:test, "still hidden")
      end
      assert_includes err, "[rubik] info test: visible now"
      refute_includes err, "still hidden"
    end
  end

  def test_invalid_log_level_falls_back_to_warn
    with_log_level("shout") do
      _out, err = capture_io do
        Rubik::Log.warn(:test, "still warned")
        Rubik::Log.info(:test, "filtered")
      end
      assert_includes err, "still warned"
      refute_includes err, "filtered"
    end
  end

  def test_emit_never_raises
    broken_stderr = ->(_line) { raise IOError, "io dead" }
    assert_silent do
      # stub inside the capture: assert_silent swaps $stderr to a StringIO,
      # and the stub must patch THAT object to intercept the write
      $stderr.stub(:puts, broken_stderr) { Rubik::Log.warn(:test, "ok") }
    end
  end

  def test_warn_once_caps_keys_and_reset_clears_state
    Rubik::Log.reset_warn_once!
    cap = Rubik::Log::MAX_WARN_ONCE_KEYS

    _out, err = capture_io do
      cap.times { |i| Rubik::Log.warn_once("k-#{i}", :test, "msg-#{i}") }
      Rubik::Log.warn_once("k-0", :test, "dup-msg-0")
      Rubik::Log.warn_once("overflow-key", :test, "should-not-emit")
    end

    assert_equal cap, err.lines.size, "warn_once must cap distinct keys at MAX_WARN_ONCE_KEYS"
    refute_includes err, "dup-msg-0"
    refute_includes err, "should-not-emit"

    Rubik::Log.reset_warn_once!
    _out, after_reset = capture_io do
      Rubik::Log.warn_once("k-0", :test, "after-reset")
    end
    assert_includes after_reset, "after-reset"
  ensure
    Rubik::Log.reset_warn_once!
  end

  def test_forwarder_supports_message_and_block_forms_and_level_gating
    forwarder = Rubik::Log.forwarder(:fw)
    block_called_at_debug = false

    _out, err = capture_io do
      forwarder.warn("plain message")
      forwarder.warn { "block message" }
      forwarder.warn("progname") { "progname block message" }
      forwarder.debug do
        block_called_at_debug = true
        "hidden debug"
      end
    end

    assert_includes err, "[rubik] warn fw: plain message"
    assert_includes err, "[rubik] warn fw: block message"
    assert_includes err, "[rubik] warn fw: progname block message"
    refute_includes err, "hidden debug"
    refute block_called_at_debug, "Forwarder must not evaluate block when level is filtered"
  end
end
