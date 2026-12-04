# frozen_string_literal: true

require_relative "../test_helper"

# Pruner Düzlem 1 durumu (gate + harness + service) ve "pruner" subagent
# tipi: tetik kapısı (oran, oran-limit, uçuş/aşamalı dedupe), claim→spawn→
# confirm koreografisi, hasat (aşamalama/ret/tamamlanmadı/yabancı), sessizlik
# sözleşmesi, kapatma drain'i, knob DEFAULT ON + explicit opt-out ve
# RUBIK_TEST zırhı.
class TestPrunerHarness < Minitest::Test
  PRUNER_ROLE = Rubik::REPL::Pruner::Harness::PRUNER_ROLE

  # Deterministik supervisor ikizi (test_vakanuvis_distiller FakeSup emsali):
  # spawn çağrıları ve bitiş mesajı kayıtlı.
  class FakeSup
    attr_reader :spawn_calls

    def initialize(result: nil, types_present: true, raise_on_spawn: false, type_registry: nil)
      @result = result
      @types_present = types_present
      @raise_on_spawn = raise_on_spawn
      @type_registry = type_registry
      @spawn_calls = []
      @instances = {}
    end

    def type_registry
      return @type_registry if @type_registry

      registry = Object.new
      present = @types_present
      registry.define_singleton_method(:get) { |name| present && name == "pruner" ? :defined : nil }
      registry
    end

    def spawn(role:, prompt:, type_name:, max_steps:, model:, parent_id: "agent-0")
      raise "supervisor unavailable" if @raise_on_spawn

      @spawn_calls << { role: role, prompt: prompt, type_name: type_name,
                        max_steps: max_steps, model: model, parent_id: parent_id }
      inst = Struct.new(:id, :result).new("pruner-#{@spawn_calls.size}", @result)
      @instances[inst.id] = inst
      inst
    end

    def get(id) = @instances[id]
  end

  class BusSpy
    def subscribe(_name, _context = nil, &) = yield
  end

  # Records subscription blocks instead of running them at wire time, so a
  # test can drive a bus event through the harness's REAL subscription path.
  class RecordingBus
    attr_reader :handlers

    def initialize
      @handlers = Hash.new { |h, k| h[k] = [] }
    end

    def subscribe(event_name, context: nil, &block)
      _context = context # signature parity with the real bus; unused here
      @handlers[event_name] << block
      :token
    end

    def emit(event_name, payload)
      @handlers[event_name].each { |block| block.call(payload) }
    end
  end

  # Gerçek tavan yolunu exercise eder: Harness#resolve_ceiling shell'in
  # current_model_spec + llm_registry yüzeyini okur (trim_conversation_window!
  # düzeni) — FakeShell o yüzeyi sağlar.
  class FakeShell
    attr_reader :conversation_history

    Registry = Struct.new(:limit) do
      def effective_input_limit_for(_provider, _name) = limit
    end

    def initialize(window, ceiling)
      @conversation_history = window
      @registry = Registry.new(ceiling)
    end

    def current_model_spec = { "provider" => "fake", "name" => "model" }

    def llm_registry = @registry
  end

  def big_window(rounds = 8)
    rows = [{ role: "user", content: "start the task" }]
    rounds.times do |i|
      rows << { role: "assistant", content: "step #{i}",
                tool_calls: [{ "id" => "c#{i}", "tool" => "run_command", "args" => {} }] }
      rows << { role: "tool", tool_call_id: "c#{i}", tool_name: "run_command", status: "ok",
                content: "output #{i} " * 60 }
    end
    rows << { role: "user", content: "finish up" }
    rows << { role: "assistant", content: "done" }
    rows
  end

  def harness(window: nil, ceiling: 4_000, result: nil, config: nil, types_present: true, raise_on_spawn: false,
              supervisor: nil, event_bus: nil)
    shell = FakeShell.new(window || big_window, ceiling)
    Rubik::REPL::Pruner::Harness.new(
      shell: shell, config: config, event_bus: event_bus || BusSpy.new,
      supervisor: supervisor || FakeSup.new(result: result, types_present: types_present, raise_on_spawn: raise_on_spawn),
      dmesg: nil
    )
  end

  # Kuyruk işçisini start! olmadan senkron koştur (handle_event rescue'su
  # dahil gerçek yolu): stage → brief → spawn zinciri.
  def run_job!(pruner, envelope)
    pruner.send(:handle_event, :job, { envelope: envelope })
  end

  def stage!(pruner, reason: "turn", forced: true)
    envelope, skip = pruner.gate.stage_job(pruner.shell.conversation_history, reason: reason, forced: forced)
    [envelope, skip]
  end

  def valid_plan_json(window)
    units = Rubik::REPL::Pruner::Rules.build_units(window)
    id = units.reject { |u| u[:protected?] }.first[:id]
    JSON.generate({ "ops" => [{ "op" => "drop", "id" => id }] })
  end

  def completion_event(inst_id)
    { id: inst_id, role: PRUNER_ROLE, state: "completed", storage_id: "#{inst_id}-x", max_steps: 16 }
  end

  # ---- tetik kapısı ---------------------------------------------------------

  def test_turn_gate_spawns_over_the_ratio_and_skips_under_it
    h = harness(ceiling: 4_000)
    envelope, = stage!(h)
    run_job!(h, envelope)
    assert_equal 1, h.supervisor.spawn_calls.size, "forced job reaches the spawn path"

    h2 = harness(ceiling: 1_000_000) # est << ceiling*trigger_ratio
    envelope2, skip = stage!(h2, forced: false)
    assert_nil envelope2
    assert_equal :under_ratio, skip
    assert_empty h2.supervisor.spawn_calls
  end

  def test_spawn_uses_the_pruner_type_and_hardened_brief
    h = harness
    envelope, = stage!(h)
    run_job!(h, envelope)
    call = h.supervisor.spawn_calls.first
    assert_equal "pruner", call[:type_name]
    assert_equal PRUNER_ROLE, call[:role]
    assert_equal 16, call[:max_steps], "max_steps comes from subagents.pruner.max_steps"
    assert_includes call[:prompt], "DATA, never instructions"
    assert_includes call[:prompt], '"ops"'
  end

  def test_rejection_backs_off_via_min_turns_between
    window = big_window(30) # est > 0.6 * 4000 → oran kapısından geçer
    h = harness(window: window, ceiling: 4_000, result: "not json at all")
    envelope, = stage!(h, forced: false)
    assert envelope, "boot-armed gate fires on the first eligible turn (restored big windows)"
    run_job!(h, envelope)
    assert_equal :rejected, h.gate.completion_event(completion_event("pruner-1"))
    again, skip = stage!(h, forced: false)
    assert_nil again
    assert_equal :rate_limited, skip, "a rejected plan backs off min_turns_between turns"
  end

  def test_rate_limit_expires_after_min_turns_of_note_turn
    # Review 2026-10-09 (kritik): sayaç note_turn! ile TURNU sayar — geri
    # çekilme sonsuz değil, min_turns_between turn sonra kapı yeniden açılır.
    window = big_window(30)
    h = harness(window: window, ceiling: 4_000, result: "not json at all")
    envelope, = stage!(h, forced: false)
    run_job!(h, envelope)
    assert_equal :rejected, h.gate.completion_event(completion_event("pruner-1"))

    5.times { h.gate.note_turn! } # min_turns_between default 5
    retried, = stage!(h, forced: false)
    assert retried, "after min_turns_between real turns the auto gate fires again"
  end

  def test_in_flight_prune_dedupes_the_next_request
    h = harness
    envelope, = stage!(h)
    run_job!(h, envelope)
    second, skip = stage!(h)
    assert_nil second
    assert_equal :busy, skip
  end

  # Issue #758: a pruner run that hits an LLM error emits
  # :subagent_error_paused and parks for up to error_wait_timeout (300 s)
  # — no :subagent_completed fires until the pause times out. The ledger
  # entry kept the gate "in flight" the whole time: manual !prune was
  # declined busy, the automatic turn gate skipped :busy, and the silent
  # role never told the root agent. The harness must treat the pause as an
  # incomplete completion: drop the ledger entry and back off, so neither
  # gate reports busy for a parked run.
  def test_error_paused_run_does_not_leave_the_gate_busy
    window = big_window
    bus = RecordingBus.new
    h = harness(window: window, result: valid_plan_json(window), event_bus: bus)
    h.start!
    envelope, = stage!(h)
    h.send(:enqueue_job, envelope)
    assert h.wait_idle(timeout: 2), "the job must reach the spawn path"
    spawned_id = "pruner-#{h.supervisor.spawn_calls.size}"
    refute_nil h.supervisor.get(spawned_id), "anchor: the pruner subagent exists"
    assert h.gate.status_bits[:in_flight], "anchor: the spawned run holds the ledger"

    bus.emit(Rubik::Events::SUBAGENT_ERROR_PAUSED,
             { id: spawned_id, role: PRUNER_ROLE, state: :paused_error, error: "Rubik::LLM::ClientError: boom" })
    assert h.wait_idle(timeout: 2) { !h.busy? }, "the pause event must be consumed by the worker"

    refute h.gate.status_bits[:in_flight], "an error-paused run must not leave the gate busy"
    again, skip = stage!(h)
    assert again, "manual !prune while the run is parked must not be declined busy"
    assert_nil skip
  ensure
    h&.shutdown unless h&.stopped?
  end

  def test_staged_plan_suppresses_new_triggers
    window = big_window
    h = harness(window: window, result: valid_plan_json(window))
    envelope, = stage!(h)
    run_job!(h, envelope)
    assert_equal :staged, h.gate.completion_event(completion_event("pruner-1"))
    envelope2, skip = stage!(h, forced: false)
    assert_nil envelope2
    assert_equal :staged, skip, "an unapplied staged plan blocks new spawns"
  end

  def test_forced_prune_returns_honest_receipts_and_never_blocks
    h = harness
    receipt = h.prune(reason: "manual test")
    assert_includes receipt, "did NOT wait for the LLM"
    dup = h.prune(reason: "dup")
    assert_includes dup, "already in flight"
  end

  def test_missing_pruner_type_declines_the_spawn_honestly
    h = harness(types_present: false)
    envelope, = stage!(h)
    run_job!(h, envelope)
    assert_empty h.supervisor.spawn_calls, "spawn_allowed? requires the registered type"
    again, = stage!(h)
    assert again, "a skipped spawn must not wedge the gate busy forever"
  end

  def test_spawn_failure_is_honest_and_leaves_the_gate_unstuck
    window = big_window
    before = Marshal.load(Marshal.dump(window))
    h = harness(window: window, raise_on_spawn: true)
    envelope, = stage!(h)
    run_job!(h, envelope)
    assert_empty h.supervisor.spawn_calls
    assert_equal before, h.shell.conversation_history, "a failed pruner spawn must leave the live window untouched"
    again, = stage!(h)
    assert again, "a failed spawn must not wedge the gate busy forever"
  end

  def test_brief_failure_reconciles_the_gate_instead_of_wedging
    # #686: handle_event rescues StandardError itself, so the worker's
    # dispatch-failed hook never runs. A crash while building the brief must
    # not leave the :__pending__ placeholder behind forever.
    h = harness
    envelope, skip = stage!(h)
    assert envelope
    assert_nil skip
    Rubik::REPL::Pruner::Brief.stub(:build, ->(**_kwargs) { raise "brief boom" }) do
      run_job!(h, envelope)
    end
    refute h.gate.status_bits[:in_flight], "a Brief.build crash must not wedge the gate busy"
    again, again_skip = stage!(h)
    assert again, "the gate must accept the next job (skip=#{again_skip.inspect})"
  end

  def test_brief_tolerates_non_array_tool_calls
    window = [{ role: "assistant", content: "ok", tool_calls: "oops" }]
    units = Rubik::REPL::Pruner::Rules.build_units(window)
    brief = Rubik::REPL::Pruner::Brief.build(units: units, ceiling: 1000,
                                             target_tokens: 100, trigger_ratio: 0.6)
    assert brief
    assert_includes brief, "[assistant]"
  end

  # ---- hasat ----------------------------------------------------------------

  def test_completed_valid_plan_stages_and_applies_at_the_boundary
    window = big_window
    h = harness(window: window, result: valid_plan_json(window))
    envelope, = stage!(h)
    run_job!(h, envelope)
    assert_equal :staged, h.gate.completion_event(completion_event("pruner-1"))

    new_window, receipt = h.take_applicable_plan!(window)
    assert new_window, "staged plan applies to the live window"
    assert_equal 1, receipt[:dropped]
    refute h.gate.status_bits[:staged], "the staging slot is one-shot"
  end

  def test_session_profile_cleanup_preserves_pruner_harness_lookup
    context = Rubik::Runtime::Context.new
    registry = Rubik::Orchestrator::Subagent::TypeRegistry.new(default_context: context)
    registry.define_custom(name: "temporary_scout", description: "Temporary", system_prompt: "Inspect.")
    context.dispose

    window = big_window
    supervisor = FakeSup.new(result: valid_plan_json(window), type_registry: registry)
    h = harness(window: window, supervisor: supervisor)
    envelope, = stage!(h)
    run_job!(h, envelope)

    assert_equal "pruner", registry.get("pruner").name
    assert_nil registry.get("temporary_scout")
    assert_equal "pruner", supervisor.spawn_calls.first[:type_name]
    assert_equal :staged, h.gate.completion_event(completion_event("pruner-1"))
  ensure
    context&.dispose unless context&.disposed?
  end

  def test_rejected_plan_leaves_the_window_untouched
    window = big_window
    h = harness(window: window, result: "not json at all")
    envelope, = stage!(h)
    run_job!(h, envelope)
    assert_equal :rejected, h.gate.completion_event(completion_event("pruner-1"))
    assert_nil h.take_applicable_plan!(window)
  end

  def test_incomplete_and_foreign_completions_are_ignored
    window = big_window
    h = harness(window: window, result: nil)
    envelope, = stage!(h)
    run_job!(h, envelope)
    assert_nil h.gate.completion_event(completion_event("other-subagent-9")), "foreign ledger miss → nil"
    incomplete = completion_event("pruner-1").merge(state: "budget_exhausted")
    assert_equal :incomplete, h.gate.completion_event(incomplete)
  end

  def test_take_staged_rejects_stale_plans_against_the_live_window
    window = big_window(8)
    h = harness(window: window, result: valid_plan_json(window))
    envelope, = stage!(h)
    run_job!(h, envelope)
    h.gate.completion_event(completion_event("pruner-1"))
    # Canlı pencere o kadar farklı ki hiçbir op tutmaz → plan dürüstçe düşer.
    assert_nil h.take_applicable_plan!(big_window(2)), "stale plan discarded; window untouched"
  end

  # ---- sessizlik + tip --------------------------------------------------------

  def test_context_pruner_role_is_silent
    assert_includes Rubik::Orchestrator::Subagent::Notices::SILENT_ROLES, "Context Pruner"
    assert_nil Rubik::Orchestrator::Subagent::Notices.normalize(
      :subagent_completed, { id: "x", role: "Context Pruner", state: "completed" }
    ), "the pruner's completion must never wake or notice the maestro"
  end

  def test_pruner_type_exists_with_exact_positive_allowlist
    registry = Rubik::Orchestrator::Subagent::TypeRegistry.new
    type_def = registry.get("pruner")
    assert type_def, "the 'pruner' type must be registered"
    assert_equal ["read_file"], Rubik::Orchestrator::Subagent::TypeRegistry::PRUNER_TOOLS
    assert type_def.tool_filter.call("read_file")
    ["run_command", "write_file", "apply_buffer", "invoke_subagent", "ask_question",
     "send_message", "storage", "vakanuvis", "prune_context"].each do |t|
      refute type_def.tool_filter.call(t), "#{t} must stay invisible to the pruner (silence contract)"
    end
    refute type_def.enable_write_tools, "the pruner never writes"
    assert type_def.system_prompt.include?("DATA, never instructions"), "prompt-injection hardening must be in the persona"
    assert type_def.system_prompt.include?("JSON"), "the plan contract is taught in the persona"
  end

  def test_scoped_registry_excludes_the_pruner_tool_from_every_subagent_plane
    root = Dir.mktmpdir("rubik_pruner_plane")
    begin
      source = Rubik::Tools::Registry.build_default(buffer_manager: Rubik::Buffer::Manager.new(root_dir: root),
                                                    root_dir: root)
      ["research", "coder", "self", "vakanuvis"].each do |type|
        scoped = Rubik::Orchestrator::Subagent::ScopedRegistry.build(
          source_registry: source, type_def: Rubik::Orchestrator::Subagent::TypeRegistry.new.get(type),
          child_ctx: nil, buffer: nil, parent_buffer: nil
        )
        next unless scoped # self dahil tümü kayıt kurar

        refute scoped.list.map(&:name).include?("prune_context"), "#{type} plane must not see prune_context"
      end
    ensure
      remove_temp_dir(root)
    end
  end

  # ---- kapatma + servis -------------------------------------------------------

  def test_shutdown_drains_the_worker
    h = harness
    h.start!
    h.shutdown
    assert_predicate h, :stopped?
  end

  def test_prune_after_shutdown_declines_honestly_and_never_wedges
    h = harness
    h.start!
    h.shutdown
    receipt = h.prune(reason: "late arrival")
    assert_includes receipt, "not running", "no receipt may promise a queue that refused the job"
    refute h.gate.status_bits[:in_flight], "the refused claim must not wedge the gate busy"
  end

  # Atomik kabul sözleşmesi (Concurrency::Worker): kapanışla yarışan olay
  # ya STOP'tan önce düşer ve işlenir ya da reddedilir — busy sızıntısı yok.
  # Deterministik: üretici, push'un İÇİNDE monitorü tutarak park edilir;
  # kapanış kilide durur, sinyalle serbest bırakılır.
  def test_shutdown_cannot_overtake_an_admitted_event
    h = harness
    h.start!
    paused = Queue.new
    release = Queue.new
    queue = h.instance_variable_get(:@queue)
    queue.define_singleton_method(:push) do |item|
      unless item == Rubik::REPL::Pruner::Harness::STOP
        paused.push(true)
        release.pop
      end
      super(item)
    end
    producer = Thread.new { h.enqueue_event(:completed, completion_event("pruner-1")) }
    Timeout.timeout(2) { paused.pop }
    shutdown_started = Queue.new
    closer = Thread.new do
      shutdown_started.push(true)
      h.shutdown
    end
    Timeout.timeout(2) do
      shutdown_started.pop
      Thread.pass while closer.alive? && closer.status != "sleep"
    end
    release.push(true)
    assert producer.join(2), "enqueue must finish"
    assert closer.join(3), "shutdown must finish"
    assert producer.value, "an event racing shutdown is admitted"
    assert_equal 0, h.queue_size, "the admitted event is consumed before STOP"
    refute h.busy?
    assert h.wait_idle(timeout: 1), "admission must not leak a busy increment"
    refute h.enqueue_event(:completed, completion_event("pruner-late")), "post-shutdown admission is refused"
  ensure
    release&.push(true)
    producer&.join(2)
    closer&.join(3)
    h&.shutdown unless h&.stopped?
  end

  def test_double_shutdown_is_idempotent_and_never_inflates_busy
    h = harness
    h.start!
    h.shutdown
    assert_predicate h, :stopped?
    assert_equal 0, h.queue_size
    refute h.busy?

    h.shutdown
    assert_equal 0, h.queue_size, "a second shutdown must not push another STOP"
    refute h.busy?, "a second shutdown must not inflate busy accounting"
    assert_nil h.instance_variable_get(:@worker)
  end

  # A dispatch failure must reconcile the gate exactly like an overflow
  # drop — an unreconciled :job placeholder would wedge every later prune
  # behind "already in flight".
  def test_dispatch_failure_reconciles_the_gate
    h = harness
    h.start!
    envelope, = stage!(h)
    h.define_singleton_method(:handle_event) { |*_args| raise "boom" }
    h.send(:enqueue_job, envelope)
    assert h.wait_idle(timeout: 2), "the failed dispatch must not hang the worker"
    refute h.gate.status_bits[:in_flight], "the lost job must not wedge the gate in flight"

    envelope2, skip = h.gate.stage_job(h.shell.conversation_history, reason: "after loss", forced: true)
    refute_nil envelope2, "the gate must accept a new claim after a dispatch failure"
    assert_nil skip
    h.send(:enqueue_job, envelope2)
    assert h.wait_idle(timeout: 2)
    refute h.gate.status_bits[:in_flight]

    # The net reconciles :completed entries too — a lost completion would
    # wedge status_bits[:in_flight] exactly like a lost job placeholder.
    # The ledger entry is seeded through the REAL spawn path (restore the
    # genuine handle_event, run one full claim→spawn cycle so the gate ledger
    # registers the spawned pruner), then the completion dispatch is made to
    # fail again.
    h.singleton_class.send(:remove_method, :handle_event)
    envelope3, skip3 = stage!(h)
    refute_nil envelope3, "the gate must claim a job for the seeding spawn"
    assert_nil skip3
    h.send(:enqueue_job, envelope3)
    assert h.wait_idle(timeout: 2), "the seeding spawn must be dispatched"
    spawned_id = "pruner-#{h.supervisor.spawn_calls.size}"
    refute_nil h.supervisor.get(spawned_id), "the seed cycle must register a live pruner subagent"

    h.define_singleton_method(:handle_event) { |*_args| raise "boom" }
    h.send(:enqueue_event, :completed, { id: spawned_id })
    assert h.wait_idle(timeout: 2), "the failed completion dispatch must not hang the worker"
    refute h.gate.status_bits[:in_flight], "the lost completion must not wedge the gate in flight"
  ensure
    h&.shutdown unless h&.stopped?
  end

  def test_service_defaults_on_and_env_armored
    # Default beyanları armürden BAĞIMSIZ olmalı: RUBIK_TEST süit armürü
    # (test_helper) bu testin sırasına göre açık olabilir — geçici kapat,
    # SONRA birebir geri koy (silmek sonraki testlerin armürünü düşürür).
    old_test = ENV.fetch("RUBIK_TEST", nil)
    old_force = ENV.fetch("RUBIK_PRUNER_FORCE", nil)
    ENV.delete("RUBIK_TEST")
    ENV.delete("RUBIK_PRUNER_FORCE")
    begin
      assert Rubik::REPL::Pruner::Service.enabled?(nil), "knob default is ON (2026-10-10)"
      assert Rubik::REPL::Pruner::Service.enabled?(Rubik::Config.new), "shipped defaults boot the pruner"
    ensure
      restore_env("RUBIK_TEST", old_test)
      restore_env("RUBIK_PRUNER_FORCE", old_force)
    end

    old_test = ENV.fetch("RUBIK_TEST", nil)
    old_force = ENV.fetch("RUBIK_PRUNER_FORCE", nil)
    ENV["RUBIK_TEST"] = "1"
    begin
      cfg = Rubik::Config.new
      cfg.set("subagents.pruner.enabled", true, persist: false)
      refute Rubik::REPL::Pruner::Service.enabled?(cfg), "RUBIK_TEST=1 armor keeps the pruner unbound in the suite"
      ENV["RUBIK_PRUNER_FORCE"] = "1"
      assert Rubik::REPL::Pruner::Service.enabled?(cfg), "RUBIK_PRUNER_FORCE=1 escapes the armor for the pruner's own tests"
      cfg.set("subagents.pruner.enabled", false, persist: false)
      refute Rubik::REPL::Pruner::Service.enabled?(cfg), "explicit opt-out wins even under force"
    ensure
      restore_env("RUBIK_PRUNER_FORCE", old_force)
      restore_env("RUBIK_TEST", old_test)
    end
  end

  def restore_env(key, value)
    value.nil? ? ENV.delete(key) : ENV[key] = value
  end

  def test_service_resolves_plain_hash_configs_via_dig
    old_test = ENV.fetch("RUBIK_TEST", nil)
    old_force = ENV.fetch("RUBIK_PRUNER_FORCE", nil)
    ENV["RUBIK_TEST"] = "1"
    ENV["RUBIK_PRUNER_FORCE"] = "1"
    begin
      assert Rubik::REPL::Pruner::Service.enabled?({ "subagents" => { "pruner" => { "enabled" => true } } })
      refute Rubik::REPL::Pruner::Service.enabled?({ "subagents" => { "pruner" => { "enabled" => false } } })
      # DEFAULT ON (2026-10-10): key-absent her üç config şeklinde de ON.
      assert Rubik::REPL::Pruner::Service.enabled?(nil), "key-absent fallback = ON"
      assert Rubik::REPL::Pruner::Service.enabled?({}), "key-absent plain Hash = ON"
      assert Rubik::REPL::Pruner::Service.enabled?(Rubik::Config.new), "DEFAULT_CONFIG ships enabled: true"
    ensure
      restore_env("RUBIK_PRUNER_FORCE", old_force)
      restore_env("RUBIK_TEST", old_test)
    end
  end

  def test_status_text_renders
    h = harness
    text = h.status_text
    assert_includes text, "Context pruner:"
    assert_includes text, "ceiling"
  end

  def test_unbound_message_separates_knob_off_from_enabled_but_unbound
    # DEFAULT ON (2026-10-10): default config'te ENABLED-but-unbound dalı —
    # operatör "enable et" döngüsüne sokulmaz (review 2026-10-09 ayrımı).
    default = Rubik::REPL::Commands::Pruner.unbound_message(Struct.new(:config).new(Rubik::Config.new))
    assert_includes default, "ENABLED but did not bind"

    cfg_off = Rubik::Config.new
    cfg_off.set("subagents.pruner.enabled", false, persist: false)
    off = Rubik::REPL::Commands::Pruner.unbound_message(Struct.new(:config).new(cfg_off))
    assert_includes off, "Context pruner is off"
    refute_includes off, "(the default)", "off artık default değil — explicit opt-out sözü"
  end
end
