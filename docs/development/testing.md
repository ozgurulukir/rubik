# Testing Guide

How to run, name, and write tests in this repository. The suite is Minitest
(`~> 5.20`) driven by Rake; always run it through Bundler. The test helper guards
against Ruby ≥ 4.0's default Minitest 6, which is outside the locked Minitest
range.

## Running tests

| Command | What it does |
| --- | --- |
| `bundle exec rake test` | Full suite (unit + integration), serial loader — the reference run |
| `bundle exec rake` | Same full suite via single-process loaders (`test:unit_once` + `test:integration`) |
| `bundle exec rake test:fast` | Unit tests minus the measured slow files (`SLOW_UNIT_FILES` in `dev/slow_unit_files.rb`) |
| `bundle exec rake test:slow` | Only the isolated slow unit files |
| `bundle exec rake test:unit` / `test:integration` | One directory tree only |
| `bundle exec rake test:parallel[4]` | N parallel worker processes; **N=4 is the only measured 0-failure config** on the dev machine (6/8 trip timing-fragile tests) |
| `bundle exec rake test:parallel:stable[4]` | The parallel-stable gate (issue #384): N workers over unit files minus `SLOW_UNIT_FILES` **and** `TIMING_SENSITIVE_FILES`; also exports `RUBIK_TEST_PERF_RELAX=1` so remaining perf budgets degrade to report-only warns |
| `bundle exec rake test:stable` | Serial one-process run of the stable selection (same exclusions, **hard** budgets — no `PERF_RELAX`) |
| `bundle exec rake test:profile` | Per-file wall-time profile → `_report/unit_profile.csv`; refresh after touching sleep/thread-heavy tests, then update `SLOW_UNIT_FILES` in `dev/slow_unit_files.rb` |
| `bundle exec rake test:badge` | Runs the full suite and rewrites the README test badges with the verified test count and date, linking directly to CI runs; refuses a red suite (`dev/update_test_badge.rb`) |
| `bundle exec ruby -Ilib -Itest test/unit/test_x.rb` | Single file, fastest feedback loop |

Rules of thumb: target one file while iterating; run `rake test:fast` before
committing; run the full `rake test` for refactor gates.

## Naming conventions (G15)

**Files** are named after the *subject under test*, not the behavior:
`test_<subject>.rb`. Use the singular when the subject is one thing
(`test_activity_log.rb`), the plural only when the subject *is* inherently a
collection or an uncountable mass noun:

- Collections (plural is correct): `test_sandbox_drivers`,
  `test_llm_stream_providers`, `test_repl_hooks`, `test_ui_approvals`.
- Mass nouns (ending in `-s` is not a plural): `test_lsp_robustness`,
  `test_exec_tools_diagnostics`, `test_synthesis`, `test_event_bus`.
- Config-key mirrors keep the key's own spelling: `test_allowed_external_dirs`.
- Subject-aspect compounds (`test_<subject>_<aspect>.rb`) are fine when the
  aspect is the file's reason to exist — the error-path family:
  `test_lsp_client_error_paths`, `test_buffer_snapshot_failures`. Subject
  first, aspect second; never a bare behavior name.

A 2026-09-29 audit of the then-28 `s`-ending unit files and a 2026-09-30
re-audit of the 7 that landed since both found collection, mass-noun,
key-mirror, or subject-aspect names only — no renames warranted. The rule
above is the standard for new files; do not mechanically de-pluralize
existing names.

**Test methods** state behavior, not mechanics: prefer
`test_agent_extends_budget_when_user_approves` over `test_extend_budget`.
Assert outcomes (state on disk, return contracts, user-visible effects), not
incidental counts — e.g. bound a loop's `result[:steps]` to its budget instead
of an exact turn count (`test/integration/test_e2e_agent_workflow.rb`).

## Templates

### Unit test

```ruby
# frozen_string_literal: true

require_relative "../test_helper"

class TestSomething < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("rubik_something")
  end

  def teardown
    remove_temp_dir(@dir)  # Windows-safe removal (EACCES retry built in)
  end

  def test_subject_behaves_expected_way_under_condition
    subject = Rubik::Subject.new(root_dir: @dir)

    result = subject.call

    assert result[:ok], "expected ok result"
  end
end
```

### Agent-loop integration test

Use the shared harness (`test/support/scripted_agent_harness.rb`) — it wires
config, buffer manager, context index, and the default tool registry, and
replays scripted assistant turns through a fake provider:

```ruby
def test_agent_fixes_file_bug_e2e
  responses = [
    { role: "assistant", content: '{"tool": "read_file", "args": {"path": "lib/x.rb"}}' },
    { role: "assistant", content: '{"tool": "finish", "args": {"message": "done"}}' }
  ]

  harness = Rubik::TestSupport::ScriptedAgentHarness.build_agent_loop(
    root_dir: @dir,
    responses: responses,
    files: { "lib/x.rb" => "class X\nend\n" }
  )

  result = harness.agent_loop.run("fix lib/x.rb")

  assert result[:ok]
  assert_operator result[:steps], :<=, harness.agent_loop.max_steps
end
```

If the script runs dry the harness returns a `finish` call, so under-scripted
tests fail on their assertions, not on a nil deref.

## Known flakes & policy (G18)

- **Open3 `IOError: stream closed in another thread`** (Ruby ≤ 3.4): cosmetic,
  0–2 per run, does not affect assertions. Deliberately *not* filtered — see
  the rationale in `test/test_helper.rb`. Fixed upstream in Ruby 3.5+.
- **Windows temp-dir removal** (`Errno::EACCES` during teardown): use
  `remove_temp_dir` (retry helper in `test/test_helper.rb`), never raw
  `FileUtils.remove_entry`, in teardown.
- **Timing-fragile tests** (sleep/thread-heavy) are quarantined in
  `SLOW_UNIT_FILES` (`dev/slow_unit_files.rb`) rather than deleted; they still run in `rake test`,
  `test:slow`, and CI-parity full runs.
- **Loopback capacity & p50 scaling on Windows** (`test/unit/test_concurrency_capacity.rb`):
  intermittent loopback socket timeouts / p50 jitter under local machine load;
  quarantined in `SLOW_UNIT_FILES` (runs in `rake test:slow` and CI, excluded from `rake test:fast`).
- **Probe a suspect**: `bundle exec ruby dev/rerun_flaky.rb
  test/unit/test_x.rb 5` re-runs one file in fresh processes, reports the
  pass count and wall-time spread, and exits nonzero on any failure. A file
  that ever fails gets `test:profile`-d and either fixed at the race site or
  quarantined; flakiness is never papered over with retries inside the
  assertion itself.

## Parallel-stable gate (issue #384)

Under 4-worker parallel load, timing-fragile families failed nondeterministically:
three full parallel runs produced **zero overlapping failures**, i.e. the flakes
were load-dependent, not code-attached. Instead of shrinking the parallel suite,
two mechanisms address it:

- **Stable gate.** `RUBIK_TEST_SUITE=stable` (via `rake test:parallel:stable[N]`
  or the serial twin `rake test:stable`) selects unit files minus
  `SLOW_UNIT_FILES` *and* `TIMING_SENSITIVE_FILES`
  (`dev/timing_sensitive_files.rb`) — the flake families plus their raw-sleep
  siblings: `test_concurrency_capacity.rb`, `test_ast_persistent_cache.rb`,
  `test_task_manager.rb`, `test_task_manager_input_failures.rb`,
  `test_allowed_external_dirs.rb`, `test_synthesis_security.rb`. Nothing is
  lost: every excluded file still runs in the full `rake test` reference suite,
  in `test:slow` (the entries overlapping `SLOW_UNIT_FILES`), and in CI.
- **Relaxed perf budgets.** Any parallel runner (`dev/run_unit_parallel.rb`)
  exports `RUBIK_TEST_PERF_RELAX=1` to its workers. When set, the wall-clock
  budget assertions in `test_concurrency_capacity.rb` (7 asserts across 3
  tests) and the cache-load budget in `test_ast_persistent_cache.rb` degrade to
  a `warn` carrying the measured values, and the test continues. Without the
  env var the behavior is unchanged — the full serial suite (`rake test`)
  always keeps the hard budgets.

## Isolation: network, sockets, terminal environment (issue #148)

Unit tests must not depend on the outside world: no DNS/internet, no provider
API keys, no inherited terminal state, and no test-order coupling.

- **Transport/pool injection.** Tests exercising the LLM client inject a fake
  transport instead of dialing: use `http_factory:` (the factory tests in
  `test_llm_connection_pool.rb`) or stub the pool seam
  (`HTTPClient.with_pooled_connection`) for call paths that hardcode the
  pooled transport (`test_llm_retry.rb`'s idle-timeout test, which still
  verifies the timeout value with zero connections). Unit tests pass with
  `Net::HTTP` hard-blocked:
  `bundle exec ruby -Ilib -Itest -e 'class Net::HTTP; def start(*) = raise; def request(*) = raise; end; require "./test/unit/test_llm_retry.rb"'`.
- **Environment snapshot/restore.** Tests touching `NO_COLOR`,
  `CLICOLOR_FORCE`, `TERM`, or `RUBIK_TEST` snapshot the keys in `setup`
  (`snapshot_env`) and restore them in `teardown` (`restore_env`, both in
  `test/test_helper.rb`) — restoring presence *and* value, including the
  unset-vs-empty distinction. Deleting instead of restoring leaks the
  inherited environment into later tests and makes the suite order-dependent.
  Color tests pass whether or not the outer shell exports `NO_COLOR`
  (product precedence: `NO_COLOR` outranks `CLICOLOR_FORCE`).
- **Socket-dependent tests are preconditioned, not assumed.** Loopback
  sockets are a capability: probe with `localhost_socket_error`
  (`test/test_helper.rb`) and `skip` with the real error only in the tests
  that need a live server — fake-transport tests in the same file keep
  running, and a product assertion failure can never hide behind a skip.
  Teardown must be nil-safe (`@server&.shutdown`) so a failed setup yields one
  clear error instead of a secondary `nil.shutdown` one. Run those tests with
  `bundle exec ruby -Ilib -Itest test/unit/test_llm_connection_pool.rb`; in
  sandboxes that forbid socket creation they report 3 skips carrying the
  sandbox reason while the injected-transport tests still pass.
- **No indiscriminate skips.** A skip is reserved for a missing environment
  capability (socket restriction, absent optional binary) and carries the
  concrete error in its message; behavior/assertion problems are fixed, never
  skipped.

## Benchmarks (G14)

`bundle exec rake bench` runs the aggregate benchmark report. Focused load
scripts live in `dev/`: `bench_ast_index.rb` (semantic-index build + lookup
over the whole tree — the cold-build load test), `bench_ast_extractors.rb`
(per-file extraction cost decomposition), `bench_context_scan.rb`,
`bench_native_tools.rb`, `bench_rg_flag_cost.rb`, and
`benchmark/tool_latency.rb`. The persistent AST cache additionally carries an
in-suite load guard (`test_ast_persistent_cache.rb` high-volume test); treat
that test's wall-time assertion as machine-sensitive — rerun it in isolation
(`dev/rerun_flaky.rb`) before believing a failure under parallel load.

## Component boundary ratchet

Cross-component `require` edges under `lib/rubik/**/*.rb` are frozen by a
boundary ratchet so component coupling cannot grow silently. Run the ratchet
and its companion isolation tests directly:

```bash
bundle exec ruby -Ilib -Itest test/unit/test_component_boundaries.rb
bundle exec ruby -Ilib -Itest test/unit/test_runtime_kernel.rb
bundle exec ruby -Ilib -Itest test/unit/test_buffer_isolation.rb
bundle exec ruby -Ilib -Itest test/unit/test_lightweight_entrypoints.rb
```

- **How `ALLOWED_EDGES` works:** `ALLOWED_EDGES` in
  `test/unit/test_component_boundaries.rb` is an exact allowlist of active
  cross-component `require` edges. Any newly introduced edge fails the test
  until it is added intentionally, and any stale entry whose edge was removed
  also fails the test so the ratchet stays tight.
- **When to update it:** Update `ALLOWED_EDGES` in the same PR whenever you
  remove a cross-component dependency (prune the stale entry) or add a
  genuinely justified one; prefer depending on a core leaf or an existing
  component boundary instead.
- **Companion guards:** The same test file enforces that the component require
  graph remains a DAG (no multi-node cycles), locks the generic runtime kernel
  files (`runtime/{context,fiber,manager,fiber_ordering,fiber_retry_gate,manager_disposal,kernel}.rb`)
  to core leaves or kernel siblings, locks top-level core leaves
  (`test_core_leaves_only_require_core_or_platform`) to other core leaves or
  `platform`, and bans new `Storage::Layout.config_get` callers in `lib/`
  (use `Rubik::Config.get`). Lightweight entrypoints
  (`rubik/runtime/kernel`, `rubik/ast`, `rubik/security`, `rubik/config`,
  `rubik/buffer`, `rubik/storage`, `rubik/prompt`, `rubik/session`,
  `rubik/transcript`, `rubik/subagent_contract`; see `docs/reference/api.md`)
  have subprocess load-footprint contracts in `test_lightweight_entrypoints.rb`
  (and `test_runtime_kernel.rb` / `test_buffer_isolation.rb`) and must not pull
  `repl`, `orchestrator`, or `tools`.

## Lifecycle soak (G26)

The Ω zero-restart audit (AGENTS.md §6): drive `Context`/`ComponentFiber`
through N lifecycle epochs and verify the accumulator returns to its
baseline with every inverse executed exactly once. Four families — context
epochs (extend/dispose), service epochs (provide swap/unprovide), fiber
activation cycles, activation-failure rollback — in two forms:

- **Guard (suite):** `test/unit/test_runtime_zero_restart_soak.rb` pins the
  four contracts at suite-friendly epoch counts; runs in every fast pass.
- **Probe (scale):** `bundle exec ruby dev/soak_lifecycle.rb [epochs=1000]`
  runs the same families at soak scale with per-family wall time and exits
  nonzero on any leak. Run it after any change under `lib/rubik/runtime/`
  (Context, ComponentFiber, Manager) or when adding a new component class.

## Runtime validation & capacity benchmarks (#151)

Single documented command to reproduce end-to-end runtime capacity, soak,
and resource telemetry with zero external API dependencies:

```bash
bundle exec ruby dev/validate_runtime_capacity.rb
# or via rake:
bundle exec rake bench:validation
```

Options:

- `bundle exec ruby dev/validate_runtime_capacity.rb 1000` — Run 1,000 epochs (default).
- `bundle exec ruby dev/validate_runtime_capacity.rb --quick` — Fast 50-epoch verification pass.
- `bundle exec ruby dev/validate_runtime_capacity.rb --artifact PATH` — Output custom markdown report path.

What it validates and proves:
1. **Lifecycle & Soak (nine families at 1,000 epochs, two single-run probes):** Context extend/dispose,
   service provide/unprovide, fiber activation/deactivation, atomic rollback,
   plugin add/reload, MCP manager register/unregister, MCP handshake failures,
   MCP stdio real process termination, MCP server crash recovery, in-flight
   reload abort, and descendant process tree cleanup.
2. **Resource Leak Telemetry:** Active threads (excluding stdlib daemon), child
   processes (zero orphans), open file descriptors (bounded jitter), and RSS
   memory arena growth.
3. **Quiet Concurrency Capacity:** 100 and 1,000 concurrent network requests over
   local loopback (verifying throughput, p50/p95/p99 latency percentiles, error
   rates), timeout/cancellation handling, and speedup vs sequential execution.
4. **AST Persistent Cache:** Multi-file cold build vs warm load time (all entries restored, <500ms and faster than cold) and compact on-disk size.
5. **Dated Artifact Report:** Markdown report saved to
   `_report/runtime-capacity-validation-<YYYY-MM-DD>.md` with anonymized paths.

The report records checkpoint resource samples and enforces thread, process, fiber,
context, FD (growth <=3), and RSS (growth <=60 MiB) limits. Missing capabilities
produce INCONCLUSIVE (exit 2), failed checks exit 1, and full PASS exits 0.
Use `--seed=151` to repeat a recorded seed.

## Coverage (G17) — wired to CI

Coverage instrumentation exists behind `RUBIK_COVERAGE=1`: `simplecov` sits in
the Gemfile's dev/test group (`require: false`), and `test/test_helper.rb`
starts it before any rubik code loads. Local runs without the env var are
unchanged.

`.github/workflows/ci.yml` is tiered. Pull requests run a fast gate — rubocop
plus the Ubuntu 4.0 `test:fast` and `test:integration` suites — while pushes
to main run the FULL surface: `test:fast`, then the `SLOW_UNIT_FILES` in
`test:slow`, then `test:integration` across Linux (Ruby 3.4 and 4.0), macOS
and Windows (4.0), plus the serial `performance` job and the soak validation.
Draft PRs run lint only, and docs-only diffs skip the test jobs (the `plan`
job emits the matrix and the docs-only flag; any doubt about the diff keeps
the full run). Coverage is enabled on the Ubuntu 4.0 run, publishing the
HTML/JSON report under the `coverage-<os>-ruby-<version>` artifacts; platform
evidence is published as `platform-<os>-ruby-<version>` (environment,
installation, package smoke and suite logs with counts and skip reasons). All
suites in a job run even if an earlier suite or package smoke fails, provided
dependency installation succeeded. Running the slow files on every main push
closes the blind spot that let `test_mcp_manager_composability` regress for
two days: nothing regular ever ran the slow-excluded files. The serial
`performance` job runs the full unit suite with `RUBIK_TEST_PERF_RELAX`
unset, so performance-budget assertions remain hard failures, and publishes
`ci-results/perf.log` as evidence. The cleanroom package smoke is skipped on
Windows, where `bundle install` already exercises the native build and the
cleanroom `gem install` would recompile the native extension from source.

Each CI step reports under its own simplecov command name
(`RUBIK_COVERAGE_SUITE` = fast/slow/integration): with one shared name every
suite's exit overwrote the previous suite's entry in `.resultset.json`, so
the artifact only ever described the last suite that ran. Distinct names let
SimpleCov merge all three suites into the final report. For local gap
analysis, snapshot `coverage/.resultset.json` after each suite and union the
snapshots yourself (one suite per `RUBIK_COVERAGE_SUITE` value).

The CI lint step is a bare `bundle exec rubocop` covering `lib/`, `test/`,
`dev/`, `Rakefile`, and `rubik.gemspec` (zero offenses). Any new offense in
that scope fails CI, so the debt cannot quietly regrow.

---

See the [documentation index](../index.md) or return to the [README](../../README.md).
