# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "tmpdir"

# Focused regression coverage for issue #761: argument-validation gaps in
# the operator-only REPL commands (!history, !model, !provider, !steps).
# Bare `to_i` truncation and unvalidated fields used to persist silently.
class TestReplIssueFixes761 < Minitest::Test
  def setup
    @root = Dir.mktmpdir("rubik-issue761-root-")
    @home = Dir.mktmpdir("rubik-issue761-home-")
    @out = StringIO.new
    @config = Rubik::Config.new(root_dir: @root, home_dir: @home)
    @shell = Rubik::REPL::Shell.new(config: @config, output: @out, root_dir: @root)
  end

  def teardown
    @shell&.stop
    FileUtils.remove_entry(@root) if @root && File.directory?(@root)
    FileUtils.remove_entry(@home) if @home && File.directory?(@home)
  end

  def reset_out
    @out.truncate(0)
    @out.rewind
  end

  def recorder
    @shell.recorder
  end

  def add_test_provider
    reset_out
    @shell.execute_input("!provider add testprov openai https://api.example.com/v1")
    assert_includes @out.string, "Successfully added provider 'testprov'", @out.string
  end

  def model_names_for(provider)
    (@config.provider_spec(provider)&.fetch("models", []) || []).map { |m| m["name"] }
  end

  def test_history_non_positive_or_non_numeric_limit_prints_usage_and_defaults
    recorder.record_user_turn("question 1")
    recorder.record_user_turn("question 2")

    reset_out
    @shell.execute_input("!history -1")
    assert_includes @out.string, "Usage: !history"
    assert_includes @out.string, "question 2", "an invalid limit must not silently print nothing"

    reset_out
    @shell.execute_input("!history abc")
    assert_includes @out.string, "Usage: !history"
    assert_includes @out.string, "question 2"
  end

  def test_history_positive_limit_still_limits
    5.times { |i| recorder.record_user_turn("question #{i}") }
    reset_out
    @shell.execute_input("!history 2")
    assert_includes @out.string, "question 4"
    refute_includes @out.string, "question 0", "the count must bound the listing to the most recent rows"
  end

  def test_model_add_rejects_non_positive_context_flag
    add_test_provider
    ["--context=0", "--context=-5", "--context=12abc"].each do |flag|
      reset_out
      @shell.execute_input("!model add testprov m2 #{flag}")
      assert_includes @out.string, "Error: --context must be a positive integer",
                      "#{flag} must be rejected: #{@out.string}"
      refute model_names_for("testprov").include?("m2"), "#{flag} must not persist the model"
    end

    reset_out
    @shell.execute_input("!model add testprov m2 --context=4096")
    assert_includes @out.string, "Added model 'm2' (4096 tokens)"
    assert model_names_for("testprov").include?("m2")
  end

  def test_model_context_rejects_zero_and_truncated_limits
    add_test_provider
    ["0", "12abc"].each do |limit|
      reset_out
      @shell.execute_input("!model context testprov m2 #{limit}")
      assert_includes @out.string, "Usage: !model context", "'#{limit}' must be refused: #{@out.string}"
      refute model_names_for("testprov").include?("m2"), "'#{limit}' must not persist a model entry"
    end

    reset_out
    @shell.execute_input("!model context testprov m2 4096")
    assert_includes @out.string, "Updated context limit"
    assert model_names_for("testprov").include?("m2")
  end

  # Issue #979: !model add and the 4-arg !model context route the
  # provider through ProviderKey.normalize, so an NBSP-padded spelling
  # finds the provider (exact-string fetch downstream) instead of
  # reporting not-found.
  def test_model_add_and_context_accept_nbsp_padded_provider
    add_test_provider

    reset_out
    @shell.execute_input("!model add \"\u00A0TestProv\u00A0\" m2 --context=4096")
    assert_includes @out.string, "Added model 'm2' (4096 tokens) to provider 'testprov'", @out.string
    assert model_names_for("testprov").include?("m2")

    reset_out
    @shell.execute_input("!model context \"\u00A0TestProv\u00A0\" m2 8192")
    assert_includes @out.string, "Updated context limit for testprov/m2 to 8192 tokens", @out.string
  end

  # Issue #979: the same handlers route the model name through
  # Profiles.normalize_model_name, so an NBSP-padded model persists
  # trimmed instead of verbatim.
  def test_model_add_and_context_trim_nbsp_padded_model_name
    add_test_provider

    reset_out
    @shell.execute_input("!model add testprov \"\u00A0m3\u00A0\" --context=4096")
    assert_includes @out.string, "Added model 'm3' (4096 tokens) to provider 'testprov'", @out.string
    assert model_names_for("testprov").include?("m3")
    refute model_names_for("testprov").include?("\u00A0m3\u00A0")

    reset_out
    @shell.execute_input("!model context \"\u00A0TestProv\u00A0\" \"\u00A0m3\u00A0\" 8192")
    assert_includes @out.string, "Updated context limit for testprov/m3 to 8192 tokens", @out.string
    assert model_names_for("testprov").include?("m3")
    refute model_names_for("testprov").include?("\u00A0m3\u00A0")
  end

  # Issue #982: the 3-arg !model context role, !model set role, !model
  # route mode and the !model subcommands themselves route through
  # ProviderKey.normalize, so NBSP-padded spellings take their branch
  # instead of falling through to usage / an unknown form.
  def test_model_context_accepts_nbsp_padded_role_and_limit
    add_test_provider
    reset_out
    @shell.execute_input("!model add testprov m2 --context=4096")
    assert_includes @out.string, "Added model 'm2' (4096 tokens)"
    reset_out
    @shell.execute_input("!model set fast testprov m2")
    assert_includes @out.string, "Set model role 'fast' to testprov/m2", @out.string

    reset_out
    @shell.execute_input("!model context \"\u00A0fast\u00A0\" \"\u00A08192\u00A0\"")
    assert_includes @out.string, "Updated context limit for fast model testprov/m2 to 8192 tokens", @out.string
    spec = @config.provider_spec("testprov")["models"].find { |m| m["name"] == "m2" }
    assert_equal 8192, spec["context_limit"]
  end

  def test_model_set_accepts_nbsp_padded_subcommand_and_role
    add_test_provider
    reset_out
    @shell.execute_input("!model add testprov m2 --context=4096")
    assert_includes @out.string, "Added model 'm2' (4096 tokens)"

    reset_out
    @shell.execute_input("!model \"\u00A0set\u00A0\" \"\u00A0fast\u00A0\" testprov m2")
    assert_includes @out.string, "Set model role 'fast' to testprov/m2", @out.string
    assert_equal "m2", @config.model_spec(:fast)["name"]
  end

  def test_model_route_accepts_nbsp_padded_subcommand_and_mode
    reset_out
    @shell.execute_input("!model \"\u00A0route\u00A0\" \"\u00A0manual\u00A0\"")
    assert_includes @out.string, "Router mode set to manual", @out.string
    assert_equal "manual", @config.fetch("router.mode")
  end

  def test_model_list_accepts_nbsp_padded_subcommand
    reset_out
    @shell.execute_input("!model \"\u00A0list\u00A0\"")
    assert_includes @out.string, "Model Router Configuration", @out.string
  end

  def test_provider_set_context_rejects_truncated_and_non_positive_limits
    add_test_provider
    ["12abc", "0", "-3"].each do |limit|
      reset_out
      @shell.execute_input("!provider set-context testprov m2 #{limit}")
      assert_includes @out.string, "Usage: !provider set-context", "'#{limit}' must be refused: #{@out.string}"
      refute model_names_for("testprov").include?("m2"), "'#{limit}' must not persist a model entry"
    end

    reset_out
    @shell.execute_input("!provider set-context testprov m2 8192")
    assert_includes @out.string, "Updated context limit for model 'm2'"
    assert model_names_for("testprov").include?("m2")
  end

  def test_provider_add_rejects_truncated_context_flag
    add_test_provider
    reset_out
    @shell.execute_input("!provider add other https://api.example.com/v1 --context=12abc")
    assert_includes @out.string, "Error: --context must be a positive integer",
                    "'12abc' must be refused instead of truncating to 12: #{@out.string}"
    assert_nil @config.provider_spec("other"), "the provider must not be persisted"
  end

  def test_provider_type_is_allow_listed_against_the_registry
    add_test_provider
    reset_out
    @shell.execute_input("!provider set testprov type whatever")
    assert_includes @out.string, "provider type", "unknown types must be refused: #{@out.string}"
    assert_equal "openai", @config.provider_spec("testprov")["type"], "the type must stay unchanged"

    reset_out
    @shell.execute_input("!provider set testprov type ollama")
    assert_includes @out.string, "Updated provider 'testprov' field 'type'"
    assert_equal "ollama", @config.provider_spec("testprov")["type"]
  end

  def test_provider_add_rejects_unknown_type
    reset_out
    @shell.execute_input("!provider add badtype whatever https://api.example.com/v1")
    assert_includes @out.string, "provider type", "unknown types must be refused: #{@out.string}"
    assert_nil @config.provider_spec("badtype"), "the provider must not be persisted"
  end

  def test_provider_free_form_fields_are_typed
    add_test_provider
    spec = -> { @config.provider_spec("testprov") }

    reset_out
    @shell.execute_input("!provider set testprov stream notabool")
    assert_includes @out.string, "boolean", "'stream notabool' must be refused: #{@out.string}"
    assert_nil spec.call["stream"]

    reset_out
    @shell.execute_input("!provider set testprov stream_timeout abc")
    assert_includes @out.string, "number", "'stream_timeout abc' must be refused: #{@out.string}"
    assert_nil spec.call["stream_timeout"]

    reset_out
    @shell.execute_input("!provider set testprov stream false")
    assert_equal false, spec.call["stream"], "parse_scalar_value coercion must keep working"
    reset_out
    @shell.execute_input("!provider set testprov stream_timeout 30")
    assert_equal 30, spec.call["stream_timeout"]
    reset_out
    @shell.execute_input("!provider set testprov num_ctx 8192")
    assert_equal 8192, spec.call["num_ctx"]
  end

  # Issue #984: a :string free-form field (dialect) goes through
  # free_form_value_acceptable?, which Unicode-trims — an NBSP-only
  # value counts as blank and is refused instead of persisting.
  def test_provider_set_refuses_nbsp_only_string_free_form_value
    add_test_provider

    reset_out
    @shell.execute_input("!provider set testprov dialect \"\u00A0\"")
    assert_includes @out.string, "expects a string", @out.string
    assert_nil @config.provider_spec("testprov")["dialect"], "an NBSP-only dialect must not persist"
  end

  def test_steps_rejects_truncated_numbers
    ["1e9", "25abc"].each do |num|
      reset_out
      @shell.execute_input("!steps default #{num}")
      assert_includes @out.string, "Usage: !steps", "'#{num}' must be refused: #{@out.string}"
      assert_equal 40, @config.fetch("agent.max_steps"), "'#{num}' must not change the budget"
    end

    reset_out
    @shell.execute_input("!steps goal 1e9")
    assert_includes @out.string, "Usage: !steps"
    assert_equal 100, @config.fetch("agent.goal_max_steps")

    reset_out
    @shell.execute_input("!steps default 25")
    assert_equal 25, @config.fetch("agent.max_steps"), "valid numbers must keep working"
  end

  # Issue #984: !provider subcommand/provider/type/field tokens route
  # through ProviderKey.normalize, so NBSP-padded spellings take their
  # branch instead of falling through to usage / invalid-name refusal.
  def test_provider_commands_accept_nbsp_padded_tokens
    reset_out
    @shell.execute_input("!provider \"\u00A0add\u00A0\" \"\u00A0TestProv2\u00A0\" \"\u00A0OpenAI\u00A0\" https://api.example.com/v1")
    assert_includes @out.string, "Successfully added provider 'testprov2' (openai -> https://api.example.com/v1/chat/completions)", @out.string

    reset_out
    @shell.execute_input("!provider \"\u00A0add-model\u00A0\" \"\u00A0TestProv2\u00A0\" \"\u00A0m2\u00A0\"")
    assert_includes @out.string, "Added model 'm2' (32768 tokens) to provider 'testprov2'", @out.string
    assert model_names_for("testprov2").include?("m2")
    refute model_names_for("testprov2").include?("\u00A0m2\u00A0"), "padded model names must persist trimmed"

    reset_out
    @shell.execute_input("!provider \"\u00A0set\u00A0\" \"\u00A0TestProv2\u00A0\" \"\u00A0Type\u00A0\" \"\u00A0Ollama\u00A0\"")
    assert_includes @out.string, "Updated provider 'testprov2' field 'type' to '\u00A0Ollama\u00A0'", @out.string
    assert_equal "ollama", @config.provider_spec("testprov2")["type"]

    reset_out
    @shell.execute_input("!provider \"\u00A0set-context\u00A0\" \"\u00A0TestProv2\u00A0\" \"\u00A0m3\u00A0\" \"\u00A08192\u00A0\"")
    assert_includes @out.string, "Updated context limit for model 'm3' on provider 'testprov2' to 8192 tokens", @out.string

    reset_out
    @shell.execute_input("!provider \"\u00A0remove-model\u00A0\" testprov2 \"\u00A0m2\u00A0\"")
    assert_includes @out.string, "Removed model 'm2' from provider 'testprov2'", @out.string
    refute model_names_for("testprov2").include?("m2")

    reset_out
    @shell.execute_input("!provider \"\u00A0list\u00A0\"")
    assert_includes @out.string, "Configured LLM Providers & Models", @out.string
  end

  # Issue #984: !provider add --model= persists through
  # normalize_model_name, so padding never lands verbatim in the spec.
  def test_provider_add_trims_nbsp_padded_model_flag
    reset_out
    @shell.execute_input("!provider add provflag https://api.example.com/v1 \"--model=\u00A0m9\u00A0\"")
    assert_includes @out.string, "Successfully added provider 'provflag'", @out.string
    assert_equal ["m9"], model_names_for("provflag")
  end

  # Issue #984: !steps keyword and bare-number forms route through
  # ProviderKey.normalize / Base.parse_context_limit.
  def test_steps_accepts_nbsp_padded_keyword_and_bare_number
    reset_out
    @shell.execute_input("!steps \"\u00A0status\u00A0\"")
    assert_includes @out.string, "Agentic Step Budget Configuration", @out.string

    reset_out
    @shell.execute_input("!steps \"\u00A0default\u00A0\" \"\u00A025\u00A0\"")
    assert_includes @out.string, "Agent default max steps set to 25", @out.string
    assert_equal 25, @config.fetch("agent.max_steps")

    reset_out
    @shell.execute_input("!steps \"\u00A0goal\u00A0\" 90")
    assert_equal 90, @config.fetch("agent.goal_max_steps"), @out.string

    reset_out
    @shell.execute_input("!steps \"\u00A0plan\u00A0\" 12")
    assert_equal 12, @config.fetch("agent.plan_max_steps"), @out.string

    reset_out
    @shell.execute_input("!steps \"\u00A030\u00A0\"")
    assert_includes @out.string, "Agent default max steps set to 30", @out.string
    assert_equal 30, @config.fetch("agent.max_steps")
  end

  # Issue #984: !verbosity / !verbose level tokens route through
  # ProviderKey.normalize — padded "off" must disable, not toggle.
  def test_verbosity_and_verbose_accept_nbsp_padded_tokens
    reset_out
    @shell.execute_input("!verbosity \"\u00A0verbose\u00A0\"")
    assert_includes @out.string, "Verbosity set to verbose (level 2)", @out.string

    reset_out
    @shell.execute_input("!verbosity \"\u00A0status\u00A0\"")
    assert_includes @out.string, "Active verbosity: verbose (level 2)", @out.string

    reset_out
    @shell.execute_input("!verbose \"\u00A0off\u00A0\"")
    assert_includes @out.string, "Verbose mode disabled (normal, level 1)", @out.string

    reset_out
    @shell.execute_input("!verbose \"\u00A0on\u00A0\"")
    assert_includes @out.string, "Verbose mode enabled (level 2)", @out.string
  end

  # Issue #984: !context subcommand routes through ProviderKey.normalize.
  def test_context_accepts_nbsp_padded_subcommand
    reset_out
    @shell.execute_input("!context \"\u00A0stats\u00A0\"")
    assert_includes @out.string, "Context & Token Statistics", @out.string
  end

  # Issue #984: workspace-family subcommands route through
  # ProviderKey.normalize; the !config list filter likewise.
  def test_workspace_family_accepts_nbsp_padded_subcommands
    reset_out
    @shell.execute_input("!workspace \"\u00A0list\u00A0\"")
    assert_includes @out.string, "Configured Workspace Roots", @out.string

    reset_out
    @shell.execute_input("!broker \"\u00A0show\u00A0\"")
    assert_includes @out.string, "Approval Broker (operator envelope)", @out.string

    reset_out
    @shell.execute_input("!allow-cmd \"\u00A0list\u00A0\"")
    assert_includes @out.string, "Allowed Command Prefixes", @out.string

    reset_out
    @shell.execute_input("!allow-dir \"\u00A0list\u00A0\"")
    assert_includes @out.string, "Allowed External Directories", @out.string

    reset_out
    @shell.execute_input("!config \"\u00A0list\u00A0\" \"\u00A0agent\u00A0\"")
    assert_includes @out.string, "Rubik Configuration", @out.string
    refute_includes @out.string, "No configuration entries found", @out.string
  end

  # Issue #984: Base.parse_context_limit caller pin — !history accepts
  # an NBSP-padded limit (the helper itself was pinned in #982).
  def test_history_accepts_nbsp_padded_limit
    5.times { |i| recorder.record_user_turn("question #{i}") }
    reset_out
    @shell.execute_input("!history \"\u00A02\u00A0\"")
    assert_includes @out.string, "question 4", @out.string
    refute_includes @out.string, "question 0", "the NBSP-padded limit must bound the listing: #{@out.string}"
    refute_includes @out.string, "Usage: !history", @out.string
  end

  # Issue #984: NBSP-padded !model add/context subcommands and the
  # limit alias (same dispatch line as the already-pinned set/route/list).
  def test_model_add_context_and_limit_accept_nbsp_padded_subcommands
    add_test_provider

    reset_out
    @shell.execute_input("!model \"\u00A0add\u00A0\" testprov m2 --context=4096")
    assert_includes @out.string, "Added model 'm2' (4096 tokens) to provider 'testprov'", @out.string

    reset_out
    @shell.execute_input("!model \"\u00A0context\u00A0\" testprov m2 8192")
    assert_includes @out.string, "Updated context limit for testprov/m2 to 8192 tokens", @out.string

    reset_out
    @shell.execute_input("!model \"\u00A0limit\u00A0\" testprov m2 4096")
    assert_includes @out.string, "Updated context limit for testprov/m2 to 4096 tokens", @out.string
  end
end
