# AGENTS.md — Rubik Engineering & Spatiotemporal Runtime Guide

Ruby 3.4+ terminal coding agent, interactive REPL, and embeddable runtime (`lib/rubik.rb`). Edits stage in an in-memory virtual buffer (`Rubik::Buffer::Manager`) and runtime extensions run inside a revertible-effect, coeffect-driven `Rubik::Runtime::Context` (Cordis / Spatiotemporal Composability).

For human guides see [README](README.md), [documentation index](docs/index.md), and the generated tool catalog [TOOLS.md](TOOLS.md).

---

## Setup & Run Commands

- **Install dependencies:** `bundle install` (Windows requires the Rust GNU toolchain with `RUST_TARGET=x86_64-pc-windows-gnu` and `BINDGEN_EXTRA_CLANG_ARGS` to compile `tree_sitter_language_pack` — copy the exact steps from [ci.yml](.github/workflows/ci.yml)).
- **Start REPL from checkout:** `./bin/rubik` (`.\bin\rubik.ps1` or `ruby bin/rubik` on Windows).
- **Provider setup wizard:** `ruby bin/rubik connect` (or `!connect` inside the REPL).
- **Build gem:** `bundle exec rake build` (outputs `pkg/rubik-<version>.gem` from [rubik.gemspec](rubik.gemspec)).

## Testing & Verification

Always run Ruby/Rake through `bundle exec` so `test/test_helper.rb` binds locked `minitest ~> 5.20` rather than Ruby 4.0's default Minitest 6.0.

- **Single test file (fastest loop):** `bundle exec ruby -Ilib -Itest test/unit/test_<subject>.rb`
- **Fast unit suite (excludes 17 `SLOW_UNIT_FILES`):** `bundle exec rake test:fast`
- **Isolated slow unit files:** `bundle exec rake test:slow`
- **Integration suite:** `bundle exec rake test:integration`
- **Default full suite (`test:unit_once` + `test:integration`):** `bundle exec rake`
- **Serial reference suite (hard perf budgets):** `bundle exec rake test`
- **Parallel stable gate (excludes `SLOW_UNIT_FILES` + `TIMING_SENSITIVE_FILES`):** `bundle exec rake test:parallel:stable[4]`
- **Probe a suspected timing flake:** `bundle exec ruby dev/rerun_flaky.rb test/unit/test_<subject>.rb 5`
- **Repo-wide lint (zero offenses required in CI):** `bundle exec rubocop`
- **Regenerate `TOOLS.md` summary table (run after changing tool declarations):** `bundle exec rake tools:doc`
- **Runtime capacity & soak validation:** `bundle exec ruby dev/validate_runtime_capacity.rb` (or `bundle exec rake bench:validation`)

When writing tests, debugging flakes, or updating `SLOW_UNIT_FILES`, read [testing guide](docs/development/testing.md). Use `remove_temp_dir` (Windows `EACCES`-safe) in `teardown` and pass an explicit `root_dir:` (never `Dir.pwd`) to `Supervisor.new` / `Instance.new`.

## Code Style & CI-Enforced Guardrails

- **RuboCop style ([.rubocop.yml](.rubocop.yml)):** `# frozen_string_literal: true`, double-quoted strings, bracket arrays (`["a", "b"]`, `[:a, :b]`), LF line endings, max line length 180.
- **Architectural boundaries (`test/unit/test_architectural_boundaries.rb`):**
  - Keep `orchestrator/`, `runtime/`, `tools/`, and `llm/` free of `require`/`require_relative` back into `repl/`.
  - Read the active shell/runtime via `Rubik::Coeffects::SHELL` rather than `Rubik.current_shell`, `Rubik.runtime_manager`, or `Rubik.runtime` outside the composition root.
  - Reference `Rubik::Runtime::ComponentFiber` directly (never bare `Fiber`, which collides with `::Fiber`).
  - Access `Orchestrator::Loop` state through `Orchestrator::ShellDeps`, and REPL command state through `REPL::CommandContext`.
- **Module line caps (`test/unit/test_module_hygiene.rb`):** Extract cohesive collaborators instead of growing files past CI caps (e.g., `tools/builtins/*.rb` < 400, `orchestrator/*.rb` < 400, `orchestrator/loop.rb` < 500, `config.rb` < 310, `config/defaults.rb` < 290, `repl/shell.rb` < 600).
- **Unified error taxonomy (`test/unit/test_error_taxonomy_hygiene.rb`):** Subclass `Rubik::Error` or `Rubik::StateError` (with `require_relative "../errors"` for standalone loading) rather than subclassing `StandardError` or `ArgumentError` directly unless allowlisted.
- **Logging & attribution:** Emit runtime diagnostics through `Rubik::Log` (`lib/rubik/log.rb`) instead of `Kernel#warn`. When adding/removing tests or classifier YAMLs, keep [ATTRIBUTION.md](ATTRIBUTION.md) accurate (`test_attribution_accuracy.rb`).

## Non-Obvious Repo Gotchas

- **Virtual buffer & Maestro gate:** Model edits (`write_file`, `replace_file_content`) stage in `Buffer::Manager` until `apply_buffer` / `!apply` (disk checks before `apply!` see pre-edit files). With `subagents.maestro_gate: true` (default), the root agent (`maestro` / `agent-0`) rejects `write_file`, `replace_file_content`, `run_command`, `run_tests`, and `manage_task(start)` — delegate code edits and commands to `coder` subagents.
- **Central storage vs worktree:** Store long-horizon artifacts (`goal`, `plan`, `memory`, `wiki`, `review`, `note`) in `rubik://storage` (`~/.rubik/rubikstorage/<project>/`) instead of creating files in the worktree (`storage.absorb_artifacts: true`).
- **Extension SSOT wiring:**
  - *New built-in tool:* add `DECLARATION` + class to `Tools::Catalog::BUILTINS` and `Tools::Registry.build_default`, then run `bundle exec rake tools:doc` (`test_tools_catalog_sync.rb`).
  - *New config key:* add default in `Config::Defaults::DEFAULT_CONFIG`, add a typed spec in `Config::Schema::DEFINITIONS` (so `Config::EnvLoader` coerces `RUBIK_<SECTION>_<KEY>` env strings), and update the first `yaml` fence in [configuration guide](docs/how-to/configuration.md) (`test_config_doc_sync.rb`).
  - *New service:* add a canonical key in `Rubik::Coeffects` and an entry in `REPL::ServiceCatalog` (derives ivars, readers, `CommandContext`, and `provide` wiring).
- **Test isolation (`test/test_helper.rb`):** `RUBIK_TEST=1` disables color, confirmations, `ast.async_warm`, `mcp.async_load`, Vakanüvis (`RUBIK_VAKANUIS_FORCE=1`), and Pruner (`RUBIK_PRUNER_FORCE=1`), and routes `SecretStore` to a temp file backend. Use `snapshot_env`/`restore_env` when touching `ENV`, `File.binwrite` for LF fixtures on Windows, `remove_temp_dir` in `teardown`, and `http_factory:` fakes (never hit live `Net::HTTP`).
- **Cross-platform & Fiber Scheduler:** Terminate child processes with `Rubik::Platform.kill_tree` (not raw `Process.kill`), validate paths with `Buffer::Manager#sanitize_path` or `Platform.resolved_path_under?`, and avoid `IO.select` inside `Rubik::Concurrency.silently` blocks (`Lint/IncompatibleIoSelectWithFiberScheduler`).

## Commits & Pull Requests

Follow [CONTRIBUTING.md](CONTRIBUTING.md): Conventional Commits (`type(scope): imperative summary`, <= 72 chars, lowercase, no trailing period), body explaining *why*, one logical change per commit. CI runs `lint`, `test` (Ubuntu Ruby 3.4/4.0, macOS/Windows Ruby 4.0), `performance` (serial hard budgets), and `runtime-validation`.

---

## Spatiotemporal Composability Protocol (§1–§7)

> Theoretical reference: *"A Programming Paradigm for Spatiotemporal Composability"* (Y. Shi, W. Zhang, T. Cui). Production context implementation: [lib/rubik/runtime/context.rb](lib/rubik/runtime/context.rb) and [lib/rubik/runtime/manager.rb](lib/rubik/runtime/manager.rb).

### 1. Theoretical Pillars & Invariants
- **A. Temporal Composability (Revertible Effects):** Pair every environmental mutation (listeners, timers, routes, child processes, registrations) with an explicit inverse via `ctx.on_dispose` at the point of application. Execute the scoped LIFO accumulator ($\Omega$) on unload/reload (`A(σ) ∼ σ₀`); if activation fails midway, drain partial inverses immediately to restore prior state.
- **B. Spatial Composability (Reactive Coeffects):** Declare dependencies explicitly as coeffects (`provide` / `require`, canonical keys in `Rubik::Coeffects`) rather than querying ambient globals. Treat `false` coeffect values as valid (`nil?` checks existence). Context changes drive dependent fibers through `Activating` (`Pending → Active`), `Deactivating` (`Active → Pending`), or `Neutral`.
- **C. Unified Context Paradigm:** Mediate all side effects and services through an explicit `ctx`. Scope sub-features, experiments, and subagents to `ctx.extend()` so disposing a parent recursively disposes every child.

### 2. Fiber Lifecycle State Machine
`Rubik::Runtime::ComponentFiber` (`lib/rubik/runtime/fiber.rb`) transitions:

| Initial State | Event / Trigger | Target State | Invariant Action |
| :--- | :--- | :--- | :--- |
| **`Unloaded`** | `register(component)` | **`Pending`** | Calculate initial coeffect satisfiability. |
| **`Pending`** | Coeffects Satisfied | **`Active`** | Instantiate fiber (`factory.call(sub_ctx, cfg)`), track inverses in $\Omega$. |
| **`Active`** | Coeffects Lost | **`Pending`** | Drain $\Omega$ in LIFO order; preserve persistent state. |
| **`Active`** | Activation Error | **`Failed`** | Drain partial $\Omega$; isolate failure; restore prior state. |
| **`*`** | Explicit Unload | **`Disposed`** | Full $\Omega$ unwind; remove fiber from registry. |

### 3. Directives for Tool Synthesis & Self-Evolution
1. **Zero-Downtime Tool Swapping:** Register and swap dynamic tools/commands without invalidating conversation history, AST caches, or in-flight tasks.
2. **Deterministic Tool Registration:** Register tool handlers with their unregister inverse on `ctx`; unregister old versions before activating replacements.
3. **Circular Dependency Avoidance:** Topologically sort the coeffect DAG (`Runtime::Manager#reconcile_all`) and isolate cycles to `:failed` without deadlocking independent fibers.
4. **Session Isolation:** Run experimental or synthesized code inside a disposable `ctx.extend()` sub-context (and preflight isolation in `Tools::PreflightRunner`). See [self-evolution guide](docs/explanation/self-evolution.md).

### 4. Implementation Contracts (Ruby)
- **`Rubik::Runtime::Context` (`lib/rubik/runtime/context.rb`):** Thread-safe (`Monitor`), error-isolated LIFO `dispose` (a failing inverse logs and continues draining; `Interrupt`/`SystemExit` defer until the drain finishes), legacy-alias coeffect resolution, one-inverse-per-key `provide` / symmetric `unprovide` (re-providing swaps value without stacking inverses), and `prune_child` on early child disposal so repeated `extend`/`dispose` cycles stay flat.
- **D. Dynamic Registry Pattern (`Driver.register` / `UriResolver`):** Pluggable registries (e.g., `Rubik::Sandbox::Driver.register('firejail', FirejailDriver, ctx: ctx)`) attach their unregister inverse to `ctx` for automatic LIFO cleanup on plugin unload/reload. See [plugin guide](docs/how-to/plugins.md).

```ruby
manager.register_component("analytics", inject: [Rubik::Coeffects::CONFIG]) do |sub_ctx, _cfg|
  cfg = sub_ctx.require(Rubik::Coeffects::CONFIG) # raises CoeffectMissingError if absent; false is valid
  worker = start_worker(cfg)
  sub_ctx.on_dispose { worker.stop }              # inverse paired at point of application (LIFO)
  Rubik::Sandbox::Driver.register("custom", CustomDriver, ctx: sub_ctx)

  scoped = sub_ctx.extend                         # isolated sub-context; prunes from parent on dispose
  scoped.on_dispose { cleanup_temp_state }
  { worker: worker, scoped: scoped }
end
```

### 5. Forbidden Anti-Patterns
- **Detached cleanup hooks:** Registering resources in setup and cleanup in a separate remote teardown — register the inverse next to the effect via `ctx.on_dispose`.
- **Implicit global singletons:** Calling ambient globals instead of injecting declared coeffects through `ctx.require`.
- **Leaked side effects:** Spawning unmanaged `Thread.new`, timers, or child processes outside `ctx` / `Kernel::Init` / `TaskManager`.
- **Destructive process restarts:** Restarting the process for plugin or config changes instead of hot-reconciling via `ctx` / `Runtime::Manager`.
- **Silent failure swallowing:** Rescuing activation or disposal errors without rolling back partial inverses or reporting via `Rubik::Log` / `Dmesg`.

### 6. Code Review & Zero-Restart Checklist
- [ ] **Locality of disposal:** Every external side effect registers an explicit inverse on `ctx`.
- [ ] **Explicit dependencies:** External services are injected via declared coeffects (`ctx.require`).
- [ ] **LIFO unwinding:** Teardown reverses effects in strict reverse chronological order.
- [ ] **Atomic rollback on error:** Mid-activation exceptions cleanly revert all partial mutations.
- [ ] **Sub-context scoping:** Child modules, experiments, and subagents use disposable `ctx.extend()`.
- [ ] **Zero-restart reloading:** Reloading 1,000 epochs leaves $\Omega$ at baseline with zero thread, process, or listener leaks (`dev/soak_lifecycle.rb`).

### 7. Documentation i18n (Drift-Accepting)
Turkish translations live beside their sources as `X.tr.md` and may lag behind the authoritative English document:
- Keep the authoritative-English banner at the top of every `X.tr.md`.
- Leave `TOOLS.md` (generated by `rake tools:doc`) and `CHANGELOG.md` (append-only) untranslated.
- Mirror cheap edits (counts, typos, security-default fixes) into `X.tr.md`; skip structural rewrites rather than deleting a lagging translation.

<!-- gitnexus:start -->
# GitNexus — Code Intelligence

This project is indexed by GitNexus as **rubik** (10410 symbols, 18009 relationships, 327 execution flows).

> Index stale? Run `node .gitnexus/run.cjs analyze --index-only` from the project root — it auto-selects an available runner. No `.gitnexus/run.cjs` yet? Bootstrap with `npx`, `bunx`, or `pnpm dlx` — e.g. `bunx gitnexus@latest analyze` (npm 11 npx crash; #1939).

## Always Do

- **MUST run impact before editing.** Use `impact({target: "symbolName", direction: "upstream"})` or `node .gitnexus/run.cjs impact "symbolName" --direction upstream --repo .`; report callers, processes, and risk. Never substitute grep for graph analysis.
- **MUST analyze graph changes before committing.** Use `detect_changes({scope: "all"})` (MCP) or `node .gitnexus/run.cjs detect-changes --scope all --repo .` (CLI fallback). `partial: true` or `truncated: true` is not a clean check — a zero means unseen, not unaffected; re-run it. For regression review: `detect_changes({scope: "compare", base_ref: "main"})` or `node .gitnexus/run.cjs detect-changes --scope compare --base-ref "main" --repo .`.
- MUST warn on HIGH/CRITICAL `risk` pre-edit; never use `riskSharedAxes` to waive a HIGH/CRITICAL `risk` warning. Compare File/symbol: MCP File omits axes; Graph-RAG expands File.
- **MUST treat `risk: UNKNOWN` as unresolved, not as low.** An empty caller set is not evidence the symbol is unused — it can also mean the callers are not resolvable by the index (plain-object property access, dynamic dispatch, cross-language calls). `impact` pairs `UNKNOWN` with a `riskNote` saying so. Confirm with a text search before treating the symbol as safe to change or delete; do not proceed on the strength of a zero.
- **MUST use `query({search_query: "concept"})` for concepts/flows, `context({name: "symbolName"})` for a named symbol, or `impact` for blast radius, on read-only callers, dependencies, imports, or execution flow.** Graph first; text search only for empty/`UNKNOWN`/literals.
- For security review, `explain({target: "fileOrSymbol"})` lists taint findings (source→sink flows; needs `analyze --pdg`).

## Never Do

- NEVER edit a function, class, or method before MCP/CLI impact analysis.
- NEVER ignore HIGH or CRITICAL risk warnings from impact analysis, and never read `UNKNOWN` as an all-clear — it means the walk could not answer, which is the one verdict that requires confirming by other means.
- NEVER rename symbols with find-and-replace — use `rename` which understands the call graph.
- NEVER commit before MCP/CLI graph change analysis.

## Resources

| Resource | Use for |
| --- | --- |
| `gitnexus://repo/rubik/context` | Codebase overview, check index freshness |
| `gitnexus://repo/rubik/clusters` | All functional areas |
| `gitnexus://repo/rubik/processes` | All execution flows |
| `gitnexus://repo/rubik/process/{name}` | Step-by-step execution trace |

## CLI

| Task | Read this skill file |
| --- | --- |
| Understand architecture / "How does X work?" | `.claude/skills/gitnexus-exploring/SKILL.md` |
| Blast radius / "What breaks if I change X?" | `.claude/skills/gitnexus-impact-analysis/SKILL.md` |
| Trace bugs / "Why is X failing?" | `.claude/skills/gitnexus-debugging/SKILL.md` |
| Rename / extract / split / refactor | `.claude/skills/gitnexus-refactoring/SKILL.md` |
| Tools, resources, schema reference | `.claude/skills/gitnexus-guide/SKILL.md` |
| Index, status, clean, wiki CLI commands | `.claude/skills/gitnexus-cli/SKILL.md` |

<!-- gitnexus:end -->
