# Rubik API — Embedding the Agent Runtime

Programmatic reference for hosting Rubik inside another Ruby program: wiring a
config, a tool registry, and an LLM provider, then driving the orchestrator
loop. All signatures below are verified against the source at the cited files.

## 1. Installation & require

```ruby
# Gemfile
gem "rubik"          # Gem name from rubik.gemspec; version follows the release.
```

```ruby
require "rubik"                   # lib/rubik.rb requires the full stack: Config, LLM,
                                  # Tools, Orchestrator, Runtime, Buffer, Security, Sandbox.
require "rubik/runtime/kernel"    # Minimal entrypoint for Context / ComponentFiber / Manager
                                  # only (no LSP, plugin, storage, security, tools, or orchestrator).
require "rubik/ast"               # AST extraction and symbol graph only
                                  # (no security, tools, repl, orchestrator, runtime, lsp, plugin, buffer, llm, or prompt).
require "rubik/security"          # Guard, classifier, path policy, and its AST parser support only
                                  # (no storage, buffer, tools, repl, orchestrator, llm, prompt, runtime, lsp, plugin, or ui).
require "rubik/config"            # Configuration loading, schema, and defaults
                                  # (no llm, repl, orchestrator, tools, prompt, storage, runtime, buffer, or ui).
require "rubik/buffer"            # In-memory virtual buffer and snapshot store
                                  # (no llm, repl, orchestrator, tools, prompt, storage, runtime, ui, lsp, plugin, or mcp).
require "rubik/storage"           # Persistent artifact storage and layout
                                  # (no config, llm, security, runtime, tools, orchestrator, or repl).
require "rubik/prompt"            # Prompt assembly and templates
                                  # (no llm, buffer, context, sandbox, orchestrator, tools, repl, ui, runtime, storage, session, security, mcp, or cli).
require "rubik/session"           # Session recording, replay, and resumption
                                  # (no llm, prompt, buffer, context, sandbox, orchestrator, tools, repl, ui, runtime, storage, security, mcp, or cli).
require "rubik/transcript"        # Conversation transcript persistence and formatting
                                  # (no llm, config, orchestrator, tools, repl, ui, prompt, security, buffer, context, runtime, lsp, plugin, or mcp).
require "rubik/subagent_contract" # Subagent contract schemas and validation
                                  # (no llm, config, orchestrator, tools, repl, ui, prompt, security, storage, buffer, context, runtime, lsp, plugin, or mcp).
require "rubik/shell_sync"        # UI-agnostic embedder Shell post-apply sync contract
                                  # (depends only on core `platform`; no component dependencies).
```

Note that `require "rubik/security"` intentionally loads `ast` parser helpers
(for bash/PowerShell command classifiers), so its load footprint is a superset
of `ast` parser support while still avoiding the rest of the agent stack.

The gem root exposes `Rubik::Error` (base class) and `Rubik::StateError < Rubik::Error`
(shared state-machine violation error), the plain `Rubik.current_shell`/`Rubik.runtime_manager`
accessors, and a deprecated ambient accessor (`Rubik.runtime` — warns; use the
context/`shell` coeffect instead, see §4).

## 2. Minimal embedding example

Modeled on `test/support/scripted_agent_harness.rb` (the working reference
wiring). Replace `ScriptedProvider` with a real provider.

```ruby
require "rubik"

root_dir = File.expand_path("~/my-agent-workspace")

# Config: defaults deep-merged with global + project YAML.
config = Rubik::Config.new(root_dir: root_dir)
config.set("models.default", { "provider" => "ollama", "name" => "qwen3.5:9b" })
spec = config.model_spec(:default)   # => {"provider"=>..., "name"=>..., "endpoint"=>...}

# Buffer: in-memory edits over the workspace, applied to disk atomically.
buffer_manager = Rubik::Buffer::Manager.new(root_dir: root_dir)
# Crash-durable apply! is opt-in for headless embedders: with a snapshot_store
# attached, apply! takes a forced pre-apply snapshot and writes an intent log,
# so a hard crash mid-apply is replayed on the next boot (issue #811/#828).
# The REPL/embedded shell (ServiceCatalog) and subagent branch managers
# (Supervisor) attach their own; without one, apply! still works and degrades
# to plain atomic per-file writes with no crash-recovery log.
buffer_manager.snapshot_store = Rubik::Buffer::SnapshotStore.new(
  storage_dir: File.join(Rubik::Platform.home_dir, ".rubik", "snapshots", "default")
)
context_index  = Rubik::Context::Index.new(root_dir: root_dir)

# Toolbelt: built-in tools. Service kwargs resolve explicitly; anything you
# omit falls back to a fail-closed fresh default (Tools::Services FRESH table).
# Pass shell: your facade so run_command approvals can reach its TTY keypress
# seam / UI_APPROVAL coeffect through the guard; omit it and approvals stay
# fail-closed (issue #1262).
registry = Rubik::Tools::Registry.build_default(
  buffer_manager:   buffer_manager,
  context_index:    context_index,
  ast_graph:        Rubik::AST::Graph.new,
  adapter_registry: Rubik::Adapter::Registry.new,
  guard:            Rubik::Security::Guard.new,
  sandbox_runner:   Rubik::Sandbox::Runner.new(root_dir: root_dir),
  root_dir:         root_dir
)

# Provider contract (lib/rubik/llm/provider.rb): implement #complete OR
# #stream_chat — each derives the other. A blocking provider returns an
# LLM::Response; tool calls may ride `tool_calls:` (native) or be encoded in
# `text` as `{"tool": name, "args": {...}}` JSON (bare or ```json-fenced),
# which the loop parses (TurnExecutor.parse_tool_call).
class ScriptedProvider < Rubik::LLM::BaseProvider
  def initialize(responses)
    super()
    @responses = responses.dup
  end

  def complete(_messages, _opts = {})
    text = @responses.shift || '{"tool": "finish", "args": {"message": "done"}}'
    Rubik::LLM::Response.new(text: text)
  end
end

# Shell: the minimal facade the loop reads collaborators from. All six slots
# may be nil except what your tools/flow need (harness passes nil for three).
# Post-apply sync is optional (see the contract below): AutoApply.apply_and_sync
# and ApplyBufferTool call Rubik::ShellSync.call(shell, files), a no-op when the
# shell does not respond to sync_context_and_ast.
Shell = Struct.new(:buffer_manager, :snapshot_store, :context_index,
                   :lsp_manager, :config, :runtime_manager)
shell = Shell.new(buffer_manager, nil, context_index, nil, config, nil)

agent = Rubik::Orchestrator::Loop.new(
  provider:      ScriptedProvider.new(['{"tool": "write_file", "args": {"path": "notes.txt", "content": "hi"}}']),
  tool_registry: registry,
  shell:         shell,
  max_steps:     25
)

result = agent.run("Create notes.txt saying hi")
result[:ok]      # => true
result[:steps]   # => 2 (loop.rb#turn_result: {ok:, steps:, tokens:, streamed:, loop_instance:})
result[:tokens]  # => {input: 0, output: 0}
result[:output]  # final assistant text (present on success)

# Edits land in the buffer; flush to disk when satisfied.
buffer_manager.apply! if buffer_manager.dirty?
# Or flush + post-apply sync in one step (tolerates the minimal shell above):
Rubik::Orchestrator::AutoApply.apply_and_sync(buffer_manager, shell)
```

`Loop#run` signature: `run(task_prompt, model: nil, plan_only: false,
goal_mode: false, initial_context: nil, conversation_history: [])`
(lib/rubik/orchestrator/loop.rb:130). It returns the result hash above —
`:error` (string) replaces `:output` on failure.

### Embedder Shell sync contract

`Rubik::ShellSync` (`lib/rubik/shell_sync.rb`, standalone via
`require "rubik/shell_sync"`) defines the UI-agnostic post-apply contract:

- **Required callback:** `sync_context_and_ast(files)` — arity 1; `files` is an
  Array of staged **relative** paths (relative to `buffer_manager.root_dir`).
  `nil`/empty `files` is a no-op; the return value is whatever the callback
  returns (`nil` on a no-op). An implemented callback that raises still
  surfaces as `Rubik::Orchestrator::AutoApply::SyncFailedError` with
  `"index sync failed (changes ARE on disk)"`.
- **Optional services:** `context_index`, `ast_graph`, `lsp_manager`,
  `cache_store` (`ShellSync::OPTIONAL_SERVICES`). A host without context/AST/LSP
  services may omit the callback entirely or define it as a no-op
  (`def sync_context_and_ast(_files); end`).
- **Canonical implementation:**
  `Rubik::ShellSync.sync!(files, root_dir:, context_index:, ast_graph: nil,
  lsp_manager: nil, cache_store: nil)` calls `context_index.update_file(rel)`
  for each relative path, `ast_graph.index_file(full_path)` for files that
  exist on disk (or `ast_graph.remove_file(full_path)` for deleted files),
  syncs LSP (`sync_buffer_file`, `did_save_file`, `did_close_file`) only when
  `lsp_manager.enabled?`, and calls `ast_graph.save_to_cache(cache_store)`
  when a cache store is supplied. `context_index` is core; the other three
  services are optional. `REPL::Shell#sync_context_and_ast` delegates here, so
  embedders need no REPL internals.

A `ShellSync.sync!`-backed host without REPL coupling:

```ruby
class EmbedderShell < Struct.new(:buffer_manager, :config, :runtime_manager, :output,
                                 :context_index, :ast_graph, :lsp_manager, :cache_store,
                                 keyword_init: true)
  def sync_context_and_ast(files)
    Rubik::ShellSync.sync!(files, root_dir: buffer_manager.root_dir,
                                  context_index: context_index, ast_graph: ast_graph,
                                  lsp_manager: lsp_manager, cache_store: cache_store)
  end
end
```

## 3. Core objects

| Object | Responsibility | Key methods |
| :--- | :--- | :--- |
| `Rubik::Config` | Merged config store + model roles | `new(root_dir:, home_dir: nil)`, `fetch(key, default=nil)`, `set(key, value, persist: nil)` (→ `{ok:…}` outcome hash), `on_change(prefix = nil, &block)` (→ unsubscribe proc), `model_spec(role = :default)`; `ModelCatalog`: `upsert_provider_model(provider, model, context_limit:, persist: nil)`, `remove_provider_model`, `provider_spec` |
| `Rubik::LLM::Registry` | Provider instances + model catalog | `new(config = nil)`, `register(name, provider)`, `get(name)`, `get_for(spec)`, `list`, `catalog`, `context_limit_for`, `max_output_tokens_for` |
| `Rubik::LLM::Router` | Role → provider resolution | `new(config:, registry: nil)`, `route(task_type: :auto, prompt: "")` → `{provider:, model:, role:, spec:, context_limit:, max_output_tokens:}`, `stream_chat(messages, …, &block)` |
| `Rubik::LLM::BaseProvider` | Provider contract | implement `#complete(messages, opts = {})` → `LLM::Response` or `#stream_chat` yielding `LLM::Chunk` (`done: true` terminator); `estimate_tokens` |
| `Rubik::Tools::Registry` | Toolbelt + schemas | `Registry.build_default(buffer_manager:, root_dir:, …)` — service override slots: `guard, context_index, adapter_registry, ast_graph, task_manager, sandbox_runner, subagent_supervisor, dmesg` (unknown kwargs raise `ArgumentError`); `register(tool, aliases: [], origin:)`, `get`, `list`, `schemas` (coeffect-gated), `swap`, `unregister` |
| `Rubik::Buffer::Manager` | Buffered edits, atomic apply | `new(root_dir:, …)`, `write(path, content, reset_baseline: false)`, `dirty?(path = nil)`, `apply!(target_paths = nil, policy: nil)` (baseline-hash conflict check; `policy: "overwrite"`), `last_conflicts`, `diff_all`, `add_root(path, rw: false)` |
| `Rubik::Runtime::Context` | Coeffects + revertible effects | see §4 |
| `Rubik::Runtime::Manager` | Reactive component lifecycle | `new(context = nil)`, `register_component(name, inject: [], requires: [], provides: [], config: {}, &factory)`, `provide`/`unprovide` (reactive), `reconcile_all(changed_service: nil)`, `swap_component`, `dispose!` |
| `Rubik::Orchestrator::Loop` | The agent loop | `initialize(provider:, tool_registry:, shell:, max_steps:)` (also `warn_at_ratio:`, `model:`, `on_step:`, `context_limit:`, `max_output_tokens:`), `run(task_prompt, …)` → result hash |
| `Rubik::ShellSync` | UI-agnostic embedder Shell sync contract | `REQUIRED_CALLBACKS`, `OPTIONAL_SERVICES`, `supported?(shell)`, `call(shell, files)`, `sync!(files, root_dir:, context_index:, ast_graph: nil, lsp_manager: nil, cache_store: nil)` (see §2) |

`ComponentFiber` states: `[:unloaded, :pending, :active, :failed, :disposed]`
(lib/rubik/runtime/fiber.rb:46). Factory is called as `factory.call(sub_context, config)`.

## 4. The Context protocol (brief)

`Rubik::Runtime::Context` implements the AGENTS.md contract: **revertible
effects** (§1.A) — every side effect registers its inverse via
`on_dispose`/`register_disposable`, and `dispose` unwinds them in strict LIFO
order; **coeffects** (§1.B) — dependencies are declared and resolved through
`provide`/`require` over an explicit context chain (canonical keys in
`Rubik::Coeffects`, legacy aliases resolved transparently), never via ambient
singletons. `provide` keeps exactly one delete-inverse per key (re-providing
swaps the value; `unprovide` retracts symmetrically), `extend` scopes a child
context that is disposed with its parent, and a failing inverse is
error-isolated: it is recorded (see `last_dispose_errors`) without aborting
the drain (§5). Raising a factory mid-activation rolls its partial inverses
back atomically (§2 — fiber `Active → Failed`).

Host-side reactive wiring (embeddable standalone via `require "rubik/runtime/kernel"` without pulling the rest of the agent stack):

```ruby
require "rubik/runtime/kernel"

manager = Rubik::Runtime::Manager.new
manager.register_component("cache", inject: ["config"], provides: []) do |ctx, cfg|
  svc = CacheService.new(ctx.require("config"))
  ctx.on_dispose { svc.shutdown }    # inverse-by-construction
  svc
end
manager.provide("config", config)    # reactive: activates pending fibers
manager.dispose!                     # full LIFO unwind
```

## 5. Error contracts

| Error | Raised by | Meaning |
| :--- | :--- | :--- |
| `Rubik::Error` | gem root (`lib/rubik/errors.rb`) | Base class for Rubik errors |
| `Rubik::StateError` | gem root (`lib/rubik/errors.rb`) | Shared state-machine transition error (`< Rubik::Error`) |
| `Rubik::LLM::ClientError` | providers/HTTP client (llm/client.rb) | Provider request failed; `RateLimitError < ClientError` adds `retry_after` |
| `Rubik::Buffer::InvalidPathError` | `Buffer::Manager#sanitize_path`/`write` | Path outside root/additional roots/allowed dirs (traversal blocked) |
| `Rubik::Runtime::CoeffectMissingError` | `Context#require` | Declared coeffect unsatisfied on the whole context chain |
| `Rubik::Runtime::ContextDisposedError` | `Context#extend` | Extending a disposed context (fail fast — no fallback) |

Provider `ClientError`s are recovered inside the loop (retry/switch); only
contract violations surface to the host.

## 6. Where to go next

- [Testing guide](../development/testing.md) — the scripted harness this
  document's example is modeled on.
- [Configuration guide](../how-to/configuration.md) — config files, scopes,
  model roles, and provider specs.
- [Built-in tool catalog](../../TOOLS.md) — tools, schemas, and custom tools.
- [Architecture](../explanation/architecture.md) and
  [plugin guide](../how-to/plugins.md) — runtime internals and plugin hosting.
- [Security practices](../../SECURITY.md) — command checks, workspace
  boundaries, and sandbox behavior.

---

See the [documentation index](../index.md) or return to the [README](../../README.md).
