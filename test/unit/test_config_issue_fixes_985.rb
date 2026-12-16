# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "tmpdir"

# Issue #985 (PR2): config values and keys route through the Unicode-trim
# SSOT (ToolCallId.trim_unicode_whitespace / ProviderKey.normalize).
# Keys are trim-only and case-sensitive (never downcased); scalars use
# downcase only as a true/false/nil/null probe over the trimmed value,
# with the case-preserved trimmed string feeding collection/numeric
# branches and the ORIGINAL value passing through untouched otherwise.
class TestConfigIssueFixes985 < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik-issue985-root-")
    @home = Dir.mktmpdir("rubik-issue985-home-")
    @out = StringIO.new
    @config = Rubik::Config.new(root_dir: @root, home_dir: @home)
    @shell = Rubik::REPL::Shell.new(config: @config, output: @out, root_dir: @root)
  end

  def teardown
    @shell&.stop
    remove_temp_dir(@root)
    remove_temp_dir(@home)
  end

  def reset_out
    @out.truncate(0)
    @out.rewind
  end

  def config_handler
    @shell.commands["config"][:handler]
  end

  def agent_ctx
    @shell.agent_caller = true
    Rubik::REPL::CommandContext.new(@shell)
  end

  def human_ctx
    @shell.agent_caller = false
    Rubik::REPL::CommandContext.new(@shell)
  end

  def invalid_utf8
    "x\xFF".dup.force_encoding("UTF-8")
  end

  # Broker double consulted only through from_config (pattern from
  # test_operator_only_broker_routing.rb): proves the gate did (or did
  # not) reach the broker at all.
  def with_spy_broker
    consulted = []
    spy = Object.new
    spy.define_singleton_method(:mode) { "auto" }
    spy.define_singleton_method(:envelope) { [] }
    spy.define_singleton_method(:resolve) do |cap, **|
      consulted << cap
      false
    end
    Rubik::Security::ApprovalBroker.stub(:from_config, ->(*_args, **_kw) { spy }) do
      yield consulted
    end
  end

  def test_parse_scalar_trims_nbsp_padded_booleans_and_null
    assert_equal true, @config.parse_scalar_value("\u00A0true\u00A0")
    assert_equal true, @config.parse_scalar_value("\u00A0TRUE\u00A0"), "downcase is a probe only"
    assert_equal false, @config.parse_scalar_value("\u00A0false\u00A0")
    assert_nil @config.parse_scalar_value("\u00A0null\u00A0")
    assert_nil @config.parse_scalar_value("\u00A0nil\u00A0")

    @config.set("llm.stream", "\u00A0false\u00A0")
    assert_equal false, @config.fetch("llm.stream")
    @config.set("llm.stream", "\u00A0true\u00A0")
    assert_equal true, @config.fetch("llm.stream")
  end

  def test_parse_scalar_trims_nbsp_padded_numbers
    assert_equal 123, @config.parse_scalar_value("\u00A0123\u00A0")
    assert_equal(-42, @config.parse_scalar_value("\u00A0-42\u00A0"))
    assert_equal 1.5, @config.parse_scalar_value("\u00A01.5\u00A0")

    @config.set("buffer.reminder_interval", "\u00A09\u00A0")
    assert_equal 9, @config.fetch("buffer.reminder_interval")
    @config.set("agent.warn_at_ratio", "\u00A00.5\u00A0")
    assert_equal 0.5, @config.fetch("agent.warn_at_ratio")
  end

  # Numeric spellings parse by type; anything else keeps the original String.
  def test_parse_scalar_numeric_spellings_table
    cases = {
      "123" => [123, Integer],
      "-42" => [-42, Integer],
      "+7" => [7, Integer],
      "007" => [7, Integer],
      "1.5" => [1.5, Float],
      "-.5" => [-0.5, Float],
      "2." => [2.0, Float],
      "2.5" => [2.5, Float],
      "1e3" => [1000, Integer],
      "1E3" => [1000, Integer],
      "2.5e2" => [250, Integer],
      "+1.25e+2" => [125, Integer],
      "-2.5E-4" => [-0.00025, Float],
      "2.e3" => [2000, Integer],
      "0.1e1" => [1, Integer],
      "-2.5e2" => [-250, Integer],
      "\u00A0+7\u00A0" => [7, Integer]
    }
    cases.each do |raw, (expected, klass)|
      parsed = @config.parse_scalar_value(raw)
      assert_instance_of klass, parsed, "#{raw.inspect} must parse as #{klass}"
      assert_equal expected, parsed, "#{raw.inspect} must parse to #{expected.inspect}"
    end

    ["abc", "1e", "1e+", "1.2.3", "0x10", "0x1F", "1_000", "true-ish", "", "1e999"].each do |raw|
      assert_same raw, @config.parse_scalar_value(raw), "#{raw.inspect} must stay a String"
    end
  end

  # A plain integer is exact at any size; an exponent spelling becomes an
  # Integer only when no precision is lost.
  def test_integer_spellings_never_change_value
    huge = "9" * 400
    assert_equal huge.to_i, @config.parse_scalar_value(huge)
    assert_instance_of Integer, @config.parse_scalar_value(huge)

    ["9007199254740993e0", "1e30", "1e-3"].each do |raw|
      parsed = Rubik::Config::NumericScalar.parse_numeric(raw)
      assert_instance_of Float, parsed, "#{raw} is not exactly an Integer"
      assert_equal raw.to_f, parsed
    end
  end

  def test_non_finite_float_spelling_cannot_be_stored
    assert_same "1e999", @config.parse_scalar_value("1e999")

    err = assert_raises(ArgumentError) { @config.set("llm.backoff_base", "1e999") }
    assert_includes err.message, "llm.backoff_base must be a float"
    assert_equal 0.2, @config.fetch("llm.backoff_base")
  end

  def test_integer_typed_key_accepts_integral_exponent_spelling
    @config.set("agent.max_steps", "1e3")

    assert_equal 1000, @config.fetch("agent.max_steps")
    assert_instance_of Integer, @config.fetch("agent.max_steps")
  end

  def test_parse_scalar_collection_preserves_case
    assert_equal ["AbC"], @config.parse_scalar_value("\u00A0[AbC]\u00A0")
    assert_equal({ "AbC" => 1 }, @config.parse_scalar_value("\u00A0{AbC: 1}\u00A0"))

    @config.set("security.command_allowlist", "\u00A0[AbC]\u00A0")
    assert_equal ["AbC"], @config.fetch("security.command_allowlist"), "collection members are never downcased"
  end

  def test_parse_scalar_invalid_utf8_passes_through_and_typed_set_fails_loud
    invalid = invalid_utf8
    assert_same invalid, @config.parse_scalar_value(invalid), "parse must not raise or coerce garbage bytes"

    @config.set("llm.stream", true)
    # Issue #991: Schema.coerce now routes through the Unicode trim
    # leaf — invalid bytes pass through uncoerced and strict validation
    # raises the keyed ArgumentError (was Encoding::CompatibilityError
    # from the ASCII strip inside coerce). Still loud, still no mutation.
    err = assert_raises(ArgumentError) { @config.set("llm.stream", invalid) }
    assert_includes err.message, "llm.stream must be a boolean"
    assert_equal true, @config.fetch("llm.stream"), "a failed set must not mutate the stored value"
  end

  def test_config_set_invalid_value_is_clean_error_without_mutation_or_raise
    @config.set("llm.stream", true)
    reset_out
    config_handler.call(["set", "llm.stream", invalid_utf8], human_ctx)
    assert_includes @out.string, "Error:", @out.string
    assert_equal true, @config.fetch("llm.stream"), "an invalid value must not mutate the stored value"
  end

  def test_provider_set_stream_persists_nbsp_padded_false
    reset_out
    @shell.execute_input("!provider add testprov openai https://api.example.com/v1")
    assert_includes @out.string, "Successfully added provider 'testprov'", @out.string

    reset_out
    @shell.execute_input("!provider set testprov stream \"\u00A0false\u00A0\"")
    assert_equal false, @config.provider_spec("testprov")["stream"],
                 "an NBSP-padded false must persist as boolean false: #{@out.string}"
  end

  def test_verbosity_level_trims_nbsp_and_tolerates_invalid
    # Writer validation rejects these spellings at the schema boundary;
    # the reader must still tolerate a padded/garbage layer that slipped
    # through (hand-edited YAML), so arrange the merged data directly.
    @config.data["ui"]["verbosity"] = "\u00A0quiet\u00A0"
    assert_equal 0, @config.verbosity_level
    @config.data["ui"]["verbosity"] = "\u00A02\u00A0"
    assert_equal 2, @config.verbosity_level
    @config.data["ui"]["verbosity"] = invalid_utf8
    assert_equal 1, @config.verbosity_level, "invalid verbosity falls back to the default level without raising"
  end

  def test_agent_nbsp_padded_security_key_refused_and_never_brokered
    with_spy_broker do |consulted|
      reset_out
      config_handler.call(["set", "\u00A0security.command_allowlist\u00A0", "self-granted"], agent_ctx)
      assert_includes @out.string, "Security Error", @out.string
      assert_empty consulted, "an NBSP-padded security.* write must be refused BEFORE broker consultation"
    end
    assert_equal [], @config.fetch("security.command_allowlist")
    refute @config.data.key?("\u00A0security"), "no shadow NBSP segment may be written"
  end

  def test_agent_nbsp_padded_ancestor_key_refused
    @config.set("buffer.model_can_apply", false, persist: false)
    reset_out
    config_handler.call(["set", "\u00A0buffer\u00A0", "5"], agent_ctx)
    assert_includes @out.string, "Security Error", @out.string
    assert_equal false, @config.fetch("buffer.model_can_apply"), "the protected leaf must keep its restrictive value"
  end

  def test_config_set_and_get_invalid_key_usage_without_mutation_or_raise
    reset_out
    config_handler.call(["set", invalid_utf8, "1"], human_ctx)
    assert_includes @out.string, "Usage: !config set", @out.string
    assert_equal "normal", @config.fetch("ui.verbosity"), "an invalid key must not mutate config"

    reset_out
    config_handler.call(["set", invalid_utf8, "1"], agent_ctx)
    assert_includes @out.string, "Usage: !config set", @out.string

    reset_out
    config_handler.call(["get", invalid_utf8], human_ctx)
    assert_includes @out.string, "Usage: !config get", @out.string
  end

  def test_human_nbsp_padded_key_writes_real_key_and_get_reads_it
    reset_out
    config_handler.call(["set", "\u00A0security.command_allowlist\u00A0", "ls"], human_ctx)
    assert_includes @out.string, "Config 'security.command_allowlist' updated", @out.string
    assert_equal ["ls"], @config.fetch("security.command_allowlist")
    refute @config.data.key?("\u00A0security"), "the write must land on the real key, not a shadow segment"

    reset_out
    config_handler.call(["get", "\u00A0security.command_allowlist\u00A0"], human_ctx)
    assert_includes @out.string, "security.command_allowlist = ", @out.string
    assert_includes @out.string, "ls", @out.string
  end

  def test_operator_only_key_matching_is_case_sensitive_and_trim_only
    assert Rubik::Config.operator_only_config_key?("\u00A0security.x\u00A0")
    refute Rubik::Config.operator_only_config_key?("Security.x"), "keys are never downcased: Security.x is a different key"
    refute Rubik::Config.operator_only_config_key?("\u00A0Security.x\u00A0")
    assert Rubik::Config.operator_only_config_ancestor?("\u00A0buffer\u00A0")
    refute Rubik::Config.operator_only_config_ancestor?("Buffer")
    refute Rubik::Config.operator_only_config_key?(invalid_utf8)
    refute Rubik::Config.operator_only_config_ancestor?(invalid_utf8)
  end
end
