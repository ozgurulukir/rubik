# TECH_DEBT_AUDIT.md — Rubik

> Local working artifact. Not part of any pull request.

## 1. Executive Summary

Rubik is a mature, heavily-hardened Ruby agent runtime: 439 parsed `lib/**/*.rb` files, a green baseline of 5,109 unit tests / 37,410 assertions, strict per-file line caps enforced by `test/unit/test_module_hygiene.rb`, and explicit cross-layer require guards. Across nine audit dimensions the codebase is in good health — most categories (secrets, SQL injection, command injection, path traversal, bare `warn`, skipped product work, unbounded caches, broken links in maintained docs) came back clean. The worst dimension is **Type/Contract debt at the config IO boundary**: one reproducible crash (cyclic YAML alias → `SystemStackError`), plus a live env var that is silently bridged into an incompatible config key. The single highest-leverage architecture issue is a three-fold copy of the config value-normalization pipeline. We found 11 concrete findings; 7 are quick wins under 30 minutes each.

## 2. Mental Model

Rubik is a pure-Ruby (3.4+) coding harness built on the "spatiotemporal composability" protocol: every runtime resource is acquired through an explicit `Context`, every side effect registers a LIFO inverse in the accumulator Ω, and required services are declared as coeffects rather than fetched from ambient globals. The assembly root is `REPL::Composition.build`, which wires 31 domains (`runtime`, `orchestrator`, `llm`, `tools`, `buffer`, `lsp`, `mcp`, `sandbox`, `security`, `storage`, …) in deterministic order. `Runtime::Context`/`Manager` own fiber lifecycle and topological reconciliation; `Orchestrator::Loop` drives turns through `ShellDeps` into `StepExecutor` and the 36-tool registry; file mutations stay in the virtual `Buffer::Manager` until `!apply`. The architecture doc (`docs/explanation/architecture.md`) and the hygiene/boundary tests are the effective design contract.

## 3. Findings Table

| ID | Category | File:Line | Severity | Effort (h) | Description | Recommendation |
|----|----------|-----------|----------|-----------|-------------|----------------|
| TD-01 | Type/Contract | `lib/rubik/config.rb:189` | **Critical** | 0.25 | `YAML.safe_load(..., aliases: true)` admits self-referential collections. `Config#set("security.command_allowlist", "[&a [*a]]")` reproducibly raises `SystemStackError` in `redact_secret_value` (`config/secret_policy.rb:54`). Reachable from a project-local `rubik.yml` in an untrusted workspace. | Set `aliases: false`; the adjacent rescue already documents alias failures as "not a typed collection → raw string". Add a regression test. |
| TD-02 | Config/Dependency | `lib/rubik/config/env_loader.rb:19` | Medium | 0.5 | `LEGACY_MAP` bridges `RUBIK_LOG_LEVEL` → `ui.verbosity`, but `Rubik::Log.level` (`log.rb:21`) reads it directly as `debug/info/warn/error` while `ui.verbosity` is `quiet/normal/verbose/debug/trace/0-3`. `=warn` is dropped by `env_guard.rb:33-36` with a spurious "Ignoring invalid environment value" warning and a wrong deprecation notice. | Remove the `RUBIK_LOG_LEVEL` entry; update `test/unit/test_config_universal_env.rb:34-49`. |
| TD-03 | Architecture | `config.rb:82-92`, `config/scoped.rb:26-35,73-82`, `config/env_guard.rb:18` | Medium | 2.0 | The parse → coerce → validate → nested-coerce → section-validate pipeline is written three times (plus a partial fourth). Deleting any copy does not remove complexity — it reappears in the others. | Extract one deep `Config::Coercion` module with `normalize_value(key, value)`; make all three sites call it. This is the top architecture deepening. |
| TD-04 | Architecture | `lib/rubik/runtime/loop_service.rb:58` | Medium | 2.0 | Runtime (low-level core) constructs `Orchestrator::Loop` via an undocumented lazy `require_relative "../orchestrator"` — a reverse edge the boundary test does not ban. | Move `AgentLoopFiber`/`LoopService` to `orchestrator/loop_fiber.rb` and wire at the composition root. Deferred: 6 lib + 3 test call sites. |
| TD-05 | Consistency | 15 sites, e.g. `config.rb:253`, `session/recorder.rb:32`, `security/command_gate.rb:271`, `runtime/overlay_storage.rb:82,426,557` | Low | 0.25 | `Rubik::Log.*` messages embed a redundant `[WARN]` prefix although `Log.emit` already prints `[rubik] <level> <subsystem>:`; two are doubly tagged. | Strip the 15 purely-redundant prefixes; keep semantic tags (`[SECURITY]`, `[BOOTSTRAP]`). |
| TD-06 | Observability | `adapter/node.rb:52`, `session/recorder.rb:123`, `runtime/discovery.rb:307`, `mcp/transport/stdio.rb:408`, `config.rb:191`, `lsp/client.rb:206`, `session/manager.rb:121`, `tools/preflight_runner.rb:273`, `tools/fuzzy_matcher.rb:6` | Low | 0.5 | Nine empty rescue bodies are intentional, documented fallbacks but emit zero diagnostics. Two are data-affecting (dropped JSONL line; package.json parse failure → wrong test command). | Add one `Rubik::Log.debug(subsystem, …)` recording `e.class` and the fallback taken. |
| TD-07 | Error handling | `lib/rubik/orchestrator/tool_timeout.rb:121` | Low | 0.25 | Bare `raise StandardError` bypasses the unified `Rubik::Error` taxonomy; a `rescue Rubik::Error` caller would not catch it. | Raise a `Rubik::Error` subclass; add it to `test_error_taxonomy_hygiene.rb`. |
| TD-08 | Consistency | `storage/vakanuvis.rb:56`, `repl/pruner.rb:27` | Low | 0.25 | The `dmesg.respond_to?(:log) ? … : Rubik::Log.send(level, …)` dispatch is duplicated verbatim; rescue tails diverge. | Extract the primary dispatch into one `Rubik::Log` helper; keep each module's rescue tail. |
| TD-09 | Docs drift | `docs/reference/environment.md:22,30,31,34,109` | Low | 0.5 | Stale "Read where" line numbers; `plugin/storage.rb:34` no longer reads `RUBIK_DEBUG`; trust now delegates to `manifest_store.trust_mode?` at `plugin/storage.rb:65`. | Correct the table. English is authoritative; `.tr.md` may lag under the drift-accepting banner. |

## 4. Top 5 Priorities (impact / effort)

1. **TD-01** — reproducible crash from untrusted config input; 15-minute fix with a regression test.
2. **TD-03** — deepest leverage: one change fixes validation drift at three seams and creates a clean test surface.
3. **TD-02** — removes a wrong deprecation path and a spurious boot warning; one-line deletion plus test update.
4. **TD-06** — makes silent data loss observable at the two data-affecting fallbacks.
5. **TD-05** — trivial, zero-risk log-format cleanup with visible output benefit.

Deferred: TD-04 (real reverse edge, but high churn and needs a composition-root migration), TD-08 (small, bundled with hygiene work if time permits), TD-09 (docs-only).

## 5. Quick Wins Checklist (<30 min each)

- [ ] Flip `aliases: true` → `false` at `config.rb:189` + regression test (TD-01)
- [ ] Remove `RUBIK_LOG_LEVEL` from `LEGACY_MAP` + update test (TD-02)
- [ ] Strip 15 redundant `[WARN] ` log prefixes (TD-05)
- [ ] Add `Rubik::Log.debug` to the two data-affecting empty rescues (`session/recorder.rb:123`, `adapter/node.rb:52`) (TD-06)
- [ ] Retag `tool_timeout.rb:121` to a `Rubik::Error` subclass (TD-07)
- [ ] Correct five stale references in `docs/reference/environment.md` (TD-09)

## 6. "Looks Bad But Is Fine"

- **Seven files over 500 LOC without a hygiene cap** (`lsp/client.rb` 724, `security/classifier/classifier.rb` 594, `runtime/overlay_storage.rb` 566, `connect/wizard.rb` 548, `concurrency/event_loop.rb` 512, `lsp/manager.rb` 506): each is a cohesive single-purpose module with internal seams, not a grab-bag; several already had extractions. No measurable violation — leave them.
- **85 constant names defined in more than one file**: every inspected case is either an intentional alias (`Guard` → `SynthesisGate`) or per-context tuning (`DEFAULT_PAGE_CHARS` 4000 vs 8000), not a duplicated vocabulary table.
- **27 `send`/`eval` sites**: all are guarded synthesis core or composition-root facades with fixed internal name sets; the AGENTS.md metaprogramming ban is not violated.
- **~100 `skip`/`omit` sites**: all are platform/capability guards (PTY, Windows POSIX semantics, tool availability), not unfinished product work.
- **357 broken links in `_plan/`/`_report/` snapshots**: archived historical material, not maintained docs; no action.
- **Empty rescue bodies**: the nine found are documented intentional fallbacks — the debt is missing diagnostics, not wrong control flow.

## 7. Open Questions

- Is the `runtime → orchestrator` edge (TD-04) deliberately tolerated for headless runtime consumers, or should the composition root be the sole owner? Needs maintainer confirmation before the move.
- Should the other seven empty-rescue sites also log, or is silence intentional at the pure-fallback leaves?
- Is the `[SECURITY]`/`[BOOTSTRAP]` prefix vocabulary meant to become structured log fields (a speculative deeper change), or stay as free text?
