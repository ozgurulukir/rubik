# frozen_string_literal: true

require_relative "../test_helper"

class TestConfigSchemaValidation < Minitest::Test
  def test_boolean_coercion_and_validation
    assert_equal true, Rubik::Config::Schema.coerce("llm.stream", "true")
    assert_equal true, Rubik::Config::Schema.coerce("llm.stream", "yes")
    assert_equal true, Rubik::Config::Schema.coerce("llm.stream", "1")
    assert_equal false, Rubik::Config::Schema.coerce("llm.stream", "false")
    assert_equal false, Rubik::Config::Schema.coerce("llm.stream", "no")
    assert_equal false, Rubik::Config::Schema.coerce("llm.stream", "0")

    assert Rubik::Config::Schema.validate_value!("llm.stream", true, strict: true)
    assert Rubik::Config::Schema.validate_value!("llm.stream", false, strict: true)

    err = assert_raises(ArgumentError) do
      Rubik::Config::Schema.validate_value!("llm.stream", "not_a_boolean", strict: true)
    end
    assert_includes err.message, "must be a boolean"
  end

  def test_integer_coercion_and_boundary_validation
    assert_equal 45, Rubik::Config::Schema.coerce("tools.timeout_seconds", "45")

    assert Rubik::Config::Schema.validate_value!("tools.timeout_seconds", 30, strict: true)

    # Below min (1)
    err = assert_raises(ArgumentError) do
      Rubik::Config::Schema.validate_value!("tools.timeout_seconds", 0, strict: true)
    end
    assert_includes err.message, "must be an integer >= 1"
  end

  def test_float_coercion_and_range_validation
    assert_equal 0.75, Rubik::Config::Schema.coerce("agent.warn_at_ratio", "0.75")

    assert Rubik::Config::Schema.validate_value!("agent.warn_at_ratio", 0.5, strict: true)

    # Exceeds max 1.0
    err = assert_raises(ArgumentError) do
      Rubik::Config::Schema.validate_value!("agent.warn_at_ratio", 1.5, strict: true)
    end
    assert_includes err.message, "must be a float between 0.0 and 1.0"
  end

  def test_array_coercion_from_comma_separated_string
    assert_equal ["ls", "cat"], Rubik::Config::Schema.coerce("security.command_allowlist", "ls,cat")
    assert_equal ["ls", "cat", "echo"], Rubik::Config::Schema.coerce("security.command_allowlist", " ls , cat ,echo ")
    assert_equal [], Rubik::Config::Schema.coerce("security.command_allowlist", " , ")
    assert Rubik::Config::Schema.validate_value!("security.command_allowlist", ["ls", "cat"], strict: true)
  end

  # Issue #808: element_type narrows the container to homogeneous members and
  # the error names the offending index so an operator can jump to the line.
  def test_array_element_type_validation_names_the_offending_index
    assert Rubik::Config::Schema.validate_value!("workspace.additional_roots", ["/valid"], strict: true)

    err = assert_raises(ArgumentError) do
      Rubik::Config::Schema.validate_value!("workspace.additional_roots", ["/valid", 42], strict: true)
    end
    assert_includes err.message, "workspace.additional_roots[1]"
    assert_includes err.message, "must be a string"

    # Fail-soft variant (boot/env/sanitize path) refuses without raising.
    refute Rubik::Config::Schema.validate_value!("workspace.allowed_external_dirs", ["/ok", nil], strict: false)
  end

  def test_workspace_root_keys_reject_non_array_containers_at_the_write_boundary
    temp_dir = Dir.mktmpdir
    temp_home = Dir.mktmpdir
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)
    defaults = {
      "workspace.additional_roots" => [],
      "workspace.allowed_external_dirs" => [],
      "workspace.rw_allowed_dirs" => nil
    }

    defaults.each do |key, pristine|
      [42, { "a" => 1 }, true].each do |bad|
        err = assert_raises(ArgumentError) { config.set(key, bad, persist: false) }
        assert_includes err.message, "must be an Array"
        assert_includes err.message, key
        if pristine.nil?
          assert_nil config.fetch(key), "a rejected write must leave the key untouched"
        else
          assert_equal pristine, config.fetch(key), "a rejected write must leave the key untouched"
        end
      end
    end
  ensure
    FileUtils.remove_entry(temp_dir)
    FileUtils.remove_entry(temp_home)
  end

  def test_workspace_root_string_scalars_follow_the_generic_comma_coercion
    temp_dir = Dir.mktmpdir
    temp_home = Dir.mktmpdir
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)

    # A String scalar is normalized by the same comma coercion every :array
    # key uses (security.command_allowlist); only NON-string scalars and
    # non-string elements are schema errors. The mid-session detonation the
    # issue describes is unreachable because no malformed value survives the
    # write boundary or the file-layer sanitizer.
    config.set("workspace.additional_roots", "lib,ext", persist: false)
    assert_equal ["lib", "ext"], config.fetch("workspace.additional_roots")
  ensure
    FileUtils.remove_entry(temp_dir)
    FileUtils.remove_entry(temp_home)
  end

  def test_rw_allowed_dirs_is_nullable_and_keeps_the_issue_688_legacy_fallback
    temp_dir = Dir.mktmpdir
    temp_home = Dir.mktmpdir
    ext = Dir.mktmpdir("rubik-ext-legacy-")
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)

    assert Rubik::Config::Schema.validate_value!("workspace.rw_allowed_dirs", nil, strict: true)

    # Unset (nil default): Buffer::Manager falls back to the legacy pre-#688
    # default — configured external dirs stay read-write.
    manager = Rubik::Buffer::Manager.new(root_dir: temp_dir, config: config, allowed_external_dirs: [ext])
    assert_equal [File.expand_path(ext)], manager.rw_allowed_dirs.to_a

    # Explicit [] revokes; an explicit list is exact.
    config.set("workspace.rw_allowed_dirs", [], persist: false)
    revoked = Rubik::Buffer::Manager.new(root_dir: temp_dir, config: config, allowed_external_dirs: [ext])
    assert_empty revoked.rw_allowed_dirs.to_a

    config.set("workspace.rw_allowed_dirs", [ext], persist: false)
    exact = Rubik::Buffer::Manager.new(root_dir: temp_dir, config: config, allowed_external_dirs: [ext])
    assert_equal [File.expand_path(ext)], exact.rw_allowed_dirs.to_a
  ensure
    FileUtils.remove_entry(temp_dir)
    FileUtils.remove_entry(temp_home)
    FileUtils.remove_entry(ext)
  end

  def test_persisting_rw_allowed_dirs_no_longer_warns_unknown_key
    temp_dir = Dir.mktmpdir
    temp_home = Dir.mktmpdir
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)

    res = config.set("workspace.rw_allowed_dirs", ["/tmp/rubik-rw"], persist: :global)
    assert res[:ok]
    assert_empty config.warnings.grep(/Unknown config key/),
                 "a declared key must not emit 'Unknown config key' on every !allow approval save"
  ensure
    FileUtils.remove_entry(temp_dir)
    FileUtils.remove_entry(temp_home)
  end

  def test_hash_typed_llm_headers_validated
    temp_dir = Dir.mktmpdir
    temp_home = Dir.mktmpdir
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)

    config.set("llm.headers", { "X-Trace" => "t" }, persist: false)
    assert_equal({ "X-Trace" => "t" }, config.fetch("llm.headers"))

    err = assert_raises(ArgumentError) { config.set("llm.headers", "Bearer x", persist: false) }
    assert_includes err.message, "must be a Hash"
  ensure
    FileUtils.remove_entry(temp_dir)
    FileUtils.remove_entry(temp_home)
  end

  def test_save_aborts_fail_closed_when_disk_config_holds_a_schema_violation
    temp_dir = Dir.mktmpdir
    temp_home = Dir.mktmpdir
    global_path = File.join(temp_home, ".rubik", "config.yml")
    FileUtils.mkdir_p(File.dirname(global_path))
    File.binwrite(global_path, "ui:\n  color: auto\n")
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)

    # An external hand-edit between boot and save plants a typed violation;
    # the save (store.rb) must abort instead of persisting warn-and-drop.
    File.binwrite(global_path, "workspace:\n  additional_roots:\n    - /ok\n    - 42\n")
    res = config.set("ui.color", "never", persist: :global)

    refute res[:ok], "a schema violation on disk must abort the save"
    assert_includes res[:error], "workspace.additional_roots[1]"
    assert_includes File.read(global_path), "42", "the aborted save must not touch the file"
    assert_equal "never", config.fetch("ui.color"), "the session layer keeps the value; only the disk write aborts"
  ensure
    FileUtils.remove_entry(temp_dir)
    FileUtils.remove_entry(temp_home)
  end

  def test_float_coercion_accepts_leading_dot_and_exponent_forms
    assert_equal 0.2, Rubik::Config::Schema.coerce("llm.backoff_base", ".2")
    assert_equal 0.001, Rubik::Config::Schema.coerce("llm.backoff_base", "1e-3")
    assert_equal(-0.5, Rubik::Config::Schema.coerce("llm.backoff_base", "-.5"))
    assert_equal 1.0, Rubik::Config::Schema.coerce("llm.backoff_base", "1")
    # Still rejects non-numeric junk (left as a String, then strict validation fails).
    assert_equal "abc", Rubik::Config::Schema.coerce("llm.backoff_base", "abc")
  end

  def test_numeric_scalar_coercion_uses_one_grammar
    { "123" => 123, "+7" => 7, "007" => 7, "1e3" => 1000, "2.5e2" => 250 }.each do |raw, expected|
      parsed = Rubik::Config::Schema.coerce("agent.max_steps", raw)
      assert_equal expected, parsed, "#{raw.inspect} must coerce to #{expected.inspect}"
      assert_instance_of Integer, parsed
    end

    ["2.5", "2.", ".5", "1e", "1e+", "0x1F", "1_000", "1e999", "abc"].each do |raw|
      assert_same raw, Rubik::Config::Schema.coerce("agent.max_steps", raw), "#{raw.inspect} must stay a String"
    end

    { ".5" => 0.5, "2." => 2.0, "2.5" => 2.5, "1e-3" => 0.001, "1e3" => 1000.0 }.each do |raw, expected|
      parsed = Rubik::Config::Schema.coerce("llm.backoff_base", raw)
      assert_in_delta expected, parsed
      assert_instance_of Float, parsed
    end
  end

  def test_non_finite_float_fails_validation_even_when_coerced
    refute Rubik::Config::Schema.validate_value!("llm.backoff_base", Float::INFINITY, strict: false)

    err = assert_raises(ArgumentError) do
      Rubik::Config::Schema.validate_value!("llm.backoff_base", Float::INFINITY, strict: true)
    end
    assert_includes err.message, "llm.backoff_base must be a float"
  end

  def test_enum_coercion_and_validation
    assert_equal "on_finish", Rubik::Config::Schema.coerce("buffer.auto_apply", "ON_FINISH")

    assert Rubik::Config::Schema.validate_value!("buffer.auto_apply", "on_test", strict: true)

    err = assert_raises(ArgumentError) do
      Rubik::Config::Schema.validate_value!("buffer.auto_apply", "sometimes", strict: true)
    end
    assert_includes err.message, "must be one of"
  end

  def test_free_form_string_keys_pass_through
    # sandbox.driver is type :string — the driver registry is dynamically
    # extensible (plugins register drivers), so the value space is open.
    assert_equal "DOCKER", Rubik::Config::Schema.coerce("sandbox.driver", "DOCKER")
    assert Rubik::Config::Schema.validate_value!("sandbox.driver", "custom_plugin_driver", strict: true)

    err = assert_raises(ArgumentError) do
      Rubik::Config::Schema.validate_value!("sandbox.driver", 42, strict: true)
    end
    assert_includes err.message, "must be a string"
  end

  def test_every_boolean_default_has_a_boolean_schema_spec
    missing = []
    walk_boolean_defaults(Rubik::Config::DEFAULT_CONFIG) do |key|
      missing << key unless Rubik::Config::Schema::DEFINITIONS[key]&.dig(:type) == :boolean
    end

    assert_empty missing,
                 "boolean defaults without a schema spec keep env values as strings: #{missing.join(', ')}"
  end

  def test_whole_section_write_is_coerced_and_validated
    temp_dir = Dir.mktmpdir
    temp_home = Dir.mktmpdir
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)

    # Coercion applies to nested leaves of a spec'd section...
    config.set("tools", { "max_output_chars" => "500" }, persist: false)
    assert_equal 500, config.fetch("tools.max_output_chars")

    # ...the caller's own Hash is not mutated (no aliasing into config state)...
    caller_hash = { "max_output_chars" => "500" }
    config.set("tools", caller_hash, persist: false)
    assert_equal "500", caller_hash["max_output_chars"]

    # ...violations raise strictly, and open sections accept arbitrary keys
    # without "Unknown config key" warnings.
    assert_raises(ArgumentError) { config.set("tools", { "timeout_seconds" => 0 }, persist: false) }
    config.warnings.clear if config.respond_to?(:warnings)
    assert_empty config.warnings
    config.set("providers", { "myprovider" => { "name" => "x" } }, persist: false)
    assert_empty config.warnings
  ensure
    FileUtils.remove_entry(temp_dir)
    FileUtils.remove_entry(temp_home)
  end

  def test_scoped_hash_overrides_are_coerced_and_validated
    temp_dir = Dir.mktmpdir
    temp_home = Dir.mktmpdir
    parent = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)

    # Nested leaves coerce like dotted-key writes...
    scoped = parent.extend("tools" => { "max_output_chars" => "500" })
    assert_equal 500, scoped.fetch("tools.max_output_chars")

    # ...and violations raise instead of being silently stored.
    err = assert_raises(ArgumentError) do
      parent.extend("tools" => { "timeout_seconds" => 0 })
    end
    assert_includes err.message, "tools.timeout_seconds"
  ensure
    FileUtils.remove_entry(temp_dir)
    FileUtils.remove_entry(temp_home)
  end

  def test_scoped_symbol_keyed_hash_overrides_are_stringified
    temp_dir = Dir.mktmpdir
    temp_home = Dir.mktmpdir
    parent = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)

    scoped = parent.extend(tools: { max_output_chars: "500" })
    assert_equal 500, scoped.fetch("tools.max_output_chars")
  ensure
    FileUtils.remove_entry(temp_dir)
    FileUtils.remove_entry(temp_home)
  end

  # Issue #1040: the non-boolean vakanuvis defaults were untyped, so a typo'd
  # enum or zero budget survived `!config set` and degraded at the consumer.
  def test_every_vakanuvis_typed_default_has_a_schema_spec
    defaults = Rubik::Config::DEFAULT_CONFIG.dig("subagents", "vakanuvis")
    typed = {
      "max_steps" => :integer, "flush_events" => :integer, "max_digest_jobs" => :integer,
      "orientation_max_topics" => :integer, "retention" => :enum, "model" => :string
    }
    typed.each do |leaf, type|
      key = "subagents.vakanuvis.#{leaf}"
      assert_equal type, Rubik::Config::Schema::DEFINITIONS[key]&.dig(:type),
                   "#{key} must be typed at the write boundary"
      assert defaults.key?(leaf), "#{key} must stay in DEFAULT_CONFIG"
    end
  end

  def test_vakanuvis_integer_and_enum_values_validate_strictly
    schema = Rubik::Config::Schema
    assert schema.validate_value!("subagents.vakanuvis.max_steps", 8, strict: true)
    assert schema.validate_value!("subagents.vakanuvis.retention", "purge", strict: true)
    assert schema.validate_value!("subagents.vakanuvis.model", nil, strict: true)

    { "subagents.vakanuvis.flush_events" => 0, "subagents.vakanuvis.max_digest_jobs" => 0,
      "subagents.vakanuvis.orientation_max_topics" => 0, "subagents.vakanuvis.max_queue" => 0,
      "subagents.vakanuvis.max_steps" => -1 }.each do |key, bad|
      err = assert_raises(ArgumentError) { schema.validate_value!(key, bad, strict: true) }
      assert_includes err.message, key
    end

    err = assert_raises(ArgumentError) do
      schema.validate_value!("subagents.vakanuvis.retention", "purg", strict: true)
    end
    assert_includes err.message, "subagents.vakanuvis.retention must be one of"
  end

  def test_vakanuvis_config_set_rejects_a_typo_and_zero_budget
    temp_dir = Dir.mktmpdir
    temp_home = Dir.mktmpdir
    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)

    assert_raises(ArgumentError) do
      config.set("subagents.vakanuvis.retention", "purg", persist: false)
    end
    assert_equal "supersede", config.fetch("subagents.vakanuvis.retention")
    assert_raises(ArgumentError) do
      config.set("subagents.vakanuvis.flush_events", 0, persist: false)
    end
    assert_raises(ArgumentError) do
      config.set("subagents.vakanuvis.max_queue", 0, persist: false)
    end
  ensure
    FileUtils.remove_entry(temp_dir)
    FileUtils.remove_entry(temp_home)
  end

  def test_issue_1116_schema_definitions_for_timeouts_breaker_and_nullable_async_flags
    defs = Rubik::Config::Schema::DEFINITIONS
    assert_equal({ type: :integer, min: 1 }, defs["tools.circuit_breaker.threshold"])
    assert_equal({ type: :float, min: 0.0 }, defs["tools.circuit_breaker.cooldown_seconds"])
    assert_equal({ type: :float, min: 0.0 }, defs["subagents.question_timeout"])
    assert_equal({ type: :float, min: 0.0 }, defs["subagents.error_wait_timeout"])
    assert_equal({ type: :float, min: 0.0 }, defs["subagents.budget_wait_timeout"])
    assert_equal({ type: :boolean, nullable: true }, defs["ast.async_warm"])
    assert_equal({ type: :boolean, nullable: true }, defs["mcp.async_load"])

    assert Rubik::Config::Schema.validate_value!("ast.async_warm", nil, strict: true)
    assert Rubik::Config::Schema.validate_value!("mcp.async_load", nil, strict: true)
    refute Rubik::Config::Schema.validate_value!("tools.circuit_breaker.threshold", 0, strict: false)
    refute Rubik::Config::Schema.validate_value!("subagents.question_timeout", -1, strict: false)
  end

  def test_sanitize_file_layer_uses_inferred_specs_for_non_definition_defaults
    temp_dir = Dir.mktmpdir
    temp_home = Dir.mktmpdir
    config_path = File.join(temp_home, ".rubik", "config.yml")
    FileUtils.mkdir_p(File.dirname(config_path))
    File.binwrite(config_path, <<~YAML)
      context:
        max_tokens: "not-an-int"
      tools:
        circuit_breaker:
          threshold: "bad"
          cooldown_seconds: -5
      subagents:
        question_timeout: "oops"
      ast:
        async_warm: "maybe"
    YAML

    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)
    assert_equal 32_768, config.fetch("context.max_tokens")
    assert_equal 5, config.fetch("tools.circuit_breaker.threshold")
    assert_equal 60, config.fetch("tools.circuit_breaker.cooldown_seconds")
    assert_equal 300, config.fetch("subagents.question_timeout")
    assert_nil config.fetch("ast.async_warm")
    assert(config.warnings.any? { |w| w.include?("context.max_tokens") })
    assert(config.warnings.any? { |w| w.include?("tools.circuit_breaker.threshold") })
    assert(config.warnings.any? { |w| w.include?("ast.async_warm") })
  ensure
    FileUtils.remove_entry(temp_dir)
    FileUtils.remove_entry(temp_home)
  end

  def test_sanitize_file_layer_keeps_structured_lsp_command_and_blocks_explicit_spec_hash_plant
    temp_dir = Dir.mktmpdir
    temp_home = Dir.mktmpdir
    config_path = File.join(temp_dir, ".rubik", "config.yml")
    command = { "executable" => "/bin/ruby", "args" => ["server.rb"] }
    FileUtils.mkdir_p(File.dirname(config_path))
    File.binwrite(config_path, YAML.dump(
                                 "lsp" => { "servers" => { "ruby" => command } },
                                 "ui" => { "banner" => { "x" => 1 } },
                                 "context" => { "max_tokens" => "not-an-int" }
                               ))

    config = Rubik::Config.new(root_dir: temp_dir, home_dir: temp_home)

    assert_equal command, config.fetch("lsp.servers.ruby"),
                 "structured LSP commands are polymorphic values, not scalar strings"
    refute(config.warnings.any? { |w| w.include?("lsp.servers.ruby") })
    assert_equal true, config.fetch("ui.banner"), "Hash at an explicitly spec'd scalar leaf must be rejected"
    assert(config.warnings.any? { |w| w.include?("Ignoring invalid 'ui.banner'") && w.include?("Hash") })
    assert_equal 32_768, config.fetch("context.max_tokens"), "inferred scalar validation must still apply"
    assert(config.warnings.any? { |w| w.include?("context.max_tokens") })
  ensure
    FileUtils.remove_entry(temp_dir)
    FileUtils.remove_entry(temp_home)
  end

  private

  def walk_boolean_defaults(node, prefix = "", &block)
    node.each do |key, value|
      full = prefix.empty? ? key.to_s : "#{prefix}.#{key}"
      if value.is_a?(Hash)
        walk_boolean_defaults(value, full, &block)
      elsif [true, false].include?(value)
        block.call(full)
      end
    end
  end
end
