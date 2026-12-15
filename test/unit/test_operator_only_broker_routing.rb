# frozen_string_literal: true

require "json"
require "stringio"
require_relative "../test_helper"

# Issue #809: the two REPL operator-only gates (the !config set gate in
# Workspace and the !model routing gate in AgentModels) route an agent's
# would-be refusal through Security::ApprovalBroker, per mode:
#
#   deny (default)  — refusal byte-identical, broker resolves nil;
#   ask             — operator prompt when a human is present, DENY otherwise;
#   auto            — envelope prefix hit allows (maestro), miss denies (envelope);
#   allow           — envelope membership only (policy).
#
# Invariant (a) under test: a security.* key write is refused BEFORE broker
# consultation even when an envelope entry prefix-matches it.
class TestOperatorOnlyBrokerRouting < Minitest::Test
  GATED_KEY = "tools.circuit_breaker.threshold" # operator-only leaf (issue #687 set)
  UNGATED_KEY = "tools.call_timeout"            # agent-writable leaf under the same section

  def setup
    @root = Dir.mktmpdir("rubik-broker-routing-root-")
    @home = Dir.mktmpdir("rubik-broker-routing-home-")
    @audit_file = File.join(@root, "audit.log")
    @config = Rubik::Config.new(root_dir: @root, home_dir: @home)
    @config.set("security.audit_log_path", @audit_file, persist: false)
    @out = StringIO.new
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

  def set_policy(mode, envelope = [])
    @config.set("security.approval_mode", mode, persist: false)
    @config.set("security.auto_approve", envelope, persist: false)
  end

  def agent_ctx
    @shell.agent_caller = true
    Rubik::REPL::CommandContext.new(@shell)
  end

  def human_ctx
    @shell.agent_caller = false
    Rubik::REPL::CommandContext.new(@shell)
  end

  def read_audit
    return [] unless File.exist?(@audit_file)

    File.readlines(@audit_file).map { |line| JSON.parse(line) }
  end

  def broker_records
    read_audit.select { |e| e.dig("details", "reason") == "approval_broker" }
  end

  def last_broker_details
    broker_records.last&.dig("details")
  end

  def with_interactive_operator(answer)
    cap_original = Rubik::UI::Capability.method(:interactive?)
    approvals_original = Rubik::UI::Approvals.method(:keypress_yes_no)
    Rubik::UI::Capability.define_singleton_method(:interactive?, ->(**_kw) { true })
    Rubik::UI::Approvals.define_singleton_method(:keypress_yes_no, ->(_shell, _q, **_kw) { answer })
    yield
  ensure
    Rubik::UI::Capability.define_singleton_method(:interactive?, cap_original)
    Rubik::UI::Approvals.define_singleton_method(:keypress_yes_no, approvals_original)
  end

  # A broker double consulted only through from_config: proves the gate did
  # (or did not) reach the broker at all.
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

  # ── Site: !config set operator-only gate (Workspace) ──────────────────

  def test_config_gate_deny_mode_keeps_refusal_and_sets_nothing
    handler = @shell.commands["config"][:handler]
    ctx = agent_ctx

    reset_out
    handler.call(["set", GATED_KEY, "99"], ctx)
    assert_includes @out.string, "Security Error"
    assert_includes @out.string, "operator-only"
    assert_equal 5, @config.fetch(GATED_KEY)
    assert_empty broker_records, "deny mode must not broker"
  end

  def test_config_gate_auto_envelope_hit_allows_and_audits_maestro
    set_policy("auto", ["tools."])
    handler = @shell.commands["config"][:handler]
    ctx = agent_ctx

    reset_out
    handler.call(["set", GATED_KEY, "99"], ctx)
    assert_includes @out.string, "Config '#{GATED_KEY}' updated to '99'"
    assert_equal 99, @config.fetch(GATED_KEY)

    details = last_broker_details
    refute_nil details, "the brokered allow must be audited"
    assert_equal "allowed", details["decision"]
    assert_equal "maestro", details["approver"]
    assert_equal "auto", details["mode"]
    assert_equal "tools.", details["envelope_prefix"]
    assert_equal GATED_KEY, details["capability"]
  end

  def test_config_gate_auto_envelope_miss_denies_and_audits_envelope
    set_policy("auto", ["sandbox."])
    handler = @shell.commands["config"][:handler]
    ctx = agent_ctx

    reset_out
    handler.call(["set", GATED_KEY, "99"], ctx)
    assert_includes @out.string, "Security Error"
    assert_equal 5, @config.fetch(GATED_KEY)

    details = last_broker_details
    assert_equal "denied", details["decision"]
    assert_equal "envelope", details["approver"], "auto outside the envelope must deny, not silently allow"
  end

  def test_config_gate_ask_non_interactive_denies_and_audits_policy
    set_policy("ask", ["tools."])
    handler = @shell.commands["config"][:handler]
    ctx = agent_ctx

    reset_out
    handler.call(["set", GATED_KEY, "99"], ctx)
    assert_includes @out.string, "Security Error"
    assert_equal 5, @config.fetch(GATED_KEY)

    details = last_broker_details
    assert_equal "denied", details["decision"]
    assert_equal "policy", details["approver"], "non-interactive ask denies (no human present)"
    assert_equal "ask", details["mode"]
  end

  def test_config_gate_ask_interactive_yes_allows_and_audits_operator
    set_policy("ask", [])
    handler = @shell.commands["config"][:handler]
    ctx = agent_ctx

    with_interactive_operator("y") do
      reset_out
      handler.call(["set", GATED_KEY, "99"], ctx)
    end
    assert_includes @out.string, "Config '#{GATED_KEY}' updated"
    assert_equal 99, @config.fetch(GATED_KEY)

    details = last_broker_details
    assert_equal "allowed", details["decision"]
    assert_equal "operator", details["approver"]
  end

  def test_config_gate_ask_interactive_no_denies_and_audits_operator
    set_policy("ask", [])
    handler = @shell.commands["config"][:handler]
    ctx = agent_ctx

    with_interactive_operator("n") do
      reset_out
      handler.call(["set", GATED_KEY, "99"], ctx)
    end
    assert_includes @out.string, "Security Error"
    assert_equal 5, @config.fetch(GATED_KEY)

    details = last_broker_details
    assert_equal "denied", details["decision"]
    assert_equal "operator", details["approver"]
  end

  def test_config_gate_allow_envelope_hit_allows_and_audits_policy
    set_policy("allow", ["tools."])
    handler = @shell.commands["config"][:handler]
    ctx = agent_ctx

    reset_out
    handler.call(["set", GATED_KEY, "99"], ctx)
    assert_includes @out.string, "Config '#{GATED_KEY}' updated"
    assert_equal "policy", last_broker_details["approver"]
  end

  def test_config_gate_allow_envelope_miss_denies
    set_policy("allow", ["sandbox."])
    handler = @shell.commands["config"][:handler]
    ctx = agent_ctx

    reset_out
    handler.call(["set", GATED_KEY, "99"], ctx)
    assert_includes @out.string, "Security Error"
    assert_equal 5, @config.fetch(GATED_KEY)
    assert_equal "denied", last_broker_details["decision"]
  end

  def test_config_gate_security_write_is_refused_before_broker_consultation
    set_policy("auto", ["security.", "security"])
    handler = @shell.commands["config"][:handler]
    ctx = agent_ctx

    with_spy_broker do |consulted|
      ["security.command_allowlist", "security.approval_mode", "security.auto_approve", "security"].each do |key|
        reset_out
        handler.call(["set", key, "self-granted"], ctx)
        assert_includes @out.string, "Security Error", "#{key} must be refused even with a matching envelope"
        assert_empty consulted, "#{key} must be refused BEFORE broker consultation (invariant a)"
      end
    end

    assert_equal [], @config.fetch("security.command_allowlist"), "the envelope must not have been re-admitted"
    assert_equal "auto", @config.fetch("security.approval_mode"), "the mode must not have been mutated by the agent"
  end

  def test_config_gate_ancestor_refusal_still_applies_and_can_be_brokered
    # Issue #759 bare-root refusal is untouched: in deny mode the refusal
    # stands for the bare root exactly as before.
    handler = @shell.commands["config"][:handler]
    ctx = agent_ctx
    @config.set("buffer.model_can_apply", false, persist: false)

    reset_out
    handler.call(["set", "buffer", "5"], ctx)
    assert_includes @out.string, "Security Error"
    assert_equal false, @config.fetch("buffer.model_can_apply"), "the protected leaf keeps its restrictive value"
    assert_empty broker_records

    # With auto + an envelope entry matching the bare root, the gate lets the
    # attempt through to the schema — which independently refuses a scalar
    # write to a Hash section. An approval narrows the gate, not the schema.
    set_policy("auto", ["buffer"])
    reset_out
    handler.call(["set", "buffer", "5"], ctx)
    assert_includes @out.string, "Error:", "schema validation still applies after a brokered allow"
    assert_equal "maestro", last_broker_details["approver"]
    assert_equal false, @config.fetch("buffer.model_can_apply")
  end

  def test_human_operator_writes_never_consult_the_broker
    set_policy("auto", [])
    handler = @shell.commands["config"][:handler]
    ctx = human_ctx

    with_spy_broker do |consulted|
      reset_out
      handler.call(["set", UNGATED_KEY, "42"], ctx)
      assert_includes @out.string, "Config '#{UNGATED_KEY}' updated"
      assert_empty consulted, "human writes skip the broker entirely"
    end
    assert_equal 42, @config.fetch(UNGATED_KEY)
  end

  def test_agent_still_writes_ungated_keys_without_the_broker
    set_policy("auto", [])
    handler = @shell.commands["config"][:handler]
    ctx = agent_ctx

    with_spy_broker do |consulted|
      reset_out
      handler.call(["set", UNGATED_KEY, "42"], ctx)
      assert_includes @out.string, "Config '#{UNGATED_KEY}' updated"
      assert_empty consulted, "keys outside the operator-only gate never consult the broker"
    end
    assert_equal 42, @config.fetch(UNGATED_KEY)
  end

  # ── Site: !model routing gate (AgentModels) ───────────────────────────

  def model_handler
    @shell.commands["model"][:handler]
  end

  def test_model_gate_deny_mode_keeps_refusal
    ctx = agent_ctx
    reset_out
    model_handler.call(["set", "default", "ollama/self-granted"], ctx)
    assert_includes @out.string, "Security Error"
    assert_includes @out.string, "model routing changes are operator-only"
    assert_empty broker_records, "deny mode must not broker"
    assert_equal "qwen2.5-coder:7b", @config.fetch("model.name")
  end

  def test_model_gate_auto_envelope_hit_allows_and_audits_maestro
    set_policy("auto", ["model."])
    ctx = agent_ctx
    reset_out
    model_handler.call(["set", "default", "ollama/brokered-model"], ctx)
    refute_includes @out.string, "Security Error"
    assert_equal "brokered-model", @config.fetch("model.name")
    assert_equal "ollama", @config.fetch("model.provider")

    details = last_broker_details
    assert_equal "allowed", details["decision"]
    assert_equal "maestro", details["approver"]
    assert_equal "model.", details["envelope_prefix"]
    assert_equal "model.set", details["capability"]
  end

  def test_model_gate_auto_envelope_miss_denies_and_audits_envelope
    set_policy("auto", ["model.list"]) # list is not gated; a narrow envelope misses "model.set"
    ctx = agent_ctx
    reset_out
    model_handler.call(["set", "default", "ollama/self-granted"], ctx)
    assert_includes @out.string, "Security Error"
    assert_equal "qwen2.5-coder:7b", @config.fetch("model.name"), "the default model must be untouched"
    assert_equal "denied", last_broker_details["decision"]
    assert_equal "envelope", last_broker_details["approver"]
  end

  def test_model_gate_ask_non_interactive_denies_and_audits_policy
    set_policy("ask", ["model."])
    ctx = agent_ctx
    reset_out
    model_handler.call(["route", "advanced"], ctx)
    assert_includes @out.string, "Security Error"

    details = last_broker_details
    assert_equal "denied", details["decision"]
    assert_equal "policy", details["approver"]
    assert_equal "model.route", details["capability"]
  end

  def test_model_gate_ask_interactive_yes_allows_and_audits_operator
    set_policy("ask", [])
    ctx = agent_ctx
    with_interactive_operator("y") do
      reset_out
      model_handler.call(["set", "default", "ollama/asked-model"], ctx)
    end
    refute_includes @out.string, "Security Error"
    assert_equal "asked-model", @config.fetch("model.name")
    assert_equal "allowed", last_broker_details["decision"]
    assert_equal "operator", last_broker_details["approver"]
  end

  def test_model_gate_allow_envelope_hit_allows_and_miss_denies
    set_policy("allow", ["model."])
    ctx = agent_ctx
    reset_out
    model_handler.call(["set", "fast", "ollama/allowed-fast"], ctx)
    refute_includes @out.string, "Security Error"
    assert_equal "allowed-fast", @config.fetch("models.fast.name")
    assert_equal "policy", last_broker_details["approver"]

    set_policy("allow", ["model.list"])
    reset_out
    model_handler.call(["set", "fast", "ollama/blocked-fast"], ctx)
    assert_includes @out.string, "Security Error"
    assert_equal "allowed-fast", @config.fetch("models.fast.name")
    assert_equal "denied", last_broker_details["decision"]
  end

  def test_model_gate_list_subcommand_stays_ungated
    set_policy("auto", [])
    ctx = agent_ctx
    reset_out
    model_handler.call(["list"], ctx)
    refute_includes @out.string, "Security Error"
    assert_empty broker_records
  end

  # Issue #982: the subcommand is normalized before the gate, so an
  # NBSP-padded "list" is the same read-only listing — ungated, broker
  # never consulted — instead of taking the broker-checked path.
  def test_model_gate_nbsp_padded_list_stays_ungated
    set_policy("auto", [])
    ctx = agent_ctx
    reset_out
    model_handler.call(["\u00A0list\u00A0"], ctx)
    refute_includes @out.string, "Security Error"
    assert_includes @out.string, "Model Router Configuration"
    assert_empty broker_records
  end

  # Issue #982: an invalid-encoding subcommand normalizes to missing
  # ("") and is refused as an unknown form without consulting the
  # broker or raising from a bare downcase ahead of the gate.
  def test_model_gate_invalid_subcommand_refused_without_broker
    set_policy("auto", [])
    ctx = agent_ctx
    reset_out
    model_handler.call(["x\xFF".dup.force_encoding("UTF-8")], ctx)
    assert_includes @out.string, "Unknown !model form"
    assert_empty broker_records
  end

  # Issue #982: the subcommand is normalized before the gate, so an
  # NBSP-padded "set" brokers as capability "model.set" — allowed by a
  # matching envelope, denied by a non-matching one.
  def test_model_gate_nbsp_padded_set_uses_model_set_capability
    set_policy("allow", ["model.set"])
    ctx = agent_ctx
    reset_out
    model_handler.call(["\u00A0set\u00A0", "fast", "ollama/padded-set-model"], ctx)
    refute_includes @out.string, "Security Error"
    assert_equal "padded-set-model", @config.fetch("models.fast.name")

    details = last_broker_details
    assert_equal "allowed", details["decision"]
    assert_equal "policy", details["approver"]
    assert_equal "model.set", details["capability"]

    set_policy("allow", ["model.list"])
    reset_out
    model_handler.call(["\u00A0set\u00A0", "fast", "ollama/blocked-padded-model"], ctx)
    assert_includes @out.string, "Security Error"
    assert_equal "padded-set-model", @config.fetch("models.fast.name")
    assert_equal "denied", last_broker_details["decision"]
    assert_equal "model.set", last_broker_details["capability"]
  end

  # A blank (NBSP-only) first token normalizes to missing ("") and is
  # refused as an unknown form before the gate — the broker is never
  # consulted and the configured default model is untouched.
  def test_model_gate_blank_token_refused_without_broker
    ctx = agent_ctx
    with_spy_broker do |consulted|
      reset_out
      model_handler.call(["\u00A0", "llama3"], ctx)
      assert_includes @out.string, "Unknown !model form"
      assert_empty consulted, "a blank first token must be refused before broker consultation"
    end
    assert_equal "qwen2.5-coder:7b", @config.fetch("model.name")
  end

  def test_repl_permission_paths_never_reach_auto_select_fallback
    klass = Rubik::Tools::AskQuestionTool
    original = klass.instance_method(:auto_select_fallback)
    klass.define_method(:auto_select_fallback) { |*| raise "INVARIANT (c) VIOLATION: auto_select_fallback decided a permission" }
    begin
      ctx = agent_ctx
      set_policy("ask", ["model."])
      reset_out
      model_handler.call(["set", "default", "ollama/trapped"], ctx)
      assert_includes @out.string, "Security Error", "non-interactive ask denies without any auto-select"

      with_interactive_operator("y") do
        reset_out
        model_handler.call(["set", "default", "ollama/trapped-yes"], ctx)
      end
      refute_includes @out.string, "Security Error", "interactive ask answers through the keypress seam"
      assert_equal "trapped-yes", @config.fetch("model.name")
    ensure
      klass.define_method(:auto_select_fallback, original)
    end
  end

  def test_human_model_changes_never_consult_the_broker
    set_policy("auto", [])
    ctx = human_ctx
    with_spy_broker do |consulted|
      reset_out
      model_handler.call(["set", "default", "ollama/human-model"], ctx)
      refute_includes @out.string, "Security Error"
      assert_empty consulted
    end
    assert_equal "human-model", @config.fetch("model.name")
  end
end
