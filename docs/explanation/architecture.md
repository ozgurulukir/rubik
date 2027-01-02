# 🏛️ Rubik System Architecture

> **Protocol:** [`AGENTS.md`](../../AGENTS.md) — Spatiotemporal Composability & Self-Evolving Runtimes
> **Related Guides:** [`TOOLS.md`](../../TOOLS.md) · [Self-evolution guide](self-evolution.md) · [Plugin guide](../how-to/plugins.md) · [REPL command reference](../reference/commands.md) · [Configuration guide](../how-to/configuration.md)

---

## 📖 1. System Overview and Design Philosophy

Rubik is a modular autonomous coding harness written in pure Ruby (3.4+), built on the **Spatiotemporal Composability & Self-Evolving Runtime** architecture.

### Core Architectural Principles:
1. **Spatiotemporal Composability (Revertible Effects & Reactive Coeffects):** Every operation in the system is isolated within a spatiotemporal context; every side effect can be atomically reverted through a LIFO ($\Omega$) inverse record.
2. **In-Memory Virtual Buffer First:** When the model writes code, files are never written directly to disk; they are staged in a virtual buffer. This offers zero-risk manipulation, snapshot history, and instant rollback (`!undo`).
3. **Pure-Ruby Cross-Platform Core:** Runs seamlessly on POSIX (Linux, macOS) and Windows 11 environments without any external native dependency.

---

## 🧩 2. Glossary of the 36 Core Domains and Responsibility Matrix

The 32 directory-backed subsystems in this matrix under Rubik's `lib/rubik/` directory, plus top-level core leaves (§2.1) with no directory of their own — originally `coeffects`, `errors`, `log`, `uris`, now also including extracted neutral helpers such as `secret_store.rb`, `redactor.rb`, and `tool_call_id.rb`:

| # | Domain | Module / Class | Responsibility & Role |
| :--- | :--- | :--- | :--- |
| 1 | **`adapter`** | `Rubik::Adapter` | Polyglot adapters for running tests, lints, and formatters (Ruby, Python, Go, Rust, TS, etc.). |
| 2 | **`ast`** | `Rubik::AST` | Hybrid engine of Prism (Ruby) and Tree-Sitter (9 grammars over 12 source extensions), semantic symbol and call graph (`Graph`), persistent JSON disk cache. |
| 3 | **`benchmark`**| `Rubik::Benchmark` | Agent performance and acceptance benchmarking harness. |
| 4 | **`buffer`** | `Rubik::Buffer` | In-memory virtual buffer (`Manager`), snapshot history, LIFO undo, and diff engine. |
| 5 | **`cli`** | `Rubik::CLI` | CLI workspace-trust gate (`WorkspaceTrust`) and `rubik connect` entrypoint (`Connect`): interactive trust prompt on first load of a workspace, with the accepted list persisted to `~/.rubik/trusted_workspaces.yml`. |
| 6 | **`coeffects`** | `Rubik::Coeffects` | Canonical runtime-context coeffect keys (the single source of truth for service key names — `DMESG`, `INIT`, etc.) and the existence-checked `Coeffects.get` accessor. |
| 7 | **`concurrency`** | `Rubik::Concurrency` | Silent concurrency: a pure-stdlib Ruby Fiber Scheduler event loop (`EventLoop` + `Scheduler`) and the `silently`/`map` boundary API — runs existing blocking I/O call sites (Net::HTTP, sleep, Open3 pipe reads/writes, Mutex/CV/Thread#join) concurrently and cooperatively on a single thread WITHOUT changing them (thousands of concurrent I/O operations; not CPU parallelism, due to the GVL). Kill-switch: `RUBIK_FIBER_SCHEDULER=off`. |
| 8 | **`config`** | `Rubik::Config` | Layered YAML configuration (defaults, deep ops, store, schema validation, secret policy). |
| 9 | **`connect`** | `Rubik::Connect` | Interactive provider setup wizard (`!connect` / `rubik connect`), live key/endpoint validation, and cached models.dev catalog lookup. |
| 10 | **`context`** | `Rubik::Context` | Code map (`Index`) and workspace scanning (`Scanner`); git metadata lives in the top-level core leaf `lib/rubik/git_info.rb` (`Rubik::GitInfo`, aliased as `Rubik::Context::GitInfo`). |
| 11 | **`diagnostics`**| `Rubik::Diagnostics` | Elm-style error formatter, `ExecutionFailure` classification, and feedback. |
| 12 | **`errors`** | `Rubik::Error` | Unified exception taxonomy root (`Rubik::Error`, `Rubik::StateError`) shared across subsystems. |
| 13 | **`event_bus`**| `Rubik::EventBus` | Backward-compatible event facade (`Pub/Sub`) over `Rubik::Kernel::Dispatcher`. |
| 14 | **`kernel`** | `Rubik::Kernel` | Kernel telemetry ring (`Dmesg`), deterministic event dispatcher (`Dispatcher`), root supervisor (`Init` - PID 1), unified execution units (`Unit`, `ProcessUnit`, `SubagentUnit`), `Record`, the kworker queue, and the micro-kernel operational backbone. |
| 15 | **`llm`** | `Rubik::LLM` | Provider abstractions (Anthropic, OpenAI, OpenAI-compatible, Ollama), the model router (`Router`), the provider `Registry`, `ProviderResolver` (canonical home; aliased as `Rubik::Orchestrator::ProviderResolver`), and the shared `Client` (streaming, chunk assembly, connection pool). |
| 16 | **`log`** | `Rubik::Log` | Central leveled logging core — the single seam for runtime diagnostics, replacing ad-hoc `Kernel#warn` call sites. |
| 17 | **`lsp`** | `Rubik::LSP` | Language server manager, RFC 8089 URI support, and in-memory live diagnostics. |
| 18 | **`mcp`** | `Rubik::MCP` | Model Context Protocol client: stdio transport, multi-server manager (`Manager`, parallel startup with overlapping boot fan-out), `BaseTool` proxy admission for discovered tools (`ProxyTool`), and zero-residue process teardown via LIFO. |
| 19 | **`orchestrator`**| `Rubik::Orchestrator`| Agent loop (`Loop`; the subagent notification queue lives in the `SubagentNoticeInbox` collaborator — validation, race-safe draining, and the run/continue lifecycle), `ShellDeps` (narrowing facade), `StepExecutor`, `BudgetManager`, `StreamManager`, `ActivityLog`, `ToolCallId` (the single home of the tool-call identity stamp), `Subagent::Supervisor` (a process table modeling the PID-1 supervisor ROLE of Linux init; naming contract — machine plane `agent-0`: parent_id/sender and persistent specs, persona plane `maestro`: text visible to the model; renamed from `init-0` on 2026-10-03 — the old name collided with the Unix `init 0` = halt and the PID-1 `init` training priors; `init-0` is now only an accepted input alias; three-way distinction: `Kernel::Init` is the runtime's true PID 1, `Subagent::Supervisor` is the subagent process-table machinery, and `maestro` is the persona driving them), `Subagent::Instance`, `Subagent::StepRunner`, and `Subagent::TypeRegistry` (shared subagent vocabulary `Notices`/`Budget` and `GoalLedger` live in `subagent_contract`, row 31). Each remaining collaborator also has a single home: `TurnExecutor` (the shared turn spine — response parsing, tool/finish-step execution, `Channel`/`NudgePolicy` policy adapters — serving both `Loop` and `Subagent::StepRunner`), `ToolHistory` (the canonical tool-result history row), `ToolCircuitBreaker` (opt-in consecutive-failure isolation per tool), `ProviderRecovery` (the one home of provider-call recovery policy), `ContinuationManager` (auto-continuation when a response is truncated by `max_output_tokens`), `FinishMessageSelector` (final user-facing message selection), `LspFeedback` (live LSP buffer-diagnostic feedback), `MaestroGate` (the persona-plane gate blocking write/run tools for `maestro`-persona agents), `GoalState`/`GoalWait` (goal-loop lifecycle with implicit wait and the premature-completion guard), and `AutoApply` (the `buffer.auto_apply` policy owner). |
| 20 | **`platform`** | `Rubik::Platform` | Cross-platform helpers (`PATHEXT`, `which`, `kill_tree`, `path_under?`). |
| 21 | **`plugin`** | `Rubik::Plugin` | Drop-in plugin storage (`Storage`), the `Rubik.plugin` DSL, and `$LOAD_PATH` refcounting. |
| 22 | **`prompt`** | `Rubik::Prompt` | System prompt builders (`ContextBuilder`), `<operational_rules>` (Rules 1-8, High-SNR), dynamic XML tags (`<subagents>`, `<workspace_status>`, `<buffer_status>`), and conversation compaction (`ContextCompactor`/`EmergencyCompactor`). |
| 23 | **`repair`** | `Rubik::Repair` | Self-healing runtime loops and diagnostics-driven repair. |
| 24 | **`repl`** | `Rubik::REPL` | Interactive shell (`Shell`), 15 command modules (`system`, `buffer`, `session`, `workspace`, `lsp`, `agent`, `connect`, `plugins`, `mcp`, `skills`, `tasks`, `subagents`, `storage`, `pruner`, `dmesg`), presentation layer, hosts the semi-deterministic ROOT conversation-window pruner (`repl/pruner/`, default ON via `subagents.pruner.*`), and `ServiceCatalog` (service definition catalog: a new service = a Coeffects key + a single catalog entry; Parts members, ivars, readers, and provide lines are all derived from the entry). |
| 25 | **`runtime`** | `Rubik::Runtime` | Spatiotemporal `Context`, the `Fiber` (`ComponentFiber`) state machine, the LIFO $\Omega$ accumulator, topological fiber reconciliation (`topological_sort_fibers`), pure context disposal (headless teardown) — also embeddable standalone via `require "rubik/runtime/kernel"` — plus `OverlayStorage`, `TaskManager` (`RingBuffer` & async processes), `ServiceDefinition` (service-declaration value-object lexicon). |
| 26 | **`sandbox`** | `Rubik::Sandbox` | Safe Execution (always active), pluggable OS sandboxes (built-in drivers `bubblewrap`, `docker`, `podman` plus the plain `process` driver, with a docker→podman availability fallback), and a dynamic registry (`Driver.register`) that plugins extend at runtime — e.g. a firejail driver (see AGENTS.md §4.D). |
| 27 | **`security`** | `Rubik::Security` | Security guard (`Guard`), Tree-Sitter AST command classifier (200 CLI YAML, Bash/Pwsh), pipeline poisoning, and critical-path blockers. |
| 28 | **`session`** | `Rubik::Session` | Session recorder (`Recorder`), `Replayer`/`Manager`, JSONL logging, and `rubik -c` resumption. |
| 29 | **`skills`** | `Rubik::Skills` | Agent Skills infrastructure (agentskills.io): `SKILL.md` discovery and frontmatter validation (`Frontmatter`, `Validator`), project/user-scoped registry (`Registry`), shadowing reports, and the `skill_manager` coeffect lifecycle (`Manager`). |
| 30 | **`storage`** | `Rubik::Storage` | The `rubik://storage` file-system database (`Store`, type.row.hash16 identities), the URI read/write router (`UriReader`, `Render`), the transcript auto-indexer, and the deterministic plane of the Vakanüvis chronicler (`vakanuvis/`: `Harness`, `AnnalWriter`, `MemorySteward`, `WikiSkeleton`, `DistillGate`, `Vocabulary` (the ref-grammar and tag/status lexicon SSOT); the LLM distiller is born from the `vakanuvis` type in `Subagent::TypeRegistry`). |
| 31 | **`subagent_contract`** | `Rubik::SubagentContract` | Shared leaf subagent vocabulary (`AdmissionPolicy`, `ProfileContract`, `ConversationId`, `Budget`, `Notices`, `Narration`, `ModelTiers`, `SpecNormalizer`) and the structured goal-loop `GoalLedger` library (`Patch`, `Schema`, `Validator`, `Ledger`, `Verifier`, `DriftNote`, `ObservationProjection`), consumed by `tools`, `orchestrator`, and `repl` without pulling in `orchestrator`. |
| 32 | **`text`** | `Rubik::Text` | Shared leaf text utilities (`Truncator`, `FuzzyMatcher`, `FullTextPointer`, `LSPSeverity`, `ContentBlocks`, `MessageShapes`, `ConversationRows`, `TokenEstimator`, `MessageSanitizer`, `HistoryWindow`, `InputBudget`), consumed across tools, storage, llm, prompt, session, orchestrator, subagent_contract, transcript, and REPL. There is no single `lib/rubik/text.rb` aggregator: callers `require` individual files in `lib/rubik/text/` directly. |
| 33 | **`tools`** | `Rubik::Tools` | 37 built-in tools (plus the dynamic `skill` proxy), the tool registry (`Registry`), Elm-style router error formatting, and `Services` (the tool layer's triple-chain resolution view: kwarg → coeffect → fresh; standalone installation remains fail-closed). |
| 34 | **`transcript`** | `Rubik::Transcript` | Shared leaf subagent transcript & result helpers (`Paging`, `TranscriptFormatter`, `TranscriptReader`, `ResultArchive`), consumed by `orchestrator` and `tools`. |
| 35 | **`ui`** | `Rubik::UI` | TUI layer, live spinner, statusline, diff colorizer, and markdown renderer. |
| 36 | **`uris`** | `Rubik::Uris` | The single home of the `rubik://` virtual URI grammar and its three schemas (`storage` = FS-DB, `goal`, `subagent`), consumed by the tools `UriResolver` dispatch seam. |

### 2.1 Component Dependency Rules

Cross-component `require` edges under `lib/rubik/` are enforced as an acyclic directed graph (DAG) by [`test/unit/test_component_boundaries.rb`](../../test/unit/test_component_boundaries.rb) (`ALLOWED_EDGES`, `test_component_graph_is_acyclic`, `test_runtime_kernel_only_requires_core`, `test_core_leaves_only_require_core_or_platform`) alongside the lightweight-entrypoint load-footprint guards in [`test/unit/test_lightweight_entrypoints.rb`](../../test/unit/test_lightweight_entrypoints.rb), [`test/unit/test_runtime_kernel.rb`](../../test/unit/test_runtime_kernel.rb), and [`test/unit/test_buffer_isolation.rb`](../../test/unit/test_buffer_isolation.rb).

- **Core leaf** (top-level `lib/rubik/*.rb` with no matching component directory, e.g. `coeffects.rb`, `errors.rb`, `log.rb`, `uris.rb`, `secret_store.rb`, `secret_policy.rb`): exempt from `ALLOWED_EDGES` cross-component edge tracking, may require only other core leaves or `platform`, and must never depend upward on higher subsystems; enforced by `test_core_leaves_only_require_core_or_platform`.
- **Component leaf** (directory with minimal or zero upward edges, e.g. `platform`, `text`, `subagent_contract`, `transcript`, `concurrency`): shared contracts or utilities consumed by multiple layers without pulling in `orchestrator`, `tools`, or `repl`.
- **Composition root & high-level orchestrators** (`repl`, `orchestrator`, `tools`): wire subsystems together; `orchestrator/`, `runtime/`, `tools/`, and `llm/` must never `require` back into `repl/`.

**Where new code belongs:**
1. *Shared neutral helper with no upward deps* → add to a core leaf or an existing component leaf (`platform`, `text`, etc.).
2. *Feature-specific leaf library or cross-layer contract* → create a new component leaf directory with its own `ALLOWED_EDGES` row (if it requires other components) and, when embeddable, a lightweight entrypoint in `test_lightweight_entrypoints.rb`.
3. *UI, shell, or cross-subsystem composition wiring* → inject via coeffects/services (`Rubik::Coeffects` + `REPL::ServiceCatalog`) instead of adding a static `require` edge.

**Updating `ALLOWED_EDGES`:** Adding or removing a cross-component `require` fails `test_component_boundaries.rb` until `ALLOWED_EDGES` is intentionally updated in the same PR (stale entries fail too). Verify with:

```bash
bundle exec ruby -Ilib -Itest test/unit/test_component_boundaries.rb
bundle exec ruby -Ilib -Itest test/unit/test_lightweight_entrypoints.rb
```

See the [testing guide](../development/testing.md) for the full verification matrix.

**Deliberate residual edges:**
- `orchestrator -> tools`, `orchestrator -> prompt`: the agent loop dispatches built-in/custom tools and assembles system prompts.
- `repl` fan-out: top-level composition root wiring the interactive shell and command modules.
- `llm -> config`: provider registry and model-spec resolution.

#### Compatibility shims

When neutral helpers or leaf contracts are extracted out of higher subsystems into core leaves (`lib/rubik/*.rb`) or component leaves (`text/`, `subagent_contract/`, `transcript/`), thin compatibility shims remain at the legacy paths so external embedders and existing tests keep working:

| Canonical home | Canonical constant | Compatibility shim path(s) | Legacy alias(es) |
| :--- | :--- | :--- | :--- |
| `lib/rubik/git_info.rb` | `Rubik::GitInfo` | `lib/rubik/context/git_info.rb` (and `lib/rubik/context.rb`) | `Rubik::Context::GitInfo` |
| `lib/rubik/path_validator.rb` | `Rubik::PathValidator` | `lib/rubik/buffer/path_validator.rb` | `Rubik::Buffer::PathValidator` |
| `lib/rubik/provider_key.rb` | `Rubik::ProviderKey` | `lib/rubik/config/provider_key.rb`, `lib/rubik/llm/provider_key.rb` | `Rubik::Config::ProviderKey`, `Rubik::LLM::ProviderKey` |
| `lib/rubik/redactor.rb` | `Rubik::Redactor` | `lib/rubik/security/redactor.rb` | `Rubik::Security::Redactor` |
| `lib/rubik/repo_context_reader.rb` | `Rubik::RepoContextReader` | `lib/rubik/context/repo_context_reader.rb` | `Rubik::Context::RepoContextReader` |
| `lib/rubik/shell_resolver.rb` | `Rubik::ShellResolver` | `lib/rubik/sandbox/shell_resolver.rb` | `Rubik::Sandbox::ShellResolver` |
| `lib/rubik/tool_call_id.rb` | `Rubik::ToolCallId` | `lib/rubik/config/tool_call_id.rb`, `lib/rubik/llm/tool_call_id.rb` | `Rubik::Config::ToolCallId`, `Rubik::LLM::ToolCallId` |
| `lib/rubik/tool_output.rb` | `Rubik::ToolOutput` | `lib/rubik/tools/output.rb` | `Rubik::Tools::ToolOutput` |
| `lib/rubik/text/history_window.rb` | `Rubik::Text::HistoryWindow` | `lib/rubik/llm/history_window.rb` | `Rubik::LLM::HistoryWindow` |
| `lib/rubik/text/input_budget.rb` | `Rubik::Text::InputBudget` | `lib/rubik/llm/input_budget.rb` | `Rubik::LLM::InputBudget` |
| `lib/rubik/text/message_sanitizer.rb` | `Rubik::Text::MessageSanitizer` | `lib/rubik/llm/message_sanitizer.rb` | `Rubik::LLM::MessageSanitizer` |
| `lib/rubik/text/token_estimator.rb` | `Rubik::Text::TokenEstimator` | `lib/rubik/llm/token_estimator.rb` | `Rubik::LLM::TokenEstimator` |
| `lib/rubik/text/message_shapes.rb`, `lib/rubik/text/conversation_rows.rb` | `Rubik::Text::MessageShapes`, `Rubik::Text::ConversationRows` | `lib/rubik/llm.rb` (constant re-exports) | `Rubik::LLM::MessageShapes`, `Rubik::LLM::ConversationRows` |
| `lib/rubik/text/truncator.rb`, `lib/rubik/text/fuzzy_matcher.rb` | `Rubik::Text::Truncator`, `Rubik::Text::FuzzyMatcher` | `lib/rubik/tools.rb` (constant re-exports) | `Rubik::Tools::Truncator`, `Rubik::Tools::FuzzyMatcher` |
| `lib/rubik/llm/provider_resolver.rb` | `Rubik::LLM::ProviderResolver` | `lib/rubik/orchestrator/provider_resolver.rb` | `Rubik::Orchestrator::ProviderResolver` |
| `lib/rubik/subagent_contract/goal_ledger.rb` | `Rubik::SubagentContract::GoalLedger` | `lib/rubik/orchestrator/goal_ledger.rb` | `Rubik::Orchestrator::GoalLedger` |
| `lib/rubik/subagent_contract/*.rb` | `Rubik::SubagentContract::{AdmissionPolicy,Budget,ConversationId,ModelTiers,Narration,Notices,ProfileContract,ProfileValidationError,SpecNormalizer}` | `lib/rubik/orchestrator/subagent/{admission_policy,budget,conversation_id,model_tiers,narration,notices,profile_contract,spec_normalizer}.rb` | `Rubik::Orchestrator::Subagent::*` |
| `lib/rubik/transcript/*.rb` | `Rubik::Transcript::{Paging,ResultArchive,TranscriptFormatter,TranscriptReader}` | `lib/rubik/orchestrator/subagent/{paging,result_archive,transcript_formatter,transcript_reader}.rb` | `Rubik::Orchestrator::Subagent::*` |

- **Internal usage rule:** New internal code under `lib/rubik/` must `require` and reference the **canonical home** directly; compatibility shims exist solely for external callers and existing tests.
- **Deprecation & removal policy:** Compatibility shims remain in place indefinitely until a documented breaking major release. Aliases are never silently dropped in minor or patch releases.

---

## 🏗️ 3. System Assembly Line (`Composition.build`) and Data Flow

Rubik brings up all of these subsystems in deterministic order in the `Composition.build` assembly layer:

```mermaid
flowchart TD
    User(["User / Terminal"]) -->|Input| Shell["Rubik::REPL::Shell"]
    Shell -->|Build & Wire| Comp["Rubik::REPL::Composition.build"]
    Comp --> RM["Rubik::Runtime::Manager<br/>Coeffects & Fibers"]

    Shell -->|Task| Loop["Rubik::Orchestrator::Loop"]
    Loop -->|Prompt| LLM["Rubik::LLM::Router / Provider"]
    LLM -->|Tool Call| StepExec["Rubik::Orchestrator::StepExecutor"]

    StepExec --> Tools["Rubik::Tools::Registry<br/>37 Built-in + Skill Proxy + Custom Tools"]
    Tools -->|File Operations| Buffer["Rubik::Buffer::Manager"]
    Tools -->|Syntax/Type Checks| LSP["Rubik::LSP::Manager"]
    Tools -->|Shell/Test Execution| Sandbox["Rubik::Sandbox::Runner"]
    Tools -->|Self-Evolution| Overlay["Rubik::Runtime::OverlayStorage"]

    Buffer -->|Live Feedback| UI["Rubik::UI::Renderer & Statusline"]
    LSP -->|Diagnostics Notice| Loop
    StepExec -->|Step Output| UI
    UI -->|Render| User
```

### 3.1 Per-Service Injection-Path Inventory (`ServiceCatalog`)

`Rubik::REPL::ServiceCatalog` (`lib/rubik/repl/service_catalog.rb`) is the single source of truth for both `Composition.build` construction order and Phase 2 `wire_runtime_context` coeffect publication. Services arrive at consumers through one of four paths:

- **Constructor-only:** Built in `Composition` (or derived as a config input) and passed via `Parts` / `Shell` ivars or constructor kwargs; never published as a runtime coeffect.
- **Both (constructor + coeffect):** Constructed in `Composition`, injected into `Shell` (and collaborating constructors), and also published into `Runtime::Context` under a canonical `Rubik::Coeffects::*` key so dynamic tools, plugins, and fibers resolve the live session instance (tools use the `Tools::Services` triple chain: explicit override → coeffect → fail-closed fresh default).
- **Both (lifecycle-bound):** Same as above, plus either a root `ctx.on_dispose` teardown hook (`after_inject`) or deferred Phase 4 service-fiber publication (`ASTService` / `IndexService`).
- **Coeffect-only / Coeffect-delivered:** Not stored as a `Shell` ivar; published into `Runtime::Context` from `Parts`, `self`, or a wire-time builder.

| Service (`ServiceCatalog`) | Coeffect Key (`Rubik::Coeffects`) | Injection Path | Notes |
| :--- | :--- | :--- | :--- |
| `config` | `CONFIG` (`"config"`) | Both (constructor + coeffect) | Layered YAML config; `Shell` ivar/reader + Phase 2 provide |
| `dmesg` | `DMESG` (`"dmesg"`) | Both (constructor + coeffect) | Kernel telemetry ring; also in `Tools::Services` triple chain |
| `dispatcher` | `DISPATCHER` (`"dispatcher"`) | Both (lifecycle-bound) | Registers `ctx.on_dispose { dispatcher.stop }` in `after_inject` |
| `event_bus` | `EVENTS` (`"events"`) | Both (constructor + coeffect) | Facade over `dispatcher`; wires `config.event_bus=` in `after_build` |
| `extra_roots` | `—` | Constructor-only (config input) | `Parts` member only (`input: true`); no `Shell` ivar/reader |
| `allowed_ext_dirs` | `—` | Constructor-only (config input) | `Parts` member only (`input: true`); no `Shell` ivar/reader |
| `allow_ext_writes` | `—` | Constructor-only (config input) | `Parts` member only (`input: true`); no `Shell` ivar/reader |
| `scratch_root` | `—` | Constructor-only (config input) | `Parts` member only (`input: true`); attached to buffer & sandbox |
| `guard` | `GUARD` (`"guard"`) | Both (constructor + coeffect) | Shared security guard; built before all consumers; `Tools::Services` |
| `buffer_manager` | `BUFFER_MANAGER` (`"buffer_manager"`) | Both (constructor + coeffect) | Virtual buffer; `after_inject` applies extra roots on injected override |
| `snapshot_store` | `SNAPSHOT_STORE` (`"snapshot_store"`) | Both (constructor + coeffect) | Crash-durable apply & undo snapshots; Phase 2 provide |
| `cache_store` | `—` | Constructor-only | Passed to `ast_graph.load_from_cache` and `Runtime::ASTService` |
| `ast_graph` | `AST_GRAPH` (`"ast_graph"`) | Both (Phase 4 lifecycle-bound) | `Shell` ivar/reader; provided by `Runtime::ASTService` in Phase 4; `Tools::Services` |
| `context_index` | `CONTEXT_INDEX` (`"context_index"`) | Both (Phase 4 lifecycle-bound) | `Shell` ivar/reader; provided by `Runtime::IndexService` in Phase 4; `Tools::Services` |
| `recorder` | `—` | Constructor-only | Session JSONL recorder; `Shell` ivar/reader only |
| `adapter_registry` | `ADAPTER_REGISTRY` (`"adapter_registry"`) | Both (constructor + coeffect) | Language adapter registry; also in `Tools::Services` triple chain |
| `llm_registry` | `—` | Constructor-only | Provider registry; injected into `router` and `Shell` ivar/reader |
| `router` | `ROUTER` (`"router"`) | Both (constructor + coeffect) | Model router; `Shell` ivar/reader + Phase 2 provide |
| `runtime_manager` | `—` | Constructor-only | Owns root `Runtime::Context`; passed by constructor injection, never as a coeffect |
| `overlay_storage` | `—` | Constructor-only | Runtime overlay storage; `Shell` ivar/reader only |
| `lsp_manager` | `LSP_MANAGER` (`"lsp_manager"`) | Both (lifecycle-bound) | Optional; registers `ctx.on_dispose { lsp&.stop_all }` in `after_inject` |
| `mcp_manager` | `MCP_MANAGER` (`"mcp_manager"`) | Both (lifecycle-bound) | Optional; registers `ctx.on_dispose { mcp&.stop_all }` in `after_inject` |
| `skill_manager` | `SKILL_MANAGER` (`"skill_manager"`) | Both (constructor + coeffect) | Optional; `Shell` ivar/reader + Phase 2 provide |
| `sandbox_runner` | `SANDBOX_RUNNER` (`"sandbox"`) | Both (constructor + coeffect) | Short coeffect key `"sandbox"`; also in `Tools::Services` triple chain |
| `plugin_manager` | `PLUGIN_MANAGER` (`"plugin_manager"`) | Both (constructor + coeffect) | `Shell` ivar (`reader: false`) + Phase 2 provide |
| `plugin_storage` | `PLUGIN_STORAGE` (`"plugin_storage"`) | Coeffect-delivered (from `Parts`) | No `Shell` ivar (`assign_ivar: false`); published from `Parts` at Phase 2 |
| `task_manager` | `TASK_MANAGER` (`"task_manager"`) | Both (constructor + coeffect) | Optional; also in `Tools::Services` triple chain |
| `subagent_supervisor` | `SUBAGENT_SUPERVISOR` (`"subagent_supervisor"`) | Both (constructor + coeffect) | Optional; also in `Tools::Services` triple chain |
| `init` | `INIT` (`"init"`) | Both (lifecycle-bound) | PID-1 supervisor; `after_inject` wires `on_dispose { init.stop }` & `init=` |
| `shell` | `SHELL` (`"shell"`) | Coeffect-only (wire-time) | Never built by `Composition` (`parts_member: false`); `Shell` publishes `self` |
| `ui_dialog` | `UI_DIALOG` (`"ui_dialog"`) | Coeffect-only (wire-time) | Built from `Shell` at Phase 2 (`provide_from: :wire`); unsatisfied headless |

> Kept in sync with `Rubik::REPL::ServiceCatalog::ENTRIES` by [`test/unit/test_architecture_service_table_sync.rb`](../../test/unit/test_architecture_service_table_sync.rb).

---

## 🛡️ 4. Design Invariants

1. **Buffer Guarantee (Buffer Invariant):** All code changes made by the model are never written directly to disk; they are held in the `Buffer::Manager` virtual layer and flushed to disk only through the `apply_buffer` (`!apply`) operation.
   - **Crash-durable apply coverage (issues #811/#825/#828):** `apply!` is crash-durable only through the manager's `snapshot_store`. REPL and embedded-shell managers get their store attached by `ServiceCatalog`; subagent branch managers get a scoped per-instance store under `~/.rubik/snapshots/<project-slug>/branches/<instance-id>` (built by `Supervisor#branch_or_inherit_buffer`). Both take a forced pre-apply snapshot and write an `ApplyIntentLog`, so a hard crash mid-apply is replayed to a consistent state by `SnapshotStore#recover_interrupted_apply` on the next boot. A store that fails to construct — and a fully headless manager built with no store at all — degrades to plain atomic per-file writes with no restore point and no recovery log; headless embedders who want crash recovery must attach one themselves (`manager.snapshot_store = Rubik::Buffer::SnapshotStore.new(storage_dir: ...)`).
2. **LIFO Inverse Guarantee ($\Omega$):** Every tool (`synthesize_tool`), adapter (`Adapter::Registry`), or service registration (`ctx.provide`) produced at runtime is cleaned up in reverse order when its lifecycle ends.
3. **Cross-Platform Transparency:** File paths, process-tree termination (`kill_tree`), and shell invocations are handled transparently per platform.
4. **Falsy-Safe Coeffect Semantics:** `false` coeffect values are legitimate dependency inputs (`sandbox: false`, `dry_run: false`). `Context#require`, `Context#get`, and `Coeffects.get` perform the existence check via `nil?`.
5. **Container and Process Isolation Integrity:** The Docker sandbox driver protects the host with least privilege (`--read-only`, `--cap-drop ALL`, `--security-opt no-new-privileges`); on timeout, the container (`docker rm -f`) and the process tree (`kill_tree`) are cleaned up deterministically.

---

## 💎 5. Pure-Ruby & Zero-Native-Dependency Architecture

Rubik is designed to run with zero setup on Windows, macOS, and Linux **without requiring an external C compiler (GCC, Clang, MSVC) or a C-extension build step**:
- **Ruby AST:** Uses the official **Prism** parser that ships built-in with Ruby 3.4+ (the project floor); there is no external native gem dependency.
- **Polyglot Tree-Sitter AST & Hybrid Semantic Engine:** Performs full syntax-tree parsing for Python, Go, Rust, TypeScript, TSX, JavaScript/JSX, C, C++, and Zig (9 tree-sitter grammars over 12 source extensions) through C/Rust-cored grammars compiled via `tree_sitter_language_pack`; it is resilient to brace traps inside comments/strings and to modern language patterns. It runs on a fail-safe graceful fallback architecture that silently reverts to the legacy regex extractors (`FallbackCleaner`) when the network or the library is unavailable. The shared C/C++ walker covers includes, typedefs, struct/union/class specifiers (nested types qualify as `Outer::Inner`), in-class member definitions and declarations (`Class#method`), namespaces (`app::Widget#run`), out-of-line definitions, constructors/destructors/operators, and unwrapped templates; macro bodies and free-function prototypes outside a class are out of scope. Every extraction returns a structured status (`Extractor.extract_result`: `:ok` / `:partial` / `:failed` / `:unavailable` + source), so a crashed parse is never confused with an empty file — and a failed re-index keeps the file's previously indexed symbols (with a log line) instead of silently deleting them.
- **Language Server Support (LSP):** For advanced type and semantic analysis, rather than external native compilation it connects over RFC 8089-compliant JSON-RPC to standard language servers installed on the system (`gopls`, `rust-analyzer`, `solargraph`, `pyright`, etc.).
- **Safe Command AST (Safe Execution):** Before executing Bash and PowerShell commands, it resolves them at the AST level using the `tree_sitter` gem and compiled grammars; structured rules for 200 CLI tools catch pipeline poisoning, root-directory writes, and dangerous flags; on failure, a fail-safe regex fallback kicks in.

---

## 🔒 6. Concurrency (Thread-Safety) and Circuit Breaker

- **Re-entrant Buffer Synchronization:** `Buffer::Manager` is protected by a `Monitor` against concurrent background AST indexing and multi-fiber access.
- **Kernel Ring Buffer Concurrency:** `Rubik::Kernel::Dmesg` operates thread-safe via a `Monitor` across multiple background threads (kworker, subagents, LLM streams) and reader fibers.
- **Kernel Init & Unit Concurrency:** `Rubik::Kernel::Init` and `Rubik::Kernel::Unit` are protected by a `Monitor` for unit state transitions and LIFO shutdown.
- **Topological Fiber and Context Concurrency:** `Rubik::Runtime::Manager` and `Rubik::Runtime::Context` use a re-entrant `Monitor` to provide multi-thread-safe reconciliation (`reconcile_all`), deadlock-free topological sorting, and signal-safe (Interrupt/SystemExit) LIFO disposal.
- **TerminalGuard and Reline Screen Protection:** While asynchronous kworker and background unit notifications are printed to the console, `Rubik::REPL::TerminalGuard` keeps the user's in-progress Reline line thread-safe using a `Monitor`, ANSI line clearing (`\r\e[2K`), and `Reline.redisplay`.
- **Silent Concurrency Boundary (`Rubik::Concurrency.silently`/`.map`):** On top of the Fiber Scheduler event loop, I/O code that merely looks blocking runs concurrently with zero syntax changes at the call site. It is I/O-only concurrency (CPU work stays serial under the GVL); regular-file reads are not parked (they run serially, harmlessly); the boundaries are documented at the top of `lib/rubik/concurrency.rb`. Error policy is raise-after-drain: a body error wins; otherwise the lowest birth-order fiber error is raised and siblings are logged (never swallowed). Scheduler installation is revertible (`Fiber.set_scheduler(nil)` inside `ensure`). **Production adoption:** `Rubik::Concurrency.map` is the active production I/O fan-out path (starting with parallel MCP server boot handshakes in `lib/rubik/mcp/boot_run.rb`), guarded by `test/unit/test_concurrency_adoption_guard.rb` so production call sites cannot silently drop to zero.

---

## 📡 7. Kernel Telemetry and Event Architecture (`Rubik::Kernel`)

### 7.1 Kernel Telemetry and Event Ring (`Rubik::Kernel::Dmesg`)

System-wide asynchronous events, subagent notifications, HTTP/LLM errors, and micro-kernel diagnostics are collected in the central `Rubik::Kernel::Dmesg` ring:
- **Monotonic Continuity:** A strictly increasing 64-bit sequence number (`seq`) and a process clock (`uptime`) based on `Process::CLOCK_MONOTONIC`. Unaffected by wall-clock (NTP) drift.
- **Zero Memory Leakage (Bounded Memory):** A pre-allocated circular array of a fixed 2048 entries (`Array.new(capacity)`). Old entries are overwritten in $\mathcal{O}(1)$ time complexity, and the memory footprint stays constant for the entire session.
- **Concurrency Protection:** With `Monitor`-based re-entrant thread-safety, concurrent `log` and `tail` calls from multiple fibers and background threads are fully safeguarded.
- **Coeffects & Tool Integration:** Injected into the `Runtime::Context` via `Rubik::Coeffects::DMESG` (`ctx.provide(:dmesg, dmesg)`, `ctx.require(:dmesg)`). Fully bidirectional accessibility is provided through the `!dmesg` operator command in the REPL and, for the LLM, the `:read`-risk `dmesg` built-in tool.

### 7.2 Deterministic Event Dispatcher and kworker Queue (`Rubik::Kernel::Dispatcher`)

`Rubik::Kernel::Dispatcher` is the FIFO thread that provides deterministic delivery of asynchronous events in the micro-kernel architecture:
- **kworker Background Queue:** Events are enqueued onto a `Thread::Queue` and consumed on a single lane by the dedicated `rubik-kworker` daemon thread (`process_queue`).
- **Non-blocking Event Posting:** The `post(event_name, payload, ...)` call returns in $\mathcal{O}(1)$ time; the calling thread or the REPL loop is never blocked.
- **Deterministic Single-Lane (FIFO) Dispatch:** Events are ordered in the sequence they were published. Events sent by concurrent producers are delivered to subscribers deterministically on the kworker lane.
- **Automatic Dmesg Telemetry:** Every dispatched event is concurrently and automatically recorded into the Dmesg ring with an `event:<event_name>` message, along with subsystem, severity, and extra data attributes.
- **Subscriber Fault Isolation:** An exception (`StandardError`) raised by a subscriber is caught and recorded as an error in Dmesg and the logging system. The worker thread does not crash, and other subscribers and subsequent events continue to be processed without interruption.
- **LIFO Lifecycle and Cleanup:** The `sync_drain(timeout)` mechanism synchronizes the draining of queued events. The `subscribe(event, context: ctx)` call registers automatic unsubscription via `context.on_dispose`; `ServiceCatalog` in turn ensures LIFO-conformant cleanup at session close via `runtime_manager.context.on_dispose { dispatcher.stop }`.
- **EventBus Backward-Compatibility Bridge:** `Rubik::EventBus` is configured as a thin facade over the `Dispatcher`. Its `emit` method preserves 100% of the legacy synchronous expectations via a `post` + `sync_drain` call.

### 7.3 Unified Kernel Execution Units (`Rubik::Kernel::Unit`)

The state and resource management of background commands (`TaskManager::Task`), autonomous subagents (`Subagent::Instance`), and kernel services is unified under the `Rubik::Kernel::Unit` base class:
- **Deterministic State Graph:** Units are governed by an 8-state (`:pending`, `:active`, `:paused_error`, `:waiting_budget`, `:budget_exhausted`, `:completed`, `:failed`, `:reaped`) finite state machine (FSM). State transitions occur atomically (`Monitor`) through `transition_to!`.
- **Terminal State Isolation:** A unit that reaches the `:reaped` state can never transition to any other state; units in the `:completed` and `:failed` states can only become `:reaped` through the garbage-collection (reap) step.
- **Automatic Kernel Telemetry:** On every state transition, a `unit:<id> state transition <from> -> <to>` diagnostic entry is written to the Dmesg ring, and a `:unit_state_changed` asynchronous event is posted to the Dispatcher queue.
- **Subclass Wrappers:**
  - `Rubik::Kernel::ProcessUnit`: Wraps `TaskManager` tasks; bridges termination (`kill`) and state synchronization (`sync_state!`) with background OS processes.
  - `Rubik::Kernel::SubagentUnit`: Wraps `Subagent::Instance` executors; manages the pause (`paused_error`, `waiting_budget`, `budget_exhausted`) and resume (`resume`) cycles on budget/error conditions.

### 7.4 Root Supervisor Lifecycle and Zombie Process Reaping (`Rubik::Kernel::Init` - PID 1)

`Rubik::Kernel::Init` is the topmost lifecycle supervisor of the Rubik runtime, analogous to the PID 1 `init`/`systemd` process in operating systems:
- **Single Source of Truth (SSOT):** All processes (`ProcessUnit`) and subagents (`SubagentUnit`) in the runtime are registered (`register`) with the `Init` supervisor the moment they start.
- **LIFO Shutdown Guarantee (AGENTS.md §1.A/B):** When the session ends or `kill_all` / `stop` is called, units are terminated in exactly the reverse chronological order of their registration (LIFO - Last In First Out). Parent units never shut down before their children; this prevents resource leaks and half-finished background operations.
- **Zombie Process Reaping (`reap_dead_units!`):** The allocated disposable sub-contexts (`ctx.extend`) of units that have reached a terminal state (`:completed`, `:failed`) are safely destroyed (`safely_dispose_context`), and the unit is moved to the `:reaped` state.
- **Context and Coeffect Integration:** Injected into the `Runtime::Context` under the `Rubik::Coeffects::INIT` key (`ctx.provide(:init, init)`, `ctx.require(:init)`). When the root context closes (`ctx.on_dispose`), the `Init` supervisor is triggered automatically and destroys all child units in LIFO order.

### 7.5 Spatiotemporal Pure Context Disposal (Headless Teardown) and Topological Fiber Reconciliation

Rubik's spatiotemporal runtime (`Rubik::Runtime`) and service catalog (`Rubik::REPL::ServiceCatalog`) offer a lifecycle that is independent of the REPL shell, pure context-driven, and deterministic:

- **Pure Context Disposal (Headless Context Disposal):** In standalone scripts, tests, or headless daemon mode where no REPL/Shell instance exists, a single `runtime_manager.context.dispose` call atomically stops all background LSP language servers (`lsp_manager.stop_all`), MCP external server processes (`mcp_manager.stop_all`), the Dispatcher kworker thread (`dispatcher.stop`), and the Init supervisor (`init.stop`) under the LIFO ($\Omega$) inverse guarantee.
  - This wiring is established through the `after_inject` hooks in the `ServiceCatalog` definitions via `values[:runtime_manager]&.context&.on_dispose`.
  - A `Shell#stop` call executed after context disposal remains idempotent and safe (a no-op); duplicate shutdown of child processes is silently tolerated.
- **Topological Fiber Reconciliation (`Manager#reconcile_all`):**
  - When activating registered components (`ComponentFiber`), the `Runtime::Manager` does not rely on random or hash order; it sorts them topologically according to the directed acyclic dependency graph (DAG - Directed Acyclic Graph) of the services components provide (`provides:`, the fiber name) and consume (`inject:`, `requires:`) (`topological_sort_fibers`, Kahn's algorithm).
  - Root services and independent components are activated first, and dependent consumer components afterward. This prevents unnecessary intermediate deactivate/reactivate churn.
- **Cycle Isolation & Deadlock Freedom:**
  - When a mutual cyclic dependency (`A -> B -> A`) is detected, the system does not deadlock. Fibers caught in the cycle are isolated via `handle_fiber_cycle`, moved to the `:failed` state, and a runtime warning is emitted. The lifecycle of independent fibers continues uninterrupted.
- **Dmesg Context Disposal Telemetry:**
  - When `Context#dispose` starts, finishes, or raises an error while executing an inverse, events are recorded in structured form into the `Dmesg` ring:
    - Start: `dmesg.log(:context, :info, "Beginning context dispose with N inverse(s)")`
    - Error case: `dmesg.log(:context, :err, "Dispose inverse failed: <Class>: <Message>")`
    - Completion: `dmesg.log(:context, :info, "Context dispose complete; N inverse(s) executed")`
  - Fiber dependency cycles are also reported to kernel telemetry via `dmesg.log(:runtime, :err, "Dependency cycle detected among fibers: ...")`.

---

## 🪟 8. ShellDeps — Interface-Narrowing Facade and PR Checklist

> Require-level invariants
> (no `orchestrator/runtime/tools/llm → repl`) are enforced in CI by
> `test/unit/test_architectural_boundaries.rb`; the list below
> covers method-level coupling that static analysis cannot see.

### 8.1 `Orchestrator::ShellDeps` (`lib/rubik/orchestrator/shell_deps.rb`)

All collaborators built by the `Loop` — `StepExecutor`,
`BudgetManager`, `StreamManager` — access Loop state **only through this
facade**; raw `@loop` reach-through is forbidden (Law of Demeter).
The Loop itself holds the facade via `@shell_deps = ShellDeps.new(self)` and
injects it into its collaborators.

| Surface | Semantics | Examples |
| :--- | :--- | :--- |
| `SURFACE` (read) | Loop accessors are **forwarded** via `method_missing` + `respond_to_missing?` and are not re-declared — test doubles stay minimal, and `deps.respond_to?(...)` queries preserve the real semantics | `deps.provider`, `deps.history`, `deps.step_count`, `deps.safe_config` |
| Command surface (write) | The Loop's `attr_accessor` fields are not leaked; mutations are named commands | `replace_history!`, `reset_invalid_tools!`, `record_invalid_tool!`, `mark_last_turn_streamed!`, `flag_context_warning!`, `emergency_compact_and_notify!` |
| `loop_instance` | Turn-result contract only: the result hash carries the Loop object, and the Shell continues with `continue_loop` | `turn_result` |

**Rules:**
1. Collaborator setup goes through `ShellDeps.wrap(loop_or_deps)`; either the
   facade or a bare loop (test double) is accepted.
2. When adding new state accessible to the Loop, first pick a category: read-only
   goes to `SURFACE`, mutations go to a named command method. If a new public
   Shell method will be called from the Loop, the second item in 7.2 applies.
3. Behavior lock: `test/unit/test_shell_deps.rb` (SURFACE forwarding, command
   surface, the `respond_to?` contract, minimal double compliance).
4. Source-guard lock (Finding 5): a bare `@loop` ivar in collaborators is forbidden —
   access to Loop state goes only through ShellDeps
   (`test_no_raw_loop_ivar_reach_through_in_collaborators`); the Loop's
   `@shell` touches are restricted to a reasoned allowlist
   (`test_loop_shell_touches_stay_on_the_allowlist`; constructor assignment,
   config/commands contract reads — the `buffer.auto_apply` read was moved to
   `Orchestrator::AutoApply` in the 2026-09-22 merge, shrinking the allowlist).

### 8.2 PR Review Checklist (Shell / Loop Growth Discipline)

On every PR that touches `lib/rubik/repl/shell.rb` or `lib/rubik/orchestrator/loop.rb`,
the reviewer asks:

- [ ] **New behavior: mixin or core?** When adding a new public
      method/lifecycle behavior to the Shell, the mixin home is asked first:
      lifecycle, presentation, config_wiring, composition, hooks,
      confirmations, turn_recorder. Additions to the core class are only for
      cross-class orchestration code.
- [ ] **Is the Loop touching a new Shell surface?** Access from the
      Orchestrator to the Shell goes only through the `ShellDeps` narrowifier.
      If a new Shell method will be called from the Loop, whether it should be
      added to the ShellDeps `SURFACE` first is discussed; direct `shell.xxx`
      reach-through is grounds for rejection. Locked in CI by source-guards:
      the bare `@loop` ban in collaborators + the `@shell` allowlist in
      `loop.rb` (`test_architectural_boundaries.rb`). A new `@shell` touch
      writes its rationale in the PR and is added explicitly to the guard allowlist.
- [ ] **Should a new collaborator be extracted?** If ≥2 private methods have
      accumulated under the same responsibility (e.g. provider-config →
      `ProviderResolver`), the ShellDeps/StepExecutor pattern is followed: narrow constructor injection + private delegation shims on the Loop.
- [ ] **Line/symbol budget:** If the PR pushes the Shell past ~600 lines or the
      Loop past ~400 lines, a rationale is mandatory; otherwise extraction
      is planned.

### 8.3 `REPL::CommandContext` — Narrowing Along the Command Axis

Bang-command handlers receive not the whole Shell but the
`Rubik::REPL::CommandContext` built on every dispatch (`handler.call(args, ctx)`); construction
happens inside `InputExecution#execute_command`, AFTER the `with_output(TeeIO...)`
capture swap — so `ctx.out` is always the IO that flows into the
transcript/LLM-history capture. The surface is closed: service readers are
derived from `ServiceCatalog.reader_names` (no second list),
`conversation_history` / `active_loop` can be re-bound through write-through accessors,
and everything else is a named single-line effect. There is no `register_command`,
no ivar access, no `respond_to?` discovery, and no `method_missing`. In command
modules, a bare `shell` may appear only in the registration backbone
(`def self.register(shell)` + `shell.register_command`); locks:
`test_repl_command_context_guard.rb` (backbone allowlist + ivar ban + catalog
derivation + allowlist-rot self-audit) and the closed-surface freeze
`test_command_context.rb`. Usage summaries live in the backbone as
single-source-of-truth `usage:` metadata; `!help <cmd>` prints it. Custom
command dispatches (SynthesizeCommandTool, OverlayStorage#eval_command,
PreflightRunner) pass ctx (the IO duck) to 2-arity handlers and the raw shell to 3-arity.

### 8.4 `REPL::TerminalGuard` — Asynchronous Screen Protection and Non-blocking REPL

While asynchronous subagents (`SubagentUnit`) and background commands (`ProcessUnit`) run in the background, `Rubik::REPL::TerminalGuard` provides both the release of the REPL command line back to the user without blocking (Prompt Liberation) and a protection line that keeps background notifications from corrupting the active input line:
- **Zero Prompt Clobbering:** While the user is typing at the prompt (`rubik > ...`) and an urgent notification arrives from the background, the active line is cleared with ANSI `\r\e[2K`, the notification is printed on a clean line, and `Reline.redisplay` is invoked so the user's half-typed text and cursor are redrawn intact on the line below.
- **Quiet Inbox Buffering:** Non-urgent background events stream silently into the `Dmesg` ring buffer and the `notice_inbox` instead of being printed straight to the screen. They are drained regularly via `flush_notices!` when the user opens a new line or presses Enter.
- **Concurrent REPL Interaction:** While independent units execute in the background, the user can run status queries such as `!dmesg`, `!subagents`, `!tasks`, or enter a new request.
- **Reactive Agent Wake-up:** While the prompt is idle and the user's input line is empty, when a subagent completes/pauses/hits an error/sends a message, `TerminalGuard#wake!` raises `Rubik::REPL::WakeSignal` (`< Interrupt`) into the reading thread; Reline unwinds it like Ctrl+C and restores raw mode/echo, `safe_readline` restores console state and returns a wake sentinel, and the loop calls `execute_subagent_notice_turn!` directly for an autonomous notification-evaluation turn for agent-0 (a synthetic prompt tagged `[reactive subagent wake-up]`; `REPL::PendingNoticeQueue` is the wake-up flag). Already-pending notices are also settled pre-read, without waiting for a signal. No wake-up happens while the user is typing, while `!paste`/burst collection or a confirmation is in progress (`with_collecting`), or while `subagents.reactive_wakeup: false`; notifications are injected into `@conversation_history` and become visible on the next turn. Subagent step-budget transparency: `Allocated Step Budget: N steps` in the system prompt and a `[Step X/Y]` marker on every step (the 75% warning latch was removed; `Budget#step_marker`).

### 8.5 Kernel & Asynchronous Subsystem Consolidation

The asynchronous subsystems of the system (Kernel, Init, Dispatcher, EventBus, Dmesg, TaskManager, Subagents) have been consolidated under a single, deterministic SSOT:
- **Single Dispatcher & kworker:** In the `ServiceCatalog` assembly, the `dmesg` and `dispatcher` definitions were moved ahead of `event_bus`, removing the hack of opening a dummy worker thread at startup and killing it later; a single persistent `rubik-kworker` thread now serves the entire system.
- **Live SubagentUnit State Synchronization:** `Subagent::Instance` state transitions are reflected instantly into the `Kernel::Unit` state machine and the `Dmesg` ring via `Unit#sync_state!`; concurrently, the `:unit_state_changed` event is fired.
- **Turn-Boundary Zombie Reaping:** Every time a turn completes (in the `ensure` block, before the user is prompted again), `Init#reap_dead_units!` is triggered so the disposable sub-contexts (`context.dispose`) of completed/failed units are promptly reaped (`:reaped`) in LIFO order.
- **Reactive Task Wake-up:** When a `ProcessUnit` (background command) completes, `Lifecycle#handle_unit_event` — in addition to printing a safe notification to the screen — injects a notification in `<task_notification ...>` format into the active LLM loop (`@active_loop`) and into `@conversation_history`.

---

See the [documentation index](../index.md) or return to the [README](../../README.md).
