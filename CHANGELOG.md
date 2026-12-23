# Changelog

All notable changes to Rubik are documented here. 0.1.0 is the first packaged
release; its section is the thematic roll-up of the pre-gem history (485
commits, 2026-08-23 → 2026-10-09, see `git log`).

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.22.0] - 2026-12-24

The hardening minor: `ruby-lsp` becomes the default Ruby language server, AST
symbol tools are exposed to coder subagents and serve cached results during
warmup, and a broad safety pass closes classifier downgrades, path-policy and
ReDoS gaps, SSE/buffer unbounded growth, secret-rollback inconsistencies, and
Windows/UI edge cases. Dev scripts are now covered by repo-wide lint.

### Added

- **ruby-lsp default:** `ruby-lsp` is the default language server for Ruby
  (3.4+), with `--stdio` auto-appended only for servers that require it;
  `typeprof` and `solargraph` remain as discovery fallbacks and configured
  overrides (#1099).
- **AST tools for coder:** the four AST symbol tools are declared for coder
  subagents and serve cached/partial results during background warmup with an
  explicit `[Warming: N/M files indexed]` notice, failing closed only on an
  empty graph or failed warmup. Prompt declarations, teachables, TOOLS.md
  schemas, and a `<ast_status>` section are aligned (PRs #1147, #1149).
- **Full-repo lint:** 49 pre-existing offenses across `dev/` are cleaned up and
  the `dev/**/*` RuboCop exclusion is removed so CI lint covers the whole repo
  (#1171, #1172).

### Changed

- **Prompt cache stability:** the AST status fingerprint tracks warmup state
  and graph presence only, so per-file warmup progress no longer busts provider
  prompt caches; <ast_status> counts require non-negative Integers (#1153).
- **Fail-closed ordering:** MaestroGate runs before pre-execution AutoApply so
  blocked root calls never flush dirty buffers, and `nil maestro_blocked` on
  write/execute tools fails closed (#1114).

### Fixed

- **Security & trust:** nil classifications default to `UNKNOWN`, builtin
  severities cannot be downgraded by user YAML, `match_all` defaults fail
  closed, multiline veto envelopes are rejected, and `PIPE_TO_INTERPRETER`
  covers flag-bearing intermediaries. PathPolicy handles bundled short-flag
  and ANSI-C-escaped write targets, `match_segments?` is iterative with depth
  guards, and bundled ANSI-C regex branches are disjoint. Project plugins and
  skills require workspace trust; skill symlink escapes, SKILL.md reads, and
  the skills XML section are bounded (PRs #1143, #1151, #1157, #1169).
- **Secrets & redaction:** multi-leaf secret writes restore prior keyring
  values on rollback and block plaintext fallback; the redactor covers bare
  JWTs, unterminated private keys, URL passwords up to the final `@`, and
  multi-word colon assignments; credential env detection and failover option
  stripping are widened (#1129, #1130, #1170).
- **LLM & SSE:** SSEParser handles all blank-line separators and bounds
  buffers, HTTPClient drains error bodies and parses HTTP 200 SSE responses,
  Responses/Anthropic formatters track delta output indices and data-only
  events, and `max_output_tokens` plus Responses `tool_choice` validation are
  honored (#1107, #1122–#1125).
- **Storage & buffer safety:** `Store#put` commits rows before meta and
  refuses symlinked legacy merge destinations; JSON parser errors are redacted
  before truncation; write/read byte caps (10 MB) and streamed paging prevent
  unbounded buffers; scratch roots, recovery paths, and preflight subprocesses
  are contained and bounded (#1113, #1119–#1121, #1158).
- **AST, LSP & context:** cache digests are pinned on load, `SystemCallError`
  and depth truncation are handled without dropping whole snapshots, tree-sitter
  extractors and the brace scanner are corrected, and LSP framing, timeouts,
  external-root diagnostics, and strict `Content-Length` validation are
  hardened (#1108–#1112, #1131–#1133, #1152, #1154). `ignored_path?` now uses
  the containing scan root (#1153).
- **Orchestrator, REPL & UI:** config schema coercion and clamps, circuit
  breaker rebuild on config change, subagent overflow sweeps, runtime dispose
  and interrupt consistency, `warn_once` caps, ANSI escape stripping at UI
  boundaries, `--color` precedence, paste-burst and command parsing fixes, and
  session rotation/cleanup order (#1114–#1118, #1126, #1136–#1140, #1159).
- **Windows & dev:** `bin/rubik.ps1` propagates `$LASTEXITCODE`, backup
  rotation clears stale `.1` files, kill_tree receives spawn-time PID identity,
  CI gate includes performance/runtime-validation, and dev harnesses guard
  destructive deletes and zero denominators (#1137–#1139, #1160).

## [0.21.1] - 2026-12-22

The load-order patch: standalone requires no longer trip over runtime,
platform/layout, or composition require cycles, and reflection seams that
existed only to satisfy test doubles are replaced with explicit wiring.
Adapter custom command updates go through a validated public API, and the
dependency-discipline tests now guard both require orders.

### Changed

- **Explicit wiring over reflection:** computed-name reflection in tool dispatch
  and REPL/orchestrator seams is replaced with explicit dispatch, and the loop
  builder fallback delegates to `CompositionWiring.build_loop` (PRs #1091,
  #1093, #1094, #1097). Module dependency discipline tests cover standalone
  load orders and the full require graph.
- **Adapter encapsulation:** custom command promotion and rollback use a public
  validated API with explicit fields, preserving config semantics and exact
  rollback (#1089, #1090, PR #1095).

### Fixed

- `Scope#home_dir` checks `respond_to?` before calling the reader so configs
  without it fall back to `HOME`, and `ServiceCatalog.parts_struct` falls back
  to a catalog-derived `Struct` when `Composition::Parts` is not loaded.
- `UriReader` requires `Tools::Output` directly so standalone
  `rubik/storage` loads surface honest `ToolOutput` errors instead of
  `NameError`; `platform`/`storage/layout` and runtime/tool composition
  require cycles are broken (PRs #1092, #1093, #1096).
- The loop builder fallback no longer masks the actionable
  "loop_builder not configured" error behind `NoMethodError`.
- Standalone dependency and `UriReader` tests invoke `RbConfig.ruby` with an
  absolute `-I` so Windows `bundle exec` argv quoting cannot truncate them.

## [0.21.0] - 2026-12-21

The full-plan minor: `!plan` executes the complete generated plan behind an
abbreviated display instead of truncating the text it runs, honours every
output truncation knob, persists plans to `rubik://storage`, and keeps plan
state intact through continuations and session restore. Truncated tool output
carries an in-band pointer to a retrievable full copy, and virtual URIs can no
longer leak into filesystem write paths.

### Added

- **In-band full-text pointer:** truncated output shown to the model carries a
  pointer to a redacted full copy in `rubik://storage`, retrievable with
  `read_file` instead of parsing the session JSONL. Wired through
  `ResultNormalizer` for both orchestrator planes, REPL bang-command echo, and
  context-compaction pruning (PR #1088). Persistence is best-effort and
  nil-safe: with no store the output is byte-identical, and failures warn
  instead of fabricating a URI.

### Changed

- **Plan display and execution:** `!plan` announces the abbreviation before
  approval and executes the in-memory full text, while the displayed and
  recorded text stay truncated so the approval contract stays honest
  (#1083, PR #1085). The bounded display now reads `max_output_lines`,
  `truncation_strategy`, and `max_output_chars` together (PR #1087); the
  300-line display bound is documented in the English and Turkish references.
- **Plan persistence and lifecycle:** generated plans are persisted to
  `rubik://storage` without writing worktree files, published as `active_loop`,
  and recorded as one coherent user/assistant pair for approval, cancellation,
  and failure (PR #1082). Plan mode survives budget continuations and error
  resumes without republishing tools or re-rendering the default prompt.

### Fixed

- Plan-only state survives `resume!` and session restore; whole-response tool
  calls in plan mode nudge instead of being shown as a plan, while prose JSON
  examples stay valid (PRs #1080, #1081).
- Plan setup failures stay inside the plan error path with a paired history row;
  tool-free budget continuation, head-tail truncation, and storage-degradation
  warnings are pinned. Missing providers and LLM errors produce friendly
  messages instead of escaping command dispatch.
- The full-text pointer survives context compaction without appending a second
  pointer or orphaning the original full-copy note.
- Virtual-URI write paths reject `rubik://` targets; bare keys, drive-relative
  spellings, and whitespace-prefixed URIs are closed in snapshot recovery and
  the manager write seam (PR #1078).
- The E2E pillar-3 synthesis test uses a load-safe 20s preflight deadline
  instead of the 5s default that timed out under parallel CI load.

## [0.20.2] - 2026-12-19

The fail-closed patch: catastrophic denials no longer suggest an allowlist or
envelope valve that cannot open the gate, blocked guidance carries the raw
verdict through every renderer, the vakanuvis lease watchdog expires silent
completions, and the connect wizard bounds catalog requests and cleans up on
Ctrl-C.

### Changed

- **Dependency refresh:** prism 2.1.0 to 2.3.0, reline 0.7.0 to 0.8.0,
  tree_sitter_language_pack 2.1.1 to 2.2.0, fiddle 1.1.8 to 1.1.9, and
  `ruby/setup-ruby` 1.348.0 to 1.349.0 in CI (#1062-#1066). The legacy Win32API
  console recovery patch was removed because reline 0.8 rewrote its Windows
  gate on `IO::Console`; the gemspec floor now requires 0.8 (#1067).

### Fixed

- **Catastrophic denial guidance (issues #1058, #1059, #1061):** `BlockedWriteError`
  now carries the gate verdict computed from the raw command string, so hints
  and renderers stop re-running the fallback regex on normalized capabilities
  or display-escaped text where newline-anchored patterns disappear. Every
  render branch for catastrophic wrappers, parse-ambiguous commands, probe
  shapes and text-munging shares a no-valve steer instead of naming `!allow-cmd`
  entries that cannot admit the command. Path-policy raise sites now carry
  structured kinds with the same tail, so operators are not told to add an
  allow-cmd entry for a block that no entry can open; `explain` dry runs state
  that they model valves only.
- **Vakanuvis lease expiry, digests, and orientation (issues #1049-#1051,
  #1056):** a ctx-scoped watchdog with an injectable clock expires stale leases
  without event traffic, and a lifecycle lock serializes start/shutdown so a
  concurrent start cannot be torn down by the previous ticker. Config knobs
  are typed at the write boundary, reserved digests warn honestly, receipts
  stay byte-stable, and the footprint cache is linear. Orientation markers and
  the full ordered shape check moved into one leaf so forged rows cannot
  suppress session-start injection; wiki ref collisions are only enforced on
  the memory-record path, letting digest recompiles rename their derived refs.
- **Connect wizard and HTTP deadline (issue #1048):** Ctrl-C inside a spinner
  routes through `finish_abort` and restores the console without relying on
  Reline; catalog and probe GETs share one monotonic deadline so slow-drip
  bodies cannot hang; spinner messages fit the terminal width and honor
  `REDUCE_MOTION`. A cancel during commit now reports the real state instead of
  claiming nothing was written.
- **Synthesis denials and preflight (issue #1046):** denials resolve the owning
  capability from the matched AST token instead of reverse-parsing formatted
  prose, so commands such as `exit!` keep their capability id. The
  `Security blocked:` prefix was restored so the formatter and renderer select
  the security style, and denials, the AST-only safety gate and preflight
  configuration are surfaced structurally.
- **Runtime process termination and flaky tests (issue #1045):** rollback paths
  route all termination through `Platform.kill_tree`/`kill_process_group`
  instead of raw `Process.kill`, which orphaned grandchildren; timing windows
  were widened in tests that flaked under parallel release gates.
- **REPL execution split and command suggestions (issues #1052, #1067):** command
  suggestions were added, execution was split into turn cancellation, error
  handling and resume modules, and the `respond_to?` ratchet now counts lines
  instead of files so its ceiling can actually fail.
- **Prompt orientation provenance (issue #1057):** runtime-generated orientation
  rows carry a Symbol out-of-band flag that JSON-restored rows cannot forge,
  with the exact-shape check kept as a secondary guard.

## [0.20.1] - 2026-12-16

The robustness patch: the AST layer stopped caching failed parses as clean
results and made failed parser acquisition retryable at batch boundaries,
diagnostics and LSP document sync preserve Windows paths and reject stale
pulls, the sandbox allowlist parses quoted arguments (and fails closed on
backslashes), plugin installs roll back crash-safely, and the event bus
keeps per-context unsubscribes across dispatcher swaps.

### Fixed

- **AST extraction, caching, and symbol serialization (issue #1005):**
  unavailable Tree-Sitter results are no longer labelled `:ok` or cached as
  authoritative clean parses; failed parser acquisition retries once per
  indexing batch; cache confinement resolves both entry and root and fails
  closed on symlink escapes; stale parses are discarded under the merge
  lock; cache loads evict graph entries absent from the snapshot; empty
  clean outlines are memoized instead of re-extracted; and all extractors
  share one body-source line array so body reads stay linear rather than
  quadratic.
- **Diagnostics, LSP document sync, and runner fallback (issue #1006):**
  Ruby syntax regex preserves Windows drive paths; rustc header-only
  errors merge with later locations; `didChange` on unopened documents
  falls back to `didOpen` so failed writes cannot delete content; pull
  diagnostics carry a generation token checked at apply time so stale
  pulls after restart are ignored; runner fallback exhausts all candidates.
- **Security allowlist, credential scrub, and mount policy (issue #1007):**
  quoted multi-word arguments parse as one argv token via `Shellwords`
  (invalid quoting fails closed); child-process env scrubbing strips
  suffix variants such as `MYTOKEN` while sparing names like `MONKEY`;
  working-tree and sanctioned writable roots stay rw in docker/podman/bwrap
  while other allowed roots mount read-only. Writable grants now reach
  sandbox drivers, the `rw` flag is authoritative, and any argument carrying
  a backslash is refused because quote context is lost after parsing.
- **LLM failover limits, breaker, streaming, and compaction (issue #1008):**
  `max_completion_tokens` normalizes to the fallback provider's declared
  token parameter; a permanent error during a half-open trial reopens the
  circuit immediately; streamed chunk assembly and context compaction edges
  harden.
- **Plugin install rollback, MCP guard parity, and packaging (issue #1009):**
  crash-safe rollback restores backups even when a partial or concurrent
  destination exists and keeps staging until rollback succeeds; install
  heartbeats stop stale sweeps reclaiming slow live installs; the MCP spawn
  guard classifies resolved binaries by their own name; the gem ships
  `bin/rubik.bat`/`.cmd`/`.ps1` with an integrity test; truncation
  warn-once is bounded at 256 knob/value pairs.
- **Event bus migration, shutdown, and task lifetime (issue #1010):**
  per-context unsubscribe tokens survive dispatcher swaps; dispatcher
  shutdown seals the queue, flushes every accepted event, and reports
  honestly when a wedged subscriber forces abandonment; disposed
  TaskManagers always deregister.
- **Config scalar normalization and commit ordering (issue #1011):**
  signed, decimal, and exponent scalars normalize consistently and rows
  commit before counts are computed.
- **REPL cancel timeout and catalog model routing (issue #1012):**
  `subagents.cancel_timeout` clamps numeric strings and falls back to a
  bounded grace period for invalid values so Ctrl-C still stops foreground
  tasks; exact provider-catalog model names resolve before colon/slash
  provider splitting so names like `llama3.1:8b-instruct/q4` route correctly.

## [0.20.0] - 2026-12-15

The provider-resilience minor: the LLM layer grew routed provider failover
with per-provider circuit breakers, an OpenAI Responses API adapter,
structured output, typed content blocks, reasoning replay, and
config-driven provider profiles — and spent the rest of the wave hardening
every wire edge the new surface exposed (provider/model/call-id
normalization, junk tool-call and history shapes, in-band error
classification). Unicode-whitespace trimming got a shared leaf that config,
REPL, tools, and payloads now route through, the OS temp dir is seeded into
the default workspace boundary, and CI grew a tiered PR gate with an
aggregate protection job.

### Added

- **Routed provider failover (PR series):** `Router#route` attempts the
  routed providers in order when the primary fails, with a per-provider
  circuit breaker (`llm.breaker` config) that parks failing providers and
  recovers them after a cooldown, so one dead endpoint no longer kills a
  session.
- **OpenAI Responses API adapter (PR series):** a full dialect for the
  Responses API — streamed reasoning capture and replay across turns (so
  thinking works with tools), reasoning-block validation before replay,
  and exclusion from vendor-prefix profile selection.
- **Structured output, tool_choice, typed content blocks (PR series):**
  `response_schema`-driven structured output; `tool_choice`,
  `parallel_tool_calls`, and per-tool `strict` support; typed content
  blocks in messages with hard wire-edge translation.
- **Provider capability profiles (PR series):** provider capabilities
  resolve from config-driven profiles, `RUBIK_PROVIDERS_*` env vars reach
  the open providers map, profile `endpoint_path` is honoured for
  dialect-selected providers on unknown hosts, and per-model catalog
  capabilities resolve for direct provider calls with a different model.
- **Provider request ids on `ClientError` (PR series):** failures carry the
  provider's request id where the API returns one, so support tickets stop
  guessing which call failed.
- **Unicode trim leaf (PR series):** a shared Unicode-whitespace trim leaf
  now serves config scalar probes and keys, schema coercion, REPL bang
  commands (tokenized on Unicode whitespace), approval `add` entries,
  `RunTestsTool` language/path trims, raw payload trims, and NUL-edge
  LLM trims — replacing a dozen ad-hoc `String#strip`/`downcase` call
  sites that each missed NBSP, CRLF, or padded-model edges.
- **Workspace temp-dir seed:** the OS temp directory is seeded read-write
  into the default workspace boundary, so tests and tools that stage in
  temp no longer trip the path policy.
- **Tiered CI gate (PRs #998-area, #932-area):** pull requests run a
  focused gate while main pushes run the full matrix, both summarized by
  an aggregate CI gate job for branch protection.

### Fixed

- **Provider wire-edge hardening (PR series, the bulk of the wave):**
  provider names normalize through one `ProviderKey` seam (routed specs,
  registry reload, dialect aliases); model names trim and validate at
  registry/config/router boundaries (padded, blank, non-scalar, routed
  failover, Ollama's own model/spec); deterministic tool-call ids are
  minted for providers that omit them and blank/Unicode-only/invalid-
  encoding ids are treated as missing; duplicate paired tool calls dedupe
  instead of 400ing; junk-only `tool_calls` count as no-calls at every
  history consumer; history shape and tool payload edges harden against
  junk input; provider-response shapes pin scalar top-level and usage-chunk
  forms; streaming formatters stop double-dispatching fallbacks and guard
  formatter state; the Anthropic `cache_control` fallback retry bounds
  itself; in-band errors classify per provider (Anthropic mixed-key tool
  ids, compound timeout codes stay transient); host profiles resolve for
  trailing-dot FQDN endpoints and schemeless hosts; removed providers evict
  on reload; legacy provider knobs and profile defaults survive registry
  rebuilds; primary options no longer leak into fallback attempts.
- **Config residuals (issue #991, PR #998):** encoding and shadow-key
  residue closed in the config layer; blank model names and invalid-encoding
  provider flag values are refused before persisting.
- **REPL dispatch edges (PR series):** command names normalize at dispatch
  lookup (bare-downcase tokens, `unsynthesize` like synthesis, command
  aliases resolve before exec session-control checks); pasted blocks with
  invalid UTF-8 fail safe; repeated invalid dmesg flag values clear the
  filter; `plugin_manager`-nil fallthrough reaches `command_context`.
- **LLM call identity (PR series):** `ToolCallId.present_id` probes
  `tool_call_id`/`call_id` spellings so history-call identity matches what
  providers echo back, keeping tool-result pairing deterministic across
  turn continuations.

### Changed

- **Formatter split (PR series):** LLM formatter dialects split into
  per-dialect files with extracted message shapes and shared collision
  helpers; token fallback estimation shares one history-text estimator;
  seen formatter ids track in a `Set`.
- **Tool arg routing (PR series):** storage, pruner, and vakanuvis tools
  route their arguments through `BaseTool#param`; AST line/brace/walker
  helpers unify; `!subagents` renderers extract into `SubagentsRender`;
  the security path policy and classifier share an `AnsiCDecoder`.

## [0.19.0] - 2026-12-12

The broker minor: the approval envelope closed its interpreter-continuation
leak and gained an operator-only `!broker` editor, dotted-key config reads
got a real home on `Config`, and the secrets store writes became
crash-durable — while subagents share the LLM client's transient taxonomy,
branch managers inherit the live workspace grants, and the grammar pack
moved to tree_sitter_language_pack 2.x.

### Added

- **Operator-only `!broker` envelope editor (issue #853c):** `!broker show`
  (aliases `list`/`status`) prints `security.approval_mode`, every
  `security.auto_approve` entry, and the `security.command_allowlist`
  entries together, so the operator sees which valve governs which phase
  (unknown -> envelope/allowlist; dangerous -> allowlist or an exact script
  envelope entry). `!broker allow "<capability>"` / `remove` edit the
  envelope (default `:human` audience, agent-vetoed) with authoring-time
  warnings for exact-only interpreter entries and dangerous-phase
  non-exact entries, a catastrophic-pattern veto, duplicate/covered
  handling, and audit logging; entries take effect immediately.
- **`Config.get` / `Config.get_int` (PR #856):** dotted-key config reads now
  have a home on `Config` instead of the 197-call-site de-facto resolver in
  `Storage::Layout.config_get`, with schema-aware coercion on the read path.

### Fixed

- **Approval-envelope hardening (issues #851, #852, #853a/b, #854, PR
  #859):** interpreter-led `security.auto_approve` entries (`sh`, `bash`,
  `ruby`, `python3`, `node`, `env`, `xargs`, …) now match only themselves
  exactly — a bare `ruby` entry no longer admits `ruby -e <code>`;
  capabilities are normalized (internal whitespace collapsed, one leading
  `./` stripped) symmetrically for entry and command, and denials carry the
  exact normalized `capability` plus a `broker_eligible` flag (`true` only
  for the unknown-command blocks). The dangerous phase now honours the
  envelope solely for an EXACT, multi-token script-path entry in
  `auto`/`allow` mode (after the operator allowlist, fallback regex re-run,
  phase audit), and dangerous denial guidance states the phase is not
  broker-reachable by continuation or prompt — report the command and stop
  retrying. Behaviour change: envelopes relying on interpreter continuation
  must spell out the full exact capability.
- **Fail-closed catastrophic veto (PR #874):** `workspace_approval.rb`
  carried two `catastrophic_pattern_blocked?` twins with divergent nil-guard
  semantics — one crashed fail-loud on a nil guard, the other silently
  skipped the hard veto (fail-open). The twins are unified behind the
  fail-closed path, and `!broker allow` entries are recalled so previously
  granted capabilities cannot outlive the hardening.
- **Crash-durable secret store (PR #862):** the file backend hand-rolled a
  tempfile+rename replace with no fsync, so a crash could silently roll the
  secrets store back to an older state. The replace now routes through
  `Rubik::Platform.atomic_write`, matching the fail-closed durability
  discipline used everywhere else.
- **Transient taxonomy sharing (PR #857):** subagent resilience matched
  transient exceptions by class-name substrings that drifted from the
  client's `RETRYABLE_ERRORS` list, so `ECONNABORTED`, `ENETUNREACH`,
  `EHOSTUNREACH` and `ETIMEDOUT` were retried by the client but prematurely
  failed the whole subagent step. Both planes now share one taxonomy.
- **Branch manager grant inheritance (PR #855):** branch subagent spawns
  rebuilt their `Buffer::Manager` field-by-field and missed the live
  read-write grant sets, so a `!workspace add <dir> --rw` granted during
  the session silently vanished on every branch spawn.
- **Subagent model enum (PR #873):** the `invoke_subagent` schema
  hand-wrote a four-tier model list while the supervisor vocabulary already
  resolves five tiers — the enum is now derived from
  `Supervisor::MODEL_ROLE_ALIASES` so the two cannot drift.
- **Failure-path gaps (PRs #865, #858, #849, #850):** supervisor registers
  the root-context disposable before subscribing wake events and derives
  router roles from a single alias map; two silent failure paths surface
  and three dead methods are dropped; `git-info` surfaces gh stderr and
  separates no-PR from failure; the live-stream markdown renderer styles
  list bullets and cross-line bold.

### Changed

- **tree_sitter_language_pack 2.x (PR #872):** the constraint widens to
  `>= 1.16, < 3` with 2.1.1 pinned, and the grammar-pack API decision moves
  into a single shared resolver (`ast/grammar_pack.rb`) used by both the
  AST extractor and the security classifier.
- **Config read consolidation (PR #864):** the five remaining subsystems
  with private `config_get` shims route through `Config.get`.
- **Shared lenient JSONL reader (PR #863):** storage store parsing, legacy
  migration, and the subagent journal share one tolerant row reader
  instead of three divergent copies.

## [0.18.0] - 2026-12-07

The migration minor: legacy storage project directories now migrate into the
canonical layout on first read, subagent branch-workspace edits are no longer
silently dropped by buffer apply ownership, and the approval envelope matches
whole words while nine read-only commands gained classifier rules.

### Added

- **Legacy storage migration (PR #844):** `Storage::LegacyMigration` merges
  the legacy bare-basename project directory (`<root>/<project>/store`) into
  the canonical digest-suffixed one before the first `Store` read or summary.
  The merge is row aware, not file aware: a type whose canonical file is
  absent moves as-is with bytes preserved; when both exist, both files are
  parsed into rows and merged so old and new stores stop forking the project
  in two.
- **`!storage migrate` command (PR #847):** dry-run by default, `--apply` to
  commit, with `index.json` superseded marking; dead `Layout.migrate_legacy_project`
  removed in favor of `LegacyMigration`. `Layout.absorb_artifacts?`,
  `Layout.sessions_dir_for`, and `Storage::Service.build` now require an
  explicit `legacy: true` when config is nil, replacing the implicit fallback.
- **Read-only classifier entries (PR #842):** nine common read-only commands
  had no classifier rule, so every use fell through to the unknown-command
  denial and forced an operator approval — teaching operators to widen the
  approval envelope for commands that cannot change state. New rules take the
  database from 191 to 200.
- **WorkspaceMode extraction (PR #845):** subagent workspace selection is now
  an explicit mode object and the default coder workspace inherits, instead
  of ad-hoc branch-workspace plumbing.

### Fixed

- **Approval envelope whole-word matching (PR #841):** entries now match
  **whole words** instead of raw string prefixes.
  `Security::ApprovalBroker#envelope_match` admits a capability only when it
  equals an envelope entry exactly or continues it after a space (`git
  status` still covers `git status -s`), and only config-key-style entries
  ending in `.` keep prefix semantics (`buffer.` still covers
  `buffer.prompt_indicator`). The previous `String#start_with?` rule let any
  attacker-planted binary whose name shared a prefix of an envelope entry run
  unchecked: with the documented `[uuidgen, base64, xxd, od, mktemp, tree,
  fd, lsof]` envelope in `auto` mode, `fdisk -l` and `fdupes -dN` matched
  `fd` and `xxdemos -rf` matched `xxd`. Envelope normalization is unchanged,
  and the catastrophic checks still run before the broker. Behaviour change:
  entries that relied on raw-prefix bleed (e.g. `git status` admitting `git
  statusx`) no longer match — spell the entry out or use a trailing `.` for
  key subtrees.
- **Buffer apply ownership (PR #839):** at completion, a branch-workspace
  subagent's buffer was flushed into the ROOT `Manager` via a plain `write`,
  which stamped each staged path with the root manager's nil `staging_scope`;
  the `apply_and_sync(scope: "subagent:<id>")` that followed matched no
  staged path, committed nothing, and returned success — the subagent's
  edits vanished with no error. Ownership is now explicit end to end, so
  subagent branch-workspace edits survive apply.
- **Storage observability (PR #846):** one-shot legacy read fallback warnings
  across `Store`, `Session::Manager`, `TranscriptFormatter`, and
  `SnapshotStore`; `SnapshotStore` legacy directory scans and dedupe drops
  are logged; canonical meta/index no longer inherit stale counts/next_row
  for missing canonical files; and legacy fallback plus `!storage doctor`
  are surfaced in the REPL.

## [0.17.0] - 2026-12-06

The resilience minor: the permission gate learned selectable deny/ask/auto/allow
postures, the LLM layer auto-continues transient errors and reports wasted
tokens, and platform writes became crash-durable with conflict-aware merges
and an apply intent log, while subagents learned transient classification
with bounded auto-resume and surface branch-merge conflicts instead of
losing content.

### Added

- **Selectable permission gate (PR #819):** deny/ask/auto/allow postures
  are selectable per session, so operators choose the enforcement level
  instead of a single fixed gate.

### Fixed

- **LLM resilience (PR #824/#829/#822):** transient errors auto-continue
  with a wasted-token report, prompt caching with cache_control falls back
  on 4xx, resumed turns get auto-continue parity, and retry backoff is
  unified behind `Rubik::LLM::Backoff`.
- **Crash durability (PR #825/#818/#831):** platform writes are
  crash-durable with fsync of parent dirs and surfaced data-fsync
  failures, buffer apply gained a crash-recovery intent log, and the
  recovery extends to buffer branch managers.
- **Subagent resilience (PR #814/#830):** transient failures get their
  own classification with bounded auto-resume and a tightened invoke
  contract, and branch-merge conflicts surface with the losing content
  retained.
- **Security & trust (PR #813/#816/#817):** the workspace trust store is
  written atomically, the agent-visible path grant works for workspace
  roots, and session scratch roots plus approval-unavailable denials are
  corrected.
- **Config (PR #815/#823):** workspace root keys are typed and the
  phantom key is removed (local audit reports are no longer tracked in
  the repo).

## [0.16.1] - 2026-12-05

The hardening patch: security classification and credential redaction
learned the remaining bypass shapes, the runtime teardown drains even when
interrupted and stopped pinning stale symbols, and a twenty-branch fix
wave hardened config trust boundaries, storage session resilience, REPL
input validation, sandbox shell grammars, LLM error surfaces, MCP/plugin
install recovery, AST Windows cache persistence and the subagent
lifecycle edges.

### Fixed

- **Security (PR #777/#778/#735):** escape decoding and extractor coverage
  in critical-path policy, system paths hidden in joined option values,
  noclobber and fd-prefixed redirects classified as writes, and every
  remaining credential shape masked in the redactor, MCP status display
  and config output.
- **Config trust (PR #779):** untrusted project config writes rejected
  along the filter's seams, env values and dotted paths validated,
  scalar writes to nested sections rejected, concurrent saves serialized
  with a sidecar flock, and project config creatable only inside the
  workspace.
- **Runtime (PR #781/#795):** teardown unwind is tracked and interrupted
  teardown still drains fully, signals defer past the drain, registration
  is rejected during the manager drain, context-satisfied edges drop
  before fiber cycle detection, reaped init units evict and completed
  task scopes dispose.
- **REPL input (PR #782/#792):** pasted bang command blocks dispatch line
  by line, replay recording is guarded, untracked aliases resolve,
  invalid limits and fields in operator commands are rejected, agent
  `!format` is staged through the buffer, and wake kicks retry at a fresh
  prompt with confirmations shielded.
- **UI (PR #792):** paint, display width and ANSI stripping are hardened
  and frame padding aligns with tab stops.
- **Storage & sessions (PR #786):** put counts are re-derived with the
  real session line logged, non-object json lines are skipped instead of
  aborting restore, meta.json non-objects, delete journaling order and
  type-row references are hardened, and requeued digests respawn while
  the session annal stays bounded.
- **Tools (PR #788):** integer params stay integer against non-numeric
  defaults, waits and delete/apply reporting are hardened, directory and
  NUL read diagnostics are honest, and indexed symlinked files are found
  by grep.
- **LLM & connect (PR #789):** in-band errors surface with retry state
  reset, empty in-band error bodies are ignored, the catalog cap lifts,
  provider limits are honored, and a diagnostic no longer truncates
  mid-entity.
- **Sandbox & platform (PR #791):** cmd/pwsh are gated with the resolved
  shell grammar (including quote-chain rejection), bwrap stops
  inheriting host env and limits, the polynomial quote regex is dropped,
  and popen_capture stays bounded when an orphan holds pipes.
- **AST & LSP (PR #794):** text-mode source is hashed so Windows cache
  saves survive, cache entries are validated with the writer's digest,
  parser failures are memoized without pinning stale symbols, the LSP
  first handshake disposal is guarded with a wider initialize timeout,
  and escaped LSP output is capped with hardened parsing.
- **MCP & plugins (PR #790/#798):** stdio close is resumable and
  oversized replies fail, manifest deletes serialize, interrupted
  installs and corrupt bootstraps recover, and a platform liveness probe
  catches stale installs.
- **Subagents & goal ledger (PR #787):** parked slots wake with lineage
  kept and children cascaded, forged goal-ledger stickiness is rejected,
  terminal ledgers retire, the pruner gate reconciles after an
  error-paused run, and orchestrator parses json tool calls before
  repairing newlines.
- **Dev tooling (PR #793):** parallel workers are killed on INT/TERM with
  only live workers signaled, and the slow-file list is read from its
  constant (dependabot bumps for `diff-lcs`, rubocop and
  `ruby/setup-ruby` in PR #734/#736/#737).

## [0.16.0] - 2026-12-04

The workspace-integrity minor: git merge readiness became a first-class
tool surface, subagents learned explicit tier inference and provider-gate
occupancy reporting, and the wave closed the drive-shaped workspace
containment escapes, hardened the subagent reap sweep and provider-gate
counters, and taught the goal ledger to return the current document on
conflict instead of losing valid operations.

### Added

- **Git merge readiness (PR #728, issue #724):** a new `git_status`
  merge-readiness surface reports whether a merge can proceed, with
  merge-base validation keeping stderr out of parsed output.
- **Provider-gate occupancy (PR #732):** subagents expose provider-gate
  occupancy and explicit tier inference from the prompt's leading intent.

### Fixed

- **Workspace containment (PR #725/#733):** buffer writes and diagnostics
  share a single containment authority, the drive-shaped path escape is
  closed and diagnostics fail closed, and Windows drive paths stay
  symlink-aware (issue #721).
- **Subagent lifecycle (PR #732/#726):** the reap sweep keeps a completed
  child's parent and stays within the supervisor cap, provider-gate
  counters are snapshotted atomically, and status additions respect
  module caps.
- **Goal ledger (PR #727, issue #723):** a conflict returns the current
  document while valid operations still apply, and partial patches plus
  search docs are clarified.

## [0.15.5] - 2026-11-30

The security-and-stability sweep: command classification and write-target
gating learned to resist bypasses, LLM endpoint credentials and streaming
redaction stopped leaking, and a nine-branch issue fix wave hardened
storage legacy migrations, AST lookups, LSP server startup, config
persistence, REPL policy enforcement, orchestrator JSON fallbacks and the
subagent/orchestrator edges.

### Fixed

- **Security (PR #703/#704):** command classification, critical paths,
  sandbox and secret persistence hardened; positional write targets stay
  limited to write commands; LLM endpoint credentials no longer leak into
  logs and userinfo redaction is non-backtracking (dependabot bumps for
  `tree_sitter_language_pack` and rubocop in PR #668/#669).
- **Storage (PR #718):** string replace honored, legacy basename
  migrations merged when the canonical dir exists, project identity
  disambiguated, and partial updates preserved.
- **AST (PR #719):** direct-map membership and status lookups kept
  working, canonical path and leaf-name indexes added for faster warm-ups,
  duplicate symbols removed and extraction/cache invalidation hardened.
- **LSP (PR #720):** servers start outside the global state lock
  (two-phase start) and concurrency-test joins widened for loaded CI.
- **Config + session (PR #712):** the default model spec and its alias
  persist atomically, and boot/replay stay resilient to malformed input.

### Changed

- **Issue fix wave (PR #705-#713):** subagents fail closed when a parent
  cannot prove its depth and spawn input validation tightened
  (PR #705), goal-ledger re-verifies after a status reset and prunes in
  linear time (PR #708), store writes and vakanuvis digest retries
  hardened (PR #707), self-evolution inputs and consent lifecycle
  hardened (PR #706), buffer/tool content boundaries and tool input
  validation hardened (PR #709), AST extraction and graph indexing
  hardened (PR #710), and diagnostics snippet reads confined with regex
  backtracking removed while compiler fusion keeps unrecognized errors
  visible (PR #711).
- **REPL (PR #702):** operator-only policy enforced, mistyped model forms
  rejected instead of silently switching the default, paste/teardown/notice
  lifecycle gaps closed, and command outcomes reported honestly.
- **CI (PR #713):** perf gate failures now propagate and workflows are
  hardened; docs refreshed to match the current runtime.
- **Hygiene:** redundant freezes on frozen literals dropped; suite-count
  windows refreshed after new regression tests.

## [0.15.4] - 2026-11-25

The taxonomy-and-tidiness patch: the unified `Rubik::Error` taxonomy finished
its sweep across `lib/`, config value handling was repaired and normalized
behind a single home, silent failure paths learned to surface, and a broad
quiet pass removed dead code, redundant log prefixes and unused requires.

### Fixed

- **Config parsing (PR #663):** `RUBIK_LOG_LEVEL` no longer aliases
  `ui.verbosity` behind the user's back, cyclic YAML aliases in typed scalar
  values are rejected, tool-worker death is classified under `Rubik::Error`
  so the orchestrator handles it like any other failure, and adapter/session
  fallback causes are logged at debug level instead of vanishing.
- **UI load order (PR #648):** the coupling between capability detection and
  the REPL `TeeIO` is resolved, so prompt echo no longer depends on
  initialization order.
- **Observability (PR #655):** silent failure paths across session, config,
  storage, connect and repl now surface instead of swallowing.
- **Security (PR #659):** catalog cache writes are hardened and secrets are
  preserved when an atomic-rename fails mid-write.
- **Docs + listeners (PR #650):** model role doc keys are corrected and a
  supervisor listener leak is cleaned up.

### Changed

- **Error taxonomy (PR #657, issue #652):** every `lib/` exception class now
  hangs off `Rubik::Error`, so a single `rescue Rubik::Error` covers the tree;
  the cancellation-refusal signal (`TaskCancelledError`) stays outside the
  taxonomy on purpose, and profile validation keeps its load-bearing
  `ArgumentError` parentage — both pinned by the new hygiene meta-test.
- **Refactors (PR #649/#654/#660/#661/#665):** `popen_capture` and task-manager
  start decompose into phases, command-gate verification splits into named
  phases returning argv analysis, MCP gains a public boot seam instead of
  private sends, and config typed-value normalization gets a single home.
- **Hygiene (PR #651/#664/#662):** dead code removed, secret/buffer/ui
  diagnostics logging centralized, redundant WARN prefixes dropped, the
  translation banner aligned and unused logger requires removed.
- **Test pins (PR #656/#658):** the agent execution command-spine registration
  and goal arg grammar, plus the MCP async boot slot/epoch seam mechanics,
  are pinned with dedicated tests.

## [0.15.3] - 2026-11-24

The hardening wave: eight fix branches landed back-to-back, closing
concurrency, buffer-integrity, security and tooling regressions across the
orchestrator, storage, config redaction, AST indexing and LLM streaming.

### Fixed

- **Concurrency (PR #641, #620/#626/#630/#636):** the priority heap invariant
  is restored after re-prioritization, index writes are serialized, and spawn
  guards cover the remaining race windows; stdio MCP teardown now passes
  spawn-time identity so the right child is killed.
- **Buffer integrity (PR #643, #628/#629):** buffer edits preserve binary
  bytes, and snapshots restore correctly after restart.
- **Security hardening (PR #646, #624/#637/#638):** every spawn path is
  gated, absolute helper paths are trusted, tool inputs are hardened,
  secrets are redacted in subscriber/listener error messages, rejected
  message previews escape control characters, and timeout kills thread the
  spawn identity through.
- **Orchestrator + REPL (PR #642, #619/#621/#635):** subagent completion is
  guaranteed (no silently dropped results), recent activity is kept, notice
  injection is atomic with window trim, and the terminal guard stays within
  the line cap.
- **Config secrets (PR #640, #622/#623/#625):** secrets are redacted in
  events, and dispatch no longer happens while holding the monitor.
- **AST indexing (PR #644, #627/#633):** parse status is reported honestly,
  index/cache paths are hardened against traversal, per-entry realpath is
  dropped from cache load, the first Go location parses, and binary-tagged
  source is normalized (CodeQL alerts cleared).
- **Buffer streaming (PR #645, #631/#634):** stream buffers are bounded and
  deadline frame body reads enforced in the LLM and LSP transports.
- **Snapshot (PR #645 wave):** startup restore is hardened against malformed
  and hostile files.
- **Dev tooling (PR #647, #632/#639):** temp-root cleanup is safe, the serial
  performance gate is documented with real CI signal, lock-probe timeouts
  are widened for loaded CI runners, and symlinked index locks are refused
  with the pool re-entry window closed (POSIX NOFOLLOW guarded for Windows).

## [0.15.2] - 2026-11-23

The suspend-and-redact patch: output-token truncation suspends a goal
instead of failing it, container driver output joins the redaction
pipeline — and three refactors collapse duplicated spawn-env, loop-context
and LSP-delegation patterns behind single seams.

### Fixed

- **Goals suspend instead of failing on output-token truncation (#614):**
  reaching the auto-continue ceiling while producing a large report used to
  fail the goal terminally. The truncation is now tagged terminal with
  `:output_truncated` and routed through the existing transient-error
  suspend path, so the goal is resumable with its loop, counters and ledger
  preserved; the continuation buffer flushes at the terminal so a resumed
  turn neither duplicates the stitched partial nor re-inherits exhausted
  strikes. A charset-less provider error body is also sanitized at
  `suspend_goal_turn` entry (the suspend path had the same
  `Encoding::CompatibilityError` gap the fail path had).
- **Container driver output is redacted (#615):** Docker, podman and
  bubblewrap drivers passed stdout/stderr/output through unredacted while
  ProcessDriver always redacted — a credential printed inside a container
  reached model-visible output unmasked. Result assembly now funnels through
  `Base#finalize_result`; podman also gains the named container +
  timeout force-remove cleanup docker already had, and redundant guard
  deduplication is dropped.

## [0.15.1] - 2026-11-20

The subagent-report-rescue patch: a report turn whose reasoning spends the
whole output budget is no longer thrown away — the channel continues the
turn instead of counting it empty, and salvages partial text rather than
failing silently.

### Fixed

- **Subagent reports survive output-budget truncation (#610):** the
  subagent channel ignored `finish_reason=length`, so a report turn whose
  reasoning spent the whole budget was counted as an empty response and
  died on the second strike, losing the report. The channel now reuses
  `ContinuationManager` to continue with a targeted nudge, stitches partial
  text across continuations, raises the per-request output cap (bounded)
  after a truncated turn, and salvages the last assistant message as a
  clearly marked result when the continue ceiling is exhausted — instead of
  an empty failure.

## [0.15.0] - 2026-11-20

The diagnostics-and-hardening minor: the LSP client learns pull diagnostics
and spec-compliant incremental sync, the connect wizard's opencode (Go)
preset becomes zero-prompt — and a broad fix wave closes credential leaks,
stream-pool poisoning, orchestrator lifecycle bugs, symlink and ANSI escape
bypasses, and a long tail of platform, buffer, and storage edge cases.

### Added

- **LSP pull diagnostics + incremental sync (#583):** the client captures
  `diagnosticProvider` at initialize and issues `textDocument/diagnostic`
  requests for documents whose snapshot is pending, recording `full` results
  through the same version-guarded path as push diagnostics (stale-version
  responses discarded, `unchanged` short-circuited, in-flight pulls deduped
  per document+version). Pull-only servers such as typeprof — the default
  Ruby server — now surface diagnostics instead of reporting "pending"
  forever. Under the negotiated Incremental sync kind, `didChange` sends one
  full-old-document ranged edit computed in UTF-16 code units; Full sync
  keeps the range-less form. `relatedDocuments` entries are now recorded
  too (#585), and the fallback scanner tracks a scope stack so top-level
  defs after a class body index at top level and nested modules yield
  `M::C` prefixes (#600).

- **Zero-prompt session header for the opencode (Go) preset:** the connect
  wizard's preset row pre-answers the session-header question — selecting
  `opencode (Go)` applies `x-opencode-session` automatically (one notice
  line instead of two prompts) and the confirm summary still names it.
  The question remains for custom endpoints and catalog picks.

### Changed

- Container sandbox drivers (Docker/Podman) now bind-mount each
  `allowed_dirs` entry read-write like Bubblewrap, so commands touching
  allowed external dirs behave identically across drivers (#591).
- Shared helpers deduplicated: `allowed_dir_mounts` hoisted into
  `Sandbox::Driver::Base`, and process env sanitizing delegates to the single
  `Rubik::Platform.credential_free_env` source (#608).

### Fixed

- **Security & sandboxing (#586, #590, #592):** task children spawn with
  credential-shaped host vars explicitly unset and task-log lines redacted
  and byte-bounded at `RingBuffer#push`; shell-plane critical-path writes
  re-resolve AST-derived targets with strict `resolved_path` so a committed
  symlink cannot redirect a write into `.git/`; and ANSI/CSI/OSC escapes are
  stripped from model-controlled tool args and dialog questions (both card
  variants) before they reach the raw terminal.

- **LLM transport & adapters (#587, #588):** a streaming callback failure
  now re-types as `StreamCallbackError` so a half-read pooled session is
  discarded instead of poisoning the next request; streaming usage keys are
  read with string spellings after `JSON.parse`; `router.mode fast/advanced`
  map to their forced roles instead of silently behaving as auto; and
  `.ts`/`.tsx` without `tsc`/`npx` returns unavailable instead of a false
  syntax error from `node --check`.

- **Orchestrator lifecycle (#593, #594, #595):** subagent tool-call ids
  include a per-run sequence so redeploys no longer re-emit ids the preserved
  history already carries, and the finish tool writes its pairing result
  row; `:budget_exhausted` units now count as dispatched work in the
  goal-completion guard so goals are not declared achieved over unfinished
  work; auto-continue absorbs prior partial rows on stitch; `continue_loop`
  disposes its stale per-run sub-context; `ask_question` pairs answers by
  `in_reply_to` question id so steering cannot pose as an answer; and the
  reaper sweep takes transcript probes out from under the supervisor lock.

- **Platform & process (#597):** deep path cleanup tracks a path stack so
  shared non-cyclic objects are no longer elided as `[...]`; the
  `popen_capture` watchdog sets `deadline_hit` only when the kill targets a
  still-live child; an explicit `timed_out` flag replaces exit-code-124
  inference; and preflight kills whole process trees.

- **LSP robustness (#601, #605, #609):** the reader rejects non-positive
  `Content-Length` and caps frames at 16 MiB, the diagnostic collector is
  keyed by file with an oldest-first eviction cap, the transport clears
  in-flight pulls on start/stop, and the `lsp.feedback_timeout` knob is
  honored for per-file queries.

- **Buffer, plugins, config, storage & session (#589, #596, #598, #599,
  #602):** snapshot persistence is debounced with a retention cap while
  in-memory undo granularity is preserved and `!diff` shares one decoding
  path; `add_plugin` guards derived names and refuses to silently heal a
  corrupt manifest; replayed turns no longer re-record into the active
  session; `Scoped#fetch` lets an explicit `nil` shadow a parent value; and
  `put(ref:)` aliases are validated against `REF_PATTERN`.

## [0.14.0] - 2026-11-19

The session-attribution minor: gateway plumbing that needed a stable
per-conversation identity arrives as a provider-scoped `session_header`
knob, subagent lanes learn provider-scoped retry knobs, the UI goes
English — and a large fix wave hardens sandboxing, the security
classifier, buffers, the AST graph, transports and the goal ledger.

### Added

- **Dynamic session header (`providers.<name>.session_header`):** gateways
  that require per-conversation session attribution — opencode's Go gateway
  hard-400s every request with `MissingSessionID` without
  `x-opencode-session` — are now first-class. Setting the knob on a
  provider spec makes every LLM request (root loop, subagents, and repair
  when its caller forwards `session_key`) carry
  `headers[<name>] = <UUID derived from the active session file>`, stable
  per conversation across `!resume` and restarts. A same-named header set
  explicitly in `providers.<name>.headers` or `llm.headers` wins —
  explicit beats automatic.

### Changed

- Subagent lanes now honor provider-scoped `providers.<name>.<retry-knob>`
  overrides (`max_retries`, `max_429_retries`, backoff, wall clock, ...)
  through the same `ProviderResolver` seam as the root loop — previously
  only the global `llm.*` spelling reached them.
- User-facing REPL, CLI and UI messages now render in English. Bilingual
  Turkish/English strings keep only the English half; `Vakanüvis` domain
  vocabulary, Turkish test fixtures and the generated `TOOLS.md` are
  intentionally unchanged. Turkish resume phrases (`devam et`) still work.

## [0.13.0] - 2026-11-17

The connect-wizard minor: provider binding collapses into an interactive
`!connect` / `rubik connect` flow that selects the provider from the
models.dev catalog, validates the key live, and routes the secret through
the existing SecretPolicy — while a review-and-CodeQL round keeps the
wizard's URL and key-normalization parsing linear-time and enriches its
model menus from catalog metadata.

### Added

- **Connect wizard (`!connect` / `rubik connect`):** an interactive provider
  setup wizard that collapses provider binding into a few answers — provider
  selection (pinned favorites plus the full models.dev catalog behind a
  type-to-filter submenu), a catalog-prefilled endpoint, a masked API key
  with live validation (auth failures re-ask; unreachable endpoints offer
  save-anyway), model selection from the provider's live list or the catalog
  (context limits written from catalog metadata), and role binding
  (default/fast/advanced). Nothing is written before the confirm step; the
  commit goes through the existing Config verbs so the key lands in the OS
  secret store and global scope is the default. The wizard is offered once on
  first run when boot resolves no LLM client (`connect.first_run_offer`
  knob), and the catalog cache (24h TTL, stale-while-error) lives under
  `~/.rubik/cache/`.

### Fixed

- **Wizard review hardening:** the provider-key trimming is linear-time
  (`delete_prefix`/`delete_suffix`, no anchored-alternation regex) to keep
  CodeQL's polynomial-ReDoS check clean; hostless http/https URLs are
  rejected; live model listings are enriched with models.dev catalog
  metadata (context limit, tool-call support); and success notes print even
  when the flow stores no secret (Ollama / env-var / skipped-key).

## [0.12.0] - 2026-11-17

The retry-and-resume minor: the LLM transport's hardcoded rate-limit and 5xx
retry budgets become typed, operator-tunable `llm.*` knobs threaded end to
end into both agent loops, and an error-interrupted REPL turn keeps its tool
history and resumes on the same Loop instead of forcing the model to
re-discover terrain from a summary — while a robustness round protects the
storage config from redaction, rolls back failed persists, hardens the
sandbox drivers against catastrophic fallbacks, scrubs the MCP server
environment, sanitizes terminal-escape output, and fixes goal token
double-counting.

### Added

- **Operator-tunable LLM retry budgets (`llm.max_retries`, `max_429_retries`,
  `backoff_base`, `max_wall_clock`, `rate_limit_max_delay`):** the transport
  layer's hardcoded rate-limit and transient-5xx constants become typed
  defaults tunable globally or per provider (English and Turkish
  configuration guides updated), threaded through the transport and both
  agent loops (root loop and subagent step runner) via a helper that passes
  only explicitly-set values so existing callers keep their built-in
  defaults; the Retry-After delay clamp is configurable end to end with the
  old ceiling preserved as the fallback.

### Changed

- **Failed free-text turns merge their tool history into conversation memory
  (#511):** a mid-run LLM error no longer drops the in-turn tool messages —
  the path-independent merge contract is wired into all three failure rescue
  bodies (LLM error, unexpected error, ^C) with the outcome text leading the
  window.

### Fixed

- **An error-interrupted free-text turn resumes on the same Loop (#511):** the
  REPL stashes the surviving Loop and an exact-match resume intent
  ("devam et"/"continue"/…) continues from the interrupted step counter with
  a `<turn_resumed>` marker instead of spawning a fresh Loop; resume-intent
  parsing is linear-time (CodeQL polynomial ReDoS) with a length-form slice
  guard.
- **Fiber retry resurrection, goal token double-count, and resume
  history/stash (#528):** the runtime retry path can no longer resurrect a
  disposed fiber, goal tokens are counted once, and loop history cursors use
  `ObjectSpace::WeakMap` so completed Loops are not retained.
- **Terminal escapes sanitized, conflict FrozenError, SSE UTF-8, router enum,
  fence tags (#530):** a robustness sweep across ui/buffer/llm/repair.
- **MCP proxy collisions, server restart on re-add, env scrubbing, and
  registry alias ownership (#527).**
- **Storage config protected from redaction, failed persists rolled back,
  digit hash lookup and atomic_write fixed (#529):** session-only semantics
  are preserved when a disk persist fails.
- **Catastrophic fallback regex enforced and sandbox drivers hardened
  (#526):** `/$x`-style patterns are classified as system paths and
  `resolved_path_under?` is reused.

## [0.11.0] - 2026-11-16

The schema-grammar minor: the goal-ledger stops teaching its schema through
failure — the bounded-retry protocol's rejection hints no longer carry the
only copy of the grammar, which is now derived from `Ledger::PRODUCTION_SCHEMA`
and surfaced on every static model-facing surface — while the extraction wave
keeps sweeping (an SSE parser and connection pool out of the LLM client, a
segment report out of the command gate, a circuit breaker out of the LSP
manager, an ignore-rules value object out of the context scanner), duplicated
invariants collapse onto single homes, the remaining `Kernel#warn` sites move
onto `Rubik::Log`, and the secret-store backends get hardened against IO
failures.

### Added

- **Goal-ledger schema grammar on static surfaces (#494):** a single-line
  grammar summary derived from `Ledger::PRODUCTION_SCHEMA` (schema SSOT, never
  hand-written) now appears in the `update_goal_ledger` tool description, as a
  state-independent `<vocabulary>` element on the Sigma XML page, and in the
  patch-budget-exhausted feedback — so a model no longer has to burn its
  rejection budget to learn the status enum, the required id, or the
  section-append rule. The exhaustion contract stays verbatim and rejection
  reasons are deliberately not cached.

### Changed

- **Remaining `Kernel#warn` call sites migrate onto `Rubik::Log` (#510):**
  all user-facing diagnostic emissions route through the sanctioned
  `Log.warn(:subsystem, message)` seam with message content (including
  `[WARN]`/`[SECURITY]`/`[DEPRECATION]`/`[BOOTSTRAP]` prefixes) preserved
  verbatim; only the two sanctioned `$stderr` sites remain.
- **SegmentReport extracted from CommandGate (#508).**
- **SSEParser and ConnectionPool split out of the LLM client (#505).**
- **IgnoreRules value object extracted from the context Scanner (#498).**
- **LSP circuit breaker and client provisioning extracted from Manager
  (#497).**
- **Duplicated invariants single-homed (#502):** SSEParser's two drain loops
  collapse into `drain_complete_events(final:)`, `post_stream_json` reuses
  `parse_and_validate_uri`, the MCP D5 boot gate resolves through one
  `boot_gate_open?` predicate, the Scanner's reserved-root rejections back
  onto one `reserved_root?`, and the two EXTENSION_MAPs get cross-reference
  comments so their deliberate divergence stays explicit.

### Fixed

- **Isolated `capability.rb` loads require `repl/tee_io` (#509):** an isolated
  load no longer NameErrors.
- **Three small goal-ledger and secret-policy defects (#496):** XmlRender
  escapes the finding `source_step` attribute (a corrupted suspend row could
  inject raw text into the conversation-history XML), `Ledger#update`
  validates patches inside the monitor, and SecretPolicy drops an unreachable
  store-failure guard.
- **SecretStore command backends hardened against IO failures (#495):**
  `IOError`/`SystemCallError` convert to `SecretStore::Error`, the stdin
  payload travels through `Platform.write_until` with a 5s deadline instead of
  parking `Config#set` on a full pipe buffer, the Linux backend clears prior
  items before storing (a re-set secret previously resolved to a corrupted
  concatenation), and the macOS reader keeps significant whitespace.

## [0.10.0] - 2026-11-15

The secret-store minor: provider credentials leave the config files for the
OS secret store (Keychain, Credential Manager, secret-service) behind
`rubik-secret:` pointers with a project-scope plaintext guard and a `!secrets`
command, abandoned tool workers get an opt-in grace-then-kill reaper — while
the extraction wave continues its sweep across the config dialects, the buffer
apply transaction, the storage search pipeline, the LSP JSON-RPC transport,
the MCP boot choreography, and the REPL lifecycle, and a robustness round
closes silent failures and unbounded pipe writes.

### Added

- **Secret store for provider credentials (#493):** plaintext
  `providers.<name>.api_key` values are no longer written to config files.
  Writes are routed to the OS secret store (macOS Keychain via `security`,
  Windows Credential Manager via PowerShell PasswordVault, Linux secret-service
  via `secret-tool`) and the config file keeps only a `rubik-secret:` pointer
  that resolves lazily at provider build time; an owner-only (0600)
  `~/.rubik/secrets.yml` file store is the honest fallback when no OS keyring
  is available. The `!secrets` command (`backend | list | has | delete |
  migrate`) reports statuses without printing values and migrates legacy
  plaintext keys in place.
- **`tools.timeout_kill_after` grace-then-kill reaper (#458):** an abandoned
  tool-call worker (its join budget expired, the result discarded) can now be
  reaped: when the knob is set, the worker is registered with a reaper thread
  and `Thread#kill`ed after the grace period, with the kill logged under
  `:tools`; workers that finish during grace are left to the existing
  late-completion log. Default nil = OFF, byte-identical to the current
  pure-abandonment behavior; invalid values warn and stay off.

### Changed

- **Nil-safe config-fetch dialects converge on `Layout.config_get`
  (#438, #489, #490, #491):** three hand-rolled dialects (respond_to? ternaries,
  private fetch_cfg/safe_config copies) collapse onto the existing single home,
  so a dotted knob resolves identically whichever file reads it; the two
  deliberate nil/false-preserving fetches stay untouched per their ruling
  comments.
- **Project-scoped secrets refused by default (#493):** `!config set
  providers.x.api_key … --project` and project-scoped provider writes holding
  plaintext keys fail with guidance (`--global`, `api_key_env`, or
  `!secrets migrate`) — project config files live inside the repository and
  leak through commits. The schema-backed `security.allow_project_secrets`
  flag restores the legacy behavior, resolved from operator trust only (a
  project config cannot enable it for itself). Project-scope store names carry
  a `.project` suffix so the two scopes can never swap each other's credential;
  `!config get/list`, the `!config set` echo, and `!provider set` no longer
  display secret values; untrusted-workspace filtering now also drops the
  `providers` section.
- **Truncator kept-window accounting single-homed (#439):** the four copies
  of the six-step byte-budget cut + scrub + omitted-accounting block collapse
  behind `clamp_head`/`clamp_tail`/`window_result` with the two sanctioned
  notice spellings pinned byte-identical.
- **Traversal and file-not-found disclosures single-homed on BaseTool
  (#440):** `traversal_blocked_message` and `file_not_found_message` own the
  allowed-roots construction and the twin fuzzy-matching blocks that
  list_files/grep_search/read_file/replace_file_content each hand-copied.
- **Adapter-command execution helpers single-homed on Commands::Base (#441):**
  the pre-execution auto-apply choreography, the adapter fallback selection,
  and the failure-diagnostic rendering that !test/!lint/!format/!sh each
  carried move behind `pre_execution_apply`/`adapter_for`/`render_diagnostic`
  with the pinned message wording byte-identical.
- **Guard/trust plane split out of OverlayStorage (#465):** path containment
  and trust/bootstrap screening move verbatim into `Runtime::OverlayGuard`
  (127 LOC) with the injected-guard kwarg seam preserved and the Kind adapter
  merged into the single class body; OverlayStorage drops 623 → 558 LOC.
- **REPL lifecycle's notice routing extracted into NoticeRouter (#469, #485):**
  the MCP boot notices, subagent event routing, and reactive-wakeup half of
  lifecycle.rb move into `REPL::NoticeRouter` with the queue/mutex/token state
  owned there and the safe-notice-print fallback single-homed; the Shell
  public surface is unchanged.
- **LSP JSON-RPC transport extracted from Client (#470, #484):** process
  spawn/teardown, the framing reader thread, request/response correlation, and
  the sanitized spawn environment move into `LSP::Transport` (~700-LOC Client
  split), with `shutdown` the exact LIFO inverse of spawn; the typed LSP
  protocol API stays on Client.
- **Buffer apply transaction extracted (#472, #483):** the two-phase apply
  (atomic writes, external-conflict detection, TOCTOU containment re-check,
  structured `ApplyFailedError`) moves into `Buffer::ApplyTransaction`; the
  Manager public API and last_* recording contracts are unchanged.
- **Storage search pipeline's pure text layer extracted (#473, #482):**
  `Storage::Search` owns tokenization, haystack construction, and the
  token-AND candidate gate; `Store#search`/`#search_ranked` delegate with
  identical scoring, ordering, and tie-breaking.
- **WorkspaceApproval value object extracted (#474, #487)** and the Loop-side
  goal-resume window concentrated into `Orchestrator::ResumeWindow` (#475,
  #486) — ctx.extend lifecycle, the cross-process history prefix, and the
  goal_resumed marker discipline become testable without running a turn.
- **MCP boot choreography threaded through a BootRun object (#460):** entries /
  connected / outcomes / boot_epoch stop travelling as mutable side-channel
  parameters; the absence-owes-stop rule becomes the named `owes_stop?`
  predicate; monitor-hold boundaries and epoch gates are verbatim, manager.rb
  drops 639 → 515 lines.
- **The dual popen3 + reader-thread implementations single-homed (#461)** and
  `execute_free_text` split into named phases on InputExecution (#462) with
  statement order, messages, and history mutation preserved verbatim.
- **The four unrelated StateError classes unified under `Rubik::StateError`
  (#463):** one rescue target for state-machine violations while keeping the
  module-qualified names, and six bare `raise "string"` sites on public APIs
  typed under `Rubik::Error` with one small class per module.
- **Direct `$stderr` writes routed through Rubik::Log (#455, #467):** only the
  two sanctioned sites write $stderr directly; overlay bootstrap refusals and
  the synthesis-gate downgrade warn emit via `Log.warn(:security)`, and the
  constructor-default loggers gain `Rubik::Log.forwarder(subsystem)` so they
  respect `RUBIK_LOG_LEVEL` and the single-line format.
- **`verify_command_safety!` split into named phases (#457):** the 165-LOC
  orchestrator reads as the AST fast-path condition, the fail-closed allowlist
  valve, the three block sites, and the interactive-approval step; decisions,
  messages, and audit events unchanged.
- **The shared goal-resume choreography extracted from GoalSession (#459)**,
  white-box test coupling reduced across the worst offenders (#464, #476,
  #488, #492), direct unit coverage added for OverlayGuard, BootRun, and
  Platform::Process (#478) and the input_execution phases (#477, #481), and
  raw-sleep cooldown assertions replaced with bounded polling (#456).

### Fixed

- **send_input pipe write bounded and the start registration window closed
  (#466):** a child that stops reading stdin can no longer deadlock kill,
  status, logs, and process shutdown — the write happens outside the manager
  monitor with a deadline-bounded `Platform.write_until` loop, and a failure
  between spawn and task registration now rolls back by killing the child.
- **Review-sweep robustness gaps closed (#468):** the kernel dispatcher's
  stopped-check + queue-push is atomic under the lock (no more stranded events
  wedging sync_drain), the LSP did_* rescues log instead of silently returning
  false, the MCP stdio child-died diagnostic captures the pid before teardown,
  and kill_tree gives TERM a bounded 200ms grace window before KILL escalates.
- **popen_capture wall clock bounded by a deadline watchdog (#479, #480):**
  the kill now always lands before the join — a deadline breach kills the
  child tree first and raises `Timeout::Error` only after the popen3 block
  returns, instead of racing the unwind.
- **Silent-failure health sweep closed (#443):** corrupt JSON lines dropped
  during session restore are logged with their line number, the at_exit sweep
  is error-isolated per manager, a failed `docker rm -f` in the ensure warns
  instead of vanishing, and five grep-verified dead methods are deleted.
- **Late completion of an abandoned tool worker logged (#442):** the worker's
  ensure records an honest warn — which tool, how long the call took, and
  whether it finished with a raise or a discarded result — closing the
  observability gap while the budget still bounds turn latency.

## [0.9.1] - 2026-11-14

The hardening-and-single-homing patch: overlay commands seal their default
wrap and compare manifest hashes in constant time, the Guard god-file splits
into five deep modules with the allowlist gates failing closed, MCP stdio
spawns get host-runtime scrubbing and a per-server credential policy, the
parallel-stable test gate retires the capacity-flake adjudication burden
(#384) — and the single-homing wave collapses duplicated logic across the
BM25 ranker, LSP document store, goal session, preview truncation, and the
overlay kind adapter.

### Added

- **MCP stdio credential policy (#429):** MCP stdio servers keep inheriting the
  host environment (minus the bundler/Ruby runtime variables the spawn-hygiene
  scrub already unsets) — a non-breaking default, since many real servers
  legitimately need operator credentials. A per-server `inherit_env:` option
  (default `true`) opts out: with `inherit_env: false`, variables matching
  `/_(API_KEY|TOKEN|SECRET|PASSWORD)$/` (case-insensitive) are additionally
  unset for that server's subprocess, leaving the sanitized base plus only its
  explicit `env:` entries. Explicit `env:` entries always win in both modes.
  The policy is documented in `docs/reference/environment.md`, the README
  security notes, and the workspace-trust notice.

### Changed

- **Guard split into five deep modules (#413):** `AuditLog`, `PathPolicy`,
  `Allowlist`, `CommandGate`, and `SynthesisGate` each own one security
  concern while `Guard` stays the delegating composition root (explicit
  delegating defs, no `method_missing`); historical `Guard::` constants
  alias to the owning module, and every security-sensitive move is
  verbatim.
- **Allowlist matching and its fail-closed valve single-homed (#401,
  #425):** the token-prefix match collapses behind one `allowlist_match_argv?`
  core feeding both AST and raw paths, the four verbatim fail-closed
  allowlist evaluations in CommandGate delegate to one helper with identical
  deny semantics, `Classifier::Engine.builtin_dangerous?` becomes the public
  predicate, and the dead `DANGEROUS_SYSTEM_ROOTS` constant is deleted.
- **Overlay command/tool quadruplets parameterized behind a Kind adapter
  (#419):** save/delete/load collapse onto shared skeletons with the 22
  public methods unchanged, the corrupt-manifest fail-closed contract is
  single-homed, and byte-exact header emission is pinned by new tests.
- **LSP DocumentStore extracted (#418):** the four per-document hashes and
  the three hand-rolled restore-on-failed-send rollbacks collapse into one
  snapshot/restore helper; the lock-order invariant is single-homed and
  the `did_close`/`did_change` failed-send restore coverage gaps are
  closed.
- **GoalSession extracted from agent_execution (#414):** the 21 `!goal`
  lifecycle methods move byte-identical into `Orchestrator::GoalSession`
  and the duplicated goal-shaped orchestrator-loop stanza folds into one
  builder; the command file shrinks 712 → 249 LOC.
- **BM25 ranking extracted into Storage::Ranking (#415):** the scored-search
  math (Okapi scoring, field-tier bonuses, ordering) moves behind one pure
  entry point with `Store#search_ranked` keeping its exact contract; the
  dead backward-compat hash branch is dropped.
- **Preview truncation markers single-homed in Truncator (#402):** six
  modules carrying three drifting marker spellings delegate to new
  `clip`/`clip_line` homes with byte-for-byte legacy output pinned.
- **Questioner poll replaced with a condition variable (#434):** the 100 ms
  answer poll becomes an unsynchronized-free condition-variable wake, the
  lifecycle repair tool's `execute` splits into discover/verify/promote
  phases (#435), and plugin/overlay integrity records share one manifest
  store (#436).
- **Parallel-stable test gate (#417):** `rake test:parallel:stable` and
  `rake test:stable` select the timing-insensitive subset (383 of 404
  unit files), parallel runs export `RUBIK_TEST_PERF_RELAX=1` so the
  wall-clock budgets degrade to report-only warns, and bounded `wait_until`
  waits replace raw sleeps — closing #384.
- **Toolchain bumps (#420, #422):** `tree_sitter_language_pack` 1.25.0
  (with the ZigWalker teaching both grammar spellings across the pack
  range) and `prism` 2.1.0.
- **Reference docs refreshed (#433):** `RUBIK_TRUST_WORKSPACE` and
  `RUBIK_TEST_ROOT` join the environment table, and a stray duplicated
  0.7.1 changelog block is removed.

### Fixed

- **MCP stdio spawn hygiene (#424):** stdio servers no longer inherit the
  host bundler/Ruby runtime variables; the LSP scrub single-homes as
  `Rubik::Platform.sanitized_spawn_env` with explicitly configured `env:`
  entries merging on top and winning.
- **Overlay integrity comparisons (#431):** overlay manifest hashes are
  compared in constant time via the same `secure_compare` helper the
  plugin packages already used.
- **Probe-shape tokenization fails closed (#430):** a quote-corrupted
  command can no longer tokenize as a read-only probe and ride the
  safe-probe exemption; the fallback yields nil and the gate denies.
- **TaskManager guard fallback and adapter sink validation (#410):** a
  TaskManager constructed without a Guard falls back to a fresh fail-closed
  one, and custom test/format adapter commands are validated through the
  guard at execution sinks, closing the promotion TOCTOU.
- **Default overlay command wrap sealed (#412):** bare-body overlay
  commands wrap into a sealed 2-arity handler on the deny-list path, and
  the arity-3 raw-shell trust model is documented at both sites.
- **Boot-time config warnings surfaced (#411):** accumulated config
  warnings print once per boot through the REPL notices seam with a
  mirrored stderr `Log.warn`, and `RETIRED_KEYS` emits the tailored
  `network.allow` deprecation.
- **Dispatcher failure logs carry the error class (#432)** so a subscriber
  or dmesg failure says what failed, not just that it failed.
- **Bare rescues narrowed, LSP handshake failure logged (#400):** five
  bare `rescue` clauses no longer swallow Ctrl-C, and `Client#start`
  emits the handshake failure cause before stopping.
- **test-unit `omit` swapped for minitest `skip` (#416):** all 18
  capability-guarded call sites would have raised `NoMethodError` the
  moment their guard fired; now they skip.

## [0.9.0] - 2026-11-09

The permission-architecture minor: subagent command permissions, the
synthesis security gate, and tool visibility are overhauled end to end
(F1-F8 command classifier, trust discovery, sealed contexts, admission
policy), the goal-ledger aligns SKILL.state with arXiv:2608.26263, context
assembly hardens its budget boundaries and injection defense — and the
single-homing wave continues (bounded-queue worker, event-name vocabulary,
sigma-row grammar, sealed-context deny-list each collapse to one owner).

### Added

- **Subagent tool admission single-homed behind one policy (#393):** the
  dynamic-origin vocabulary, risk ladder, per-plane rules, and capability
  labels live in one `AdmissionPolicy` while the executor stays
  `ScopedRegistry`; unknown planes raise at the boundary, every non-builtin
  origin is ladder-gated on research/coder, a caller-provided `tool_filter`
  is rejected up front (the installed-filter marker keeps re-registration
  legal), and filter-less type_defs fail the label simulation loudly.
- **Subagent command permissions, synthesis security gate, and tool
  visibility overhauled (#392):** the classifier command DB expands with 19
  command families, workspace trust discovery and interactive approval land,
  Ruby synthesis decouples from the shell classifier with
  `SynthesizedCommandContext` sealed, preflight goes conditional, and the
  2-arity sealed tool context arrives; the review round closed the sealed
  `tool_registry`/`tools` escape, preflight verdict spoofing
  (`exit!`/`SystemExit`/strict-boolean verdict), the nil-type_def silent
  grant, and several silent downgrades that now warn.
- **Permission & authorization architecture hardening (F1-F8) (#391):**
  synthesis forbidden capabilities block constant-aliasing escapes
  (Kernel, File, ENV, ObjectSpace, Rubik, Fiber); `.rubik/**` joins
  `Guard::DEFAULT_CRITICAL_PATTERNS` and untrusted project configs get
  sensitive keys stripped; `RepairProbe` is confined to a diagnostic
  whitelist behind `Guard#verify_command_safety!`; `rubik --trust` CLI flag
  for trusted workspaces; `!mcp` mutating commands restricted for agent
  callers; classifier Windows dangerous roots and HOME prefix detection
  fixed with `critical_path?` verification on shell write paths; relative
  traversal blocked in `BaseTool.normalize_path_filter`;
  `buffer.model_can_apply` enforced with `!autoapply`/`!format` agent-caller
  guards.
- **GoalLedger aligned with arXiv:2608.26263 (#389):** continuous
  observation projection hooks `BudgetManager#evaluate_context_compaction!`
  so banked tool observations are projected without waiting for ceiling
  exhaustion, verbose assistant reasoning is pruned on banked calls,
  deterministic RFC 6902 index attributes land on ledger list items,
  `rubik://goal/ledger.json` exposes machine-readable state, `DeepOps#
  deep_freeze` freezes in-place, and the declarative verification specs are
  documented in system prompts.

### Changed

- **`network.allow` alias retired; buffer-sync writers derived from
  Declarations (#397):** the deprecation listener names the
  `sandbox.allow_network` replacement and SECURITY.md states honestly that
  config-file entries are silently ignored; the LSP buffer-sync writer set
  is derived from tool Declarations instead of a hand-maintained list.
- **Event-name vocabulary single-homed in a zero-require leaf (#396):**
  `lib/rubik/events.rb` owns the bus event names; every emit/subscribe site
  uses the shared symbols so names cannot drift from their single home.
- **Bounded-queue worker skeleton single-homed (#395):** atomic admission,
  idempotent shutdown, busy accounting, and the guarded dispatch-failure net
  live in `Rubik::Concurrency::Worker`; pruner and vakanuvis harnesses
  migrate onto it.
- **Sigma-row grammar single home; verifier seam narrowed (#388):**
  `GOAL_LEDGER_TAG`/`LEDGER_DRIFT_TAG` live in the prompt layer (consumed by
  XmlRender, DriftNote, the injection-escape site, and the new
  `drift_message?` predicate), the ledger's byte-for-byte reimplementations
  are deleted, and `Verifier.at_step_boundary!` speaks values instead of
  reaching through the loop object.
- **Max-steps terminal carries a structured reason (#387):** `reason:
  :budget_exhausted` on the terminal hash; both consumers (goal
  auto-continue, ask-continue) branch on the symbol instead of
  substring-matching the English prose, so rewording can no longer dead the
  `agent.goal_auto_continue_limit` knob.
- **Goal-ledger copy families consolidated (#385):** `stamp_row!`, a shared
  `DeepOps` page, schema-derived seed/snapshot/load-check with a tripwire
  test, and `Ledger.load` give the stamp, deep-copy discipline, and sigma
  vocabulary single owners; dead `Verifier.stale?` and `Patch#raw_bytesize`
  deleted; five degradation pins kept green through the refactor.

### Fixed

- **Context assembly, budget boundaries, and injection defense hardened
  (F1-F9) (#390):** tool schema tokens reserved in compaction with unified
  max_output_tokens resolution; dynamic system prompt fingerprinting with
  in-place refresh on tool/skill/subagent changes; protocol files capped
  (highest priority only, 8k tokens) with closing-tag sanitization; XML
  escaping in custom command rendering; LSP diagnostics capped at 50 with
  error-first priority; 'self' subagent inherits protocol XML and the
  environment line; `sanitize_dialogue_turn` validates roles and neutralizes
  unescaped pin tags from prior turns; `SystemCallError`/`EncodingError`
  handled in git branch detection.
- **Suspend tokens assigned absolutely and reported honestly (#386):** the
  transient-ClientError rescue passes real `orchestrator.total_tokens` into
  the suspended terminal (was zero), `GoalState#suspend!` assigns absolutely
  instead of additive `+=` so suspend→resume→suspend no longer
  double-counts, and dead `GoalState#record_tokens!` is deleted.

## [0.8.1] - 2026-11-06

A reliability-and-single-homing patch: the kernel hardens the spatiotemporal
invariants (failure rollback, lock ordering, queue observability), the subagent
family converges on guarded state machines and truthful reporting for unborn
work, and five duplicated helpers (config_get, pagination window, coeffect
resolution, attention vocabulary, tombstone table) each collapse to one owner.

### Changed

- **Per-tool coeffect resolution unified behind `BaseTool#service` (#383):**
  each builtin's private "fetch a service (or its subagent-plane fallback)"
  dance now delegates to one Services-delegating helper, closing issue #368;
  nil-guard on the fallback mock tightened in both `BaseTool#service` and
  `SubagentToolHelpers`.
- **Shared pagination window extracted (ResultArchive ≅ TranscriptReader)
  (#381):** the duplicated page-window slicing (offset/limit, ellipsis
  framing) moved into one module closing issue #374; the predicate exposed
  via `alias_method` to satisfy rubocop without renaming call sites.
- **Five `config_get` copies converged on `Layout.config_get` (#382):** the
  string/symbol dotted-key access duplicated across five call sites now
  delegates to one superset helper closing issue #373.
- **DeferredSpec transitions guarded like the family contract (#372):** the
  raw `attr_accessor` written from six supervisor sites became a
  `TRANSITIONS`-guarded machine (`mark_spawning!`/`requeue!`/`cancel!`,
  fail-loud `StateError` on undeclared edges, same-state idempotency,
  first-reason-wins cancellation), so an illegal edge can no longer fail
  silently and `cancel_spec!`'s inline twin is gone.
- **Attention vocabulary derived from Lifecycle (#376):** the tool plane's
  hand-copied "needs attention" state set moved beside `TRANSITIONS` in
  `lifecycle.rb` (`PARKED_STATES`/`ATTENTION_STATES`, `parked?` recomposed
  under one monitor acquisition); `TranscriptReader::ACTIVE_STATES` drops
  its dead `:queued` entry — an Instance can never hold that state.
- **Tombstone table single-owned (#370):** the finished table is born in the
  constructor alongside `@instances`/`@deferred` instead of relying on nine
  defensive `@finished ||= {}`-style sites across seven files; semantics
  unchanged.

### Fixed

- **Kernel & Runtime Composability & Resilience Hardening (F1-F5) (#380):**
  - **Fiber Failure Reversibility (F1):** `ComponentFiber#activate!` now rolls back partial inverses on `Interrupt`, `SystemExit`, and non-`StandardError` signals before re-raising, eliminating leaked sub-contexts and unexecuted inverses.
  - **Fail-Fast Provide on Disposed Context (F2):** `Context#provide` and `Manager#provide` now raise `ContextDisposedError` when invoked on a disposed context/manager instead of silently dropping services.
  - **Context Dispose Lock-Order (F3):** `Context#dispose` now resolves `dmesg` outside `@monitor.synchronize`, preserving strict parent→child locking across context hierarchies and preventing latent deadlocks.
  - **Monitor Scope Decoupling (F4):** `Init#kill_all`, `Init#reap_dead_units!`, and `Manager#dispose!` now take snapshots under the monitor and invoke external teardown/kills outside the lock, preventing blocking of supervisor inspection methods (`Init#get`, `Manager#active_fibers`).
  - **Dispatcher Queue Watermark Observability (F5):** `Dispatcher#post` now emits a warning to the logger and `dmesg` when queue depth reaches high watermarks (`DEFAULT_WARN_QUEUE_DEPTH = 1000`), enhancing event queue visibility under high throughput.
- **Redeploy rolls back its transaction like spawn (#371):** a settle race
  (reaper archive/kill between the redeployable? check and the guarded reset)
  or any raise after the irreversible `redeploy_for!` mutation previously
  leaked the freshly extended child context, a mutated instance, a registered
  unit — and when `start_async` flipped then aborted, a `:running` zombie
  holding a concurrency slot forever; the spawn-style rollback now covers it.
- **Queued and launching specs reported truthfully (#375):** `invoke_subagent`
  no longer answers `:queued` for a requeue the cancelled-guard refused,
  `send_message` to a queued spec names the deps and the real next actions
  instead of "redeploy it" (false twice over), and the REPL list prints
  "queued/launching (waiting on: ...)" instead of "ended (0.0s)" for a
  mid-launch spec.
- **Deps:** `tree_sitter_language_pack` 1.22.1 → 1.23.1 (#379), rubocop dev
  dep 1.92.1 → 1.92.2 (#378), CI `actions/cache` v4 → v6 (#377).

## [0.8.0] - 2026-11-05

A configuration-architecture minor: the write plane goes strict — typed
schema enforcement, layered composable configuration with delta pruning,
and a universal 12-factor environment loader — while the toolbelt deepens
around it (single-homed argument access and output normalization,
tool-owned plane membership, tool-owned terminal flag) and the vakanüvis
recall plane is extracted from the Harness. Existing configs carrying
out-of-spec values (a removed `buffer.auto_apply` value, an out-of-range
integer) will fail boot loudly — the value was never reaching a consumer
anyway.

### Added

- **Layered composable configuration (#362):** a five-layer model
  (`@defaults` → `@global` → `@project` → `@env` → `@session`) with
  automated delta persistence that prunes redundancy against
  `DEFAULT_CONFIG` on save; `config.extend` scoped child configurations
  for subagent context isolation; strict typed schema validation
  (`Schema`) with boundary checks and scalar coercion; a 12-factor
  universal environment loader (`RUBIK_<SECTION>_<KEY>`) with a legacy
  deprecation bridge; revertible configuration mutations
  (`set_revertible`) with reactive delete events; and lifecycle-aligned
  observers (Sandbox::Runner, REPL observers) bound to `Context#on_dispose`.
  The `!config set` operator surface is hardened to be operator-only
  against autonomous agent tampering.

### Changed

- **Single-homed model-supplied argument access in `BaseTool#param`
  (#367):** ~110 builtin call sites across four string/symbol
  normalization dialects (||-chains, `.to_i/.to_s.strip` postfix,
  `== true` flag compares, hash-fetch) now delegate to
  `param(args, *keys, type:, default:)`, keeping the old chains' byte
  semantics — string key before symbol key per key, first non-nil wins,
  `false` falls through to the default exactly like the old ||-chains,
  type coercion applied to the resolved value and the default. The three
  densest files (files, grep, dmesg) migrate first; remaining builtins
  migrate per-touch, and rescue ladders stay deliberately untouched.
- **Tool-output normalization single-homed (#365):** the root StepExecutor and the
  subagent ToolDispatch each carried a private copy of the carrier
  classification (Result / status-duck / raw string), the error-prefix
  lexicon and the truncation-knob fetch. Both planes now delegate to
  `Rubik::Tools::ResultNormalizer`; the parity suite stays as anti-drift
  insurance and a non-fetchable config object now warns once instead of
  silently dropping operator-set truncation limits. Subagent-plane edge
  cases (blank error first line, error?/failed? precedence) unified onto
  the root behavior, pinned by tests.
- **Tool plane membership declared on the tool (#366):** ScopedRegistry's
  hand-maintained `ROOT_ONLY_TOOLS` / `BUFFER_BOUND_TOOLS` name lists now
  project from the tools' own `Declaration`s (`root_only:`, `buffer_bound:`)
  via `Catalog` — the same declaration→projection pattern the archetype
  allowlists, spawn set, write gate and maestro gate already use.
- **Vakanüvis recall plane extracted (#363):** the deterministic recall prose and
  the RECALL_* policy constants moved out of the Harness thread core into
  a pure Recall module - Harness#recall is now a one-line delegate, the
  verbatim first_body_line duplication between Harness and Orientation is
  gone, and Orientation/DistillGate no longer reach into Harness constants.
- **Terminal flag and plane rebinds declared on the tool (#369):** finish
  was string-compared at four dispatch sites — `Declaration` gains
  `terminal:`, the FinishTool declares it and `Catalog` projects
  `terminal_tools`, with the name compare kept as the duck-typed fallback
  so fake registries and Declaration-less finish tools still complete the
  turn. The five tool classes ScopedRegistry case-matched onto the
  subagent plane now own `rebind_to(ctx)`, reusing their own
  `resolve_supervisor`; constructor knowledge and the rebind live in one
  place per tool.

### Fixed

- **Strict typed schema enforcement (#364):** `Config#set`, `Scoped#set`, and
  `Scoped` constructor overrides now reject values that violate
  `Schema::DEFINITIONS` (previously the validation result was ignored —
  e.g. `set("agent.max_steps", 0)` was silently accepted). The per-key
  prompt-grace escape hatch is gone; the schema is the single validation
  authority, including whole-section writes (nested leaves are coerced
  first) and boot-time merged-tree validation. The stale
  `buffer.auto_apply` enum gained the documented `on_test`/`on_finish`
  modes, `sandbox.driver` became free-form (the driver registry is
  plugin-extensible), and `tools.call_timeout` accepts `0` as its
  documented off value.
- **Phantom legacy env mappings removed (#364):** six `LEGACY_MAP` entries pointed
  at config keys no consumer reads (their real consumers read ENV
  directly), so their deprecation advice was false and the mapped values
  tripped "Unknown config key" warnings. Only config-backed legacy
  variables remain.
- **CodeQL ReDoS and sanitization alerts resolved:** the four polynomial
  backtracking quantifiers from the previous ReDoS pass converted to
  possessive forms whose boundaries are forced by characters outside
  their classes (captures and match results unchanged, backtracking
  removed), and listing titles truncate before escaping so an escape
  pair can no longer be cut in half. Closes the 5 open code scanning
  alerts (#12, #33, #34, #35, #36).
- **Storage markdown cell escaping single-passed:** the two-gsub
  backslash-then-pipe chain replaced with one pass over the character
  class; the mapping is byte-identical (backslash doubles, pipe gains a
  backslash) and truncation can no longer split an escape sequence.

## [0.7.1] - 2026-11-04

An LSP maturity patch: the language-server integration comes back from
its first full review with twelve findings closed — symmetric coeffect
retraction, honest restarts, protocol capability declarations, and
Windows path correctness — and gains a references tool, a diagnostics
feedback timeout knob, and a `!lsp reset` escape hatch for tripped
circuit breakers.

### Added

- **LSP references tool (`lsp_references`, aliases `lsp_refs`/`find_references_lsp`)
  (#361):** finds the call and reference sites of a symbol through the language
  server instead of text search; declared with explicit `lsp:<lang>` REQUIRES
  coeffects so it degrades honestly when no server is live, and the built-in
  tool count rises to 36.
- **Diagnostics feedback knob and breaker reset (`lsp.feedback_timeout`, `!lsp reset`)
  (#361):** the seconds to wait for compiler diagnostics after a buffer sync or
  file write are configurable (default 0.5s unchanged) with `wait_for_diagnostics`
  polling; `!lsp reset [lang]` clears tripped circuit breakers without a full
  restart; the default Python server moves to `ruff server`.

### Fixed

- **LSP review remediations (#361):** client loss retracts its coeffects
  symmetrically through the new `Context#unregister_disposable`, so
  provide/unprovide cycles return the Omega accumulator to baseline instead of
  growing it; restart stops the dangling process before relaunching and isolates
  the Bundler env from the client child; the initialize request declares
  `workspaceFolders` and the workspace capability, with `open_close` sync
  inferred when omitted alongside incremental sync; the REPL shell dispatches
  `did_close_file` for unindexed and deleted files; Windows file URIs decode
  correctly and relative paths normalize case-insensitively, with absolute
  Windows drive paths preserved by diagnostics collection on posix runners.

## [0.7.0] - 2026-11-03

A turn-stall-and-honesty minor: `list_files` and `grep_search` never
trigger a synchronous full scan again, partial context scans disclose
themselves instead of serving truncated truth as clean, huge session
roots get boot-time guidance instead of a silent minutes-long warm
walk, and a single stalling tool can no longer pin the whole turn —
the first dispatcher-level call budget lands as an off-by-default knob.

### Added

- **Bounded tool execution (`tools.call_timeout`, `tools.call_timeout_overrides`)
  (#355):** an off-by-default dispatcher budget applied at the tool-dispatch seam
  on both orchestrator planes; a fired budget returns an honest error result (the
  call is abandoned, not killed) and the turn continues, with the timeout visible
  via `!dmesg -s tools`. Precedence: an explicit env disable
  (`RUBIK_TOOLS_CALL_TIMEOUT=0`) wins over everything, per-tool overrides refine
  the resolved global, and the env budget beats the config file. Knob unset means
  byte-identical inline execution.
- **Huge-root guidance (`context.huge_root_notice`, `context.boot_scan_on_huge_root`)
  (#356):** a session root that looks like a huge tree (the user home directory, a
  filesystem root, or a root holding OS data directories) now prints one guidance
  notice at boot and skips the boot-time warm scan; `!context scan` is the explicit
  opt-in, and the knob restores the boot walk. Ordinary repositories boot with no
  new output.

### Fixed

- **Partial context scans are disclosed instead of served as truth (#357):** the
  scanner records every dropped-subtree abort into a completeness verdict that
  `Index#status_summary` publishes under the same lock as the files; `!context
  scan` reports `finished PARTIALLY`, `!context status`/`stats` show the flag,
  and `list_files`/`grep_search` append a PARTIAL note to answers served from a
  truncated index (hits, no-matches, and ignored-directory verdicts alike).
  Completed scans produce byte-identical output.
- **Tools never scan (#358):** an empty context index no longer triggers a
  synchronous full walk inside `list_files`/`grep_search` — in a session rooted
  at a large non-repo tree that walk ran for minutes inside the turn and, the
  Ruby walker holding the GVL, stalled the whole REPL with it. An empty index
  now answers honestly ("not ready, run `!context scan`"), the ignore-rules
  explanation is reserved for indexes that were actually built, grep's
  memory-only dirty-buffer searches disclose their scope on hits and no-hits
  alike, AppData moves to the root-anchored hard-prune set (`.ollama`/`.zcode`
  join the default ignores) with the rg prune globs gaining the any-depth forms
  the Ruby side always applied, and `!context scan` warns on an empty result
  instead of claiming success.

## [0.6.0] - 2026-11-02

A measurement-and-honesty minor: the planned vakanüvis fixes gain their
baseline with a tool-adoption bench scenario, goal suspensions finally
reach the chronicle through a typed digest contract, interleaved-goal
suspend rows stop mispairing their records, the annal dedupe can no
longer be poisoned by free-text `event=` markers, and a typo'd
truncation strategy warns instead of silently no-oping.

### Added

- **Goal suspension chronicling:** the chronicler now subscribes to
  `:goal_suspended` (previously posted by `GoalState` but bus-orphaned —
  the producer comment promised a consumption that never existed) and
  appends a `goal.<n>.suspended` row to the session annal; the ordinal is
  peeked rather than minted, so the eventual finish shares the same
  `goal.<n>` record and no duplicate goal note is born from a suspension.
- **vakanüvis tool-adoption bench scenario (#338, #354):** a two-plane
  measurement of whether models actually adopt recall/record — a
  deterministic replay (default, runs in `rake bench` and CI) driving the
  real tool plane through adopter/wrong-path/struggler profiles, and an
  opt-in live plane (`rake bench:vakanuvis_adoption MODELS=...`) looping
  real provider completions with both tools available; per-model metrics
  cover recall adoption, Keywords usage, record-via-vakanüvis vs direct
  storage put, answer grounding and turn-cap hits, with honest Skip
  (quota) vs Error rows and a fresh seeded store per driver.
  `:goal_suspended` (previously posted by `GoalState` but bus-orphaned —
  the producer comment promised a consumption that never existed) and
  appends a `goal.<n>.suspended` row to the session annal; the ordinal is
  peeked rather than minted, so the eventual finish shares the same
  `goal.<n>` record and no duplicate goal note is born from a suspension.

### Changed

- **Digest contract typed:** the digest job is one `DistillGate::Job`
  Struct (the queue's two Hash literals collapse into a keyword-minted
  shape), the orphaned `:goal_id` read that no site ever set becomes a
  live `goal_ordinal` carried from goal-end auto-digest — the distiller
  brief now cites the goal record for goal-tied digests — and the digest
  receipt text is single-homed in the DistillGate rules module
  (`receipt` / `duplicate_receipt` / `full_receipt`) instead of three
  templates across two files.
- **Truncation strategy parity:** `tools.truncation_strategy` was honored
  by exactly one of the Truncator call sites while the subagent tool
  dispatch hard-coded `head_tail` under a comment claiming the two planes
  cannot drift; both orchestrator planes now fetch the knob (fallback
  `Truncator::DEFAULT_STRATEGY`), the restated 12_000/300 literals resolve
  from `Truncator::DEFAULT_MAX_CHARS/LINES`, and a parity pin test turns
  the prose invariant into a test invariant (classification, truncation
  and the strategy knob are asserted equal across the two planes, oracle-
  anchored against Truncator directly). The configuration docs now name
  the honoring consumers.

### Fixed

- **Goal-identity suspend keys and honest logs (#350, #351):** suspend
  rows key on goal identity (ledger id, else slug) plus steps and an
  error digest instead of a peeked ordinal — interleaved goals no longer
  mispair A's suspend row to B's finish and two suspensions sharing a
  peek no longer dedupe into one row; `AnnalWriter.event_context` adds
  status + goal so a dropped suspension and a dropped finish are
  distinguishable in the logs; a `:duplicate` auto-digest admission warns
  with the topic and unattached ordinal instead of silently succeeding;
  the append dedupe anchors on line ends so free-text fields carrying
  `(event=...)` cannot plant phantom keys that suppress genuine rows; the
  chronicler worker gains a per-iteration last-ditch rescue with a
  backtrace frame, the ledger id is stamped before `suspend!`, and a
  spawn-disabled flush warns honestly instead of queueing in silence.
- **Unrecognized truncation strategy values warn once (#349):** a typo'd
  `tools.truncation_strategy` (or `context.emergency_truncate_strategy`)
  previously fell into the `head_tail` else branch with no signal in
  either plane; `Truncator::STRATEGIES` is now the honest frontier, all
  three config-fetch sites resolve through it, and each distinct unknown
  value warns exactly once per knob+value pair with a UTF-8-scrubbed
  message that can never turn tool results into errors.

## [0.5.0] - 2026-10-31

A vakanüvis minor: the memory system gains a harness-owned auto-digest
loop and a deterministic topics orientation injected at session start
and after compaction, the prompt doctrine's recall/record contradiction
is closed with a single storage write path, duck-typed AST cache stores
stop breaking `save_to_cache`, and the security redactor's clean-text
path skips its intermediate allocations.

### Added

- **Harness-owned auto-digest of touched topics (#346, #348):** topics
  recorded or updated since the last digest are tracked in the Harness
  and auto-digested at goal completion and queued (spawn-free) at
  shutdown, gated by the `subagents.vakanuvis.auto_digest` knob
  (default on); per-topic error isolation re-arms failed or refused
  topics for the next flush instead of losing them, the drain window
  between store write and touched-topic tracking is closed with one
  monitor section, and shutdown always joins/kills the digest worker
  with an honest dmesg listing parked topics.
- **Deterministic topics orientation (#343):** session start and budget
  compaction inject a compact, deterministic overview of the memory
  topics so the model is oriented without a recall round-trip.

### Fixed

- **Keywords-in-query contradiction closed (#342):** the vakanüvis
  teaching now separates the recall and record directions, stops
  telling the model to add Keywords to recall queries, renders a single
  write-path storage variant when vakanüvis is active, and folds the
  doctrine down to two core duties with the duplicated
  `goal_storage_rule` wording removed (SSOT).
- **Duck-typed AST cache stores (#347):** `save_to_cache` probes
  `store.method(:save).parameters` once and dispatches deterministically
  instead of rescuing `ArgumentError` (which swallowed genuine errors
  and double-fired side-effecting stores); 1-arity stores get the
  snapshot without statuses plus a warn naming the store class, while
  stores declaring the canonical kwarg signature keep the full-map
  delivery — including in the clean-graph case.

### Performance

- **Redactor clean-text fast path (#337):** `Redactor.redact` no longer
  allocates an intermediate scrub/dup string before testing
  `QUICK_CHECK_REGEX` on valid-encoding clean input.

## [0.4.2] - 2026-10-29

A reliability patch: plugin file loads become transactional with
timing-safe integrity checks, MCP transport and handshake lifecycles
shed their remaining deadlocks and wedged-boot races, buffer apply
failures report faithfully, the repair loop can no longer return
unverified code as success, and vakanüvis slugs stop colliding across
scripts and long topics.

### Fixed

- **MCP transport lifecycle deadlocks closed (#308):** server stderr is
  drained on a dedicated thread with a bounded diagnostic tail (also
  attached to `TimeoutError` messages), a dead transport incarnation is
  reaped on re-open instead of leaking its file descriptors and waiter,
  and a fast async boot can no longer park a dead thread handle that
  permanently wedged the sync-boot gate after `stop_all`.
- **AST persistent cache no longer pins stale symbols (#308):** a failed
  re-index is excluded from the cache snapshot so its protected stale
  symbols are never validated under the current file's fresh digest;
  per-entry extraction status is persisted and validated on load
  (cache schema version 2, backward compatible with existing caches).
- **Plugin file loads are transactional (#334):** `load_plugin_file`
  prepares the replacement before touching the running plugin so a
  failed re-add no longer bricks the live plugin; reloading a previously
  `:active` plugin that lands in `:pending` rolls back to the last
  working version; the manifest TOCTOU window is closed by evaluating
  the in-memory verified content via `TOPLEVEL_BINDING.eval`; manifest
  SHA-256 checks use timing-safe `secure_compare`; and directory
  creation failures are always reported with `Rubik::Log.warn`.
- **MCP handshake and boot races closed (#336):** the manager's
  handshake lock is split so a slow connect no longer serializes
  unrelated state reads; async boots carry epoch-tagged guards that
  discard a superseded connection instead of adopting it; the stdio
  transport gains a synchronized reaper and a bounded `stderr_tail`
  diagnostic; and rollback paths log the client they stopped.
- **Repair loop no longer reports unverified code as success (#335):**
  a missing diagnostics adapter, an empty LLM proposal, or an exception
  mid-repair now undoes the buffer snapshot and returns `ok: false`
  (flagging `unverified:` when syntax could not be checked) instead of
  writing broken code; LSP rollback only restores clients that are
  alive and running.
- **Buffer apply failures report faithfully (#333):** `apply!` commits
  `last_applied` and `last_conflicts` in an `ensure` block so files
  already written to disk before a failure are remembered and
  `clean_buffer_message` no longer hides them; garbage-skipped edits
  are tracked in `last_skipped`/`ApplyFailedError.skipped` and surfaced
  in `ApplyContract.failure_lines` and tool outputs; and conflict event
  payloads are frozen copies, closing the live-array aliasing mutation.
- **Vakanüvis slugs no longer collide across scripts and topics
  (#332):** slug generation Unicode-folds and transliterates Turkish
  characters (ç, ğ, ı, ö, ş, ü) and appends a deterministic 6-character
  SHA-256 suffix when normalization is lossy, when the topic exceeds the
  40-char limit, or when punctuation-only input yields the untitled
  fallback — distinct topics can no longer resolve to the same storage
  key.
- **UI capability detection unwraps capture streams (#331):**
  `Capability.resolve_mode`, `color?`, and `spinner?` unwrap `TeeIO`
  targets so a live terminal wrapped in a capture stream renders styled
  dialogs and notices again; non-empty truthy `CLICOLOR_FORCE` values
  (e.g. `true`, `yes`) now force ANSI color while `NO_COLOR` keeps
  precedence.

### Performance

- **Prism `CallNode` filter lists hoisted to frozen Sets (#307):** the
  Ruby extractor's hot walk no longer allocates two temporary Arrays per
  call node (~140k fewer heap objects per 10k file extractions).

## [0.4.1] - 2026-10-29

A hardening patch: CodeQL-driven fixes remove ReDoS-prone regular
expressions and tighten output escaping, LSP client loss retracts its
coeffects symmetrically, and subagent waits wake reactively instead of
polling.

### Fixed

- **CodeQL scanning alerts resolved — ReDoS, escaping, and workflow
  permissions:** polynomial-time regular expressions in AST extractors,
  the diagnostics parser, storage slug generation, and path helpers are
  replaced with deterministic string operations or bounded alternation;
  `Render.listing` escapes backslashes before pipes in Markdown tables;
  and the CI workflow's default `GITHUB_TOKEN` is floored to
  `contents: read`.
- **Streamed thought duplication in REPL suppressed (#287):** when an LLM turn
  with tool calls streams preliminary text live to the terminal, `TurnExecutor`
  and UI renderers no longer reprint the identical thought line prefixed with
  `💭` at verbose/debug log levels.
- **LSP client loss retracts the `lsp:<lang>` coeffect symmetrically
  (#306):** a new `unregister_client_unlocked` runs on every client-removal
  path — `stop_client`, `stop_all`, crash recovery, and dead-client
  detection — so the context `unprovide` pairs with the original `provide`
  and `registered_disposable_langs` tracking is cleared. Crash paths
  previously leaked the coeffect and its dispose hook, leaving stale
  services behind after a server died.

### Performance

- **Subagent waiters wake reactively via ConditionVariable (#299):** the
  wait loop parks on a monitor-owned condition variable instead of polling
  every 100 ms; every settle, pause, unpark, and launch transition
  (completion, `release_ready!`, kill, resume, budget/error/question
  events) broadcasts the wakeup. The sleep fallback keeps standalone
  `WaitSupervisor` includers working.
- **LSP diagnostics aggregation merges outside the monitor (#294):**
  `all_diagnostics` and `all_diagnostic_snapshots` collect client hashes
  under the monitor and bulk-merge outside it, dropping the per-client
  merge from the locked section; the result is always a fresh hash.
- **`compact.map` chains fused into `filter_map` (#290, #291, #297,
  #302):** single-pass collection replaces the intermediate arrays in
  `WaitSupervisor#wait`, subagent dependency normalization,
  `dangerous_system_roots`, and `ConversationId.normalize_list`, with the
  nil-skip semantics of the originals preserved exactly.

## [0.4.0] - 2026-10-27

A diagnostics-reach minor: the diagnostics engine gains native
parsers for Python tracebacks, TypeScript/JavaScript compiler
output, and C++ error streams, alongside an AST-graph correctness
restore, multibyte-safe truncation, and hot-path performance
streamlines.

### Added

- **Diagnostics parser speaks Python, TypeScript/JavaScript, and
  C++ (#286):** Python tracebacks (`File "...", line N` headers
  paired with exception lines) parse into structured entries with
  syntax-vs-type categorization; tsc-style `file(line,col): error
  TSxxxx:` and `file:line:col: error` streams parse with error codes
  and columns; C++ compilers route through the existing zig/c
  parser. Unrecognized output still falls back to the generic
  parser.

### Fixed

- **AST plain-symbol lookups on file removal restored (#280, #282):**
  PR #281's squash merge accidentally reverted the #280 work; the
  reviewed restoration is back on main. Removing a file from the AST
  graph again repairs only the plain symbol entries it owned, and
  `SymbolMap` completes Hash parity (single-yield `#each`,
  `#to_h` applied once, `#dig` raising `TypeError` on non-diggable
  intermediates), with removal/parity edge cases covered by tests.
- **Truncator output is valid UTF-8 at every step (#284):** byteslice
  cutting multibyte characters midway left invalid byte sequences in
  intermediate results and undercounted `omitted_chars`; sliced
  substrings are now scrubbed immediately in all strategies, so
  line counts and character statistics stay accurate.

### Performance

- **Python `extract_calls` is cheaper (#278):** the string scan and
  filtering path is streamlined, cutting work in hot call-extraction.
- **TokenEstimator message field evaluation streamlined (#279):**
  per-message field access in token estimation is evaluated more
  cheaply.
- **Security classifier avoids per-call allocations (#283):** the
  home-token list in `Engine#system_path?` is hoisted into a frozen
  constant, removing an array allocation on every system-path check.

### Changed

- **No-behavior-change decompositions (#281, #285):**
  `StepExecutor#execute_registered_tool` is split into private
  helpers, with the file kept under the 350-line hygiene cap, and
  the LLM registry's `register_provider_spec` extracts
  `build_provider_instance` and `register_models_catalog` helpers.

## [0.3.5] - 2026-10-24

A vakanuvis-durability patch: the chronicler's digest pipeline stops
losing in-flight work and serving stale reads, LSP diagnostics and
document sync get hardened across the board, and AST call
extraction runs measurably cheaper.

### Fixed

- **vakanuvis recall and digest are durable (#266, #267, #268,
  #270, #271, #272):** in-place memory and wiki edits now register
  as durable content updates for digest dirty tracking; superseded
  records no longer surface as exact recall hits or pass smoke
  checks; annal write failures and harness shutdown no longer
  strand targeted digest jobs or events enqueued after the STOP
  marker; the pending digest queue is bounded when the distiller is
  unavailable; and the rogue-memory sweep preserves canonical
  `mem.*` aliases, superseding raw duplicates in the canonical
  line's favor.
- **LSP diagnostics and sync hardened (#252, closes #245–#251):**
  diagnostic freshness is tracked per canonical document — stale
  versioned publications are rejected and pending or unversioned
  analysis is reported accurately; document state and LSP frame
  writes are serialized, and transport failures propagate to wake
  pending requests; text-document synchronization capabilities are
  honored (unsupported dynamic registrations rejected, save
  notifications sent when supported); server selection is separated
  from document language IDs, with crash history retained across
  short-lived restarts; and structured executable/argv server
  configuration is supported through discovery, repair and client
  startup without invoking a shell.
- **Anthropic API key resolution hardened (#261):** the reported
  hardcoded-secret finding is confirmed a false positive (the
  literal env-var name in error messages); `resolve_api_key` now
  falls back to `ANTHROPIC_API_KEY` defensively when the configured
  environment-variable name is blank or empty.

### Performance

- **AST call extraction is cheaper (#277):** the Go, Rust and
  TypeScript extractors use zero-capture lookahead regexes and
  frozen keyword-exclusion Sets — 35–80% fewer allocations and
  ~25–27% faster in hot call-extraction paths, verified
  output-identical.

### Changed

- **No-behavior-change decompositions (#254–#265):** oversized
  methods across the OpenAI-compatible provider, goal-turn driving,
  the MCP/workspace/session/model/context command registrations,
  buffer registration and apply, subagent spawn and adapter process
  management were split into helpers — same behavior, reviewable
  units.

## [0.3.4] - 2026-10-23

A security-hardening patch: three injection/traversal findings in
child-process enumeration, the docker sandbox driver and overlay
storage are closed, scan-heavy paths got faster, and a wave of
oversized REPL/LLM methods was decomposed with no behavior change.

### Fixed

- **Command injection in child-process enumeration (#238):**
  `direct_child_pids` interpolated the target pid into backtick
  shells (`pgrep -P #{pid}` / `ps --ppid #{pid}`); both lookups now
  run through array-parameterized `Open3.capture2` calls, so pid
  values never reach a shell for re-parsing.
- **Command injection in the docker sandbox driver (#237):**
  `DockerDriver#available?` and container cleanup built command
  strings with interpolation (`docker rm -f #{container_name}`);
  both now use array-form `system`, keeping shell metacharacters
  inert.
- **Path traversal in OverlayStorage (#232):** overlay directories
  are validated against an allowlist of the four known overlay dirs
  resolved under their trusted roots, manifests and every
  command/tool write path are containment-checked, and traversal
  attempts are rejected loudly with a `[SECURITY]` warning instead
  of escaping the overlay root.

### Performance

- **Faster scanning internals (#220, #225, #227, #228, #244):**
  storage indexing parses JSON lines with less string churn;
  `Session::Replayer` streams with `File.foreach`;
  `Buffer::Manager#all_files` prunes `.git` traversal;
  `FuzzyMatcher#find_closest_subsequence` tightens its inner loop;
  and `clean_utf8_deep` gains an allocation-free fast path
  (Symbol#name validation, Hash-based cycle tracking, ~3.3x on
  clean input). `Buffer::Manager#diff_all` also reads through
  `Platform.read_text`, so on-disk content is UTF-8-tagged
  consistently (#226).

### Changed

- **No-behavior-change decompositions (#231, #233, #234, #235,
  #239, #240, #242, #243):** oversized REPL command registrations
  (workspace allow-list, goal, agent providers, allow-cmd, LSP),
  the LLM client's `post_json`, `GoalLedger::Patch#normalize_op`
  and config `Defaults` scalar validation were split into helper
  methods — same behavior, reviewable units.

## [0.3.3] - 2026-10-21

A field-incident patch: subagent runs get a lifetime step ceiling,
budget grants stop lying about what they applied, and execution
journals keep their terminal outcomes after truncation.

### Fixed

- **Subagent runs have a lifetime step ceiling (#219):** a live
  incident showed one subagent at 950 model steps, 1,004 tool calls
  and 10 budget grants — repeated grants could extend a run forever.
  The new `subagents.max_total_steps` ceiling (default 256) bounds
  the initial allocation plus every grant; grants that would exceed
  it are truncated to the remaining room and partial or rejected
  grants are reported as such, so the REPL and `manage_subagents`
  echo the number that actually applied.
- **Execution journals keep their terminal outcomes (#219):** when a
  journal hits its byte cap, truncation now preserves the terminal
  `run_finished` and `cancelled` records instead of cutting exactly
  the facts a post-mortem needs; the default per-execution journal
  cap rises from 2 MiB to 8 MiB (`subagents.journal.max_bytes`).

### Changed

- **Bare `rescue` clauses are explicit `rescue StandardError`
  (#218):** standardization across platform, process, sanitize,
  config store and the interrupt handler — same semantics, harder to
  misread.

## [0.3.2] - 2026-10-21

A reliability patch: LSP requests tell timeouts and crashes apart and
recover atomically, AST symbol lookup answers precisely, deep
tree-sitter input no longer overflows the stack, and the tool circuit
breaker's half-open state actually gates.

### Fixed

- **LSP requests distinguish failures and recover (#214, closes
  #206, #196):** a successful JSON `null` result is no longer
  misread as a timeout — hover, definition and references return the
  proper error outcome; a dead client's recovery is atomic, so
  concurrent callers all land on the same new client or get a
  specific recovery error; queries and
  didOpen/didChange/didClose normalize URIs identically
  (case-preserving document keys on Windows); server-to-client
  requests are handled before response correlation;
  `workspace/configuration` returns empty settings objects and
  unsupported methods answer `-32601`.
- **AST symbol lookup is precise (#213, closes #204, #195, #197):**
  qualified symbol identities are preserved and ambiguous bare names
  come back with their candidate lists; tree-sitter and Ruby call
  extraction keep receiver information, so self-recursive calls are
  retained; symbol search output is sorted and bounded; warmup,
  extraction errors and argument types are reported explicitly;
  indexed file keys resolve through symlinked parent paths; the AST
  cache validates its schema version and guards missing symbol files
  instead of serving stale lookups.
- **Tree-sitter walkers cap recursion depth (#203, closes #202 and
  #191):** Go, C/C++, TypeScript and Zig walkers stop at 50 levels —
  Zig's `find_function`/`find_identifier` helpers included — so
  3,000-layer-deep inputs no longer overflow the stack; deeper
  subtrees are deliberately treated as leaves.
- **The tool circuit breaker's half-open state is repaired (#215):**
  half-open admits exactly one probe — the token is consumed on
  entry and concurrent or subsequent calls are denied while the
  probe is in flight — and a `cooldown_elapsed?` ArgumentError that
  broke recovery paths is gone.

### Changed

- **TokenEstimator is ~3.4x faster on tool-call-heavy histories
  (#216):** `tool_calls` and `tool_schemas` estimation skips the
  deep UTF-8 clean/re-serialize path, cutting allocations ~90% with
  bit-for-bit identical output — statusline updates, loop iterations
  and compaction checks stop paying that tax on every message.
- **`callers_of` lookups use a Set (#190):** reverse-call indexing
  drops redundant membership scans.

## [0.3.1] - 2026-10-19

A hygiene patch: the Truncator honors the budgets you give it across
threads and separators, and the fuzzy matcher's Levenshtein fallback
gets much cheaper and UTF-8 safe.

### Fixed

- **Truncator honors caller budgets (#189):** the `:head_tail`
  strategy drops its hardcoded `clamp(1, 150)` / `clamp(1, 6000)`
  caps — `max_lines` and `max_chars` are honored as given, small
  budgets (`max_lines <= 1`) stay under their ceilings, and inputs
  shorter than the budget no longer duplicate or overlap lines;
  non-default separators no longer bypass the budget check (small
  texts were wrongly reported `truncated: true`); omitted-line
  accounting matches byte-budget slicing; and negative budgets clamp
  to zero.
- **Truncator line separation is thread-safe (#187):** `truncate`
  takes an explicit `separator: "\n"` instead of reading the ambient
  `$/` global, removing cross-thread separator races and the Ruby
  3.4+ deprecation warnings.
- **FuzzyMatcher survives invalid UTF-8 (#185):** the Levenshtein
  fallback scrubs invalid byte sequences before codepoint iteration
  instead of raising.

### Changed

- **Levenshtein fallback is ~31% faster with 96% fewer allocations
  (#185):** codepoint iteration with a single mutation buffer
  replaces per-character string and row-array churn.
- **LSP reader-thread failures are structured (#184):** JSON parse
  errors and reader exceptions log through `Rubik::Log.warn(:lsp, …)`
  instead of bare `Kernel#warn`.

## [0.3.0] - 2026-10-18

The subagent-governance minor: runtime-defined archetypes become
context-scoped and reversible, spawn turns transactional, outcomes
are measured, and the first interactive launch asks before trusting
a workspace. Prompt teachings and tool schemas are aligned against
the declared contracts.

### Added

- **Context-scoped, reversible archetype registration (#175, closes
  #171):** runtime `define_subagent` profiles are owned by an explicit
  runtime context with LIFO revision stacks and context-bound disposal
  inverses — disposing the owner pops the registration and restores
  the prior profile; stale out-of-order cleanups remove only what they
  own; built-ins stay reserved; re-registering a live archetype
  requires `replace: true`; and nested profiles are owned and cleaned
  up by the child context.
- **Workspace trust prompt (#183, closes #182):** interactive launches
  in an untrusted workspace show the resolved path, explain Rubik's
  file and command capabilities and the `buffer.model_can_apply:
  false` limitation, and offer a per-workspace Trust and continue or
  Exit choice (exit is the default); script and non-interactive
  launches do not block on the prompt.
- **Validated subagent profile contracts (#177, closes #172):** custom
  archetypes declare required coeffects and allowlisted capability
  grants; profiles default to no write or nested-spawn grants; invalid
  names, dependencies, grants and field limits return structured
  validation errors before registration; custom tool filters derive
  only from allowlisted grants.
- **Subagent profile outcomes and bounded prompt visibility (#179,
  closes #174):** root prompts keep every built-in and show only the
  eight newest active custom profiles; run journals record profile
  identity and version, outcome, bounded redacted error summaries,
  duration, step and tool-call counts, and provider-reported token
  usage — missing token and cost data are marked unavailable, never
  estimated.

### Fixed

- **Subagent spawn is transactional (#178, closes #173):** required
  coeffects are validated before the worker starts; a startup failure
  rolls back the child context, scoped registry, kernel registration,
  instance and generated ID; each instance pins an immutable profile
  snapshot (redeploys keep the original); and honest spawn failures
  reach the maestro.
- **The system prompt follows active tools and mode (#170, closes
  #166):** teachings for gated tools are filtered when their
  coeffects are unsatisfied, plan-only mode directs no tool calls or
  synthesis, and read-only orientation vs delegated execution is
  harmonized across rules and role headers.
- **Storage and Vakanüvis write rules are aligned (#169, closes
  #165):** direct `storage put` targets work artifacts
  (goal/plan/review/note) while durable `memory` cards and `wiki`
  pages route through `vakanuvis` record/digest when available; the
  tool declaration documents the contract and the coder prompt
  surfaces durable lessons to the maestro.
- **Tool teachings match declared schemas (#168, closes #167):**
  `replace_file_content` guidance drops the unadvertised aliases
  (runtime tolerance preserved) and `synthesize_tool` requires
  `params_schema` when the synthesized tool accepts arguments.

### Changed

- **Documentation navigation:** user and developer guides reorganized
  under `docs/`, README quickstart and feature summary refreshed, and
  GitHub issue and pull request templates plus a code of conduct
  added; provider and local model IDs refreshed across README,
  configuration, command, API and first-session examples.
- **Process stream capture is consolidated (#180):**
  `Rubik::Platform.popen_capture` centralizes Open3 startup,
  concurrent stdout/stderr capture, exit-status mapping and timeout
  process-tree termination; ProcessDriver, Bubblewrap, Docker and
  Podman drivers share it.
- **Hot paths get cheaper:** `TokenEstimator.estimate_text` switches
  to exact integer math with zero allocations (~7.8% on history
  estimation, #181); `Store#search_ranked` ranking cuts allocations
  by ~43% (#176).
- **Deps:** `tree_sitter_language_pack` bumps to 1.22.1 (#162); dev
  rubocop to 1.92.0 (#163).

## [0.2.0] - 2026-10-16

The first minor of the 0.2 era is a hardening minor: a reproducible
runtime validation harness with capacity proofs, a fail-closed
security posture across the command guard, transactional plugin
reload, and failure reporting that names what actually happened.

### Added

- **Reproducible runtime validation harness (#160, closes #151):**
  `bundle exec ruby dev/validate_runtime_capacity.rb` runs without
  provider credentials and writes a dated report — environment, seed,
  fixture sizes, raw metrics, resource checkpoints, thresholds and
  verdicts. Nine lifecycle families soak for the configured 1,000
  epochs (real subprocess shutdown, failed JSON-RPC handshake,
  crash/recovery); two single-run probes cover in-flight
  disable/re-enable and known-descendant cleanup. Missing
  capabilities report INCONCLUSIVE (exit 2), failed thresholds FAIL
  (exit 1). The soak also surfaced production fixes that ship here:
  nonblocking IO hooks keep their return codes and minimum lengths,
  select wakes only fibers interested in each readiness direction,
  queued wakeups carry their park generation so stale events cannot
  resume a later operation, and a crashed MCP pipe closes with the
  process tree terminated before stdin (recursive descendant
  discovery on Unix).

### Fixed

- **Command classifier fails closed (#143):** a classifier crash or a
  partial tree-sitter parse no longer downgrades to the catastrophic
  regex gate — both raise structured blocks (`:classifier_error` /
  `:parse_ambiguous`) with the crash cause audited; the catastrophic
  regex keeps first refusal for precise destructive-shape reasons and
  the operator allowlist stays the only valve. SECURITY.md's
  fallback residual is updated to the fail-closed policy.
- **Plugins verify whole packages and reload transactionally
  (#144):** directory-plugin manifests hash every regular file under
  the package root (additions, deletions and modifications audited;
  symlinks and special files are containment violations); legacy
  entry-file-only manifests require explicit re-consent; and
  `reload_plugin` discovers, verifies and prepares the replacement
  before touching the running version — a failed reload leaves the
  old version running instead of claiming success.
- **Runtime repair verifies before promoting (#145):** LSP candidates
  must complete an isolated initialize handshake and other targets
  run bounded argv probes that preserve the proposed arguments; live
  promotion records inverses and unwinds the transaction on failure,
  rolling back to the previously configured client (with an honest
  report if restoration itself fails).
- **Buffer apply names its authority and its partial truth (#146):**
  `buffer.model_can_apply` is honored in every registry rebuild
  (branch workspaces included); a multi-file `apply!` failure raises
  a structured `ApplyFailedError` carrying what reached disk, what
  failed and what a retry still writes; retry is incremental and the
  tool and `!apply` render one shared failure vocabulary — a partial
  apply is never reported as "Successfully applied".
- **C++ extraction sees classes and reports parse status (#147):**
  the shared C/C++ walker no longer crashes on unknown declarator
  shapes — class/struct/union symbols, namespaces, in-class members
  (definitions, declarations, ctors, operators) and templates are
  recorded; the extractor returns a structured status
  (`:ok`/`:partial`/`:failed`/`:unavailable`) and a failed reindex
  keeps the file's previously indexed symbols instead of silently
  deleting them.
- **Plugin reinstallation survives symlinked ancestors (#158):**
  resolved-source × lexical-destination comparison could delete the
  source before copying it; file identity now detects an
  already-installed directory.
- **Unit tests are isolated from external network and terminal env
  (#148):** handshake-deadline assertions no longer depend on cleanup
  timing.

### Changed

- **CI measures the platform matrix (#158):** four jobs — Linux Ruby
  3.4/4.0, macOS Ruby 4.0, Windows Ruby 4.0 — each install the gem
  into an isolated GEM_HOME, run CLI/require smoke and all three
  suite loaders, and publish evidence artifacts; README and TESTING
  replace the universal green-run guarantee with commit-specific
  evidence.
- **Docs calibrate absolute guarantees (#159):** README, SECURITY,
  CONFIG, PLUGINS and SELF_EVOLUTION swap "zero-risk"-style claims
  for concrete preconditions and bounded behavior (the full buffer
  review gate is `auto_apply: manual` + `model_can_apply: false`).
- **Cold scan gets cheaper (#161):** integer-micros mtime math, a
  backslash translation that runs only when backslashes exist, and
  in-place dedup; the fast scan keeps bracket-class ignores intact.

## [0.1.6] - 2026-10-15

The execution-contract release: subagent runs become first-class,
inspectable objects — retained results, one canonical transcript, an
append-only journal, cancellable task trees — and the REPL learns to
hand a just-entered prompt back for editing instead of firing it.

### Added

- **Execution contracts and task supervision (#136):** completed
  subagent results are retained with paginated retrieval instead of
  truncated previews; live and persisted transcript reads collapse
  into one canonical reader with snapshot tokens; an append-only
  execution journal records each step (redacted before clipping);
  foreground cancellation propagates through owned descendants while
  detached tokens stay uncancellable; the runtime reports current
  operations with actionable wait states; and command exit codes plus
  metadata survive both dispatch paths. Closes #122–#127 and #129.
- **Esc returns pending prompts to editing (#141):** a configurable
  admission window (`ui.prompt_grace_window_ms`, default 1000, 0 to
  disable) lets Esc hand the complete prompt back to Reline before
  any task, model call or turn recording starts; Ctrl+C cancels the
  pending submission, reactive wake-ups cannot inject Enter into the
  restored editor, and bang/exit commands plus programmatic input
  keep direct execution.

### Changed

- **Redactor skips irrelevant static passes, keeps replacement order
  (#142):** a precompiled union regex skips the eight static
  credential passes when the input holds only assignments or URL
  credentials, and the original replacement order is preserved —
  masking a preceding token in one combined pass can create the word
  boundary that exposes an adjacent bearer credential (regression
  tested over 10,000 differential cases).
- **Truncator fast path ~62% (#138):** `Truncator.truncate`
  short-circuits untruncated texts with zero line allocations, and
  custom truncator separators are preserved.
- **Fuzzy matcher prunes window evaluations (#140):**
  `find_closest_subsequence` pre-computes target line membership and
  a prefix-sum upper bound before running LCS calls.

## [0.1.5] - 2026-10-13

A dependency-floor release: the reactive wakeup contract moves into
the gemspec, and the triaged open-PR backlog lands as reviewed test
hardening.

### Fixed

- **Reactive wakeup requires Reline >= 0.7:** the idle-prompt kick
  (`TerminalGuard#safe_wakeup!` → `Reline.ungetc`) only reaches a reader
  already blocked in Reline's getc loop on 0.7.0+, whose ANSI gate re-checks
  the ungetc buffer on every poll iteration; on 0.6.x the injected Enter
  stranded until the next keystroke (maestro "wakes only when I press a
  key"). `rubik.gemspec` now floors `reline >= 0.7`, the gemspec-integrity
  test pins the floor (0.7.0 satisfies, 0.6.3 does not), and an integration
  test pins the contract against the real gate under a PTY.

### Changed

- **Triaged open-PR batch lands (#110–#119):** SkillTool branch pins,
  real-supervisor error paths, and ast/symbols/storage coverage harden
  the suite; ContextBuilder builds its prompt parts with `filter_map`
  (parity proven, golden-prompt pinned).

## [0.1.4] - 2026-10-13

The autonomy release: `!goal` becomes resumable across transient
provider outages, and the maestro gets a leaner, more proactive
contract for driving subagents unattended.

### Added

- **Resumable `!goal` (#107):** transient provider transport failures
  (exhausted connect/DNS retries, exhausted 5xx, HTTP 429) suspend the
  goal instead of failing terminally — the loop, its counters and the
  Σ ledger survive. `!goal resume` continues in-process (same Loop
  instance) or cross-process (Σ-stamp rehydration with an honest
  continuity notice); schema-corrupt Σ bodies are refused at
  `Ledger.load` and stale suspend stamps are stripped from rehydrated
  links. Issue #106 Faz 1+2a (Faz 2b deferred).
- **Lean maestro autonomy:** subagents carry a 4-part final-report
  contract (research/coder), doctrine gains proactive budget guidance
  and predecessor-transcript chaining, `agent.goal_auto_continue_limit`
  grants unattended `!goal` runs up to 20 extra auto-extensions with an
  honest `auto=true` notice, and `!goal --steps N` sizes the step
  budget up front with usage-error validation.

### Changed

- **Scanner orders paths via NUL translation:** `order_like_walker`
  keys paths with `String#tr("/", "\0")` instead of `Array#split` —
  order-equivalent with fewer allocations.

## [0.1.3] - 2026-10-12

A robustness release straight from a field incident: the `!goal` loop
no longer strands state when the provider fails mid-goal, and the
redactor gets measurably cheaper on secret-free input.

### Fixed

- **`!goal` survives provider errors (#105):** an api read-timeout
  `ClientError` escaped the goal handler (only `Interrupt` was
  rescued), leaving `GoalState` stuck in `:running`, the ledger
  unfinalized and the session silent while the batch spinner kept
  cycling with the cursor hidden. One `fail_goal` channel now serves
  the `:error` return plus `ClientError`/`StandardError` rescues
  (`Interrupt` still means `:stopped`); both command-dispatch branches
  kill the leaked spinner instead of masking the real failure; and
  goal steps record their tool calls to the session like free-text
  turns.

### Changed

- **Redactor short-circuits secret-free lines (#104):** pre-compiled
  quick-check constants plus a trigger check before scrubbing cut
  allocations by ~68% on a mixed redact workload (172,940 -> 54,864
  objects per 20x2000-line pass) with byte-for-byte output parity;
  invalid-UTF-8 input stays total (masked/scrubbed) instead of raising
  ArgumentError.

## [0.1.2] - 2026-10-11


The Anthropic correctness release: the provider now speaks the modern
extended-thinking contract, so pinning any current Claude model works
instead of failing with HTTP 400.

### Fixed

- **Anthropic provider speaks the modern thinking contract:** the
  default model pin moves from the stale `claude-3-7-sonnet-20250219`
  to `claude-sonnet-5-5`, and the extended-thinking payload follows the
  model line ? 4.6+ and the 5.x/Fable models get the adaptive form
  (`thinking: {type: "adaptive"}` with an `output_config` effort),
  3-7-sonnet through the 4.5 line keep the `budget_tokens` math, and
  pre-thinking lines get nothing attached. 0.1.1 sent the legacy form
  to every Anthropic model, which Claude 4.7+ rejects with HTTP 400.

### Changed

- Extended thinking auto-enables on every thinking-capable Anthropic
  model line (previously only claude-3-7-sonnet); `thinking: false`
  still disables it everywhere and `thinking_budget_ratio` shapes the
  legacy form only. Requests that carry thinking still force
  `temperature` to 1.0.
- README quick start documents the native Anthropic provider
  (`ANTHROPIC_API_KEY` + `!model anthropic/<model>`) next to the
  OpenAI-compatible example.

## [0.1.1] - 2026-10-11


The Linux surface release: CI now proves Linux on Ruby 3.4 and 4.0
(`linux-test` is a required check), and the host seams that surface
exposed are fixed. Ships the structured goal ledger, the default-on
context pruner, and the vakanüvis recall/write hardening below.

### Fixed

- **Fiber Scheduler: Net timeouts no longer fire watchdogs into
  unrelated frames** (#102): Net::HTTP implemented its open/read
  deadlines with the Timeout module — an async `Thread#raise` into the
  originating thread. Under the scheduler that thread hops between
  parked fibers, so an expired deadline landed in whichever frame was
  running (observed on Linux killing the test reporter's stdout write
  and `safe_select`'s `IO.select` itself). Deadlines are now
  fiber-native: EventLoop timers drive them, and the timeout never
  leaves the owning fiber.
- **LSP diagnostics keys normalize by path shape, not host OS** (#103):
  a windows-drive root plus `file:///C:/...` uris and backslash lookups
  resolved differently on a linux host; drive semantics now follow the
  path's own shape.
- **Allowlist `.exe` alias matches lexically** (#103): the windows
  executable-extension rule engaged through a second host seam the
  platform stub did not cover; the alias is decided inside the matcher.
- **Task manager fixtures are shell-safe and poll for readiness**
  (#103): fixed sleeps raced linux process startup, so a kill arrived
  after the task had already FAILED.
- **REPL wake-loop**: subagent notices stranded at turn end re-armed the
  reactive wake (synthetic Enter), so a steady subagent stream chained
  autonomous maestro turns forever — the prompt never returned and the cycle
  survived Ctrl+C, because the interrupted turn's own ensure block re-armed
  the wake. Settlement invariant: an autonomous notice turn never spawns
  another one, and an interrupted turn settles the wake debt; the
  model-channel no-loss delivery is unchanged.

### Added

- **Vakanüvis recall + write hardening** (issues #99/#100): `storage put`
  now rejects non-string tags instead of silently stringifying booleans
  into tag lists; search folds queries and haystacks with a Turkish-aware
  I-class rule (ı/İ now match ASCII I text both ways) and ranks matches
  with a deterministic field-tier bonus (title > tags > body, BM25 still
  primary); an empty keyword-AND recall degrades honestly — top-3
  OR-relaxed fallback matches plus a matching-transcript count hint;
  `record` accepts first-class `tags` and deterministically auto-repairs
  a missing `Keywords:` line; `forget` retires note refs (annal.*)
  besides memory cards; digest compiles supersede byte-identical or
  same-title duplicate pages instead of opening twins; a manual wiki
  delete rebuilds the home index immediately; and two new chronicler
  actions — `topics` (cold-start orientation over recorded cards) and
  `digest_status` (queued vs in-flight digest visibility).

- **Structured goal ledger** (`orchestrator/goal_ledger/`, `goal.ledger.*`,
  default ON — SKILL.state adaptation): the `!goal` loop now keeps a
  rev-guarded ΔΣ state ledger (objective, tasks, findings, decisions,
  open questions, environment notes) that the maestro patches through the
  root-only `update_goal_ledger` tool (RFC 6902 subset; classified
  `syntax/schema/conflict` feedback with a bounded retry budget). The
  current Σ is pinned through every compaction tier and re-injected each
  step; every accepted revision appends a storage row (`goal-ledger`
  ref). Re-verification (`goal.ledger.verify`): declarative FS verify
  specs are re-checked at step boundaries — failures flip tasks to
  `stale` via an internal rev-bumping mutation (a stale-rev `:conflict`
  is the drift signal) and ride a silent `:ledger_drift` event plus a
  bounded drift note. Observation projection
  (`goal.ledger.observe_projection`): at compaction time, banked tool
  results get per-row `<absorbed_into_ledger>` tombstones (rows are
  never dropped; the last `observe_window` turns stay raw). All three
  knobs ship ON with explicit opt-out; `goal.*` config is operator-only.

- **Context pruner** (`repl/pruner/`, via `subagents.pruner.*` — shipped
  DEFAULT OFF on 2026-10-09, then enabled by DEFAULT on 2026-10-10, see
  Changed below):
  a semi-deterministic cleaner for the ROOT (maestro) conversation window,
  modeled on the Vakanüvis two-plane design. An LLM "Context Pruner"
  subagent proposes a keep/drop/summarize plan from a deterministic unit
  snapshot; the harness validates it against strict invariants (goal
  pinning, tool-use pairing, head/tail bands, target token budget) and
  applies it atomically at the next turn boundary — never mid-turn, never
  from a background thread. Surfaces: the `prune_context` tool
  (root-only, coeffect-gated, invisible while the knob is off), the
  `!prune [now|status]` command, auto-scheduling on `:turn_finished`
  gated by `trigger_ratio`/`min_turns_between`. The deterministic
  compaction stack is unchanged and remains the safety net; subagent
  pruning stays fully deterministic and untouched.

### Changed

- **The root window pruner is enabled by default** (`subagents.pruner.enabled`
  `false` → `true`, 2026-10-10 user decision). Every root session now boots the
  pruner harness: the `prune_context` tool and `!prune` command are on, and the
  LLM pruner auto-fires at `trigger_ratio` once the window estimate crosses it
  (budget still bounded by `max_steps`/`min_turns_between`; the deterministic
  compaction stack remains the safety net and subagent channels stay untouched).
  The knob remains as an explicit opt-out kill-switch
  (`subagents.pruner.enabled: false`); the `RUBIK_TEST=1` suite armor is
  unchanged, so scripted tests keep the pruner unbound unless
  `RUBIK_PRUNER_FORCE=1`.

- **Subagent transcript health package**: the durable subagent transcript
  is now an operational log, not a verbatim history dump. (1) The runtime-
  assembled system prompt (history row 1) serializes as a meta stub —
  `[assembled system prompt omitted] prompt_sha256=<first 16 hex>` — for
  builtin archetypes, whose prompts are reconstructible from defaults;
  custom types (`synthesize_tool`) and caller-provided `system_prompt:` keep
  the verbatim copy, since they are the single record anywhere. A frozen
  prompt blob was a config+version derivative with neither recorded;
  the provenance hash makes it verifiable and drift-detectable instead.
  (2) Redaction parity with root session logs: every durable row passes the
  same `Rubik::Security::Redactor` masker (text patterns + secret-shaped
  keys), so a secret echoed in tool output or args no longer lands raw in
  the storage-absorbed transcript; in-memory history stays raw for provider
  wire fidelity. (3) Transcript index entities are task+result centric
  instead of "first 40 JSONL lines": system-prompt boilerplate no longer
  pollutes the BM25 corpus and the final result is now searchable ("which
  subagent reported red?"); failed instances still get a body (task + state
  line) and the upsert/dedupe/canonical-link contract is unchanged.

## [0.1.0] - 2026-10-09

First rubygems.org release of the `rubik` gem. Linux and macOS install out of
the box; **Windows** needs the Rust GNU toolchain because
`tree_sitter_language_pack` publishes no Windows prebuilt — see the README
installation section.

### Added

- **Vakanüvis v2 pipeline** (plan `_plan/vakanuvis-v2-2026-10-06.md`, from the
  vue-hakedis review `note.2.6af8197f2600ea57`): the chronicler's compile
  pipeline is now card-first and recall-aware.
  - `Store#search_ranked` — BM25-lite relevance ranking for recall (same
    token-AND candidate gate as `search`; df free from the filter pass,
    bytesize length normalization, tf scanned only over matches; ties break
    `updated_at` desc then `[type,row]`). `search`'s `[type,row]` contract is
    untouched; ranking lives in the recall presentation layer only. New rake
    bench metric measures the ranked/plain add-on ratio (1.44x measured).
  - Card-first distiller brief: memory cards head the source list (capped,
    honest empty state), the session annal is demoted to an event index, and
    the content policy bans "turn N" narratives/raw measurements, requires a
    one-sentence opener (doubles as the home-index line), `Last verified:`,
    and a bilingual `Keywords:` line (recall is keyword-AND; a TR query
    cannot find an EN page without shared vocabulary). Harvest stamps
    `links['verified_session']` as the deterministic staleness trace.
  - Source discipline: `job[:transcript_uris]` (previously declared but never
    populated) now snapshots completed-only, non-vakanuvis transcripts
    (newest 8); the brief fences the list as out-of-scope beyond it.
  - Recall smoke test: proposals may end with up to 5 `CHECK: <query>` lines;
    the harness runs them through real recall semantics after each compile,
    writes recall-gap note cards on misses, surfaces them in the next brief
    as Keywords-enrichment requests, and supersedes the gap note on a clean
    pass (self-healing; Plane 1 never edits distilled prose).
  - Dirty-guarded batch spawning (durable-content footprint instead of raw
    event counts — pure turn traffic no longer burns a distiller) and digest
    dedupe ("already queued" receipt for in-flight targets). The wiki home
    index now carries a one-line summary per page.

### Changed

- **Storage reads are UTF-8-pinned and cached**: store file reads
  (`load_records`, meta/index, transcript excerpts) force UTF-8 with scrub
  instead of trusting the process external encoding — non-ASCII recall
  queries no longer risk `Encoding::CompatibilityError` on non-UTF-8 Windows
  locales (TR cp1254/cp857). `Store#search`/`list` accept a type ARRAY,
  and parsed records plus search haystacks are memoized behind an
  mtime-validated cache (writes drop it; external edits self-heal). Measured
  123 ms → 14 ms per warm scoped query on a synthetic 1150-row/1 MB store.

- **Silent concurrency via Fiber Scheduler** (`Rubik::Concurrency`): a
  pure-stdlib `Fiber::Scheduler` event loop (`IO.select` + monotonic timer
  heap + self-pipe cross-thread wakeups) with a thread-scoped `silently` /
  `map(enum, concurrency:)` boundary. Plain blocking I/O call sites —
  Net::HTTP, sleep backoffs, Open3 pipe reads/writes, Mutex/CV waits,
  Thread#join — interleave cooperatively on one thread with ZERO changes at
  the call sites (thousands of concurrent ops; I/O concurrency, not CPU
  parallelism). Handles the Ruby 3.3/4.0 scheduler protocol drift
  (`fiber(&blk)` creation handoff, io_read/io_write buffer contracts) and
  Windows realities (no `IO#nonblock=`; `Fiber.blocking`-wrapped
  nonblocking primitives). Escape hatch: `RUBIK_FIBER_SCHEDULER=off`
  degrades every boundary to sequential execution.

- **MCP config boot overlaps server connect phases**:
  `Manager#load_from_config` now runs the slow I/O half (spawn +
  initialize + tools/list) of every configured server concurrently through
  the concurrency boundary while registration and state application stay
  sequential in config order. Boot wall clock goes sum(per-server) →
  max(per-server); one hung server no longer delays the rest. Per-server
  failure isolation, warning text, and tool registration order are
  byte-identical to the sequential path (`RUBIK_FIBER_SCHEDULER=off`
  restores it). Tests can inject fakes via `Manager.new(client_factory:)`.

### Highlights

- **Self-evolving tool runtime**: synthesized tools with fail-closed AST
  security gates, hot reload, and unsynthesize; skills and MCP tools join the
  same coeffect-gated registry.
- **Spatiotemporal runtime**: revertible-effect `Context` (LIFO Ω unwind,
  atomic rollback, deferred-signal drain), topological fiber reconciliation,
  reactive provide/unprovide, and a kernel event bus with dmesg telemetry
  (Plans 102–107).
- **Subagent hierarchy**: init-0 orchestration contexts, step budgets with
  pause/resume negotiation, wait protocol with reactive event-bus wakeups,
  process-unique transcript ids, and budget transparency (Plans 94–96, 109).
- **Security gate hardening**: command classifier with fail-closed unknown
  handling, symlink-resolved critical-write block, TOCTOU-closed atomic
  writes, unified guard policy, secret redaction, and sandbox process
  isolation (Plan 108, 111).

### Added

- Agent loop: token budget autonomy with auto-continuation, wait hints,
  reactive wakeups, and structured failure notices (Plan 90, 109).
  buffer with `!dmesg` (Plans 102–104).
- Tools: `ask_question` interactive dialog (Plan 92), async background task
  manager with `manage_task` (Plan 93), native search with rg fallback,
  AST-backed symbols, LSP diagnostics surfacing.
- REPL: `!paste` mode with burst join (Plan 91), per-dispatch CommandContext,
  session prune, command usage synopses, non-blocking prompt with terminal
  guard (Plan 105).
- Config: typed model/provider catalog CRUD (`upsert_provider_model`,
  `set_model_spec`, …) with uniform persist-failure outcome hashes; modular
  Config (defaults/deep_ops/store/model_catalog mixins).
- Testing: shared scripted agent-loop harness, slow-file quarantine with
  measured profiling, parallel worker task (N=4 stable).

### Fixed

- Security: classify env-assignment payloads as inner commands; expression-
  exclusive dangerous-AST sentinel; normalize paths and canonicalize Windows
  allowlists; keep delegated redirects classified.
- Runtime: per-fiber dispose isolation with LIFO unwind; complete context
  drain before re-raising interrupts; post-dispose registration guard;
  task-tree teardown via `kill_all` inverse.
- LLM: jittered retries, idle-reset stream timeouts, honest blocked-guidance
  reasons, overflow-pattern hardening.
- Buffer: resolved containment enforced at both sanitize and apply
  boundaries; rename-only atomic writes; apply-failure surfacing.
- LSP: robust header framing with response TTL and cancellation; Windows byte
  framing; reader-loop error isolation.
- Config/REPL: silent-persist gaps closed — blocked deletions surfaced,
  persist failures reported instead of silent success.

### Performance

- AST: sub-second mtime plus content-hash cache keys; persistent lazy
  indexing (Plan 39); background warmup with teardown joins.
- Context: serialized index mutations, snapshot-outside-lock reconcile,
  streaming-first truncation.

[Unreleased]: https://github.com/ozgurulukir/rubik/compare/v0.22.0...HEAD
[0.22.0]: https://github.com/ozgurulukir/rubik/compare/v0.21.1...v0.22.0
[0.21.1]: https://github.com/ozgurulukir/rubik/compare/v0.21.0...v0.21.1
[0.21.0]: https://github.com/ozgurulukir/rubik/compare/v0.20.2...v0.21.0
[0.20.2]: https://github.com/ozgurulukir/rubik/compare/v0.20.1...v0.20.2
[0.20.1]: https://github.com/ozgurulukir/rubik/compare/v0.20.0...v0.20.1
[0.20.0]: https://github.com/ozgurulukir/rubik/compare/v0.19.0...v0.20.0
[0.19.0]: https://github.com/ozgurulukir/rubik/compare/v0.18.0...v0.19.0
[0.18.0]: https://github.com/ozgurulukir/rubik/compare/v0.17.0...v0.18.0
[0.17.0]: https://github.com/ozgurulukir/rubik/compare/v0.16.1...v0.17.0
[0.16.1]: https://github.com/ozgurulukir/rubik/compare/v0.16.0...v0.16.1
[0.16.0]: https://github.com/ozgurulukir/rubik/compare/v0.15.5...v0.16.0
[0.15.5]: https://github.com/ozgurulukir/rubik/compare/v0.15.4...v0.15.5
[0.15.4]: https://github.com/ozgurulukir/rubik/compare/v0.15.3...v0.15.4
[0.15.3]: https://github.com/ozgurulukir/rubik/compare/v0.15.2...v0.15.3
[0.15.2]: https://github.com/ozgurulukir/rubik/compare/v0.15.1...v0.15.2
[0.15.1]: https://github.com/ozgurulukir/rubik/compare/v0.15.0...v0.15.1
[0.15.0]: https://github.com/ozgurulukir/rubik/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/ozgurulukir/rubik/compare/v0.13.0...v0.14.0
[0.13.0]: https://github.com/ozgurulukir/rubik/compare/v0.12.0...v0.13.0
[0.12.0]: https://github.com/ozgurulukir/rubik/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/ozgurulukir/rubik/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/ozgurulukir/rubik/compare/v0.9.1...v0.10.0
[0.9.1]: https://github.com/ozgurulukir/rubik/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/ozgurulukir/rubik/compare/v0.8.1...v0.9.0
[0.8.1]: https://github.com/ozgurulukir/rubik/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/ozgurulukir/rubik/compare/v0.7.1...v0.8.0
[0.7.1]: https://github.com/ozgurulukir/rubik/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/ozgurulukir/rubik/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/ozgurulukir/rubik/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/ozgurulukir/rubik/compare/v0.4.2...v0.5.0
[0.4.2]: https://github.com/ozgurulukir/rubik/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/ozgurulukir/rubik/compare/v0.4.0...v0.4.1
[0.1.0]: https://github.com/ozgurulukir/rubik/releases/tag/v0.1.0
