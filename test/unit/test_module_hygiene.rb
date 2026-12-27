# frozen_string_literal: true

require_relative "../test_helper"

class TestModuleHygiene < Minitest::Test
  BUILTIN_CLASSES = [
    "ReadFileTool", "WriteFileTool", "ListFilesTool", "ReplaceFileContentTool", "GrepSearchTool", "SearchSymbolsTool",
    "GetOutlineTool", "FindReferencesTool", "GetSymbolTool", "LSPDiagnosticsTool", "LSPHoverTool",
    "LSPDefinitionTool", "LSPReferencesTool", "RunTestsTool", "RunCommandTool", "ManageTaskTool", "ExecReplCommandTool", "SynthesizeCommandTool",
    "SynthesizeToolTool", "UnsynthesizeTool", "InspectRuntimeTool", "ProvideServiceTool", "ApplyBufferTool",
    "RepairRuntimeTool", "AskQuestionTool", "InvokeSubagentTool", "ManageSubagentsTool", "SendMessageTool",
    "DefineSubagentTool", "DmesgTool", "StorageTool", "VakanuvisTool", "PruneContextTool", "UpdateGoalLedgerTool",
    "ShowFileTool", "FinishTool", "GitStatusTool"
  ].freeze

  def test_builtins_loader_is_a_shim
    lines = line_count("tools/builtins.rb")
    assert lines < 60, "builtins.rb must stay a require-shim under 60 lines, got #{lines}"
  end

  def test_builtin_domain_files_stay_small
    files = Dir.glob(File.join(lib_root, "tools", "builtins", "*.rb"))
    expected = [
      "define_subagent.rb", "dmesg.rb", "exec.rb", "files.rb", "git.rb", "goal_ledger.rb", "grep.rb", "interactive.rb", "lifecycle.rb", "lsp.rb",
      "pruner.rb",
      "runtime.rb", "send_message.rb", "show_file.rb", "skill.rb", "storage.rb", "subagent.rb",
      "subagent_lifecycle.rb", "symbols.rb", "synthesis.rb", "task.rb", "unsynthesize.rb", "vakanuvis.rb"
    ]
    assert_equal expected, files.map { |f| File.basename(f) }.sort,
                 "expected exactly the Plan 54 D-3 domain files + the later additions (vakanuvis included)"
    files.each do |f|
      lines = File.readlines(f).size
      assert lines < 400, "#{File.basename(f)} must stay under 400 lines, got #{lines}"
    end
  end

  def test_all_builtin_classes_loaded
    BUILTIN_CLASSES.each do |klass|
      assert Rubik::Tools.const_defined?(klass), "Rubik::Tools::#{klass} missing after the split"
    end
  end

  def test_build_default_registers_all_builtin_tools
    dir = Dir.mktmpdir("rubik_hygiene")
    begin
      buffer_manager = Rubik::Buffer::Manager.new(root_dir: dir)
      registry = Rubik::Tools::Registry.build_default(buffer_manager: buffer_manager, root_dir: dir)
      assert_equal 37, registry.list.size, "build_default must register exactly the 37 builtin tools"
    ensure
      remove_temp_dir(dir)
    end
  end

  def test_loop_stays_a_coordinator
    lines = line_count("orchestrator/loop.rb")
    assert lines < 500, "orchestrator/loop.rb must stay a coordinator under 500 lines, got #{lines}"
  end

  def test_conversation_rows_stays_small
    # 132: the conversation-row wire dialect SSOT (probes + the notice
    # merge policy); a cap keeps provider-formatting concerns from
    # accreting here (arch-deepening 2026-10-08 #7). Bumped from 120 for
    # issues #888 (reasoning_blocks preservation) and #889 (block-array
    # content passthrough with per-text-block escaping).
    assert line_count("text/conversation_rows.rb") < 132,
           "conversation_rows.rb must stay the row-dialect SSOT under 132 lines"
  end

  def test_orchestrator_collaborators_stay_small
    Dir.glob(File.join(lib_root, "orchestrator", "*.rb")).each do |f|
      # loop.rb has its own coordinator cap; goal_session.rb (issue #404)
      # carries its own driver cap below — both exempt from the glob.
      next if ["loop.rb", "goal_session.rb"].include?(File.basename(f))

      lines = File.readlines(f).size
      assert lines < 400, "#{File.basename(f)} must stay under 400 lines, got #{lines}"
    end
  end

  def test_goal_session_stays_the_goal_driver
    # Issue #1244: Start, Turn, and Resume collaborators extracted from
    # orchestrator/goal_session.rb; keep GoalSession a thin public facade
    # under 150 lines and each collaborator bounded.
    assert line_count("orchestrator/goal_session.rb") < 150,
           "orchestrator/goal_session.rb must stay a thin facade under 150 lines"
    assert line_count("orchestrator/goal_session/start.rb") < 160,
           "orchestrator/goal_session/start.rb must stay under 160 lines"
    assert line_count("orchestrator/goal_session/turn.rb") < 220,
           "orchestrator/goal_session/turn.rb must stay under 220 lines"
    assert line_count("orchestrator/goal_session/resume.rb") < 220,
           "orchestrator/goal_session/resume.rb must stay under 220 lines"
  end

  def test_config_module_hygiene
    # 310 (was 300): the SecretPolicy wiring (require + include + the
    # set/delete admission seams) joined; all policy logic lives in
    # secret_policy.rb and the file keeps its one-block-per-subsystem shape.
    assert line_count("config.rb") < 310, "config.rb must stay under 310 lines"
    # 290 (was 285, was 260): the RETIRED_KEYS boot-deprecation map
    # (issue #399) joined the schema-validation block, and the connect
    # wizard's first-run-offer knob joined the sections; the file keeps
    # its one-block-per-subsystem shape.
    assert line_count("config/defaults.rb") < 290, "config/defaults.rb must stay under 290 lines"
    # 185 (was 180): issue #985 routes the operator-only key predicates
    # through ToolCallId.trim_unicode_whitespace (require + invalid guards).
    assert line_count("config/deep_ops.rb") < 185, "config/deep_ops.rb must stay under 185 lines"
    assert line_count("config/store.rb") < 200, "config/store.rb must stay under 200 lines"
    assert line_count("config/model_catalog.rb") < 200, "config/model_catalog.rb must stay under 200 lines"
  end

  def test_plugin_module_hygiene
    assert line_count("plugin/storage.rb") < 300, "plugin/storage.rb must stay under 300 lines"
    assert line_count("plugin/manager.rb") < 350, "plugin/manager.rb must stay under 350 lines"
    # Issue #144 extractions: the package inventory/containment policy and
    # the requires: DAG check are pure pages; the caps keep the storage and
    # manager coordinators from re-absorbing their logic.
    assert line_count("runtime/package_inventory.rb") < 110,
           "runtime/package_inventory.rb must stay the pure package policy under 110 lines"
    assert line_count("plugin/requires_dag.rb") < 70,
           "plugin/requires_dag.rb must stay a pure DAG check under 70 lines"
  end

  def test_buffer_module_hygiene
    # The extracted apply-contract vocabulary (issue #146): one home for the
    # model-authority knob and the partial-apply report, shared by the
    # ApplyBufferTool and the !apply REPL plane.
    assert line_count("buffer/apply_contract.rb") < 100,
           "buffer/apply_contract.rb must stay the apply-contract vocabulary under 100 lines"
    # Issue #1235: DiskIO, WorkspacePolicy, and WorkingTree extracted from
    # buffer/manager.rb; keep Manager a thin facade/transaction coordinator
    # and each collaborator bounded.
    assert line_count("buffer/manager.rb") < 400, "buffer/manager.rb must stay a coordinator under 400 lines"
    assert line_count("buffer/disk_io.rb") < 70, "buffer/disk_io.rb must stay under 70 lines"
    assert line_count("buffer/workspace_policy.rb") < 230, "buffer/workspace_policy.rb must stay under 230 lines"
    assert line_count("buffer/working_tree.rb") < 90, "buffer/working_tree.rb must stay under 90 lines"
  end

  def test_runtime_manager_module_hygiene
    assert line_count("runtime/manager.rb") < 260, "runtime/manager.rb must stay a coordinator under 260 lines (G4)"
    assert line_count("runtime/fiber_ordering.rb") < 120, "runtime/fiber_ordering.rb must stay a pure sort under 120 lines"
    assert line_count("runtime/fiber_retry_gate.rb") < 120, "runtime/fiber_retry_gate.rb must stay the retry gate under 120 lines"
  end

  def test_task_manager_module_hygiene
    assert line_count("runtime/task_manager.rb") < 350, "runtime/task_manager.rb must stay under 350 lines"
    assert line_count("tools/builtins/task.rb") < 250, "tools/builtins/task.rb must stay under 250 lines"
    assert line_count("repl/commands/tasks.rb") < 200, "repl/commands/tasks.rb must stay under 200 lines"
  end

  def test_tool_declaration_module_hygiene
    # 110: the buffer_sync_writer flag joined the frozen policy VO — the
    # field, its initializer default, and the predicate are the whole delta.
    assert line_count("tools/declaration.rb") < 110, "declaration.rb must stay a frozen VO under 110 lines"
    assert line_count("tools/catalog.rb") < 140, "catalog.rb must stay a projection under 140 lines"
    assert line_count("prompt/tool_teachings.rb") < 90, "tool_teachings.rb must stay a keyed prose table under 90 lines"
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

  def test_runtime_core_module_hygiene
    # 340 (was 320): arch-strong 2026-10-08 (candidate 5) — the coeffect
    # alias bridge got one home in Context: the three-spelling contract doc
    # + the protected resolve_coeffect walker absorbing resolve_with_alias,
    # with LEGACY_ALIASES aliased beside CANONICAL_OF as the SSOT pointer.
    # 351 (was 350): the error-taxonomy require_relative joined (issue #652).
    # 350 (was 340): CoeffectBlockedError joined the error family beside
    # CoeffectMissingError — the sealed-context denial keeps its honest
    # class without breaking existing rescue clauses.
    assert line_count("runtime/context.rb") < 351, "runtime/context.rb must stay under 351 lines"
    assert line_count("runtime/sealed_coeffects.rb") < 100,
           "runtime/sealed_coeffects.rb must stay the shared sealed deny-list under 100 lines"
  end

  def test_subagent_module_hygiene
    assert line_count("subagent_contract/budget.rb") < 150, "budget.rb must stay under 150 lines"
    assert line_count("orchestrator/subagent/supervisor.rb") < 350, "supervisor.rb must stay under 350 lines"
    # branch_buffer.rb is the issue #828 branch-manager crash-durability
    # wiring (per-instance snapshot store) — a leaf collaborator beside
    # spawn_transaction.rb, extracted to keep supervisor.rb under its cap.
    assert line_count("orchestrator/subagent/branch_buffer.rb") < 70,
           "branch_buffer.rb must stay the branch store wiring under 70 lines"
    # 365 (was 350): the guarded-transition discipline (fail_run failure
    # drain, per-wake terminal guards) costs real lines after the state
    # vocabulary itself already moved to lifecycle.rb.
    # 385 (was 365): session-review 2026-10-07 (fffcr B3/B4/B11) — grant
    # telemetry + live-result clearing + grant-aware halt wording.
    # 395 (was 385): issue #681 moves answer pairing to the in_reply_to id
    # and stops budget grants from closing a live question window.
    assert line_count("orchestrator/subagent/instance.rb") < 395, "instance.rb must stay under 395 lines"
    # 130: the lifecycle vocabulary (TRANSITIONS table + predicates + the
    # guarded transition! seam) extracted from instance.rb — a pure state
    # machine deserves its own page, not headroom to grow back.
    assert line_count("orchestrator/subagent/lifecycle.rb") < 130, "lifecycle.rb must stay the vocabulary table under 130 lines"
    assert line_count("orchestrator/subagent/step_runner.rb") < 250, "step_runner.rb must stay under 250 lines"
    # 200 (was 150): the dmesg emission door (SUBSYSTEM / SEVERITIES / emit)
    # — bug-llm-timeout-observability — routes every subagent-plane event to
    # subsystem :subagent with an operationally-matched severity in the one
    # vocabulary home (user-approved stretch, 2026-10-03).
    # 210 (was 200): session-review 2026-10-07 (fffcr B11) — grant/step cycle
    # markers on repeated budget pauses.
    # 220 (was 210): review follow-up (#595-4) — in_reply_to question-answer
    # pairing vocabulary (question_id notice attr + pairing guidance).
    assert line_count("subagent_contract/notices.rb") < 220, "notices.rb must stay under 220 lines"
    assert line_count("orchestrator/subagent/resilience.rb") < 150, "resilience.rb must stay under 150 lines"
    assert line_count("orchestrator/subagent/concurrency_gate.rb") < 100, "concurrency_gate.rb must stay under 100 lines"
    assert line_count("orchestrator/subagent/type_registry.rb") < 200, "type_registry.rb must stay under 200 lines"
    # admission_policy.rb is THE subagent tool-admission vocabulary (origin
    # sets, risk ladder, plane rules, capability labels) — a pure policy leaf.
    assert line_count("subagent_contract/admission_policy.rb") < 170,
           "admission_policy.rb must stay the admission vocabulary under 170 lines"
    assert line_count("orchestrator/subagent/builtin_types.rb") < 150, "builtin_types.rb must stay under 150 lines"
    assert line_count("orchestrator/subagent/type_definition.rb") < 120, "type_definition.rb must stay under 120 lines"
    assert line_count("orchestrator/subagent/dynamic_store.rb") < 120, "dynamic_store.rb must stay under 120 lines"
    assert line_count("orchestrator/subagent/storage_id.rb") < 60, "storage_id.rb must stay under 60 lines"
    # 160 (was 150): issue #681 resets grant telemetry on redeploy.
    assert line_count("orchestrator/subagent/reuse.rb") < 160, "reuse.rb must stay under 160 lines"
    assert line_count("orchestrator/subagent/redeploy_transaction.rb") < 100, "redeploy_transaction.rb must stay under 100 lines"
    assert line_count("orchestrator/subagent/reaper.rb") < 150, "reaper.rb must stay under 150 lines"
    assert line_count("orchestrator/subagent/completion.rb") < 100, "completion.rb must stay under 100 lines"
    assert line_count("orchestrator/subagent/dependency.rb") < 400, "dependency.rb must stay under 400 lines"
    # 365 (was 350): the DECLARATION hoist carries archetype/spawn/write-grant/
    # maestro policy per tool, and invoke_subagent holds its dynamic
    # max_steps schema in one params_schema_for method (single-source).
    # 375 (was 365): session-review 2026-10-07 (fffcr B5/B10) — three-dialect
    # conversation_ids normalization, roster hint, truncation URI in wait.
    # (The normalization grammar itself moved to conversation_id.rb,
    # arch-deepening 2026-10-08 #8.)
    assert line_count("tools/builtins/subagent.rb") < 375, "subagent.rb must stay under 375 lines"
    assert line_count("tools/builtins/subagent_lifecycle.rb") < 150, "subagent_lifecycle.rb must stay under 150 lines"
    # 170 (was 210): issue #991 extracted the read-only renderers
    # (list/status/types) into subagents_render.rb, leaving the handler
    # + mutating actions here; the tighter cap keeps it that way.
    assert line_count("repl/commands/subagents.rb") < 170, "subagents.rb must stay under 170 lines"
    # conversation_id.rb is THE subagent conversation-id vocabulary (B5
    # dialect grammar + ROOT_ID + root recipient aliases) — a parse-side
    # leaf with no second home; the naming-doctrine comment is half the file.
    assert line_count("subagent_contract/conversation_id.rb") < 100,
           "conversation_id.rb must stay the id vocabulary under 100 lines"
    # arch-strong 2026-10-08: narration.rb is the pure render seam
    # (lifecycle state -> prose; state_note/guidance + the manage_subagents
    # action vocabulary) — state prose has no second home to grow in.
    assert line_count("subagent_contract/narration.rb") < 170, "narration.rb must stay the pure render seam under 170 lines"
    # activation.rb is the birth choreography (provides + unit registration
    # order derived from instance state + start) — spawn/redeploy stay thin
    # adapters over it.
    assert line_count("orchestrator/subagent/activation.rb") < 110, "activation.rb must stay the birth choreography under 110 lines"
  end

  def test_kernel_module_hygiene
    assert line_count("kernel/dmesg.rb") < 180, "kernel/dmesg.rb must stay under 180 lines"
    # 90 (was 80): session-review 2026-10-07 (fffcr B1) — bounded payload
    # rendering (safe_utf8-guarded key=value) joined format_line here.
    assert line_count("kernel/record.rb") < 90, "kernel/record.rb must stay under 90 lines"
    assert line_count("kernel/dispatcher.rb") < 180, "kernel/dispatcher.rb must stay under 180 lines"
    # 165 (was 150): notify_transition escalates severity/subsystem by target
    # state (paused_error/failed -> err, budget parks -> warn; subagent units
    # under subsystem :subagent) so a stalled unit surfaces in
    # dmesg(level: "err") — bug-llm-timeout-observability (user-approved
    # stretch, 2026-10-03).
    assert line_count("kernel/unit.rb") < 165, "kernel/unit.rb must stay under 165 lines"
    assert line_count("kernel/init.rb") < 200, "kernel/init.rb must stay under 200 lines"
    assert line_count("event_bus.rb") < 80, "event_bus.rb must stay under 80 lines"
  end

  def test_mcp_module_hygiene
    # 130: the boot-state vocabulary (TRANSITIONS table + the guarded
    # transition_server!/claim_boot_slot! seams + the epoch and stop-debt
    # rules), extracted from manager.rb — mirrors the subagent lifecycle
    # precedent: a pure state machine deserves its own page.
    assert line_count("mcp/boot_lifecycle.rb") < 130, "boot_lifecycle.rb must stay the boot vocabulary under 130 lines"
    # 640: arch-strong 2026-10-08 (candidate 6) — boot writes moved behind
    # BootLifecycle guarded seams and perform_load_from_config decomposed
    # into five named phase methods; the headroom carries the D5/D6/D10
    # rationale comments.
    assert line_count("mcp/manager.rb") < 640, "manager.rb must stay under 640 lines"
    # 130: after the alias bridge moved into Context, coeffects.rb is the
    # constants table (canonical keys, LEGACY_ALIASES, canonical()) plus
    # the thin get/resolve delegation.
    assert line_count("coeffects.rb") < 130, "coeffects.rb must stay the constants table under 130 lines"
    # 40: events.rb is the bus event-name vocabulary's single home — a
    # zero-require leaf (Coeffects/Uris precedent); a vocabulary page that
    # must never grow logic to keep the cross-layer requires honest.
    assert line_count("events.rb") < 40, "events.rb must stay the event-name vocabulary under 40 lines"
  end

  def test_vakanuvis_module_hygiene
    # 140: the chronicler grammar's single home (mint/parse for all ref
    # families, tag vocabularies, status lexicon, digit-slug guard) —
    # grammar changes touch this page and nothing else.
    assert line_count("storage/vakanuvis/vocabulary.rb") < 140, "vocabulary.rb must stay the grammar home under 140 lines"
    # 320 (was 280): Gate owns the digest queue, spawn registry, dirty mark
    # and three seams. #272 adds bounded admission and retry reservations;
    # #266 adds content fingerprints, including turn-only annal filtering.
    # #694 adds a bounded retry/drop policy with a durable failure note.
    assert line_count("storage/vakanuvis/gate.rb") < 320, "gate.rb must stay the digest state owner under 320 lines"
    # 40: the digest job contract's single home — the queue's two Hash
    # literals and the orphaned :goal_id read collapse into one typed Struct
    # (arch scan card 1, 2026-11-01; defer #9 closes).
    assert line_count("storage/vakanuvis/job.rb") < 40, "job.rb must stay the digest job contract under 40 lines"
    # 465 (was 450): review round 2 defense-in-depth (2026-11-02) — worker
    # last-ditch rescue net, rescue-log backtrace frame, and the spawn-
    # disabled honest flush warn joined the lifecycle plane.
    # 403: recall prose + policy moved to the Recall plane (2026-11-04).
    assert line_count("storage/vakanuvis/harness.rb") < 410, "harness.rb must stay the lifecycle+request plane under 410 lines"
    # 120: recall.rb is the deterministic recall plane — pure query→digest
    # text + the RECALL_* policy constants' single home.
    assert line_count("storage/vakanuvis/recall.rb") < 120, "recall.rb must stay the pure recall plane under 120 lines"
    # 340: distill_gate.rb stays rules-only (validator/brief/harvest/smoke);
    # the spawn choreography lives in Gate.
    # 360 (was 340): issue #694 adds the reserved-target receipt and
    # one-line quoting of model-authored titles in the distiller brief.
    assert line_count("storage/vakanuvis/distill_gate.rb") < 360, "distill_gate.rb must stay rules-only under 360 lines"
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

  def test_concurrency_module_hygiene
    # 65: the bounded-join mechanics single home (monotonic-deadline loop +
    # poll cadence + error-as-data contract); log policy stays at call sites.
    assert line_count("concurrency/join.rb") < 65, "join.rb must stay the bounded-join mechanics under 65 lines"
    # 145: the bounded-queue worker skeleton single home (atomic admission
    # with STOP-refusal, idempotent shutdown, busy accounting, guarded
    # last-ditch net); domain drop accounting and log phrasing stay at the
    # host hooks.
    assert line_count("concurrency/worker.rb") < 145, "worker.rb must stay the bounded-queue worker skeleton under 145 lines"
  end

  def test_repl_terminal_guard_hygiene
    # 170 (was 120, Plan 109): the wake primitives (idle_and_empty? /
    # safe_wakeup! / with_collecting) joined the guard — still
    # single-purpose terminal safety.
    assert line_count("repl/terminal_guard.rb") < 170, "terminal_guard.rb must stay under 170 lines"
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
    guarded_lines = Dir.glob(File.join(lib_root, "repl", "*.rb")).sum do |file|
      File.readlines(file).count { |line| line.include?("respond_to?(:") && !line.strip.start_with?("#") }
    end
    assert_operator guarded_lines, :<=, ceiling,
                    "repl respond_to?(: guarded lines must not exceed #{ceiling} (got #{guarded_lines})"
  end

  def test_ast_module_hygiene
    # 130 (was 100): issue #147 status plumbing — extract_result carries the
    # parse verdict (ok/partial/failed/unavailable) next to the symbols so a
    # crashed parse is never confused with an empty file.
    # 165 (was 130): issue #695 adds the .h C++-header sniff and the
    # .pyi/.mjs/.mts/.cc/.cxx/.hxx extension map to this single dispatch home.
    assert line_count("ast/treesitter_extractor.rb") < 165, "treesitter_extractor.rb must stay under 165 lines"
    # 310 (was 280): issue #147 — per-file extraction status plus the
    # failed-extraction guard that keeps previously indexed symbols.
    # 325 (was 310): issues #695/#696 add extractor fingerprints, fallback
    # re-extraction on cache load, and lock-free indexing/merge.
    assert line_count("ast/graph.rb") < 325, "graph.rb must stay under 325 lines"
  end

  def test_sandbox_driver_hygiene
    assert line_count("sandbox/driver/docker.rb") < 140, "docker.rb must stay under 140 lines"
  end

  def test_llm_module_hygiene
    # Issue #940: the three dialect formatters moved out of formatter.rb
    # into formatter/{openai,anthropic,ollama}.rb (ResponsesFormatter /
    # collision_ids precedent); formatter.rb keeps BaseFormatter plus the
    # self-requires so `require "rubik/llm/formatter"` is unchanged. The
    # 400 caps keep the dialects from re-accumulating into one file.
    assert line_count("llm/formatter.rb") < 400, "formatter.rb must stay the BaseFormatter home under 400 lines"
    assert line_count("llm/formatter/openai.rb") < 400, "formatter/openai.rb must stay under 400 lines"
    assert line_count("llm/formatter/anthropic.rb") < 400, "formatter/anthropic.rb must stay under 400 lines"
    assert line_count("llm/formatter/ollama.rb") < 400, "formatter/ollama.rb must stay under 400 lines"
    # Issue #1220: ProviderFactory extracted from llm/registry.rb; keep
    # Registry a thin lifecycle facade under 400 lines.
    assert line_count("llm/registry.rb") < 400, "llm/registry.rb must stay a thin lifecycle facade under 400 lines"
  end

  def test_storage_store_module_hygiene
    # Issues #1221/#1226: RecordRepository, MetaStore, and IndexRepository
    # extracted from storage/store.rb; keep Store a thin coordinator and
    # each collaborator bounded.
    assert line_count("storage/store.rb") < 400, "storage/store.rb must stay a coordinator under 400 lines"
    assert line_count("storage/record_repository.rb") < 220, "storage/record_repository.rb must stay under 220 lines"
    assert line_count("storage/meta_store.rb") < 180, "storage/meta_store.rb must stay under 180 lines"
    assert line_count("storage/index_repository.rb") < 110, "storage/index_repository.rb must stay under 110 lines"
  end

  def test_lsp_client_hygiene
    # Issues #1227/#1228: Diagnostics and DocumentSync extracted from
    # lsp/client.rb; keep Client a thin coordinator and each collaborator bounded.
    assert line_count("lsp/client.rb") < 400, "lsp/client.rb must stay a coordinator under 400 lines"
    assert line_count("lsp/diagnostics.rb") < 350, "lsp/diagnostics.rb must stay under 350 lines"
    assert line_count("lsp/document_sync.rb") < 350, "lsp/document_sync.rb must stay under 350 lines"
  end

  def test_lsp_manager_hygiene
    # Issue #1234: StatusReport, ClientDelegation, and ContextBinding extracted
    # from lsp/manager.rb; keep Manager a thin registry/lifecycle coordinator
    # and each collaborator bounded.
    assert line_count("lsp/manager.rb") < 400, "lsp/manager.rb must stay a coordinator under 400 lines"
    assert line_count("lsp/status_report.rb") < 100, "lsp/status_report.rb must stay under 100 lines"
    assert line_count("lsp/client_delegation.rb") < 180, "lsp/client_delegation.rb must stay under 180 lines"
    assert line_count("lsp/context_binding.rb") < 120, "lsp/context_binding.rb must stay under 120 lines"
  end

  def test_security_command_gate_hygiene
    # Issues #1229/#1230/#1231: ProbePolicy, ApprovalFlow, and BlockResponder
    # extracted from security/command_gate.rb; keep CommandGate a thin
    # coordinator and each collaborator bounded.
    assert line_count("security/command_gate.rb") < 400, "security/command_gate.rb must stay a coordinator under 400 lines"
    assert line_count("security/probe_policy.rb") < 100, "security/probe_policy.rb must stay under 100 lines"
    assert line_count("security/approval_flow.rb") < 220, "security/approval_flow.rb must stay under 220 lines"
    assert line_count("security/block_responder.rb") < 300, "security/block_responder.rb must stay under 300 lines"
  end

  def test_security_classifier_hygiene
    # Issue #1232: GitConfigPolicy, PathPolicy, and ExpressionAssembler
    # extracted from security/classifier/classifier.rb; keep Engine a thin
    # coordinator and each collaborator bounded.
    assert line_count("security/classifier/classifier.rb") < 400, "security/classifier/classifier.rb must stay a coordinator under 400 lines"
    assert line_count("security/classifier/git_config_policy.rb") < 200, "security/classifier/git_config_policy.rb must stay under 200 lines"
    assert line_count("security/classifier/path_policy.rb") < 260, "security/classifier/path_policy.rb must stay under 260 lines"
    assert line_count("security/classifier/expression_assembler.rb") < 150, "security/classifier/expression_assembler.rb must stay under 150 lines"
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

  def test_runtime_overlay_storage_hygiene
    # Issue #1236: OverlayLayout, OverlayIntegrity, and OverlayKinds extracted
    # from runtime/overlay_storage.rb; keep OverlayStorage a thin facade/eval
    # owner and each collaborator bounded.
    assert line_count("runtime/overlay_storage.rb") < 400, "runtime/overlay_storage.rb must stay a coordinator under 400 lines"
    assert line_count("runtime/overlay_layout.rb") < 90, "runtime/overlay_layout.rb must stay under 90 lines"
    assert line_count("runtime/overlay_integrity.rb") < 190, "runtime/overlay_integrity.rb must stay under 190 lines"
    assert line_count("runtime/overlay_kinds.rb") < 200, "runtime/overlay_kinds.rb must stay under 200 lines"
  end

  def test_mcp_transport_stdio_hygiene
    # Issue #1237: StdioSpawner, StdioLineFramer, and StdioInbound extracted
    # from mcp/transport/stdio.rb; keep Stdio a thin facade/lifecycle owner
    # and each collaborator bounded.
    assert line_count("mcp/transport/stdio.rb") < 400, "mcp/transport/stdio.rb must stay a coordinator under 400 lines"
    assert line_count("mcp/transport/stdio_spawner.rb") < 180, "mcp/transport/stdio_spawner.rb must stay under 180 lines"
    assert line_count("mcp/transport/stdio_line_framer.rb") < 130, "mcp/transport/stdio_line_framer.rb must stay under 130 lines"
    assert line_count("mcp/transport/stdio_inbound.rb") < 100, "mcp/transport/stdio_inbound.rb must stay under 100 lines"
  end

  def test_mcp_manager_hygiene
    # Issue #1238: CommandDisplay, ServerConnection, and BootControl extracted
    # from mcp/manager.rb; keep Manager a thin facade/lifecycle coordinator
    # and each collaborator bounded.
    assert line_count("mcp/manager.rb") < 400, "mcp/manager.rb must stay a coordinator under 400 lines"
    assert line_count("mcp/manager/command_display.rb") < 100, "mcp/manager/command_display.rb must stay under 100 lines"
    assert line_count("mcp/manager/server_connection.rb") < 250, "mcp/manager/server_connection.rb must stay under 250 lines"
    assert line_count("mcp/manager/boot_control.rb") < 200, "mcp/manager/boot_control.rb must stay under 200 lines"
  end

  def test_llm_client_hygiene
    # Issue #1239: errors, ResponseHandling, and Streaming extracted from
    # llm/client.rb; keep HTTPClient a thin facade/retry coordinator and
    # each collaborator bounded.
    assert line_count("llm/client.rb") < 300, "llm/client.rb must stay a coordinator under 300 lines"
    assert line_count("llm/client/errors.rb") < 100, "llm/client/errors.rb must stay under 100 lines"
    assert line_count("llm/client/response_handling.rb") < 200, "llm/client/response_handling.rb must stay under 200 lines"
    assert line_count("llm/client/streaming.rb") < 220, "llm/client/streaming.rb must stay under 220 lines"
  end

  def test_connect_wizard_hygiene
    # Issue #1240: ProviderSelector, ModelMenu, and Committer extracted from
    # connect/wizard.rb; keep Wizard a flow/validation facade and each
    # collaborator bounded.
    assert line_count("connect/wizard.rb") < 350, "connect/wizard.rb must stay a facade under 350 lines"
    assert line_count("connect/wizard/provider_selector.rb") < 130, "connect/wizard/provider_selector.rb must stay under 130 lines"
    assert line_count("connect/wizard/model_menu.rb") < 140, "connect/wizard/model_menu.rb must stay under 140 lines"
    assert line_count("connect/wizard/committer.rb") < 190, "connect/wizard/committer.rb must stay under 190 lines"
  end

  def test_prompt_context_builder_hygiene
    # Issue #1241: WorkspaceSections, ToolingSections, and DiagnosticsSections
    # extracted from prompt/context_builder.rb; keep ContextBuilder an
    # assembler facade and each collaborator bounded.
    assert line_count("prompt/context_builder.rb") < 300, "prompt/context_builder.rb must stay a facade under 300 lines"
    assert line_count("prompt/context_builder/workspace_sections.rb") < 150, "prompt/context_builder/workspace_sections.rb must stay under 150 lines"
    assert line_count("prompt/context_builder/tooling_sections.rb") < 190, "prompt/context_builder/tooling_sections.rb must stay under 190 lines"
    assert line_count("prompt/context_builder/diagnostics_sections.rb") < 190, "prompt/context_builder/diagnostics_sections.rb must stay under 190 lines"
  end

  def test_llm_openai_compatible_hygiene
    # Issue #1242: EndpointNormalizer, PayloadBuilder, and ResponseParser
    # extracted from llm/openai_compatible.rb; keep OpenAICompatibleProvider
    # a public facade/orchestrator and each collaborator bounded.
    assert line_count("llm/openai_compatible.rb") < 300, "llm/openai_compatible.rb must stay a facade under 300 lines"
    assert line_count("llm/openai_compatible/endpoint_normalizer.rb") < 190, "llm/openai_compatible/endpoint_normalizer.rb must stay under 190 lines"
    assert line_count("llm/openai_compatible/payload_builder.rb") < 160, "llm/openai_compatible/payload_builder.rb must stay under 160 lines"
    assert line_count("llm/openai_compatible/response_parser.rb") < 180, "llm/openai_compatible/response_parser.rb must stay under 180 lines"
  end

  def test_lsp_transport_hygiene
    # Issue #1243: ReadFramer, Correlation, and MessageWriter extracted from
    # lsp/transport.rb; keep Transport a lifecycle/API owner under 350 lines
    # and each collaborator bounded.
    assert line_count("lsp/transport.rb") < 350, "lsp/transport.rb must stay under 350 lines"
    assert line_count("lsp/transport/read_framer.rb") < 180, "lsp/transport/read_framer.rb must stay under 180 lines"
    assert line_count("lsp/transport/correlation.rb") < 160, "lsp/transport/correlation.rb must stay under 160 lines"
    assert line_count("lsp/transport/message_writer.rb") < 60, "lsp/transport/message_writer.rb must stay under 60 lines"
  end

  def test_llm_responses_formatter_hygiene
    # Issue #1245: InputFormatter, ResponseParser, and StreamParser extracted
    # from llm/responses_formatter.rb; keep ResponsesFormatter a thin public
    # facade and each collaborator bounded.
    assert line_count("llm/responses_formatter.rb") < 180, "llm/responses_formatter.rb must stay under 180 lines"
    assert line_count("llm/responses_formatter/input_formatter.rb") < 180, "llm/responses_formatter/input_formatter.rb must stay under 180 lines"
    assert line_count("llm/responses_formatter/response_parser.rb") < 160, "llm/responses_formatter/response_parser.rb must stay under 160 lines"
    assert line_count("llm/responses_formatter/stream_parser.rb") < 330, "llm/responses_formatter/stream_parser.rb must stay under 330 lines"
  end

  def test_llm_anthropic_hygiene
    # Issue #1246: PayloadBuilder, ResponseBuilder, and RequestPrep extracted
    # from llm/anthropic.rb; keep AnthropicProvider a public facade/orchestrator
    # and each collaborator bounded.
    assert line_count("llm/anthropic.rb") < 350, "llm/anthropic.rb must stay under 350 lines"
    assert line_count("llm/anthropic/payload_builder.rb") < 250, "llm/anthropic/payload_builder.rb must stay under 250 lines"
    assert line_count("llm/anthropic/response_builder.rb") < 110, "llm/anthropic/response_builder.rb must stay under 110 lines"
    assert line_count("llm/anthropic/request_prep.rb") < 130, "llm/anthropic/request_prep.rb must stay under 130 lines"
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

  def test_concurrency_event_loop_hygiene
    # Issue #1248: IoInterest, TimersAndParking, and Lifecycle extracted from
    # concurrency/event_loop.rb; keep EventLoop a thin reactor facade under
    # 300 lines and each collaborator bounded.
    assert line_count("concurrency/event_loop.rb") < 300, "concurrency/event_loop.rb must stay under 300 lines"
    assert line_count("concurrency/event_loop/io_interest.rb") < 210,
           "concurrency/event_loop/io_interest.rb must stay under 210 lines"
    assert line_count("concurrency/event_loop/timers_and_parking.rb") < 130,
           "concurrency/event_loop/timers_and_parking.rb must stay under 130 lines"
    assert line_count("concurrency/event_loop/lifecycle.rb") < 150,
           "concurrency/event_loop/lifecycle.rb must stay under 150 lines"
  end

  def test_secret_store_hygiene
    # Issue #1249: CommandBackend/OS backends and FileBackend extracted into
    # top-level core-leaf collaborators; keep SecretStore facade and
    # collaborators bounded without creating a secret_store/ component.
    assert line_count("secret_store.rb") < 280, "secret_store.rb must stay under 280 lines"
    assert line_count("secret_store_backends.rb") < 300, "secret_store_backends.rb must stay under 300 lines"
    assert line_count("secret_store_file_backend.rb") < 140, "secret_store_file_backend.rb must stay under 140 lines"
  end

  private

  def lib_root
    File.expand_path("../../lib/rubik", __dir__)
  end

  def line_count(rel_path)
    File.readlines(File.join(lib_root, rel_path)).size
  end
end
