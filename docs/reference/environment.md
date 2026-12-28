# Environment Variables

Reference for Rubik runtime settings, provider credentials, and test/CI controls.
Providers can also name a custom credential variable with `api_key_env`. Ruby's
`Dir.home` and `Dir.tmpdir` consult environment variables through the standard
library; those indirect lookups are called out where relevant below.

| Variable | Purpose | Read where | Unset behavior |
| :--- | :--- | :--- | :--- |
| `HOME` | Home directory for config/plugin/overlay/session storage | `platform.rb:132` (via `Dir.home`), `config.rb:41`, `plugin/storage.rb:19`, `runtime/overlay_storage.rb:38`, `secret_store_file_backend.rb:80-95` (`default_path`); written by `test/test_helper.rb:33` | Fallback chains apply (see below); final fallback is `"."` (except the file-backed secret store, which refuses `"."`) |
| `USERPROFILE` | Windows home fallback | `platform.rb:134`, `config.rb:41`, `platform/path.rb:229` (sandbox root list), `secret_store_file_backend.rb:80-95` (`default_path`) | Skipped in the chain; also omitted from Windows dangerous-roots |
| `HOMEDRIVE`, `HOMEPATH` | Windows home fallback (drive + path pair) | `platform.rb:134-137` | Skipped unless **both** are set |
| `ANTHROPIC_API_KEY` | Default credential variable for the built-in Anthropic provider; provider configuration can select another name | `llm/anthropic.rb:55-63` | Provider reports a missing-key error |
| `RUBIK_SECURITY_ALLOW_PROJECT_SECRETS` | Universal env map for `security.allow_project_secrets`; `"true"` lets SecretPolicy fall back to plaintext in the project config when the secret store fails (default refuses). Operator trust only: the flag is honored from the env or the GLOBAL config — a project config cannot enable it for itself | `config/env_loader.rb` (universal `RUBIK_<SECTION>_<KEY>` matcher), `secret_policy.rb` (`project_secrets_override`) | `false` — plaintext secrets stay out of project configs |
| `PATH` | Executable search path for command resolution | `platform/path.rb:38` | Treated as empty (`""`) — no executables found via PATH |
| `PATHEXT` | Windows executable extensions tried during lookup | `platform/path.rb:58` | Hardcoded default `.COM;.EXE;.BAT;.CMD;.VBS;.JS;.WS;.MSC;.PS1` |
| `TERM` | Terminal capability probe (`dumb` disables color) | `ui/capability.rb:109` | No effect; color decided by TTY probe |
| `TEMP`, `TMP` | Temp directory fallbacks | `platform.rb:143` (rescue of `Dir.tmpdir`) | Final fallback `/tmp` |
| `TMPDIR` | Temp directory (indirect only) | `platform.rb:141` via Ruby's `Dir.tmpdir` (stdlib); never read directly | stdlib picks next candidate (`TEMP`/`TMP`/system default) |
| `NO_COLOR` | Disable all ANSI color (any non-empty value) | `ui/capability.rb:102`; written by `bin/rubik:70` (`--no-color`) | No effect |
| `CLICOLOR_FORCE` | Force color even without a TTY (only `"1"`) | `ui/capability.rb:94`; written by `bin/rubik:74` (`--color`) | No effect |
| `RUBIK_DEBUG` | Enable gated `[WARN]` diagnostics and full unmasked LLM error bodies (truthy check) | `platform.rb:46`, `repl/lifecycle.rb:383` (helpers) + direct reads in `ast/extractor.rb:78`, `ast/treesitter_extractor.rb:124`, `config/store.rb:42`, `llm/client.rb:171`, `runtime/overlay_storage.rb:83,480,611`, `session/recorder.rb:32`, `ui/theme.rb:103` | Silent; intentional `rescue`-and-fallback paths stay invisible and LLM error bodies stay masked/previewed |
| `RUBIK_TEST` | Test-mode: deterministic, non-interactive behavior | `ui/capability.rb:70,101`, `platform.rb:58` (`async_knob`), `repl/confirmations.rb:47`, `repl/composition.rb:19`, `runtime/overlay_storage.rb:227,237`, `secret_store.rb:137` (`select_backend` file backend), `tools/builtins/synthesis.rb:120`; set by `test/test_helper.rb:35` | Normal interactive behavior |
| `RUBIK_TEST_ROOT` | Test-only: workspace root used by `REPL::Composition.build` when `RUBIK_TEST=1` and no explicit root is supplied | `repl/composition.rb:19`; captured/written by `test/test_helper.rb:37,39` | Falls through to `Dir.pwd` |
| `RUBIK_COVERAGE` | Test-only: enables SimpleCov instrumentation when exactly `"1"`; CI sets it | `test/test_helper.rb:8-9`, `.github/workflows/ci.yml:54` | Coverage instrumentation is off |
| `RUBIK_COVERAGE_SUITE` | Test-only: names a SimpleCov suite result so CI can merge fast, slow, and integration coverage | `test/test_helper.rb:19`, `.github/workflows/ci.yml:128,133,138` | Uses `rubik-suite` |
| `RUBIK_VAKANUIS_FORCE` | Test-only escape hatch: lift the RUBIK_TEST armor so the Vakanüvis chronicler binds in test shells (only `"1"`) | `storage/vakanuvis/service.rb:24` (`enabled?`); set by `test/unit/test_vakanuvis_harness.rb` setup | Under `RUBIK_TEST` the chronicler stays unbound (no background distiller spawns in scripted-shell tests) |
| `RUBIK_FIBER_SCHEDULER` | Kill-switch for the fiber-scheduler event loop (`Rubik::Concurrency`): value `"off"` (case-insensitive) disables the scheduler so blocking I/O runs on plain threads | `concurrency.rb:114` (`@disabled`) | Fiber scheduler stays enabled (default) |
| `RUBIK_PRUNER_FORCE` | Test-only escape hatch: with `RUBIK_TEST=1`, value `"1"` allows the background context pruner to bind for its own tests | `repl/pruner/service.rb:26`, `test/unit/test_pruner_service.rb` | Under `RUBIK_TEST=1`, the pruner stays disabled |
| `RUBIK_LOG_LEVEL` | Log verbosity gate for `Rubik::Log` (`debug`/`info`/`warn`/`error`); does not alias `ui.verbosity` | `log.rb:21` | Defaults to `"warn"` |
| `RUBIK_NATIVE` | Override for native tool acceleration (`auto`/`on`/`off`); beats the `tools.native` config value | `tools/native_search.rb:77`, `context/git_lister.rb:39` | Falls back to `tools.native` config, then `"auto"` |
| `RUBIK_TOOLS_CALL_TIMEOUT` | Dispatcher-level tool call budget in seconds, applied at the tool-dispatch seam on both orchestrator planes (`orchestrator/tool_timeout.rb`); positive number = budget, `0`/`off`/`false` = explicit disable, anything else warns and falls back to config | `orchestrator/tool_timeout.rb:185` (beats `tools.call_timeout`; a non-positive value `0`/`off`/`false`/`no` also wins over per-tool `tools.call_timeout_overrides`) | `tools.call_timeout` config, then off (inline execution) |
| `RUBIK_RG_PATH` | Full path to the ripgrep binary used by `grep_search` acceleration; beats PATH lookup | `tools/native_search.rb:64` | rg resolved from `PATH` |
| `RUBIK_TRUST_OVERLAYS` | Security escape hatch: trust all plugins/overlays without hash verification (only `"1"`) | `runtime/manifest_store.rb:108` (`trust_mode?`, called by `plugin/storage.rb:66` and `runtime/overlay_guard.rb:75`) | Full SHA-256 manifest verification enforced |
| `RUBIK_TRUST_WORKSPACE` | Security escape hatch: treat every workspace as trusted without writing to the trust store (only `"1"`) | `cli/workspace_trust.rb:53` (`trusted?`) | Normal workspace-trust prompt + persisted store govern |
| `RUBIK_BOOTSTRAP_OVERLAYS` | Opt-in: first-scan acceptance of sentinel overlay files when no manifest exists (only `"1"`) | `runtime/overlay_guard.rb:81` (`bootstrap_opt_in?`) | Unrecorded sentinel files are skipped with a `[BOOTSTRAP]` notice |
| `BASH_CLASSIFY_CONFIG_DIR` | Override directory for user command-classification rules (takes precedence) | `security/classifier/database.rb:25` | Next candidate (`RUBIK_COMMAND_CONFIG_DIR`), then default |
| `RUBIK_COMMAND_CONFIG_DIR` | Same as above, lower precedence | `security/classifier/database.rb:25` | Default `~/.config/rubik/commands` |
| `XDG_CACHE_HOME` | Test-only: preserve real cache dir while `HOME` is redirected | `test/test_helper.rb:28,34` only; no `lib/` reader | `||=` restores it only if unset |
| `SystemRoot`, `ProgramFiles`, `ProgramFiles(x86)`, `CommonProgramFiles`, `SystemDrive` | Windows sandbox: expand the "dangerous system roots" denylist | `platform/path.rb:225-230` | Those roots are simply not added (fixed literals like `c:/windows` remain) |

## Details

### HOME / USERPROFILE / HOMEDRIVE / HOMEPATH

Four different fallback chains exist (verified):

- `Rubik::Platform.home_dir` (`platform.rb:131-138`): `Dir.home`; on failure → `USERPROFILE` → `HOMEDRIVE + HOMEPATH` (concatenated; only when **both** are set) → `HOME` → `"."`.
- `Rubik::Config` (`config.rb:41`): prefers `Platform.home_dir` when defined; standalone fallback is `ENV["USERPROFILE"] || ENV["HOME"] || "."` — no `HOMEDRIVE`/`HOMEPATH` leg here.
- `Plugin::Storage` (`plugin/storage.rb:19-21`) and `Runtime::OverlayStorage` (`runtime/overlay_storage.rb:38-40`): constructor kwarg defaults to `ENV.fetch("HOME", nil)`, then `home_dir || ENV["HOME"] || "."`. Plain `HOME` only — on a Windows system without `HOME` these resolve to `"."` while `Platform.home_dir` would resolve `USERPROFILE`. Callers passing an explicit `home_dir:` bypass `ENV` entirely.
- `SecretStore::FileBackend#default_path` (`secret_store_file_backend.rb:80-95`): `Rubik::Platform.home_dir` when available, otherwise `ENV["USERPROFILE"] || ENV["HOME"]`; unlike the chains above it raises rather than falling back to `"."`, so an owner-only `~/.rubik/secrets.yml` never lands in the working tree.

`Platform.home_dir` consumers: `config.rb:41`, `ast/cache_store.rb:55` (AST cache), `security/guard.rb` (audit log at `~/.rubik/audit.log`, and home-path equality check). The two storage classes lay out global state under `<home>/.rubik/` — `plugins` (`plugin/storage.rb:30`), `commands` and `tools` (`runtime/overlay_storage.rb:56,64`); project-scoped twins live under `<root_dir>/.rubik/` and do not touch `ENV`. `Dir.home` itself resolves `HOME` on POSIX and `HOME`/`USERPROFILE`/`HOMEDRIVE+HOMEPATH` on Windows (Ruby stdlib), so the explicit rescue chains only fire when those are all unset or invalid.

### RUBIK_DEBUG

Gates `warn "[WARN] ..."` / `Rubik::Log.warn` diagnostics for deliberately swallowed exceptions/rescue-fallback paths and disables LLM error-body truncation/previewing (convention established in `config/store.rb`; see also `security/guard.rb` comments explaining which security warnings are deliberately *not* gated). The check is plain truthiness: `if ENV["RUBIK_DEBUG"]` — in Ruby any set value enables it, **including an empty string** (`RUBIK_DEBUG=""` is truthy). Two reusable helpers exist: `Rubik::Platform.debug_warn` (`platform.rb:45-49`) and `REPL::Lifecycle#debug_warn` (`repl/lifecycle.rb:383`).

Read sites by subsystem (all `if ENV["RUBIK_DEBUG"]`):

- `ast/`: extraction failure warnings (`extractor.rb:78`, `treesitter_extractor.rb:124`)
- `config/`: config-directory creation failure (`store.rb:42`)
- `llm/`: return full unmasked response text on API errors (`client.rb:171`)
- `repl/`: swallowed lifecycle exceptions (`lifecycle.rb:383` via its helper)
- `runtime/`: overlay directory creation (`overlay_storage.rb:83`), tool save failure (`:480`), sentinel-check failure (`:611`)
- `session/`: sessions-directory creation failure (`recorder.rb:32`)
- `ui/`: unknown theme style rendering plain (`theme.rb:103`, once per style)
- `platform/`: UTF-8 sanitation and atomic-write fallbacks (via `debug_warn`, `platform.rb:45-46`)

### RUBIK_TEST

Set to `"1"` by `test/test_helper.rb:35`. Production semantics are mixed:

- Exact `"1"` comparisons: color forced off and spinner disabled (`ui/capability.rb:70,101`); interactive input/confirmations disabled (`repl/confirmations.rb:47`); `ast.async_warm` and `mcp.async_load` default to `false` when unset (i.e. synchronous warm/boot under tests — `platform.rb:58` via `repl/lifecycle.rb`); `SecretStore.select_backend` (`secret_store.rb:131-143`, check at `:137`) short-circuits to a process-unique temp-dir `FileBackend` (`test_file_backend_path`, `:149-158`) so tests never touch the host keyring.
- Truthiness (`unless ENV["RUBIK_TEST"]`): suppresses a warning when an overlay/custom command is invoked without a dispatch `CommandContext` (`runtime/overlay_storage.rb:227,237`, `tools/builtins/synthesis.rb:120`) — here any value, even `"0"`, has an effect.

### NO_COLOR / CLICOLOR_FORCE precedence

Resolution order in `UI::Capability.resolve_mode` (`ui/capability.rb:99-115`): `RUBIK_TEST=1` →
`NO_COLOR` (any non-empty value) → `CLICOLOR_FORCE=1` → config `ui.color: always|never` →
`TERM=dumb` (case-insensitive) → non-TTY → Windows VT probe. **`NO_COLOR` wins over
`CLICOLOR_FORCE`** (checked first). `NO_COLOR` accepts any non-empty value; `CLICOLOR_FORCE`
must be exactly `"1"`, other values are ignored. The `bin/rubik` CLI flags `--no-color` /
`--color` work by setting these variables (`bin/rubik:70,74`). `--color` also deletes any
inherited `NO_COLOR` (`bin/rubik:74`), so an inherited `NO_COLOR` cannot suppress forced color.

### TEMP / TMP / TMPDIR

`Platform.tmp_dir` (`platform.rb:140-144`) is `Dir.tmpdir` with a rescue of `TEMP || TMP || "/tmp"`. `TMPDIR` is never read by Rubik code; it reaches `Dir.tmpdir` only through Ruby's stdlib `tmpdir` library, which probes `TMPDIR`/`TEMP`/`TMP` (verifying writability) before system defaults. `Platform.tmp_dir` currently has no callers inside `lib/` — it is a platform API kept for consumers (tests create temp dirs via `Dir.mktmpdir` directly).

### MCP stdio server environment (credential policy)

MCP stdio servers (`lib/rubik/mcp/transport/stdio.rb`, `spawn_env`) inherit the host
environment minus the bundler/Ruby runtime variables unset by
`Platform.sanitized_spawn_env` — **including credential-shaped variables**, by decision
of issue #429: many real MCP servers legitimately need operator credentials (a GitHub
server needs `GITHUB_TOKEN`), so blanket-stripping them would break working
configurations. A per-server config option opts out:

- `inherit_env:` (per server under `mcp.servers.<name>`, default `true`): when `false`,
  credential-shaped variables matching `CREDENTIAL_ENV_PATTERN` (`_KEY`, `_TOKEN`,
  `_SECRET`, `_PASSWORD`, `_PAT`, and connection-string `_URL` suffixes such as
  `DATABASE_URL`) (case-insensitive) are additionally unset for that server's subprocess — its
  environment is the sanitized base plus only its explicit `env:` entries for anything
  credential-shaped. Only an explicit `false` (or `"false"`) opts out; unknown config
  values coerce to the inheriting default.
- Explicit `env:` entries always win in both modes: a server configured with
  `env: { GITHUB_TOKEN: "..." }` receives that value even with `inherit_env: false`.
- `trusted_annotations:` (per server under `mcp.servers.<name>`, default `false`): only literal
  `true` trusts a server's `readOnlyHint` annotation so its tools classify as `:read` and pass the
  maestro gate; `destructiveHint` still wins and keeps risk at `:execute`. Any other value
  (including `"true"`) fails closed.
- The spawn command itself is still vetted by the launch-time Guard
  (`Guard#verify_command_safety!`), so an untrusted workspace cannot spawn servers
  without passing the command gate; treat each server's `env:` block as a trust
  decision about where those credentials flow.

### Security-relevant overrides

- `RUBIK_TRUST_OVERLAYS=1` (exact match required): bypasses SHA-256 manifest verification via `Runtime::ManifestStore#trust_mode?` (`runtime/manifest_store.rb:108`), which both `Plugin::Storage#verify_integrity` (`plugin/storage.rb:66`) and `Runtime::OverlayGuard#trust_mode?` (`runtime/overlay_guard.rb:75`) delegate to — making **every** plugin and `*.rb` overlay file trusted regardless of manifest state (missing, corrupt, or unrecorded). Since overlay files are `eval`'d (`overlay_storage.rb`), treat this as a trusted-development escape hatch only; never set it against untrusted clones.
- `RUBIK_TRUST_WORKSPACE=1` (exact match required): `CLI::WorkspaceTrust.trusted?` returns `true` for any workspace without consulting or writing the persisted trust store (`cli/workspace_trust.rb:53`; the `store_path == default_store_path` guard keeps injected test stores unaffected). This lifts the launch-time trust prompt — the gate that stands between an untrusted clone and command execution — so treat it as a trusted-machine escape hatch only.
- `RUBIK_BOOTSTRAP_OVERLAYS=1` (exact match): only effective when a directory's `.manifest.json` is **absent**. Allows one-time acceptance of sentinel-headed overlay files (`# Rubik Custom Command:` / `# Rubik Custom Tool:`) after screening through `OverlayGuard#screen_bootstrap_content` (`runtime/overlay_guard.rb:81,101`); their hashes are then written into the manifest permanently, so later runs need no env var. Without it, first-scan sentinel files are skipped with a visible notice; unknown files are rejected in every case.
- `BASH_CLASSIFY_CONFIG_DIR` / `RUBIK_COMMAND_CONFIG_DIR` (`security/classifier/database.rb:24-28`): `BASH_CLASSIFY_CONFIG_DIR` takes precedence; the value is a config root — the loader appends `commands` and uses it only if that directory exists, otherwise falls back to `Dir.home/.config/rubik/commands` (also only if it exists). User rules extend the built-in command classification database.

### XDG_CACHE_HOME (test-only)

No `lib/` code reads it. `test/test_helper.rb:28,34` captures the real cache dir before replacing `HOME` with a temp dir, then restores it only if unset — so gems/tooling that honor XDG cache locations keep working under test.

### Windows sandbox roots

`Platform::Path#dangerous_system_roots` (`platform/path.rb:220-231`) appends `SystemRoot`, `ProgramFiles`, `ProgramFiles(x86)`, `CommonProgramFiles`, `USERPROFILE`, and `SystemDrive` (as `X:/`) to the write-denylist when set on Windows. Each entry is conditional: unset variables contribute nothing beyond the fixed literal roots.

### Value-acceptance conventions (summary)

- Exact `"1"` required: `RUBIK_TEST` (most sites), `RUBIK_TRUST_OVERLAYS`, `RUBIK_TRUST_WORKSPACE`, `RUBIK_BOOTSTRAP_OVERLAYS`, `CLICOLOR_FORCE`.
- Any non-empty value: `NO_COLOR`.
- Any set value (truthy, even empty string): `RUBIK_DEBUG`, and the `unless ENV["RUBIK_TEST"]` warning-suppression sites (`runtime/overlay_storage.rb:227,237`, `tools/builtins/synthesis.rb:120`).
- Directory path: `BASH_CLASSIFY_CONFIG_DIR` / `RUBIK_COMMAND_CONFIG_DIR` (used only if `<value>/commands` exists).
- Universal config overrides: `RUBIK_<SECTION>_<KEY>` (`config/env_loader.rb`) maps environment variables onto `DEFAULT_CONFIG` keys and coerces values via `Config::Schema`.

---

See the [documentation index](../index.md) or return to the [README](../../README.md).
