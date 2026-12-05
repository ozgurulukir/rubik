# frozen_string_literal: true

require_relative "../test_helper"

require "tmpdir"
require "fileutils"

# Issue #774: the set() write pipeline — malformed dotted paths must be
# rejected with a reason before any mutation, and the key's type must be
# known before scalar parsing so string-typed keys keep their strings.
class TestConfigWriteValidation < Minitest::Test
  def setup
    @temp_root = Dir.mktmpdir("rubik-write-root-")
    @temp_home = Dir.mktmpdir("rubik-write-home-")
    @config = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
  end

  def teardown
    remove_temp_dir(@temp_root)
    remove_temp_dir(@temp_home)
  end

  def test_string_typed_keys_keep_raw_strings
    @config.set("project.test_command", "0.5")
    @config.set("ui.statusline_template", "{a} {b}")

    assert_equal "0.5", @config.fetch("project.test_command"), "a shell command must not become a Float"
    assert_instance_of String, @config.fetch("project.test_command")
    assert_equal "{a} {b}", @config.fetch("ui.statusline_template"),
                 "a template must not be parsed into a Hash and replaced by the default"
    assert_instance_of String, @config.fetch("ui.statusline_template")
  end

  def test_string_typed_keys_persist_their_raw_string
    res = @config.set("ui.statusline_template", "{model} · ctx {ctx}", persist: :global)

    assert res[:ok], "expected the save to succeed, got: #{res.inspect}"
    reloaded = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    assert_equal "{model} · ctx {ctx}", reloaded.fetch("ui.statusline_template")
  end

  def test_malformed_dotted_paths_are_rejected_with_a_reason
    ["ui.", "agent.max_steps.y", "", ".", "ui..color", "llm.stream.x"].each do |bad_key|
      error = assert_raises(ArgumentError) { @config.set(bad_key, 6) }

      assert_includes error.message, "invalid config key", "expected a reason for #{bad_key.inspect}"
    end
  end

  def test_malformed_path_rejection_leaves_the_layer_untouched
    before = @config.fetch("ui")

    assert_raises(ArgumentError) { @config.set("ui.", 2) }

    assert_equal before, @config.fetch("ui")
    assert_equal true, @config.fetch("ui.banner"), "the ui section must not be replaced by an Integer"
    assert_equal 40, @config.fetch("agent.max_steps"), "the typed leaf must not be written through"
  end

  def test_rejected_writes_leave_persisted_saves_working
    assert_raises(ArgumentError) { @config.set("", 1) }
    assert_raises(ArgumentError) { @config.set("agent.max_steps.y", 6) }

    res = @config.set("ui.color", "never", persist: :global)

    assert res[:ok], "a persisted save after rejected writes must not fail with persist_failed: #{res.inspect}"
    reloaded = Rubik::Config.new(root_dir: @temp_root, home_dir: @temp_home)
    assert_equal "never", reloaded.fetch("ui.color")
  end

  # Issue #785: delete and fetch must agree with set on dotted paths — a
  # trailing empty segment addresses nothing instead of the whole section.
  def test_delete_rejects_trailing_dot_and_leaves_the_section_intact
    assert_raises(ArgumentError) { @config.delete("ui.") }

    assert_equal true, @config.fetch("ui.banner"), "the ui section must survive a malformed delete"
    assert_nil @config.fetch("ui.")
    assert_equal :fallback, @config.fetch("ui.", :fallback)
  end

  def test_scoped_delete_and_fetch_reject_trailing_dot
    scoped = @config.extend

    assert_raises(ArgumentError) { scoped.delete("ui.") }
    assert_nil scoped.fetch("ui.")
    assert_equal true, scoped.fetch("ui.banner")
  end

  def test_traversal_through_an_existing_scalar_node_is_rejected
    error = assert_raises(ArgumentError) { @config.set("mcp.timeout.x", 1) }

    assert_includes error.message, "holds a scalar"
    assert_equal 10, @config.fetch("mcp.timeout")
  end

  def test_scoped_child_validates_dotted_paths
    scoped = @config.extend

    assert_raises(ArgumentError) { scoped.set("ui.", 2) }
    assert_raises(ArgumentError) { scoped.set("agent.max_steps.y", 6) }

    assert_equal 40, @config.fetch("agent.max_steps")
  end

  def test_a_hash_section_must_stay_a_hash
    # Issue #759: set("buffer", 5) reset every protected leaf under buffer to
    # its permissive default.
    error = assert_raises(ArgumentError) { @config.set("buffer", 5) }

    assert_includes error.message, "configuration section"
    assert_equal true, @config.fetch("buffer.model_can_apply")
    assert_equal true, @config.fetch("buffer.exit_guard")
  end

  def test_nested_hash_sections_must_stay_a_hash
    # The section guard must resolve the full dotted path, not only top-level
    # defaults: tools.circuit_breaker is a section too. Empty-default sections
    # (providers, plugins.aliases) stay open by contract.
    ["tools.circuit_breaker", "model"].each do |key|
      error = assert_raises(ArgumentError) { @config.set(key, 5) }

      assert_includes error.message, "configuration section", "expected #{key} to be protected"
    end

    assert_equal false, @config.fetch("tools.circuit_breaker.enabled")
    assert_equal 5, @config.fetch("tools.circuit_breaker.threshold")
  end
end
