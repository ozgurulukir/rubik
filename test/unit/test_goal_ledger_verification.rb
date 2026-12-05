# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/orchestrator/goal_ledger"
require "timeout"

# Plan B doğrulama yüzeyi: spec grammar (kapalı set), tri-state dürüstlük
# (containment kanıtlanamayan her şey unknown — flip YAPMAZ), iç drift
# mutasyonu (rev bump — :conflict drift sinyalidir), sessiz :ledger_drift
# ve DriftNote render'ı. FS testleri gerçek tmpdir workspace üzerindedir.
class TestGoalLedgerVerification < Minitest::Test
  GL = Rubik::Orchestrator::GoalLedger

  def setup
    @root = Dir.mktmpdir("goal-verify")
    @store = Rubik::Storage::Store.new(root: @root, project: "verify-test")
    @bus_events = []
    events = @bus_events
    @bus = Object.new
    @bus.define_singleton_method(:post) { |*args| events << args }
  end

  def teardown
    FileUtils.remove_entry(@root) if @root && File.exist?(@root)
  end

  def ledger(goal_text: "Ship verified", tasks: [], notes: [])
    led = GL::Ledger.create!(goal_text: goal_text, store: @store, dmesg: nil, event_bus: @bus)
    ops = []
    tasks.each do |t|
      value = { "id" => t["id"], "title" => t["id"], "status" => t["status"] }
      value["verify"] = t["verify"] if t["verify"]
      ops << { "op" => "add", "path" => "/tasks/-", "value" => value }
    end
    notes.each do |n|
      value = { "id" => n["id"], "text" => n["text"] }
      value["verify"] = n["verify"] if n["verify"]
      ops << { "op" => "add", "path" => "/environment_notes/-", "value" => value }
    end
    led.update(JSON.generate({ "rev" => 0, "ops" => ops })) unless ops.empty?
    led
  end

  def exists_spec(path)
    { "type" => "file_exists", "path" => path }
  end

  # ---- VerifySpec grammar ----

  def test_verify_spec_accepts_the_closed_predicate_set_and_rejects_unknown_types
    ["file_exists", "file_contains", "marker"].each do |type|
      raw = { "type" => type, "path" => "lib/x.rb" }
      raw["marker"] = "needle" if type == "marker"
      raw["pattern"] = "needle" if type == "file_contains"
      verdict, = GL::VerifySpec.normalize(raw)
      assert_equal :ok, verdict
    end
    verdict, reason = GL::VerifySpec.normalize({ "type" => "http_ok", "path" => "x" })
    assert_equal :invalid, verdict
    assert_includes reason, "unknown verify type"
  end

  def test_verify_spec_requires_workspace_relative_paths_and_rejects_absolute_or_dotdot_escape
    [["/etc/passwd", "workspace-relative"], ["../secrets", "escape"], ["lib/../../x", "escape"]].each do |path, why|
      verdict, reason = GL::VerifySpec.normalize(exists_spec(path))
      assert_equal :invalid, verdict, path
      assert_includes reason, why
    end
    assert_equal :ok, GL::VerifySpec.normalize(exists_spec("lib/deep/x.rb"))[0]
  end

  def test_verify_spec_bounds_path_pattern_and_marker_lengths
    long = "x" * (GL::VerifySpec::PATH_MAX_CHARS + 1)
    assert_equal :invalid, GL::VerifySpec.normalize(exists_spec(long))[0]
    fat = { "type" => "marker", "path" => "a.md", "marker" => "y" * (GL::VerifySpec::NEEDLE_MAX_CHARS + 1) }
    assert_equal :invalid, GL::VerifySpec.normalize(fat)[0]
    assert_equal :invalid, GL::VerifySpec.normalize({ "type" => "marker", "path" => "a.md" })[0]
  end

  def test_marker_is_a_readable_alias_of_file_contains_in_grammar
    _, spec_a = GL::VerifySpec.normalize({ "type" => "file_contains", "path" => "a.rb", "pattern" => "n" })
    _, spec_b = GL::VerifySpec.normalize({ "type" => "marker", "path" => "a.rb", "marker" => "n" })
    assert_equal "n", spec_a[:needle]
    assert_equal "n", spec_b[:needle]
  end

  # ---- tri-state verifier ----

  def test_file_exists_reports_failed_when_workspace_file_is_missing
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => exists_spec("lib/gone.rb") }])
    result = GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    assert_equal 1, result[:flipped]
    assert_includes led.to_xml, 'status="stale"'
  end

  # #550: a missing workspace path is a proven false for EVERY predicate type.
  # needle_read used to raise ENOENT from File.size and fall into the generic
  # :unknown rescue, so file_contains/marker never flipped a done task stale.
  def test_missing_verify_target_is_failed_for_all_three_predicate_types
    specs = {
      "file_exists" => exists_spec("lib/gone.rb"),
      "file_contains" => { "type" => "file_contains", "path" => "lib/gone.rb", "pattern" => "needle" },
      "marker" => { "type" => "marker", "path" => "lib/gone.rb", "marker" => "needle" }
    }
    specs.each do |type, spec|
      led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => spec }])
      result = GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
      assert_equal 1, result[:flipped], "#{type}: a missing target must flip done -> stale"
      assert_empty result[:unknowns], "#{type}: a missing target is proven :failed, not :unknown"
      assert_includes led.to_xml, 'status="stale"'
    end
  end

  # #550: File.size returns 0 for a FIFO and File.open would block forever
  # waiting for a writer. The verify path is model-authored, so a repo holding
  # a FIFO must report :unknown quickly and never hang the goal-loop thread.
  def test_fifo_verify_target_reports_unknown_without_blocking
    skip "mkfifo unavailable on this platform" unless File.respond_to?(:mkfifo)
    fifo = File.join(@root, "pipe.log")
    File.mkfifo(fifo)
    spec = { "type" => "marker", "path" => "pipe.log", "marker" => "needle" }
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => spec }])
    result = Timeout.timeout(3) do
      GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    end
    assert_equal 0, result[:flipped], "a FIFO is not readable proof - no flip"
    assert_equal 1, result[:unknowns].size
    assert_includes result[:unknowns].first[:reason], "not a regular file"
  end

  def test_file_contains_matches_literal_substring_and_never_regex
    File.write(File.join(@root, "routes.rb"), "post /health\n")
    regex_like = { "type" => "marker", "path" => "routes.rb", "marker" => "po.*ealth" }
    led = ledger(notes: [{ "id" => "e1", "text" => "routes", "verify" => regex_like }])
    result = GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    assert_equal 1, result[:flipped], "a regex pattern must NOT match its literal being absent"

    literal = { "type" => "marker", "path" => "routes.rb", "marker" => "post /health" }
    led2 = ledger(notes: [{ "id" => "e1", "text" => "routes", "verify" => literal }])
    assert_nil GL::Verifier.verify!(led2, trigger: :step, root_dir: @root, config: {}),
               "a satisfied predicate is silent (ok produces nothing)"
  end

  def test_path_outside_workspace_reports_unknown_never_ok
    escapes = exists_spec("../outside.txt")
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => escapes }])
    result = GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    assert_equal 0, result[:flipped], "unknown never flips"
    assert_equal 1, result[:unknowns].size
    assert_includes result[:unknowns].first[:reason], "workspace"
  end

  def test_permission_error_reports_unknown_without_flip
    skip "chmod is a no-op on Windows" if Gem.win_platform?
    locked = File.join(@root, "locked.rb")
    File.write(locked, "x")
    File.chmod(0o000, locked)
    led = ledger(tasks: [{ "id" => "t1", "status" => "done",
                           "verify" => { "type" => "marker", "path" => "locked.rb", "marker" => "x" } }])
    result = GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    assert_equal 0, result[:flipped]
    assert_equal 1, result[:unknowns].size
  ensure
    File.chmod(0o644, locked) if locked && File.exist?(locked)
  end

  def test_truncated_read_cannot_prove_absence_and_reports_unknown
    big = File.join(@root, "big.log")
    File.write(big, "#{'x' * GL::VerifySpec::READ_CAP_BYTES}NEEDLE")
    spec = { "type" => "marker", "path" => "big.log", "marker" => "NEEDLE" }
    led = ledger(notes: [{ "id" => "e1", "text" => "big", "verify" => spec }])
    result = GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    assert_equal 1, result[:unknowns].size, "needle past the cap: absence is unprovable"
    assert_equal 0, result[:flipped]
  end

  def test_spec_overflow_and_malformed_specs_report_unknown
    led = ledger(tasks: [{ "id" => "t1", "status" => "todo", "verify" => { "type" => "file_exists" } }])
    result = GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    assert_equal 1, result[:unknowns].size, "malformed spec → unknown, never a crash"
  end

  def test_knob_off_makes_entrypoints_noop_without_touching_the_ledger
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => exists_spec("lib/gone.rb") }])
    result = GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: { "goal" => { "ledger" => { "verify" => false } } })
    assert_nil result
    assert_includes led.to_xml, 'status="done"', "knob off: no flip"
    assert_empty @bus_events
  end

  # ---- drift mutation + persistence + note ----

  def test_failed_task_flips_even_done_to_stale_bumps_rev_and_persists_the_revision
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => exists_spec("lib/gone.rb") }])
    led.update(JSON.generate({ "rev" => 1, "ops" => [
                               { "op" => "replace", "path" => "/tasks/0/status", "value" => "done" }
                             ] }))
    rev_before = led.snapshot[:rev]
    GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})

    assert_operator led.snapshot[:rev], :>, rev_before, "internal drift bumps rev (conflict IS the drift signal)"
    row = @store.get(type: "goal", id: led.snapshot[:storage_id])
    assert_equal led.snapshot[:rev], JSON.parse(row["body"])["rev"], "drift persists through the single-writer path"
    assert_equal "stale", JSON.parse(row["body"])["tasks"][0]["status"]
  end

  def test_an_unchanged_failed_check_does_not_reflip_on_every_step
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => exists_spec("lib/gone.rb") }])

    rev_before = led.snapshot[:rev]
    4.times { GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {}) }

    assert_equal rev_before + 1, led.snapshot[:rev], "only the real transition bumps rev (issue #679)"
    assert_equal 1, @bus_events.size, "one drift event, not one per step"
    row = @store.get(type: "goal", id: led.snapshot[:storage_id])
    assert_equal led.snapshot[:rev], JSON.parse(row["body"])["rev"], "the store is rewritten only on transition"
  end

  def test_a_changed_verify_spec_is_checked_again_after_a_failed_check
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => exists_spec("lib/gone.rb") }])
    GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    rev_after_first = led.snapshot[:rev]

    # A genuinely new predicate must be re-checked even though the previous
    # one was already recorded as failed.
    new_spec = exists_spec("lib/also_gone.rb")
    ops = [{ "op" => "replace", "path" => "/tasks/0/verify", "value" => new_spec }]
    led.update(JSON.generate({ "rev" => rev_after_first, "ops" => ops }))
    rev_before_second = led.snapshot[:rev]
    GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})

    assert_equal rev_before_second + 1, led.snapshot[:rev], "a changed spec produces a fresh flip"
    assert_equal 2, @bus_events.size
  end

  def test_a_status_reset_rechecks_an_unchanged_failed_spec
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => exists_spec("lib/gone.rb") }])
    GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})

    # The model resets the stale task to done without touching the spec.
    rev = led.snapshot[:rev]
    ops = [{ "op" => "replace", "path" => "/tasks/0/status", "value" => "done" }]
    led.update(JSON.generate({ "rev" => rev, "ops" => ops }))
    rev_before = led.snapshot[:rev]

    result = GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})

    assert_equal 1, result[:flipped], "a status reset must not hide a still-failing predicate"
    assert_equal rev_before + 1, led.snapshot[:rev]
    assert_includes led.to_xml, 'status="stale"'
  end

  def test_environment_note_failure_annotates_last_check_without_status_flip
    led = ledger(notes: [{ "id" => "e1", "text" => "note", "verify" => exists_spec("lib/gone.rb") }])
    GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    xml = led.to_xml
    assert_includes xml, "environment_notes"
    # environment-note hatası status FLIP'i üretmez; kelimenin kendisi Σ
    # sözlüğünde (enum dağarcığı) meşru olarak yaşar — pini render edilen
    # gerçek olguya (status attribute'u) bağla, substring'e değil.
    refute_includes xml, 'status="stale"'
  end

  def test_drift_emits_silent_ledger_drift_event_outside_wake_kinds
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => exists_spec("lib/gone.rb") }])
    GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    refute_empty @bus_events
    event_name, = @bus_events.first
    assert_equal :ledger_drift, event_name
    refute_includes Rubik::REPL::Lifecycle::WAKE_KINDS, :ledger_drift, "silence contract: never a wake"
  end

  # Bus yokluğu bilinçli degradasyondur (review 2026-10-10 sözleşmesi):
  # kayıt bus'a düşemez ama tamamen sessiz de kalamaz — tek dürüst Log warn.
  def test_drift_without_an_event_bus_degrades_to_one_honest_warn_without_crashing
    led = GL::Ledger.create!(goal_text: "x", store: @store, dmesg: nil, event_bus: nil)
    led.update(JSON.generate({ "rev" => 0, "ops" => [
                               { "op" => "add", "path" => "/tasks/-",
                                 "value" => { "id" => "t1", "title" => "t1", "status" => "done",
                                              "verify" => exists_spec("lib/gone.rb") } }
                             ] }))
    warnings = []
    Rubik::Log.stub(:warn, ->(*args) { warnings << args }) do
      outcome = GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
      refute_nil outcome, "the flip itself is unaffected by the missing bus"
      assert_equal 1, outcome[:flipped]
    end
    assert warnings.any? { |args| args.join(" ").include?("event bus unavailable") },
           "the degradation is visible in Log, never swallowed"
    assert_equal "stale", JSON.parse(@store.get(type: "goal", id: led.snapshot[:storage_id])["body"])["tasks"][0]["status"]
  end

  def test_drift_note_renders_bounded_and_escapes_xml
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => exists_spec("lib/gone <rb>.rb") }])
    GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    note = led.send(:render_drift_note)
    refute_nil note
    assert_includes note, "<ledger_drift "
    assert_includes note, "&lt;rb&gt;"
    assert_includes note, "-&gt; stale", "every byte of the note is xml-escaped (-> included)"
  end

  def test_model_can_clear_stale_through_a_normal_delta_patch
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => exists_spec("lib/gone.rb") }])
    GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    rev = led.snapshot[:rev]
    result = led.update(JSON.generate({ "rev" => rev, "ops" => [
                                        { "op" => "replace", "path" => "/tasks/0/status", "value" => "done" }
                                      ] }))
    assert_equal :applied, result.status, "stale is a regular enum member — the model re-verifies, the harness never heals"
    assert_includes led.to_xml, 'status="done"'
  end

  # ---- reinjection carrier ----

  def test_refresh_carries_the_drift_note_beside_the_sigma_row_once
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => exists_spec("lib/gone.rb") }])
    GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    history = [{ role: "user", content: "<user_task>\nShip\n</user_task>" }]
    led.refresh_in_history!(history)
    notes = history.select { |m| m[:content].to_s.start_with?("<ledger_drift ") }
    assert_equal 1, notes.size
    assert history.index { |m| m[:content].to_s.start_with?("<goal_ledger ") } <
           history.index { |m| m[:content].to_s.start_with?("<ledger_drift ") }

    led.update(JSON.generate({ "rev" => led.snapshot[:rev], "ops" => [
                               { "op" => "replace", "path" => "/tasks/0/status", "value" => "done" }
                             ] }))
    led.refresh_in_history!(history)
    assert_empty history.select { |m| m[:content].to_s.start_with?("<ledger_drift ") },
                 "an accepted patch clears the one-shot drift note"
  end

  # ---- issue #749: the harness annotation is not model-writable ----

  # The flip's own last_check record, copied back with `to` rewritten to the
  # status the forged patch re-installs — exactly what a model can write.
  def forged_verify_with(doc_verify, to:)
    doc_verify.merge("last_check" => doc_verify["last_check"].merge("to" => to))
  end

  def test_forged_last_check_cannot_hide_a_failing_spec
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => exists_spec("lib/gone.rb") }])
    GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    forged_verify = forged_verify_with(led.snapshot_doc["tasks"].first["verify"], to: "done")
    assert forged_verify["last_check"], "setup: the flip installed the harness annotation"

    rev = led.snapshot[:rev]
    result = led.update(JSON.generate({ "rev" => rev, "ops" => [
                                        { "op" => "replace", "path" => "/tasks/0",
                                          "value" => { "id" => "t1", "title" => "t1", "status" => "done",
                                                       "verify" => forged_verify } }
                                      ] }))
    assert_equal :applied, result.status

    5.times { GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {}) }

    assert_equal "stale", led.snapshot_doc["tasks"].first["status"],
                 "a copied last_check must not suppress re-verification of a failing spec (issue #749)"
    assert_operator led.snapshot[:rev], :>, rev, "the failing spec flips again after the forged patch"
    assert_equal 2, @bus_events.size, "the re-check emits its own drift event"
  end

  def test_forged_last_check_via_verify_field_write_is_stripped_too
    led = ledger(tasks: [{ "id" => "t1", "status" => "done", "verify" => exists_spec("lib/gone.rb") }])
    GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    forged_verify = forged_verify_with(led.snapshot_doc["tasks"].first["verify"], to: "done")

    rev = led.snapshot[:rev]
    led.update(JSON.generate({ "rev" => rev, "ops" => [
                               { "op" => "replace", "path" => "/tasks/0/status", "value" => "done" },
                               { "op" => "replace", "path" => "/tasks/0/verify", "value" => forged_verify }
                             ] }))
    5.times { GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {}) }

    assert_equal "stale", led.snapshot_doc["tasks"].first["status"],
                 "the /tasks/N/verify write path strips the harness annotation too (issue #749)"
    assert_operator led.snapshot[:rev], :>, rev
  end

  # ---- issue #749: unknown results do not re-emit on every step ----

  def contains_spec(path)
    { "type" => "file_contains", "path" => path, "pattern" => "needle" }
  end

  def test_unknown_results_do_not_reemit_their_event_on_every_step
    File.write(File.join(@root, "big.txt"), "x" * (GL::VerifySpec::READ_CAP_BYTES + 1))
    led = ledger(notes: [{ "id" => "e1", "text" => "note", "verify" => contains_spec("big.txt") }])
    rev_before = led.snapshot[:rev]

    7.times { GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {}) }

    assert_equal 1, @bus_events.size,
                 "an unprovable read emits its warn once per (rev, item fingerprint), not per step (issue #749)"
    assert_equal rev_before, led.snapshot[:rev], "unknowns never flip, so rev stays put"
  end

  def test_unknown_event_dedup_reopens_once_per_rev
    File.write(File.join(@root, "big.txt"), "x" * (GL::VerifySpec::READ_CAP_BYTES + 1))
    led = ledger(notes: [{ "id" => "e1", "text" => "note", "verify" => contains_spec("big.txt") }],
                 tasks: [{ "id" => "t1", "status" => "done", "verify" => exists_spec("gone.rb") }])
    GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    assert_operator led.snapshot[:rev], :>, 0, "setup: the failing task flipped and bumped the rev"
    assert_equal 1, @bus_events.size, "setup: the flip and the unknown share one event"

    3.times { GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {}) }
    assert_equal 2, @bus_events.size,
                 "the unknown is re-observed once at the bumped rev, then stays silent (issue #749)"
  end

  def test_one_step_reads_a_shared_verify_file_once
    File.write(File.join(@root, "shared.txt"), "needle here")
    led = ledger(notes: [
                   { "id" => "e1", "text" => "one", "verify" => contains_spec("shared.txt") },
                   { "id" => "e2", "text" => "two", "verify" => contains_spec("shared.txt") }
                 ])
    reads = 0
    original_open = File.method(:open)
    counting_open = lambda do |*args, &block|
      reads += 1 if args.first.to_s.end_with?("shared.txt")
      original_open.call(*args, &block)
    end

    File.stub(:open, counting_open) do
      GL::Verifier.verify!(led, trigger: :step, root_dir: @root, config: {})
    end

    assert_equal 1, reads, "one evaluation pass reads a shared file once (issue #749)"
  end
end
