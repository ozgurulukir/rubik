# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"

# Issue #991 (schema SSOT slice): Schema.coerce and the enum branch of
# validate_value! route through ToolCallId.trim_unicode_whitespace
# instead of ASCII strip/downcase, so direct Config#set callers with
# invalid-UTF-8 values get the keyed ArgumentError from strict
# validation instead of Encoding::CompatibilityError from inside the
# coercion. Also pins minor note A: edge-padded key segments are
# rejected at the write boundary instead of planting inert shadows.
# Issue #997 pins the six residuals left by that slice: BINARY-invalid
# passthrough, shadow segments via whole-section Hashes and extend(),
# delete of pre-existing padded segments, keyed invalid-UTF-8 dotted
# keys, valid Latin-1 segments, and file-layer enum normalization.
class TestConfigSchemaSsot991 < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik-schema991-root-")
    @home = Dir.mktmpdir("rubik-schema991-home-")
    @config = Rubik::Config.new(root_dir: @root, home_dir: @home)
  end

  def teardown
    remove_temp_dir(@root)
    remove_temp_dir(@home)
  end

  def invalid_utf8
    "x\xFF".dup.force_encoding("UTF-8")
  end

  # ── Invalid UTF-8 per typed branch: keyed ArgumentError, no mutation ──
  def test_invalid_utf8_boolean_set_raises_keyed_argument_error_without_mutation
    @config.set("llm.stream", true)

    err = assert_raises(ArgumentError) { @config.set("llm.stream", invalid_utf8) }

    assert_includes err.message, "llm.stream must be a boolean"
    assert_equal true, @config.fetch("llm.stream")
  end

  def test_invalid_utf8_integer_set_raises_keyed_argument_error_without_mutation
    @config.set("agent.max_steps", 40)

    err = assert_raises(ArgumentError) { @config.set("agent.max_steps", invalid_utf8) }

    assert_includes err.message, "agent.max_steps must be an integer"
    assert_equal 40, @config.fetch("agent.max_steps")
  end

  def test_invalid_utf8_float_set_raises_keyed_argument_error_without_mutation
    err = assert_raises(ArgumentError) { @config.set("agent.warn_at_ratio", invalid_utf8) }

    assert_includes err.message, "agent.warn_at_ratio must be a float"
  end

  def test_invalid_utf8_enum_set_raises_keyed_argument_error_without_mutation
    err = assert_raises(ArgumentError) { @config.set("llm.reasoning_effort", invalid_utf8) }

    assert_includes err.message, "llm.reasoning_effort must be one of"
  end

  def test_invalid_utf8_array_set_raises_keyed_argument_error_without_mutation
    err = assert_raises(ArgumentError) { @config.set("security.command_allowlist", invalid_utf8) }

    assert_includes err.message, "security.command_allowlist must be an Array"
  end

  def test_enum_validate_non_strict_invalid_returns_false_instead_of_raising
    refute Rubik::Config::Schema.validate_value!("llm.reasoning_effort", invalid_utf8)
    err = assert_raises(ArgumentError) do
      Rubik::Config::Schema.validate_value!("llm.reasoning_effort", invalid_utf8, strict: true)
    end
    assert_includes err.message, "llm.reasoning_effort must be one of"
  end

  def test_coerce_invalid_utf8_passes_through_for_every_type
    invalid = invalid_utf8
    ["llm.stream", "agent.max_steps", "agent.warn_at_ratio", "llm.reasoning_effort", "security.command_allowlist"].each do |key|
      assert_same invalid, Rubik::Config::Schema.coerce(key, invalid),
                  "coerce must pass invalid bytes through untouched for #{key}"
    end
  end

  # ── NBSP-padded valid values now coerce (matching parse_scalar_value) ──
  def test_nbsp_padded_typed_values_coerce
    @config.set("llm.stream", "\u00A0false\u00A0")
    assert_equal false, @config.fetch("llm.stream")

    @config.set("agent.max_steps", "\u00A042\u00A0")
    assert_equal 42, @config.fetch("agent.max_steps")

    @config.set("agent.warn_at_ratio", "\u00A00.5\u00A0")
    assert_equal 0.5, @config.fetch("agent.warn_at_ratio")

    @config.set("llm.reasoning_effort", "\u00A0HIGH\u00A0")
    assert_equal "high", @config.fetch("llm.reasoning_effort")

    @config.set("security.command_allowlist", "\u00A0ls, cat\u00A0")
    assert_equal ["ls", "cat"], @config.fetch("security.command_allowlist")
  end

  def test_nbsp_padded_enum_validates
    assert Rubik::Config::Schema.validate_value!("llm.reasoning_effort", "\u00A0Low\u00A0")
  end

  # ── Minor note A: edge-padded segments rejected at the write boundary ──
  def test_edge_padded_segment_set_is_rejected_without_planting_shadow
    err = assert_raises(ArgumentError) { @config.set("security\u00A0.command_allowlist", ["x"]) }

    assert_includes err.message, "invalid config key"
    assert_equal [], @config.fetch("security.command_allowlist")
    refute @config.data.key?("security\u00A0"), "no shadow segment may be planted"
  end

  def test_leading_padded_segment_set_is_rejected
    assert_raises(ArgumentError) { @config.set("\u00A0security.command_allowlist", ["x"]) }
  end

  def test_invalid_utf8_segment_set_is_rejected
    assert_raises(ArgumentError) { @config.set("secur\xFFity.command_allowlist".dup.force_encoding("UTF-8"), ["x"]) }
  end

  def test_interior_space_segment_stays_legal
    @config.set("providers.my provider.stream", false)

    assert_equal false, @config.fetch("providers.my provider.stream")
  end

  def test_case_variant_keys_stay_case_sensitive_and_inert
    # Deliberately pinned in #985: keys are never downcased, so a case
    # variant can never collapse into the real key.
    @config.set("Security.command_allowlist", ["y"])

    assert_equal ["y"], @config.fetch("Security.command_allowlist")
    assert_equal [], @config.fetch("security.command_allowlist")
  end

  # ── Issue #997 item 1: BINARY-invalid values pass through untouched ──
  # The trim leaf transcodes BINARY with :replace, so without the strict
  # pre-check an array key coerced "x\xFF".b to ["x�"] and stored it.
  def test_binary_invalid_array_set_raises_keyed_without_mutation
    err = assert_raises(ArgumentError) { @config.set("security.command_allowlist", "x\xFF".b) }

    assert_includes err.message, "security.command_allowlist must be an Array"
    assert_equal [], @config.fetch("security.command_allowlist")
  end

  def test_binary_invalid_enum_set_raises_keyed_without_mutation
    err = assert_raises(ArgumentError) { @config.set("llm.reasoning_effort", "x\xFF".b) }

    assert_includes err.message, "llm.reasoning_effort must be one of"
  end

  def test_coerce_binary_invalid_passes_through_untouched
    binary = "x\xFF".b

    assert_same binary, Rubik::Config::Schema.coerce("security.command_allowlist", binary)
    assert_same binary, Rubik::Config::Schema.coerce("llm.reasoning_effort", binary)
  end

  def test_valid_latin1_values_still_coerce
    latin1_low = "LOW".dup.force_encoding("ISO-8859-1")
    assert_equal "low", Rubik::Config::Schema.coerce("llm.reasoning_effort", latin1_low)

    @config.set("llm.reasoning_effort", latin1_low)
    assert_equal "low", @config.fetch("llm.reasoning_effort")

    latin1_list = "a,b".dup.force_encoding("ISO-8859-1")
    @config.set("security.command_allowlist", latin1_list)
    assert_equal ["a", "b"], @config.fetch("security.command_allowlist")
  end

  # ── Issue #997 item 2: shadow segments via Hash writes and extend() ──
  def test_whole_section_padded_nested_key_is_rejected_without_planting_shadow
    err = assert_raises(ArgumentError) { @config.set("security", { "command_allowlist\u00A0" => ["x"] }) }

    assert_includes err.message, "invalid config key"
    refute @config.data["security"].key?("command_allowlist\u00A0")
    assert_equal [], @config.fetch("security.command_allowlist")
  end

  def test_extend_padded_dotted_key_is_rejected
    err = assert_raises(ArgumentError) { @config.extend({ "security\u00A0.command_allowlist" => ["x"] }) }

    assert_includes err.message, "invalid config key"
  end

  def test_open_section_padded_nested_key_is_rejected
    err = assert_raises(ArgumentError) { @config.set("providers", { "acme\u00A0" => { "stream" => false } }) }

    assert_includes err.message, "invalid config key"
    refute @config.data["providers"].key?("acme\u00A0")
  end

  def test_interior_space_nested_key_stays_legal
    @config.set("providers", { "my provider" => { "stream" => false } })

    assert_equal false, @config.fetch("providers.my provider.stream")
  end

  # ── Issue #997 item 3: pre-existing padded segments stay deletable ──
  def test_preexisting_padded_segment_can_be_deleted
    @config.send(:deep_set_key, @config.data, "security\u00A0.command_allowlist", ["old"])
    assert_equal ["old"], @config.fetch("security\u00A0.command_allowlist")

    result = @config.delete("security\u00A0.command_allowlist")

    assert result[:ok], "delete must succeed for a pre-existing padded segment"
    refute @config.data.key?("security\u00A0")
    assert_equal [], @config.fetch("security.command_allowlist")
  end

  def test_set_of_padded_segment_still_raises_after_delete_exemption
    assert_raises(ArgumentError) { @config.set("security\u00A0.command_allowlist", ["x"]) }
  end

  def test_scoped_delete_of_padded_segment_works
    scoped = @config.extend({})
    scoped.send(:deep_set_key, scoped.overrides, "security\u00A0.command_allowlist", ["old"])

    result = scoped.delete("security\u00A0.command_allowlist")

    assert result[:ok]
    # deep_delete removes the leaf (the now-empty shadow section hash
    # remains, exactly as for an unpadded scoped delete).
    refute scoped.overrides.fetch("security\u00A0", {}).key?("command_allowlist")
    assert_nil scoped.fetch("security\u00A0.command_allowlist")
  end

  # ── Issue #997 item 4: invalid-UTF-8 dotted keys raise keyed ──
  def test_invalid_utf8_dotted_key_raises_keyed_message
    err = assert_raises(ArgumentError) { @config.set("secur\xFFity.command_allowlist".dup.force_encoding("UTF-8"), ["x"]) }

    assert_includes err.message, "invalid config key"
    refute_includes err.message, "invalid byte sequence"
  end

  # ── Issue #997 item 5: valid Latin-1 segments pass, padded reject ──
  def test_valid_latin1_key_segment_is_accepted
    latin1_key = "s\xE9curity.command_allowlist".dup.force_encoding("ISO-8859-1")

    assert_equal latin1_key, Rubik::Config::KeyPath.valid_config_key_path!(latin1_key, {})
  end

  def test_latin1_open_key_set_is_accepted
    latin1_key = "s\xE9curity.foo".dup.force_encoding("ISO-8859-1")
    @config.set(latin1_key, 1)

    assert_equal 1, @config.fetch(latin1_key)
  end

  def test_latin1_edge_padded_segment_is_rejected
    padded = "security\xA0.command_allowlist".dup.force_encoding("ISO-8859-1")

    err = assert_raises(ArgumentError) { Rubik::Config::KeyPath.valid_config_key_path!(padded) }

    assert_includes err.message, "invalid config key"
  end

  # ── Issue #997 item 6: file-layer enum values normalize in place ──
  def test_file_layer_padded_enum_value_is_normalized_in_place
    layer = { "llm" => { "reasoning_effort" => "\u00A0LOW\u00A0" } }
    warnings = []
    @config.send(:sanitize_file_layer!, layer, warnings)

    assert_equal "low", layer["llm"]["reasoning_effort"]
    assert_empty warnings
  end

  def test_file_layer_invalid_padded_enum_value_is_dropped_with_warning
    layer = { "llm" => { "reasoning_effort" => "\u00A0bogus\u00A0" } }
    warnings = []
    @config.send(:sanitize_file_layer!, layer, warnings)

    refute layer["llm"].key?("reasoning_effort")
    assert(warnings.any? { |w| w.include?("llm.reasoning_effort") })
  end
end
