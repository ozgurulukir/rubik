# frozen_string_literal: true

require_relative "../test_helper"

# REPL caps (extracted from test_module_hygiene so the core hygiene file stays
# under its own line cap).
class TestReplModuleHygiene < Minitest::Test
  def test_repl_module_hygiene_file_stays_small
    lines = File.readlines(__FILE__).size
    assert lines < 200, "test_repl_module_hygiene.rb must stay under 200 lines, got #{lines}"
  end

  def test_service_catalog_module_hygiene
    assert line_count("repl/service_catalog.rb") < 380,
           "service_catalog.rb must stay the single ordered declaration table under 380 lines"
    assert line_count("runtime/service_definition.rb") < 60, "service_definition.rb must stay a pure data VO under 60 lines"
    assert line_count("service_registration.rb") < 50, "service_registration.rb must stay a thin spine under 50 lines"
    assert line_count("tools/services.rb") < 100, "tools/services.rb must stay a tier table under 100 lines"
    # composition.rb's < 120 cap lives once, in test_repl_composition.rb
    # ("the escape valve that keeps shell.rb under its decoupling cap").
  end

  def test_repl_terminal_guard_hygiene
    # 170 (Plan 109; briefly 175 in #1374 before removing the cached adapter): the wake primitives (idle_and_empty? /
    # WakeSignal / wake! / with_collecting) joined the guard — still
    # single-purpose terminal safety. #1373/#1389 add once-only wake-failure
    # logging inside the same cap; #1374 wraps @reline on demand via
    # LineEditorAccess instead of caching a second adapter ivar.
    assert line_count("repl/terminal_guard.rb") < 170, "terminal_guard.rb must stay under 170 lines"
    assert line_count("repl/reline_adapter.rb") < 208, "reline_adapter.rb must stay the narrow front-end boundary under 208 lines"
  end

  def test_input_execution_module_hygiene
    # Issue #1026: 500 (was 715) — the resume, error/teardown and cancellation
    # clusters moved into included collaborators, leaving the command dispatch
    # and the named free-text phases here. The caps keep them from re-absorbing
    # the extracted logic (behavior stays on the Shell through `include`).
    assert line_count("repl/input_execution.rb") < 500, "input_execution.rb must stay under 500 lines"
    # Issue #1257: the UI-agnostic registry/runner pair extracted from Shell
    # dispatch — standalone-loadable leaves that must never reabsorb Shell
    # or UI coupling (enforced by test_command_registry's guard test).
    assert line_count("repl/command_registry.rb") < 150, "command_registry.rb must stay under 150 lines"
    assert line_count("repl/command_runner.rb") < 180, "command_runner.rb must stay under 180 lines"
    assert line_count("repl/turn_cancellation.rb") < 100, "turn_cancellation.rb must stay under 100 lines"
    assert line_count("repl/turn_error_handler.rb") < 130, "turn_error_handler.rb must stay under 130 lines"
    assert line_count("repl/turn_resume.rb") < 130, "turn_resume.rb must stay under 130 lines"
  end

  def test_repl_mandatory_verb_guard_ratchet
    # Issue #1027: respond_to?(: lines on mandatory internal verbs silently
    # skip required composition. 84 (was 91) after converting the seven
    # notice/reap guards to explicit calls. NON-INCREASING: lower it as more
    # mandatory verbs become explicit; never raise it.
    ceiling = 84
    # reline_adapter.rb probes an external library's version-dependent surface;
    # its duck-type guards are capability checks, not skipped internal verbs.
    files = Dir.glob(File.join(lib_root, "repl", "*.rb")).reject { |f| f.end_with?("reline_adapter.rb") }
    refute_empty files, "repl/*.rb glob must not be empty"
    guarded_lines = files.sum do |file|
      File.readlines(file).count { |line| line.include?("respond_to?(:") && !line.strip.start_with?("#") }
    end
    assert_operator guarded_lines, :<=, ceiling,
                    "repl respond_to?(: guarded lines must not exceed #{ceiling} (got #{guarded_lines})"
  end

  def test_pruner_module_hygiene
    # Context pruner (2026-10-09): same shape contract as the vakanüvis
    # home — namespace stays a doc+helper shim, rules stays the pure
    # validator/applier, brief stays deterministic text, gate owns the
    # ledger/staging state, harness the worker lifecycle, service the
    # composition hook.
    assert line_count("repl/pruner.rb") < 90, "pruner.rb must stay the namespace shim under 90 lines"
    assert line_count("repl/pruner/rules.rb") < 380, "rules.rb must stay the pure rules module under 380 lines"
    assert line_count("repl/pruner/brief.rb") < 160, "brief.rb must stay the brief builder under 160 lines"
    # 300 (planned 240): the review round (2026-10-09) added honest-failure
    # surfaces — note_turn!, discard_completion, reason-specific spawn
    # refusal, failure receipts; the vakanüvis gate (260) carries less
    # state — user-authorized stretch.
    assert line_count("repl/pruner/gate.rb") < 300, "gate.rb must stay the prune state owner under 300 lines"
    assert line_count("repl/pruner/harness.rb") < 280, "harness.rb must stay the lifecycle+request plane under 280 lines"
    assert line_count("repl/pruner/service.rb") < 120, "service.rb must stay the composition hook under 120 lines"
  end

  def test_repl_workspace_commands_hygiene
    # Issue #1233: Support, DirectoryCommands, ApprovalCommands, and
    # ConfigCommand extracted from repl/commands/workspace.rb; keep Workspace
    # a thin registration coordinator and each command surface bounded.
    assert line_count("repl/commands/workspace.rb") < 150, "repl/commands/workspace.rb must stay a coordinator under 150 lines"
    assert line_count("repl/commands/workspace/support.rb") < 110, "repl/commands/workspace/support.rb must stay under 110 lines"
    assert line_count("repl/commands/workspace/directory_commands.rb") < 320, "repl/commands/workspace/directory_commands.rb must stay under 320 lines"
    assert line_count("repl/commands/workspace/approval_commands.rb") < 200, "repl/commands/workspace/approval_commands.rb must stay under 200 lines"
    assert line_count("repl/commands/workspace/config_command.rb") < 250, "repl/commands/workspace/config_command.rb must stay under 250 lines"
  end

  def test_repl_workspace_approval_hygiene
    # Issue #1247: WorkspaceApproval, CommandPrefixApproval, and
    # BrokerEnvelopeApproval extracted from repl/commands/workspace_approval.rb;
    # keep the top-level file a thin require hub and each collaborator bounded.
    assert line_count("repl/commands/workspace_approval.rb") < 80, "repl/commands/workspace_approval.rb must stay under 80 lines"
    assert line_count("repl/commands/workspace_approval/workspace_approval.rb") < 170,
           "repl/commands/workspace_approval/workspace_approval.rb must stay under 170 lines"
    assert line_count("repl/commands/workspace_approval/command_prefix_approval.rb") < 160,
           "repl/commands/workspace_approval/command_prefix_approval.rb must stay under 160 lines"
    assert line_count("repl/commands/workspace_approval/broker_envelope_approval.rb") < 290,
           "repl/commands/workspace_approval/broker_envelope_approval.rb must stay under 290 lines"
  end

  private

  def lib_root
    File.expand_path("../../lib/rubik", __dir__)
  end

  def line_count(rel_path)
    File.readlines(File.join(lib_root, rel_path)).size
  end
end
