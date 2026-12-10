# Security Practices

This document describes Rubik's security architecture as implemented in code: the command
gate, critical-write protection, synthesis gates, the sandbox, workspace containment, and
the audit log.

## Threat Model

Rubik is an agent harness: an LLM writes files and runs shell commands on the user's
machine. The security layer is the boundary between model intent and host effects — model
output is untrusted input at every execution seam. Every shell command, file write, and
piece of dynamically synthesized code passes an explicit verification gate before it
reaches the host. The gates fail closed: when a verdict cannot be produced (unknown
binary, unresolvable path, classifier error), the action is blocked, not permitted.

## Security Guarantees and Limits

Rubik's Safe Execution gate reduces risk; it is not a complete security boundary and does
not prove that an allowed action is harmless. It relies on parsers, classification rules,
path checks, runtime behavior, and the host operating system. Those checks can have gaps
or bugs and cannot anticipate every indirect effect. A command classified as allowed can
still modify data, contact external services, or trigger behavior through programs or
scripts it invokes, using the user's privileges.

A passing verdict means the action passed the configured checks, not that it is safe to
run. Review commands and resulting changes, use least-privilege credentials, and avoid
giving untrusted projects access to sensitive files. The command gate does not provide
operating-system isolation. The optional sandbox is configured separately and disabled
by default; when enabled, its isolation depends on the selected driver, its configuration,
and the host environment.

This policy documents the current controls and known limits; it does not guarantee that
every vulnerability will be found or every harmful outcome prevented. The maintainer's
practical security work is to explain the implemented behavior, assess privately reported
vulnerabilities, and publish fixes for confirmed issues as appropriate. Only the latest
stable release is supported, and no response or remediation deadline is promised. This
does not mean the maintainer assumes every consequence of a user's local environment,
modified code, or chosen commands. Responsibility for a particular incident depends on
the facts, fault, causation, and applicable law; this document does not determine it.

## Command Gate

Entry point: `Guard#verify_command_safety!` in `lib/rubik/security/guard.rb`, backed by the
classifier in `lib/rubik/security/classifier/`.

The agent's [`run_command` tool](lib/rubik/tools/builtins/exec.rb) applies this gate to
foreground and background commands before execution; background tasks are checked again
when spawned. The gate is a policy check, not an interactive approval step: commands that
pass it—including those classified as `readonly`, `local_effects`, or `external_effects`,
configured safe probes, and commands covered by an operator allowlist—run without a
separate per-command human prompt. Dangerous, unknown, and ambiguously parsed commands
are blocked unless an operator allowlist entry applies; the catastrophic fallback block
patterns remain non-bypassable. Buffer approval settings do not change this command
behavior.

1. **AST classification.** Commands are parsed into a full syntax tree (bash and PowerShell
   parsers) and matched against per-tool rule files — 191 YAML rule definitions under
   `lib/rubik/security/classifier/commands/` — covering subcommands, flags, delegation
   (`bash -c`, `sudo`, `xargs`), pipelines, and redirects. Verdicts: `readonly` /
   `local_effects` / `external_effects` (allowed), `dangerous` and `unknown` (blocked).
2. **Un-bypassable blocklist.** `DANGEROUS_COMMAND_PATTERNS` in
   `lib/rubik/security/guard.rb` runs as a fallback regex on every command — including
   allowlisted and safe-probe commands. It blocks `rm -rf /`, `mkfs`, `dd ... of=/dev/`,
   fork bombs, `shutdown`/`reboot`, destructive Windows cmdlets and `format`, and the
   pipe-to-interpreter RCE shape (`curl|wget ... | sh`). Allowlisting cannot bypass it.
3. **Fail-closed unknown handling.** A binary absent from the rule database classifies as
   `unknown` and is blocked. The block message points at the
   operator valve. The only sanctioned `allow_unknown: true` call site is the internal
   synthesis pre-check (see Synthesis Gates).
4. **Operator allowlist.** `security.command_allowlist` holds token-prefix entries, e.g.
   `node` (broad) or `node scripts/lint.js` (narrow — preferred). An entry rescues a
   blocked command only if it covers EVERY segment recursively — pipeline inners, wrapper
   inners, and safe sibling segments included. The dangerous builtins `source` and `.` are
   never rescuable. Allowlist evaluation itself fails closed on error, and the
   catastrophic fallback regex still runs afterwards.
5. **Safe probes.** With `security.allow_safe_probes: true` (default), a single command
   whose arguments are exclusively `--version`, `-v`, `--help`, or `-h` is exempted — the
   fallback regex still runs. Unknown binaries get no probe exemption: their `--version`
   still executes an unvetted binary; the allowlist is the valve.
6. **Operator approval envelope.** `security.approval_mode` (`deny` / `ask` / `auto` /
   `allow`, both operator-only keys) can narrow the unknown-command denial through the
   `security.auto_approve` envelope. Envelope entries match **whole words**, case
   sensitively: an entry admits exactly the capability string it spells, or that string
   followed by a space — `git status` covers `git status -s` but not `git statusx`, and
   `fd` covers `fd .` but not `fdisk -l` or `fdupes -dN`. Raw string-prefix matching is
   deliberately not used: it would admit any attacker-planted binary whose name merely
   starts with an envelope entry. The one prefix form is a config-key-style entry ending
   in `.`, which covers the whole subtree of a dotted key (`buffer.` covers
   `buffer.prompt_indicator`). Matching is applied to whitespace-collapsed,
   `./`-stripped normal forms symmetrically, and interpreter-led entries
   (`ruby`, `bash`, …) match only themselves exactly. The envelope is
   consulted only after the catastrophic checks above, so it can never
   re-admit a dangerous shape — except one narrow admission: in
   `auto`/`allow` mode an EXACT, multi-token, script-path entry may admit a
   dangerous-classified command after the allowlist, with the fallback
   regex re-run before the audit record. Operators edit the envelope with
   the operator-only `!broker allow/remove` REPL command (agents are
   vetoed); `!broker show` displays both envelope and allowlist per phase.

If the classifier itself crashes, the shell gate fails closed: the command is blocked with a structured
`classifier_error` reason (the audit log records the crash and the decision), the catastrophic fallback
regex gets first refusal so destructive shapes keep their precise `dangerous_pattern` reason, and the
operator allowlist — restricted to an exact single-command prefix — is the only valve. The
`allow_unknown: true` synthesis seam keeps flowing into its own deny layers (regex deny patterns + RubyVM
AST walk). An ambiguous parse (tree-sitter syntax error) is treated the same way with `parse_ambiguous`
as the block reason; there the allowlist valve applies with the full per-segment check.

## Critical-Write Protection

`Guard#verify_path_write!` in `lib/rubik/security/guard.rb`:

- **Critical patterns.** `DEFAULT_CRITICAL_PATTERNS`: `.git/**`, `.env*`, `secrets.*`,
  `*.pem`, `*.key`, `id_rsa*` — matched against the raw path, the expanded path, and the
  pwd-relative form. Operators can add patterns.
- **Symlink resolution before the block.** After the lexical checks, the path is resolved
  via `Rubik::Platform.resolved_path(path, strict: true)`. A symlink planted inside the
  workspace (`foo -> .git/config`) is caught at the resolved target; dangling symlinks and
  resolution failures (symlink loop, permission wall) block the write fail-closed.
- **Atomic writes vs multi-file transactions.** Individual disk writes go through `atomic_write`
  (`lib/rubik/platform/filesystem.rb`): write to a temp file, `fsync`, then `rename` —
  never unlink-first — so a partially written file is never observable and the
  rename-time TOCTOU window is closed. Transient Windows rename locks are retried.
  However, multi-file buffer application (`Buffer::Manager#apply!`) is not an all-or-nothing
  transaction across files. If a write fails midway (e.g. disk full, permission error, or
  containment block), previously written files remain on disk while failed and pending files
  stay dirty in memory with a structured partial progress report (`applied`, `failed`, `pending`,
  `conflicts`).
- **Workspace root safety.** `Guard#verify_root_safety!` refuses dangerous system roots
  (`/`, `/etc`, `/home`, drive roots, the home directory) as workspace roots.

## Synthesis Gates

Synthesized tool/command code (`lib/rubik/tools/builtins/synthesis.rb`) is refused before
it is ever `eval`'d by `Guard#verify_synthesis_safety!` in `lib/rubik/security/guard.rb`:

1. **Shell-classifier pre-check** with `allow_unknown: true` — the single sanctioned seam:
   Ruby source legitimately classifies `unknown` through the shell classifier, but
   dangerous shell shapes still block and the catastrophic regex still runs.
2. **Regex deny patterns** (`DANGEROUS_SYNTHESIS_PATTERNS`): the `send` family and
   method-object reflection, `eval`/`instance_eval`/`binding.eval`, `const_get`/
   `const_set`, `system`/`exec`/`spawn`/`fork`/`syscall`, `IO.popen`, `Open3.*`,
   `Process.*`, `Kernel.*`, unmanaged threads, backticks, and `%x`.
3. **AST walk** (`RubyVM::AbstractSyntaxTree`):
   - Forbidden node types: `xstr`, `dxstr`, `defn`, `defs`, `class`, `sclass`, `alias`,
     `undef`, `gvar`, `gasgn`.
   - Forbidden calls (any form): the eval family, `system`/`exec`/`spawn`/`fork`,
     `popen`/`Open3` capture set, the `send` family, file destructors, `load`/`autoload`.
   - Forbidden **bare** calls only: `require`, `require_relative`, `load`, `autoload` —
     the receiver form `ctx.require('database')` (the coeffect accessor every synthesized
     tool depends on) stays allowed by design.
   - Forbidden receiver constants: `IO`, `File`, `Dir`, `FileUtils`, `Process`, `Kernel`,
     `Open3`, `RubyVM`, `Object`, `Class`, `Module`, `BasicObject`, `Thread`, `ENV`,
     `ObjectSpace`, `STDIN`/`STDOUT`/`STDERR`/`ARGF`, `Signal`.
   - Network/serialization constants forbidden on **any** reference, not just as a call
     receiver: `Socket`, `IPSocket`, `TCPSocket`, `TCPServer`, `UDPSocket`, `UNIXSocket`,
     `UNIXServer`, `Net`, `Marshal`. Top-level scoping (`::TCPSocket`) and aliasing
     (`X = TCPSocket; X.new`) are both covered.

Every refusal raises `BlockedWriteError` before evaluation; code with syntax errors is
handed to the normal `SyntaxError` path instead of being misclassified as an attack.
An optional pre-flight execution runs the handler in an isolated child process
(`lib/rubik/tools/preflight_runner.rb`) before registration.

## Sandbox

The command gate is policy; the sandbox (`lib/rubik/sandbox/`) is optional kernel-level
isolation. It is **disabled by default** (`sandbox.enabled: false`): commands run as
direct safe host execution with the command gate active and a `chdir` root check, and no
network isolation — Rubik does not inject misleading proxy environment variables in this
mode. Real network/filesystem isolation requires enabling the sandbox: Bubblewrap
(`--unshare-net`, host `/` read-only, workspace read-write) or Docker/Podman
(`--network none`, mount and cgroup limits). A `process` driver provides the direct-host
mode; additional drivers can be registered as plugins.

| Key | Default | Meaning |
| :--- | :--- | :--- |
| `sandbox.enabled` | `false` | Enable the isolation cage (or `!sandbox on`) |
| `sandbox.driver` | `bwrap` | `bwrap`, `docker`, `podman`, `process`, or plugin driver |
| `sandbox.image` | `rubik-sandbox:latest` | Container image for container drivers |
| `sandbox.timeout_seconds` | `15` | Per-command execution timeout |
| `sandbox.memory_limit_mb` | `512` | Memory limit |
| `sandbox.cpus` | `"1.0"` | CPU limit |
| `sandbox.allow_network` | `false` | Network access inside the cage |
| `sandbox.shell` | `auto` | Shell selection per command (`auto`, `bash`, `pwsh`, `cmd`, `sh`) |
| `network.allow` | — | Retired legacy alias: no effect (runtime sets log a deprecation warning; entries in config files are silently ignored); use `sandbox.allow_network` |

## Workspace Containment

All tool file access goes through `Buffer::Manager#sanitize_path`
(`lib/rubik/buffer/manager.rb`):

- Containment resolves symlinks on **both** sides of the prefix check, so a link planted
  inside the workspace cannot redirect reads or writes outside it. Violations raise
  `Buffer::InvalidPathError`.
- Writes additionally pass `Guard#verify_path_write!` on the root-anchored expanded path.
- External locations are **opt-in**: writes outside the primary workspace root require
  `workspace.allow_external_writes: true` (or the root/dir added with `--rw`).

| Key | Default | Meaning |
| :--- | :--- | :--- |
| `workspace.additional_roots` | `[]` | Extra workspace roots |
| `workspace.allowed_external_dirs` | `[]` | Individual external directories agents may touch |
| `workspace.allow_external_writes` | `false` | Global write enable for external roots/dirs |

**Apply-time TOCTOU re-verify.** `Buffer::Manager#apply!` re-checks containment
immediately before each atomic write: a symlink swapped between buffering and apply
blocks the write loudly instead of landing outside the workspace.

## Buffer Staging & File-Write Review Gate

- **Virtual Staging:** File writes generated by the model are staged in an in-memory virtual buffer
  rather than written directly to disk.
- **Authority Contract:** Staging does not inherently guarantee human-in-the-loop review. By default,
  `buffer.auto_apply: manual` stages changes, but `buffer.model_can_apply: true` allows the model to
  flush its own staged writes via the `apply_buffer` tool.
- **Enforcing Human Review for Buffered File Changes:** To require operator review before buffered
  changes reach the host filesystem, set `buffer.model_can_apply: false` alongside
  `buffer.auto_apply: manual`. In this mode, the `apply_buffer` tool is rejected and only the
  operator's explicit `!apply` command commits those edits.
- **Scope:** This gate covers buffered file writes only. It does not govern shell commands or
  background processes. Those use the command gate described above, which does not prompt for
  each command classified as allowed.
- **Automatic Apply Policies:** When `buffer.auto_apply` is configured as `on_test`, `on_finish`, or
  `always`, the runtime flushes dirty buffer edits automatically at execution boundaries, without
  requiring operator confirmation.

## External Integrations and Trust Boundaries

- **Language Server Protocol (LSP):** Language servers (`rust-analyzer`, `gopls`, `ruff`,
  `typescript-language-server`, `typeprof`, etc.) are external binaries running on the host system
  as child processes with the user's privileges. Rubik communicates with them over stdio JSON-RPC
  and strips bundler/Ruby runtime and credential-shaped environment variables (`Platform.credential_free_env`)
  before spawning. If a language server binary is missing, unconfigured, or fails its handshake,
  Rubik degrades gracefully to AST/regex analysis without interrupting the session.
- **AST Parser Fallbacks:** Symbol analysis uses built-in Prism (for Ruby) and Tree-Sitter grammars for
  supported languages. If Tree-Sitter grammars or C extensions are unavailable or encounter syntax errors,
  the engine falls back to legacy regex extractors, which have known structural limitations with nested
  constructs, comments, and strings.
- **Plugin Manifests vs Host Execution:** Drop-in plugins (`.rubik/plugins/`) must match SHA-256 digests
  recorded in `.manifest.json`. The manifest guarantees origin integrity and detects unauthorized file
  modifications on disk. However, once loaded, plugins execute arbitrary Ruby code within the host process
  and have access to host resources. Manifests provide integrity verification, not runtime process sandboxing.

## Audit Log

- **Default location:** `~/.rubik/audit.log`
  (`Guard.default_audit_log_path` in `lib/rubik/security/guard.rb`, resolved at call time
  from `Platform.home_dir`).
- **Key:** `security.audit_log_path` is wired at runtime (live-reconfigurable, zero
  restart) but intentionally absent from the schema defaults in
  `lib/rubik/config/defaults.rb` — the Guard is the single source of the default. An
  explicit `null`/blank value **disables** auditing; a non-path value warns and disables.
- **Format:** JSON Lines — `{ts, action, details}`. Events include `blocked_write`,
  `blocked_command`, `blocked_synthesis`, `allowed_command`, `safe_probe`, and
  `classifier_error`. Details pass through the redactor
  (`lib/rubik/security/redactor.rb`) before being written.
- **Known limits**: the log is a plain append with no
  tamper-evidence (no HMAC/chain); allow-paths return unlogged. Treat the audit trail as
  diagnostic, not a compliance control, until elevated.

| Key | Default | Meaning |
| :--- | :--- | :--- |
| `security.audit_log_path` | `~/.rubik/audit.log` | Audit destination; `null`/blank disables |
| `security.command_allowlist` | `[]` | Token-prefix command allowlist entries |
| `security.allow_safe_probes` | `true` | Exempt `--version`/`--help`-shaped probes |

## Supported Versions

Only the latest published stable release is supported and receives security
fixes. Older releases are unsupported. Reports about older releases may still
be submitted; include the affected version and, where possible, verify whether
the issue also affects the latest release.

## Reporting Vulnerabilities

If you find a security vulnerability, please do **not** open a public issue. Use GitHub's
**private vulnerability reporting**: open the repository's **Security** tab and click
**Report a vulnerability** — the report goes to the maintainers privately, and you can
coordinate a fix and advisory through GitHub. (If the tab is unavailable, contact the
maintainer directly via their GitHub profile.) Please include a description, reproduction
steps, and the affected commit, and allow time for a fix before public disclosure.

## Verification Surface

The gates above are pinned by the unit suites under `test/unit/`:

- `test_command_classifier_{bash_parser,pwsh_parser,matcher,database,models,integration,sweep}.rb`
  — the command classifier and its rule database.
- `test_critical_write_guard.rb` — critical-write patterns, symlink resolution, command
  gate and allowlist semantics.
- `test_synthesis_security.rb` — synthesis deny layers, including the `ctx.require`
  regression guard.

Run the suite from the repository root to verify the behavior described here against your
checkout.

---

See the [documentation index](docs/index.md) or return to the [README](README.md).
