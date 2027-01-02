# frozen_string_literal: true

require "json"
require_relative "../test_helper"
require "rubik/runtime/context"

# Issue #809: unit coverage for Security::ApprovalBroker — mode
# normalization (fail-closed to deny), the pinned case-sensitive whole-word
# envelope rule, per-mode decisions, and the audit record shape (approver
# identity + mode + matching envelope prefix on every record).
class TestApprovalBroker < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_approval_broker")
    @audit_file = File.join(@temp_dir, "audit.log")
    @audit = Rubik::Security::AuditLog.new(@audit_file)
  end

  def teardown
    remove_temp_dir(@temp_dir)
  end

  def read_audit
    return [] unless File.exist?(@audit_file)

    File.readlines(@audit_file).map { |line| JSON.parse(line) }
  end

  def broker(mode: "deny", envelope: [], prompt: nil)
    Rubik::Security::ApprovalBroker.new(mode: mode, envelope: envelope, audit: @audit, prompt: prompt)
  end

  # ── Mode normalization: fail-closed on unknown values ────────────────

  def test_unknown_mode_value_normalizes_to_deny
    ["bogus", "AUTO_APPROVE_EVERYTHING", "", nil, 42, "yes"].each do |bad|
      assert_equal "deny", broker(mode: bad).mode, "#{bad.inspect} must fail closed to deny"
    end
  end

  def test_valid_modes_normalize_case_and_whitespace
    assert_equal "auto", broker(mode: " AUTO ").mode
    assert_equal "allow", broker(mode: "Allow").mode
    assert_equal "ask", broker(mode: "ASK").mode
    assert_equal "deny", broker(mode: "deny").mode
  end

  def test_mode_setter_fail_closed_too
    b = broker(mode: "auto")
    b.mode = "not-a-mode"
    assert_equal "deny", b.mode
  end

  # ── Envelope normalization + the pinned matching rule ────────────────

  def test_envelope_entries_are_trimmed_and_empties_dropped
    b = broker(envelope: ["  git status  ", "", nil, "mytool", "git status"])
    assert_equal ["git status", "mytool"], b.envelope
  end

  def test_envelope_matching_is_case_sensitive_whole_word
    b = broker(envelope: ["git status"])
    assert_equal "git status", b.envelope_match("git status"), "bare entry matches itself"
    assert_equal "git status", b.envelope_match("git status -s"), "entry followed by a space -> match"
    assert_nil b.envelope_match("git statusx"), "whole-word: a longer word sharing the prefix must NOT match"
    assert_nil b.envelope_match("Git status"), "case differs -> no match"
    assert_nil b.envelope_match("git"), "capability shorter than entry -> no match"
    assert_nil b.envelope_match("git stash"), "different subcommand -> no match"
  end

  # Regression: the raw String#start_with? rule admitted any binary sharing an
  # envelope entry's prefix (fd -> fdisk/fdupes, xxd -> xxdemos). Measured on
  # the live envelope [uuidgen, base64, xxd, od, mktemp, tree, fd, lsof].
  def test_envelope_matching_does_not_admit_prefix_sharing_binaries
    b = broker(envelope: ["fd"])
    assert_nil b.envelope_match("fdisk -l"), "'fd' must not admit 'fdisk -l'"
    assert_nil b.envelope_match("fdupes /tmp/a"), "'fd' must not admit 'fdupes /tmp/a'"
    assert_nil b.admit?("fdisk -l"), "admit? must deny the prefix-sharing impostor"
    assert_equal "fd", b.envelope_match("fd"), "the bare entry still matches"
    assert_equal "fd", b.envelope_match("fd ."), "entry followed by a space still matches"

    x = broker(envelope: ["xxd"])
    assert_nil x.envelope_match("xxdemos -rf /tmp/x"), "'xxd' must not admit 'xxdemos -rf /tmp/x'"
    assert_equal "xxd", x.envelope_match("xxd file.bin"), "the real tool still matches"
  end

  def test_envelope_prefix_covers_dotted_config_keys
    b = broker(envelope: ["buffer."])
    assert_equal "buffer.", b.envelope_match("buffer.prompt_indicator")
    assert_nil b.envelope_match("bufferx.prompt_indicator"), "dotted prefix does not bleed into sibling keys"
  end

  def test_envelope_setter_replaces_whole_envelope
    b = broker(envelope: ["a"])
    b.envelope = ["b", "c"]
    assert_equal ["b", "c"], b.envelope
    assert_nil b.envelope_match("a"), "old entry gone"
  end

  def test_single_line_envelope_rejects_multiline_capability
    b = broker(envelope: ["echo ok"])
    assert_nil b.envelope_match("echo ok\nsocat -l")
    assert_nil b.envelope_match("echo ok\r\nsocat -l")
    assert_nil b.admit?("echo ok\nsocat -l")
    assert_equal "echo ok", b.envelope_match("echo ok\n")

    mb = broker(envelope: ["echo ok\nsocat -l"])
    assert_equal "echo ok\nsocat -l", mb.envelope_match("echo ok\nsocat -l")
  end

  # ── auto mode: envelope in, maestro; out, envelope ────────────────────

  def test_auto_inside_envelope_allows_and_audits_maestro_with_prefix
    b = broker(mode: "auto", envelope: ["mytool"])
    assert b.admit?("mytool deploy --dry")

    entry = read_audit.last
    assert_equal "allowed_command", entry["action"]
    details = entry["details"]
    assert_equal "mytool deploy --dry", details["capability"]
    assert_equal "allowed", details["decision"]
    assert_equal "maestro", details["approver"]
    assert_equal "auto", details["mode"]
    assert_equal "mytool", details["envelope_prefix"]
    assert_equal "approval_broker", details["reason"]
  end

  def test_auto_outside_envelope_denies_and_audits_envelope_approver
    b = broker(mode: "auto", envelope: ["mytool"])
    refute b.admit?("unlisted_tool --flag")

    entry = read_audit.last
    assert_equal "blocked_command", entry["action"]
    details = entry["details"]
    assert_equal "denied", details["decision"]
    assert_equal "envelope", details["approver"]
    assert_equal "auto", details["mode"]
    assert_equal "unlisted_tool --flag", details["capability"]
  end

  # ── allow mode: static envelope membership, approver policy ──────────

  def test_allow_envelope_hit_allows_without_prompting_and_audits_policy
    prompted = false
    prompt = lambda do |_q|
      prompted = true
      "y"
    end
    b = broker(mode: "allow", envelope: ["mytool"], prompt: prompt)
    assert b.admit?("mytool status")
    refute prompted, "allow mode never prompts"

    assert_equal "policy", read_audit.last["details"]["approver"]
  end

  def test_allow_envelope_miss_denies_without_prompting
    b = broker(mode: "allow", envelope: ["mytool"], prompt: ->(_q) { flunk("allow mode never prompts") })
    refute b.admit?("other_tool status")
    assert_equal "policy", read_audit.last["details"]["approver"]
  end

  # ── ask mode: prompt seam only; non-interactive denies ───────────────

  def test_ask_non_interactive_denies_without_prompting_and_audits_policy
    b = broker(mode: "ask", envelope: ["mytool"], prompt: ->(_q) { flunk("non-interactive ask must not prompt") })
    refute b.ask("mytool deploy", interactive: false)

    details = read_audit.last["details"]
    assert_equal "denied", details["decision"]
    assert_equal "policy", details["approver"]
    assert_equal "ask", details["mode"]
  end

  def test_ask_interactive_yes_allows_and_audits_operator
    b = broker(mode: "ask", prompt: ->(_q) { "y" })
    assert b.ask("mytool deploy", interactive: true, question: "Allow?")

    details = read_audit.last["details"]
    assert_equal "allowed", details["decision"]
    assert_equal "operator", details["approver"]
  end

  def test_ask_interactive_no_denies_and_audits_operator
    b = broker(mode: "ask", prompt: ->(_q) { "n" })
    refute b.ask("mytool deploy", interactive: true)

    assert_equal "operator", read_audit.last["details"]["approver"]
    assert_equal "denied", read_audit.last["details"]["decision"]
  end

  def test_ask_without_any_prompt_callable_fails_closed_to_n
    b = broker(mode: "ask", prompt: nil)
    refute b.ask("mytool deploy", interactive: true), "no prompt callable -> fail-closed deny"
  end

  # ── resolve dispatch: deny is not brokered at all ─────────────────────

  def test_resolve_returns_nil_in_deny_mode_and_never_prompts
    b = broker(mode: "deny", prompt: ->(_q) { flunk("deny mode must not prompt") })
    assert_nil b.resolve("mytool deploy", interactive: true)
    assert_empty read_audit, "deny mode records nothing through the broker"
  end

  def test_resolve_dispatches_ask_auto_allow
    assert_equal false, broker(mode: "ask").resolve("x", interactive: false)
    assert_equal true, broker(mode: "auto", envelope: ["x"]).resolve("x -y")
    assert_equal false, broker(mode: "auto", envelope: ["x"]).resolve("y -z")
    assert_equal true, broker(mode: "allow", envelope: ["x"]).resolve("x")
    assert_equal false, broker(mode: "allow", envelope: ["x"]).resolve("y")
  end

  # ── invariant (a): the broker never mutates its own inputs ───────────

  def test_decisions_never_mutate_mode_or_envelope
    envelope = ["mytool"]
    b = broker(mode: "auto", envelope: envelope)
    10.times { b.admit?("mytool run") }
    b.admit?("other run")

    assert_equal "auto", b.mode
    assert_equal ["mytool"], b.envelope
    assert_equal ["mytool"], envelope, "the caller's array is copied, not aliased"
  end

  # ── from_config reads the live operator config ────────────────────────

  def test_from_config_reads_mode_and_envelope
    Dir.mktmpdir do |root|
      cfg = Rubik::Config.new(root_dir: root, home_dir: root)
      cfg.set("security.approval_mode", "auto", persist: false)
      cfg.set("security.auto_approve", ["git status", "mytool"], persist: false)

      b = Rubik::Security::ApprovalBroker.from_config(cfg, audit: @audit)
      assert_equal "auto", b.mode
      assert_equal ["git status", "mytool"], b.envelope
    end
  end

  def test_from_config_tolerates_a_config_without_the_keys
    Dir.mktmpdir do |root|
      cfg = Rubik::Config.new(root_dir: root, home_dir: root)
      b = Rubik::Security::ApprovalBroker.from_config(cfg, audit: @audit)
      assert_equal "deny", b.mode, "older configs without the keys default to deny"
      assert_empty b.envelope
    end
  end

  def test_from_config_fails_closed_on_a_garbage_mode_value
    Dir.mktmpdir do |root|
      cfg = Rubik::Config.new(root_dir: root, home_dir: root)
      cfg.set("security.auto_approve", ["x"], persist: false)
      cfg.instance_variable_get(:@data)["security"]["approval_mode"] = "root" # bypass schema: a stale/garbage value

      b = Rubik::Security::ApprovalBroker.from_config(cfg, audit: @audit)
      assert_equal "deny", b.mode
      assert_nil b.resolve("x"), "garbage mode must not broker"
    end
  end

  def test_broker_without_audit_object_still_decides
    b = Rubik::Security::ApprovalBroker.new(mode: "auto", envelope: ["x"], audit: nil)
    assert b.admit?("x"), "missing audit must not break the decision"
  end

  # ── Issue #1255: UI_APPROVAL coeffect routing for non-TTY hosts ───────

  def ui_approval_shell(callback)
    ctx = Rubik::Runtime::Context.new
    ctx.provide(Rubik::Coeffects::UI_APPROVAL, callback)
    shell = Object.new
    shell.define_singleton_method(:runtime_manager) { Struct.new(:context).new(ctx) }
    shell.define_singleton_method(:interactive_input?) { false }
    shell.define_singleton_method(:input) { StringIO.new }
    shell.define_singleton_method(:output) { StringIO.new }
    shell
  end

  def test_keypress_prompt_routes_to_ui_approval_coeffect
    captured = nil
    shell = ui_approval_shell(lambda { |q, default:|
      captured = [q, default]
      " YES "
    })

    answer = Rubik::Security::ApprovalBroker.keypress_prompt(shell).call("Allow?")

    assert_equal "yes", answer
    assert_equal ["Allow?", "n"], captured
  end

  def test_keypress_prompt_normalizes_boolean_coeffect_answers
    assert_equal "y", Rubik::Security::ApprovalBroker.keypress_prompt(ui_approval_shell(->(_q, **_kw) { true })).call("Allow?")
    assert_equal "n", Rubik::Security::ApprovalBroker.keypress_prompt(ui_approval_shell(->(_q, **_kw) { false })).call("Allow?")
  end

  def test_keypress_prompt_with_nil_shell_fails_closed_without_touching_the_ui_seam
    assert_equal "n", Rubik::Security::ApprovalBroker.keypress_prompt(nil).call("Allow?")
  end

  def test_keypress_prompt_fails_closed_on_nil_and_raising_coeffect
    assert_equal "n", Rubik::Security::ApprovalBroker.keypress_prompt(ui_approval_shell(->(_q, **_kw) {})).call("Allow?")
    assert_equal "n", Rubik::Security::ApprovalBroker.keypress_prompt(ui_approval_shell(->(_q, **_kw) { raise "host boom" })).call("Allow?")
  end

  def test_keypress_prompt_resolves_direct_context_facade
    ctx = Rubik::Runtime::Context.new
    ctx.provide(Rubik::Coeffects::UI_APPROVAL, ->(_q, **_kw) { "y" })
    shell = Struct.new(:context).new(ctx)

    assert_equal "y", Rubik::Security::ApprovalBroker.keypress_prompt(shell).call("Allow?")
  end

  def test_keypress_prompt_string_shell_stays_fail_closed_without_coeffect
    # Sandbox drivers pass dialect strings ("bash") as the shell argument;
    # with no coeffect anywhere the prompt must stay hard fail-closed.
    assert_equal "n", Rubik::Security::ApprovalBroker.keypress_prompt("bash").call("Allow?")
  end

  def test_ask_admits_via_ui_approval_coeffect_on_non_tty_shell
    shell = ui_approval_shell(->(_q, **_kw) { "y" })

    verdict = broker(mode: "ask").ask(
      "some.capability",
      interactive: true,
      prompt: Rubik::Security::ApprovalBroker.keypress_prompt(shell)
    )

    assert verdict
    assert_equal "operator", read_audit.last.dig("details", "approver")
    assert_equal "allowed", read_audit.last.dig("details", "decision")
  end

  # ── Issue #1372: late WakeSignal on the broker's prompt seam ──────────

  def test_keypress_prompt_re_asks_on_late_wake_signal
    calls = 0
    shell = Object.new
    shell.define_singleton_method(:input) { StringIO.new }
    shell.define_singleton_method(:output) { StringIO.new }

    stub = lambda do |*_args, **_kwargs|
      calls += 1
      raise Rubik::REPL::WakeSignal if calls == 1

      "y"
    end

    result = Rubik::UI::Approvals.stub(:keypress_yes_no, stub) do
      Rubik::Security::ApprovalBroker.keypress_prompt(shell).call("Allow?")
    end

    assert_equal "y", result
    assert_equal 2, calls, "a late wake must re-ask the keypress prompt, not deny or cancel"
  end

  def test_ui_approval_callback_re_asks_on_late_wake_signal
    calls = 0
    callback = lambda do |*_args, **_kwargs|
      calls += 1
      raise Rubik::REPL::WakeSignal if calls == 1

      "y"
    end

    answer = Rubik::Security::ApprovalBroker.keypress_prompt(ui_approval_shell(callback)).call("Allow?")

    assert_equal "y", answer
    assert_equal 2, calls, "a late wake must re-ask the callback prompt, not fail-closed deny"
  end

  def test_repeated_wake_signals_fail_closed_without_leaking_to_caller
    callback = ->(*_args, **_kwargs) { raise Rubik::REPL::WakeSignal }
    calls = 0
    counted = lambda do |*args, **kwargs|
      calls += 1
      callback.call(*args, **kwargs)
    end

    answer = Rubik::Security::ApprovalBroker.keypress_prompt(ui_approval_shell(counted)).call("Allow?")

    assert_equal "n", answer
    assert_equal 4, calls, "one initial attempt plus three bounded retries"
  end
end
