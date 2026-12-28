# Configure Rubik

This guide explains Rubik's configuration hierarchy and settings for providers,
models, tools, workspace access, the in-memory buffer, and the REPL.

The model IDs in the examples were checked on 2026-10-18. Provider catalogs
change; check the [OpenRouter](https://openrouter.ai/models),
[DeepSeek](https://api-docs.deepseek.com/quick_start/pricing/),
[Mistral](https://docs.mistral.ai/models/), or [Ollama](https://ollama.com/library)
catalog before use.

---


## 🏛️ 1. Configuration Hierarchy and Precedence Order

Rubik merges configuration in a layered, transactional (`YAML::Store`) model (deep merge):

```text
┌─────────────────────────────────────────────────────────────────────────┐
│ 1. Default Core Settings (Default Config)                               │
│    └─► 2. Global User Settings (~/.rubik/config.yml)                    │
│         └─► 3. Project-Level Settings (.rubik/config.yml or rubik.yml)  │
│              └─► 4. REPL Runtime Parameters                             │
└─────────────────────────────────────────────────────────────────────────┘
```

- **Global Configuration:**
  - **Linux / macOS:** `~/.rubik/config.yml`
  - **Windows:** `C:\Users\<Username>\.rubik\config.yml` (`%USERPROFILE%\.rubik\config.yml`)
- **Project Configuration:** `.rubik/config.yml` or `rubik.yml` in the project root (applies only to that project; overrides global settings).

## 🎯 Common Configuration Tasks

| Goal / Recipe | Key(s) | Description |
| :--- | :--- | :--- |
| **Stream model tokens live** | `llm.stream: true` | Stream output token-by-token (0s TTFT), abortable with Ctrl+C. |
| **Require manual diff approval** | `buffer.auto_apply: manual`<br>`buffer.model_can_apply: false` | Prevent the model from applying changes directly; requires operator `!apply`. |
| **Exclude files or directories** | `context.exclude: ["dist", "tmp"]` | Exclude paths from workspace indexing and search. |
| **Connect language servers (LSP)** | `lsp.enabled: true`<br>`lsp.servers.<lang>: ...` | Enable live compiler diagnostics and define language server binaries. |
| **Enable sandbox isolation** | `sandbox.driver: docker`<br>`sandbox.image: "alpine:latest"` | Run commands inside a bubblewrap, docker, or podman sandbox. |
| **Assign model roles** | `models.fast: ...`<br>`models.advanced: ...` | Route routine tasks vs. complex tasks to specialized models, e.g. `models.fast: { provider: ollama, name: qwen3.5:9b, endpoint: http://localhost:11434 }`. |
| **Adjust prompt grace window** | `ui.prompt_grace_window_ms: 1000` | Adjust the delay before prompt execution to allow editing via Esc. |

## 📄 Fully Annotated Configuration Template

```yaml
# ==============================================================================
# 🎲 Rubik Configuration File (.rubik/config.yml or ~/.rubik/config.yml)
# ==============================================================================

# ------------------------------------------------------------------------------
# 🌊 0. LLM Communication and Live Token Streaming (Streaming vs. Batch)
# ------------------------------------------------------------------------------
llm:
  # Live token streaming engine:
  #   • true  : Model output flows to the terminal token by token the moment it is produced (0s TTFT).
  #             Can be cut off instantly with Ctrl+C, preventing needless token spend (Default).
  #   • false : Blocking batch mode. Waits until the entire response has been generated, then prints it in one go.
  stream: true

  # Autonomous continuation loop on token-ceiling interruptions (finish_reason: length / max_tokens):
  # instead of stopping when the model's thinking process or a long code generation cuts the
  # output short, it lets the model automatically resume from where it left off.
  auto_continue_on_length: true

  # Safety fuse for auto-continuation (maximum continuation count, preventing an infinite loop):
  max_auto_continues: 3

  # Bounded automatic re-entry when a TRANSIENT provider error (429 / 5xx / network /
  # stream-abort) kills the main turn or suspends a goal run. 0 = today's operator-typed
  # `continue` / `!goal resume` contract (no unattended recovery); a positive value is a
  # hard ceiling on auto-continues. Non-transient errors (4xx, moderation) never auto-continue.
  max_transient_auto_continues: 0

  # Prompt-cache breakpoints (Anthropic `cache_control`). 'auto' emits breakpoints on the
  # stable prefix (system + tools) and the newest turn where the provider supports it;
  # 'off' disables cleanly. Providers without support (OpenAI, Ollama) ignore this.
  prompt_caching: auto

  # Provider failover (issue #890): ordered "provider/model" strings tried
  # only after the primary exhausts its retry budget on a transient error
  # (or its circuit breaker is open). A permanent error from the primary
  # never fails over; a permanent error from a fallback continues to the
  # next fallback (issue #910).
  fallback: []

  # Per-provider circuit breaker: opens after this many consecutive
  # transient failures, half-open again after the cooldown. Only
  # engages when fallback above is non-empty; with fallback: [] the
  # breaker is never consulted. cooldown_seconds: 0 effectively
  # disables the breaker (any positive elapsed time already exceeds
  # the cooldown, so the next attempt proceeds immediately; at the
  # exact same monotonic instant the circuit is still open).
  breaker:
    threshold: 3
    cooldown_seconds: 300

  # Reasoning budget ratio for Anthropic extended-thinking models (0.0 - 0.8).
  # Wrapped up on 2026-10-05 after a dropped connection: the value is now
  # bridged into the request opts. null = not sent, the adapter falls back to its own default
  # (0.5 in llm/anthropic.rb). When set, the given percentage of the output token budget
  # goes to thinking:
  thinking_budget_ratio: null

  # Thinking intensity for OpenAI models that support reasoning effort:
  # 'low' | 'medium' | 'high'. null = not sent. CAUTION: a non-null value also
  # triggers the reasoning_model? detection in openai_compatible — set it only
  # for models that genuinely reason:
  reasoning_effort: null

  # Network timeouts (seconds): open_timeout = TCP connection establishment,
  # stream_timeout = once the stream has started, the ceiling on inter-chunk silence:
  open_timeout: 15
  stream_timeout: 120

  # Capture the model's reasoning content and keep it in context:
  capture_reasoning: true

  # Default maximum output token budget (dynamic smart ceilings are applied per model):
  default_max_output_tokens: 4096

  # Extra HTTP headers sent with every provider request (open map — e.g.
  # HTTP-Referer / X-Title for OpenRouter attribution). For a dynamic
  # per-conversation session header, see providers.<name>.session_header
  # in the providers section below:
  headers: {}

  # HTTP transport resilience (batch requests). Transient 5xx/connect failures
  # are retried `max_retries` times; HTTP 429 rate limiting has its own,
  # larger `max_429_retries` budget and honors the server's Retry-After hint.
  # Retries use exponential backoff `backoff_base` seconds (±20% jitter) and
  # are bounded by `max_wall_clock` total seconds so an interactive turn cannot
  # hang. A single Retry-After-driven sleep is clamped to
  # `rate_limit_max_delay` seconds so a pathological header cannot stall a turn.
  # Every value may also be overridden per provider (providers.<name>.<key>).
  #   0 disables a retry budget; defaults: 2 / 5 / 0.2 / 120 / 60.
  max_retries: 2
  max_429_retries: 5
  backoff_base: 0.2
  max_wall_clock: 120
  rate_limit_max_delay: 60

# 💡 STREAMING VS. BATCH AND THE 50% COST SAVINGS GUIDE:
#   • Streaming Mode (`llm.stream: true`):
#       - Ideal for interactive REPL sessions and pair programming.
#       - The model's chain of thought appears on screen instantly; perceived latency is zero.
#       - Unwanted code generation or a loop is cut off within milliseconds via Ctrl+C.
#   • Batch Mode (`llm.stream: false`):
#       - Suited to background scripts, CI/CD pipelines, and automated analyses.
#       - Dedicated Batch Endpoints (OpenAI Batch API, Anthropic Message Batches):
#         batch endpoints running asynchronously with a 24-hour SLA offer cost savings
#         of up to 50% and much higher rate limit quotas.
#
# ------------------------------------------------------------------------------
# 🖥️ 0-b. Display Layer (Hybrid TUI: Theme, Spinner, Statusline, Markdown)
# ------------------------------------------------------------------------------
# Rubik's terminal display layer was refreshed: the ⏺/⎿ agent flow
# language, a live verb spinner, an above-prompt statusline, live markdown
# rendering, and a colored diff viewer. Every surface is capability-aware: on
# non-TTY pipes, under NO_COLOR=1 or RUBIK_TEST=1, output falls back to classic
# plain text and session logs never contain ANSI codes.
ui:
  # Color mode: auto (default; on when TTY) | always | never
  color: auto
  # Glyph set: unicode (⏺ ⎿ ✻) | ascii (legacy conhost terminal fallback)
  glyphs: unicode
  # Version + model + workspace banner at startup (interactive TTY only)
  banner: true
  # Live verb spinner while waiting on the LLM (Thinking, Roasting, Distilling...)
  spinner: true
  # Custom spinner verbs (if left empty, the built-in English set is used)
  spinner_verbs: []
  # Markdown processing of the assistant response: live (line-by-line, live) | off
  markdown: live
  # Above-prompt context strip (model, context percentage, dirty buffer, sandbox)
  statusline: true
  # Statusline template; placeholders: {project} {branch} {model} {ctx}
  # {dirty} {sandbox} {verbosity}
  statusline_template: "{model} · ctx {ctx} · {dirty} · sandbox {sandbox}"
  # Boxed input area experiment (top frame + left rail; beta, off by default)
  input_box: false
  # Multi-line paste: if the gap between two readline returns is below this
  # window (ms), the lines are joined into a single prompt turn. Manually typed lines
  # stay above this window and are therefore never joined. For guaranteed multi-line
  # input, use the `!paste` command in the REPL (terminate with a period).
  paste_join_window_ms: 120

  # Delay before a user prompt starts in the interactive terminal (milliseconds).
  # Non-negative integer; 0 disables the window, 2000 gives two seconds.
  prompt_grace_window_ms: 1000
  # Quiet notice buffer: when true, background subagent or task notifications
  # are not printed straight to the screen; they queue up in the notice_inbox and are
  # flushed in bulk before the next prompt (!config set ui.quiet_notices true).
  quiet_notices: false

# 💡 DISPLAY LAYER TIPS:
#   • `rubik --no-color`  : Fully disables ANSI color/banner/spinner (CI-friendly).
#   • `rubik --color`     : Forces colors even when piped (CLICOLOR_FORCE).
#   • The NO_COLOR=1 environment variable is also supported (https://no-color.org).
#   • REDUCE_MOTION=1 switches the spinner to a static single line (no animation);
#     like NO_COLOR, any non-empty value except 0/false/no/off opts in.
#   • All ui.* keys such as `!config set ui.color never -g` can be changed while the
#     REPL is running; the display layer is rebuilt dynamically (refresh_ui!).
#   • The spinner thread has a Runtime Context LIFO inverse (ctx.on_dispose),
#     allowing session shutdown to stop it when cleanup succeeds (AGENTS.md protocol).
#
# ------------------------------------------------------------------------------
# 🌐 1. Dynamic LLM Providers and Custom Endpoints (Providers Registry)
# ------------------------------------------------------------------------------
# You can define as many OpenAI-compatible (OpenRouter, DeepSeek, Ollama, LMStudio, etc.),
# Mistral AI, or Anthropic providers — and their models — here as you like.
providers:
  # A. OpenRouter (hundreds of models, one API)
  openrouter:
    type: openai_compatible
    endpoint: https://openrouter.ai/api/v1/chat/completions
    api_key_env: OPENROUTER_API_KEY
    headers:
      HTTP-Referer: https://github.com/ozgurulukir/rubik
      X-Title: Rubik AI Coding Agent
    # Dynamic per-conversation session header (opencode's Go gateway and
    # similar session-attribution contracts): every request routed to this
    # provider — root loop, subagents, repair — carries
    # headers[x-opencode-session] = <UUID derived from the active session
    # file, stable per conversation across !resume and restarts>. A
    # same-named header in the static headers above (or in llm.headers)
    # wins — explicit beats automatic.
    # session_header: x-opencode-session
    # Capability profile (issue #886): `dialect` names a built-in profile
    # (generic, openai, anthropic, ollama, deepseek, openrouter, lmdeploy,
    # groq, gemini, cline, mistral, xai, opencode, openai_responses —
    # the Responses API adapter, issue #887, stateless with store: false);
    # without it the profile
    # is selected by the model's vendor/ prefix, then the endpoint host.
    # `capabilities` overrides individual profile fields per provider —
    # token_param, supports_temperature, reasoning (none|effort|adaptive|
    # budget), stream_usage, prompt_caching, mid_system_role (inline|
    # as_user), split_stream_index, replay_reasoning, context_limit,
    # max_output_tokens, tool_native, structured_output, tool_choice,
    # parallel_tool_calls — and a model's own `capabilities:`
    # entry under models[] beats both. The resolved profile id is logged
    # at debug level on every request. Note: for type: anthropic,
    # `endpoint` is the full Messages URL used verbatim (no path is
    # appended) — unlike the OpenAI-compatible types above.
    # dialect: openrouter
    # capabilities:
    #   stream_usage: true
    # Env equivalents (issue #899): RUBIK_PROVIDERS_<KEY>_DIALECT=openrouter,
    # RUBIK_PROVIDERS_<KEY>_CAPABILITIES_TOKEN_PARAM=max_tokens, or a whole
    # JSON object in RUBIK_PROVIDERS_<KEY>_CAPABILITIES. Only these shapes
    # reach the providers map via env; provider secrets stay YAML/REPL-only.
    models:
      - name: anthropic/claude-sonnet-5.5
        context_limit: 200000
      - name: google/gemini-3.8-flash
        context_limit: 200000
      - name: deepseek/deepseek-v4-pro
        context_limit: 128000
      - name: deepseek/deepseek-flash
        context_limit: 128000

  # B. DeepSeek (official API)
  deepseek:
    type: openai_compatible
    endpoint: https://api.deepseek.com/chat/completions # (or just https://api.deepseek.com)
    api_key_env: DEEPSEEK_API_KEY
    models:
      - name: deepseek-flash
        context_limit: 128000
      - name: deepseek-v4-pro
        context_limit: 128000

  # C. Cline API Gateway
  cline:
    type: openai_compatible
    endpoint: https://api.cline.bot/api/v1/chat/completions # (or just https://api.cline.bot)
    api_key_env: CLINE_API_KEY
    models:
      - name: your-cline-model-id # Replace with a model ID enabled for your account.
        context_limit: 64000
      - name: deepseek/deepseek-v4-pro
        context_limit: 128000

  # D. Ollama / LMStudio OpenAI Compatibility Server
  ollama:
    type: openai_compatible
    endpoint: http://localhost:8000/v1/chat/completions # (or just http://localhost:8000)
    models:
      - name: your-served-model-id # Replace with the model ID exposed by your server.
        context_limit: 32768

  # F. Local Ollama (native /api/chat protocol)
  # num_ctx: the context window sent to the Ollama server. If undefined,
  #   the model's registered context_limit is used — otherwise Ollama silently
  #   truncates the head of the prompt to its own default (~2-4k tokens) and the
  #   model "forgets" the earlier conversation. To bound VRAM on small GPUs you
  #   can write a fixed value here.
  ollama_native:
    type: ollama
    endpoint: http://localhost:11434
    num_ctx: 32768
    default_model: qwen3.5:9b

  # E. Mistral AI
  mistral:
    type: openai_compatible
    endpoint: https://api.mistral.ai/v1/chat/completions
    api_key_env: MISTRAL_API_KEY
    models:
      - name: mistral-large-latest
        context_limit: 32000
      - name: mistral-small-latest
        context_limit: 32000

# ------------------------------------------------------------------------------
# 🧠 2. Model and Multi-Role Routing (Multi-Role Router)
# ------------------------------------------------------------------------------
model:
  provider: openrouter          # 'openrouter', 'cline', 'deepseek', 'mistral', 'anthropic', 'openai', 'ollama'
  name: deepseek/deepseek-flash  # Model name
  endpoint: https://openrouter.ai/api/v1/chat/completions

models:
  # Default Role (general pair coding, analysis, and chat)
  default:
    provider: openrouter
    name: deepseek/deepseek-flash
    # Optional endpoint override; omitted = the provider's own endpoint:
    endpoint: https://openrouter.ai/api/v1/chat/completions

  # Fast Role (!plan generation or lightweight context queries)
  fast:
    provider: ollama
    name: qwen3.5:9b
    endpoint: http://localhost:11434

  # Advanced Role (complex refactors or long-running !goal autonomous loops)
  advanced:
    provider: openrouter
    name: anthropic/claude-sonnet-5.5
    endpoint: https://openrouter.ai/api/v1/chat/completions

# Router Mode: 'auto' (picks automatically based on task type) or 'manual' (the default model is used)
# sticky: when true, free-text turns stay pinned to the settled
#   provider/model for the whole conversation; keywords like "quick check" do not
#   switch the model mid-conversation. Switching happens only via the !model command
#   or a new conversation. false → reclassification on every turn (legacy behavior).
router:
  mode: auto
  sticky: true

# Connect Wizard: first_run_offer controls whether rubik asks once per boot
#   to run the interactive provider setup wizard (!connect / `rubik connect`)
#   when no usable LLM provider could be resolved. false silences the offer;
#   the wizard stays available via !connect at any time.
connect:
  first_run_offer: true

# Update Checker: enabled controls whether rubik checks RubyGems in the
#   background on interactive startup (cached for 24h in ~/.rubik/update_check.json).
#   false disables the background check completely.
update_check:
  enabled: true

# ------------------------------------------------------------------------------
# 🤖 3. Agentic Orchestration and Step Budget (Agentic Step Budget)
# ------------------------------------------------------------------------------
agent:
  # Maximum step count for standard interactive prompts (Default: 40)
  max_steps: 40

  # Step count for the !goal autonomous test-passing loop (Default: 100)
  goal_max_steps: 100

  # Step count for !plan generation (Default: 15)
  plan_max_steps: 15

  # Budget warning threshold (0.75 = sends the model an XML convergence warning at 75% of the budget)
  warn_at_ratio: 0.75

  # Ask to auto-continue in the REPL when the budget is exceeded
  ask_continue_on_limit: true

  # Unattended auto-extensions in !goal mode before prompting the operator (Default: 0; N = auto-extend by +20 steps N times)
  goal_auto_continue_limit: 0

  # !goal early-termination guard: while a live subagent exists, the loop does not close
  # even if the maestro writes a text-only result or calls finish — subagents are awaited
  # automatically until done and their notifications injected. Upper bound of this wait
  # per occurrence (seconds; 0 = non-blocking, instant re-prompt; Default: 300)
  goal_wait_timeout: 300

# ------------------------------------------------------------------------------
# Central Storage (rubik://storage virtual FS-DB)
# ------------------------------------------------------------------------------
storage:
  # Whether the storage database and absorb are on (storage tool + URI routes)
  enabled: true

  # Storage root (~ is expanded). Under projects: <root>/<project>/store/
  root: ~/.rubik/rubikstorage

  # Project slug override; if null, derived as <root basename>-<12-hex digest of the absolute root>
  project: null

  # true: new session files + subagent transcripts are absorbed into the storage
  # root (the worktree stays clean); legacy .rubik/ locations are still read.
  # Note: if the key is ABSENT from the configuration, legacy behavior is preserved.
  absorb_artifacts: true

  # true: the legacy bare-basename project is automatically merged into the
  # canonical digest-suffixed project on the first load, row by row (union on
  # row id) so no legacy row can be lost. Idempotent; the legacy read fallback
  # remains as a safety net after migration.
  auto_migrate_legacy: true

# ------------------------------------------------------------------------------
# 🛠️ 4. Tool Input / Output and Smart Context Truncation (Tool I/O & Truncation)
# ------------------------------------------------------------------------------
tools:
  # Maximum character limit for a single tool output (prevents context blowups)
  max_output_chars: 12000

  # Maximum line limit
  max_output_lines: 300

  # Truncation strategy: 'head_tail' (keeps head and tail lines), 'head_only', 'tail_only'.
  # Honored by both orchestrator planes: the root step executor and the subagent tool dispatch.
  truncation_strategy: head_tail

  # Tool execution timeout (seconds)
  timeout_seconds: 30

  # Dispatcher-level call budget (seconds; null = off, the default). Applied at
  # the tool-dispatch seam on BOTH orchestrator planes (root executor and
  # subagent dispatch), so it covers every tool uniformly. When the budget
  # expires the model receives an honest error result and the turn continues.
  # Ruby threads cannot be force-killed: the timed-out call is ABANDONED, not
  # terminated — it keeps running in the background and its result is
  # discarded, so this bounds turn latency, not resource use. Timeout events
  # are visible via `!dmesg -s tools`. Precedence: an explicit env disable
  # (`0`/`off`/`false`/`no`) wins over everything; then call_timeout_overrides
  # (off or budget for one tool); then the RUBIK_TOOLS_CALL_TIMEOUT env budget;
  # then this value.
  call_timeout: null

  # Per-tool budgets (canonical tool name => seconds); 0 or false disables the
  # budget for that tool. Set the dispatcher budget ABOVE a tool's own internal
  # bound (e.g. run_command already self-bounds via timeout_seconds; run_tests
  # via test.timeout) — otherwise the dispatcher timeout fires first and
  # abandons a call that was about to finish.
  call_timeout_overrides: {}
  # call_timeout_overrides:
  #   run_command: 120

  # Opt-in grace-then-kill reaper for abandoned tool workers (issue #449):
  # seconds an abandoned worker may keep running past its call_timeout budget
  # before a reaper thread force-kills it (Thread#kill — runs the worker's
  # ensure blocks; accepts the documented mid-body-kill residual of partial
  # external effects). nil = off (pure abandonment: the worker keeps running
  # in the background and only its late completion is logged). The value IS
  # the grace period — set it directly in seconds, not relative to the budget.
  # Only meaningful when call_timeout is on: it bounds the thread/fd leak that
  # repeated timeouts otherwise accumulate.
  timeout_kill_after: null

  # Circuit breaker: on repeated tool failures, after `threshold` consecutive
  # errors the breaker opens for `cooldown_seconds`.
  # (V29 design decision: off by default — network_retry_count and
  # subagents.error_wait_timeout already manage the failure paths)
  circuit_breaker:
    enabled: false
    threshold: 5
    cooldown_seconds: 60

  # Native fast paths: speeds up grep_search and context scanning using
  # the rg (ripgrep) and git binaries on the system.
  #   • auto : fast path when rg/git are available, pure Ruby otherwise (Default)
  #   • on   : force the fast path (silently falls back to pure Ruby if the binary is missing)
  #   • off  : force pure Ruby paths (deterministic, no spawning)
  # ENV overrides: RUBIK_NATIVE=off | on | auto, RUBIK_RG_PATH=<full path>
  native: auto

  # Surgical, targeted code editing (`replace_file_content`) and an Elm-compiler-style
  # error formatter (`DiagnosticReporter` & `FuzzyMatcher`):
  # lets frontier-level LLMs reach the highest first-attempt pass rate. When the block
  # to be replaced cannot be found, the nearest lines via diff-lcs and DidYouMean
  # suggestions are offered automatically.

# ------------------------------------------------------------------------------
# ⚡ 5. Language Server Protocol (LSP) and Live Compiler Diagnostics
# ------------------------------------------------------------------------------
lsp:
  # Enable the LSP engine (true: compiler-grade types/diagnostics, false: pure AST)
  enabled: true

  # Auto-start the language server in the background when a relevant source file is opened
  auto_start: true

  # Feed compiler/linter errors back to the model instantly when write_file is called
  auto_diagnostics: true

  # Seconds to wait for the initialize handshake. Cold or large workspaces can
  # exceed the legacy 5s deadline; a slow handshake is not a crash.
  initialize_timeout: 30

  # Seconds to wait for compiler diagnostics after buffer sync or file write
  feedback_timeout: 0.5

  # Multi-language LSP server binary mappings
  servers:
    rust: "rust-analyzer"
    typescript: "typescript-language-server --stdio"
    javascript: "typescript-language-server --stdio"
    python: "ruff server"
    ruby: "ruby-lsp"
    bash: "bash-language-server start"
    crystal: "crystalline"
    gleam: "gleam lsp"
    go: "gopls"
    zig: "zls"
    c: "clangd"
    cpp: "clangd"
    vue: "vue-language-server --stdio"

# ------------------------------------------------------------------------------
# 🔌 5.1 Model Context Protocol (MCP) and Spatiotemporal Tool Integration
# ------------------------------------------------------------------------------
mcp:
  # Enable the MCP engine (true: connects external MCP servers)
  enabled: true

  # Connect handshake timeout (seconds; initialize + tools/list). Servers with
  # slow spawns hold up startup by this long; the per-server "timeout"
  # overrides this value. An invalid value (not a number / <= 0) warns and falls
  # through to the next source — boot never blows up over a bad knob.
  timeout: 10

  # tools/call round-trip timeout (seconds). ping is fixed at 5s (technical probe).
  call_timeout: 30

  # Load MCP servers in the background (nil = environment-sensitive: async in production,
  # synchronous under RUBIK_TEST=1; true/false forces). Background loading never blocks
  # the first prompt; completion is visible via `!dmesg -s mcp` and a REPL notice. While
  # boot is in flight, !mcp disable/remove overrides the pending load decision.
  async_load: null

  # Registered MCP server definitions (stdio transport); the per-server "timeout"
  # overrides the global mcp.timeout (connect handshake only). Per-server
  # trusted_annotations defaults to false: only literal true lets a server's
  # readOnlyHint classify tools as :read (destructiveHint still wins), so an
  # untrusted server cannot self-downgrade its risk or maestro gate:
  servers:
    # filesystem:
    #   command: "npx"
    #   args: ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"]
    #   enabled: true
    #   timeout: 30
    #   trusted_annotations: false
    # fetch:
    #   command: "uvx"
    #   args: ["mcp-server-fetch"]
    #   enabled: true
    # NOTE: prefer file-based server commands over long inline interpreter
    # payloads (`ruby -e '<many lines>'`): on Windows, long multiline `-e`
    # children have been observed to start silently unresponsive (issue #54).
    # Write the server script to a file and point `args` at its path.

# ------------------------------------------------------------------------------
# 📝 6. In-Memory File Buffer and Safety
# ------------------------------------------------------------------------------
buffer:
  # The buffer stages edits in memory; nothing reaches disk until an APPLY
  # runs. Two independent knobs decide applies:
  #   auto_apply      — when the SYSTEM flushes the buffer automatically
  #   model_can_apply — whether the MODEL may flush early via the apply_buffer tool
  #
  #   auto_apply        Automatic flush timing
  #   manual (default)  none — only an explicit apply (operator !apply, or the
  #                     apply_buffer tool when model_can_apply allows it)
  #   on_test           immediately before !test / run_tests
  #   on_finish         when the task completes (finish tool / subagent completion)
  #   always            right after every buffered write
  #
  # model_can_apply: false is the human-review mode for the model plane: the
  # apply_buffer tool refuses, and only the operator !apply command writes the
  # buffer to disk. For a complete review gate on buffered file writes, combine
  # it with auto_apply: manual — any other auto_apply mode still flushes at its
  # own trigger (the knob gates the model, not the policy). These settings do
  # not gate shell commands or background processes; see SECURITY.md. The
  # default stays true: existing flows depend on it, and false is the explicit
  # opt-out.
  auto_apply: manual

  # Allow the model to call the apply_buffer tool on its own initiative
  model_can_apply: true

  # Show the dirty buffer file count in the REPL prompt (e.g.: rubik (app) [DIRTY: 2 ✎] >)
  prompt_indicator: true

  # Warn the user when exiting the REPL while a dirty buffer exists
  exit_guard: true

  # Show a reminder message if an unapplied buffer persists for a number of turns
  reminder_interval: 3

  # Buffer application policy when an external modification is detected on disk:
  #   • 'skip'      : Skips the externally modified file, preventing data loss (Default & Safest)
  #   • 'overwrite' : Ignores the external change and force-writes the buffer contents to disk
  on_external_modification: skip

  # Atomicity: every file is written atomically (temp file + rename), but a
  # multi-file apply is NOT a transaction. If a write fails mid-run, files
  # already written stay on disk; the error/report names applied, failed,
  # still-dirty, and conflict-skipped entries, and a retry writes only the
  # remaining dirty files.

# ------------------------------------------------------------------------------
# 🛡️ 7. Security, Safe Execution, and Pluggable Sandbox Isolation
# ------------------------------------------------------------------------------
sandbox:
  enabled: false                # true: the sandbox cage is active, false: direct safe host execution
  driver: bwrap                 # 'bwrap' (Linux default), 'docker', 'podman', or a plug-in engine ('firejail')
  prompt_on_startup: true       # Gentle suggestion shown at startup when Linux & bwrap are detected
  image: rubik-sandbox:latest   # Default image for container engines
  timeout_seconds: 15
  memory_limit_mb: 512
  cpus: "1.0"
  allow_network: false
  shell: auto                   # 'auto', 'bash', 'pwsh', 'cmd', or 'sh'
  isolation_note: true          # false: silence the per-run_command "🔍 Isolation/Execution" note

security:
  # Audit log where blocked file writes, root additions, and dangerous command attempts are recorded.
  # An explicit `null`/empty value = auditing OFF (Guard#for_config); it can be changed live
  # during the session with !config set (Plan: guard-policy-unification). The key has no
  # entry in the config schema (Guard.default_audit_log_path is the single source), so a
  # config file containing it loads with an "Unknown config key" warning; the value is
  # still merged and read at call time.
  audit_log_path: ~/.rubik/audit.log

  # Operator-managed allowlist: token-prefix entries (e.g. "node scripts/lint.js")
  # that Guard admits beyond the 200-rule classifier:
  command_allowlist: []

  # `bash --version`-style version/help probes bypass the blocklist:
  allow_safe_probes: true

  # false (default): plaintext provider api_key values are refused for the
  # project scope — writes are routed to the OS secret store (macOS Keychain /
  # Windows Credential Manager / Linux secret-service) and the config file
  # keeps only a "rubik-secret:" pointer. true restores legacy
  # plaintext-in-project behavior (keys leak through commits — use only for
  # trusted, never-committed workspaces). Operator trust only: the flag is
  # read from this global file or the RUBIK_SECURITY_ALLOW_PROJECT_SECRETS
  # env var — a project config cannot enable it for itself.
  allow_project_secrets: false

  # Permission gate mode (issue #809) — how a would-be denial is resolved:
  #   deny   (default) today's static behaviour; allowlist/classifier only,
  #         plus the legacy interactive prompt for unknown commands.
  #   ask    escalate the denial to the operator interactively; a session
  #         with no human present denies.
  #   auto   the maestro may approve only what an auto_approve entry
  #         covers; outside the envelope it denies unconditionally.
  #   allow  only auto_approve-listed capabilities run at all; no prompts.
  # Every brokered decision is audit-logged with the approver identity
  # (operator / maestro / envelope / policy). Operator-only key; an
  # unrecognised value evaluates to deny.
  approval_mode: deny

  # The envelope: operator-authored capabilities Security::ApprovalBroker
  # may admit in auto/allow mode. Entries match CASE-SENSITIVELY on whole
  # words — an entry admits exactly the same capability string, or the
  # entry followed by a space ("git status" covers "git status -s" but
  # not "git statusx"; "fd" covers "fd ." but not "fdisk -l"). The one
  # prefix form is a config-key-style entry ending in ".", which covers
  # every key under it ("buffer." covers "buffer.prompt_indicator").
  # Operator-only key — agents can never write security.approval_mode or
  # security.auto_approve. Edit the envelope with the operator-only
  # `!broker allow/remove "<capability>"` REPL command (`!broker show`
  # prints both brokered keys). Interpreter-led entries match only
  # themselves exactly, and capability matching normalizes whitespace
  # runs and one leading "./" symmetrically.
  auto_approve: []

  # Hard deadline (seconds, min 1) for synthesize_tool / synthesize_command
  # pre-flight verification — both the isolated child process and the
  # in-process fallback. Operator-only via the "security." prefix.
  synthesis_preflight_timeout: 5

# `sandbox.shell` — which shell run_command commands run under.
# `auto` (default) selects per command through a syntax gate:
#   - cmd.exe builtins with no binary (dir, where, cls, ...) [Windows]      -> cmd
#   - bash-mandatory syntax (<(...), >(...), /dev/null, heredoc)  -> bash
#   - PowerShell fingerprints ($env:, Verb-Noun cmdlets: Select-String, Get-*, ConvertTo-*, ...) -> pwsh
#   - $-variables/command substitution ($(...), `, $VAR) and POSIX single quotes ('...') [Windows] -> bash
#   - plain commands (&&, ||, |, binary invocations)                      -> Windows: cmd, elsewhere: bash (sh)
# The choice is labeled in the command result: `[EXIT 1] (bash) ...`. The system prompt
# announces the shell behavior to the model up front via the <environment> line.
# `powershell` (5.1) is deliberately outside the set: it does not support `&&` chains
# and propagates exit codes unreliably; even when explicitly selected it falls back to `auto`.

# Maximum step count for the self-repair loop
repair:
  max_attempts: 3

### 🛡️ Safe Execution vs Sandbox Isolation Matrix

1. **Safe Execution (Always-On Universal Policy — Tree-Sitter AST + Fail-Safe Regex):**
   - **Tree-Sitter AST Primary Security Shield:**
     Bash (`tree-sitter-bash`) and PowerShell (`tree-sitter-powershell`) commands are scanned at the full abstract syntax tree (AST) level before execution.
   - **200 CLI YAML Rule Database:**
     With the rules defined for 200 popular CLI tools (`lib/rubik/security/classifier/commands/*.yaml`), subcommands, arguments, and flags are sorted into semantic categories (`read`, `write`, `execute`, `network`, `destructive`, `elevated`, etc.).
   - **Path Normalization & Root Directory Protection:**
     File and directory arguments in AST nodes are normalized so dangerous system roots (`/`, `C:\`, `~`, `/etc`, `/dev`, etc.) and `../` path traversal escapes are caught.
   - **Pipeline Poisoning Shield:**
     Subcommands hidden inside `|`, `&&`, `;` pipelines and command chains are scanned recursively.
   - **Fail-Safe Regex Fallback:**
     When the tree-sitter grammar is not ready or AST parsing fails, the multi-layered hardened regex engine (`DANGEROUS_COMMAND_PATTERNS`) steps in and blocks dangerous commands (`rm -rf /`, `mkfs`, `dd if=`, fork bombs, etc.).
   - **Security Audit Log (`security.audit_log_path`):**
     Every blocked write, root addition, and command attempt is recorded to the audit log in JSON Lines format with a timestamp and the reason for the block.

2. **Sandbox (Optional Hardware/Kernel-Level Isolation Cage):**
   Kicks in when `sandbox.enabled: true` is set or `!sandbox on` is issued.

| Mode / Driver | Isolation Strength | Network Isolation | Filesystem Boundary | Supported Platforms |
| :--- | :---: | :---: | :---: | :--- |
| **Direct Host (`sandbox.enabled: false`)** | **Direct Safe Execution (Direct Safe Host)** | No isolation (host network; no fake proxy injected) | Only `chdir` root directory checks | All platforms (zero overhead) |
| **`bwrap` (Bubblewrap)** | **Strong (Strong OS Namespaces)** | Kernel `--unshare-net` | Host `/` Read-Only, workspace RW | Linux only (OS-Gated) |
| **`docker`** | **Strong (Strong OCI Container)** | OCI network namespace (`--network none`) | Mount boundaries, cgroups | Linux / macOS / Windows (Daemon) |
| **`podman`** | **Strong (Strong Rootless OCI)** | Rootless network namespace | Mount boundaries, cgroups | Linux / macOS / Windows (CLI) |
| **`firejail` (Plugin)** | **Strong** | Firejail `--net=none` | Whitelist/Blacklist profile | Linux (Pluggable Add-On) |

> ℹ️ **Honest Network Policy:** In direct host execution (`sandbox.enabled: false`), Rubik does not inject deceptive `127.0.0.1:9999` proxy environment variables. Real hardware/kernel-level network isolation is provided only while the sandbox is active (`--unshare-net` with `bwrap`, `--network none` with `docker`/`podman`).

> ⚠️ **`run_command` scope (chdir fence):** the command sandbox — in direct host execution AND under drivers — validates only the *starting directory* (`chdir`) against the allowed roots; it does not parse or contain absolute paths named inside command arguments, so a shell command targeting an arbitrary external path (e.g., `/var/tmp/x`) executes even though the edit tools refuse `write_file` for that path. By default, the OS temp directory (`workspace.allow_temp_dir: true`) and the session-scoped `workspace.scratch_dir` (see the workspace block below) are granted read-write to BOTH the edit tools and the shell by construction. Any path outside the workspace, the OS temp dir (when enabled), and that scratch area needs an explicit operator grant (`!workspace add`, `!allow-dir`).

> 📝 **Sandbox mount policy:** with a sandbox driver active, commands mount the working tree, the OS temp dir (when enabled), the session scratch dir and every `workspace.rw_allowed_dirs` entry read-write. Other allowed roots — `workspace.additional_roots` and `workspace.allowed_external_dirs` — are mounted read-only. `workspace.allow_external_writes` governs the edit tools only; it never widens sandbox mounts, so grant shell writes with `workspace.rw_allowed_dirs` or `!allow-dir <path> --rw`.


# ------------------------------------------------------------------------------
# 📁 8. Context Scanning and Smart Compaction (Context Engine & Compactor)
# ------------------------------------------------------------------------------
context:
  include: []
  # Additional excludes on top of the scanner's built-in DEFAULT_IGNORES
  # (.git, node_modules, vendor/**, tmp, dist, build, .cache, coverage, ...)
  # and the repo's .gitignore (context/scanner.rb); default: none.
  exclude: []

  # Fallback context window for subagents (tokens): used when the routed model
  # entry has no context_limit (subagent/instance.rb, subagent/spawn_transaction.rb):
  max_tokens: 32768

  # Context compaction strategy:
  #   • 'hybrid'             : truncates stale tool outputs + summarizes the oldest dialogues (Default)
  #   • 'prune_tool_results' : prunes only stale tool outputs
  #   • 'sliding_window'     : drops turns outside a given window
  #   • 'off'                : disables automatic compaction
  compaction_strategy: hybrid
  max_tokens_ratio: 0.85
  tool_result_prune_chars: 1500
  preserve_first_n: 2
  preserve_last_n: 6
  safety_margin_tokens: 1024
  # Emergency truncation strategy: the strategy of the blind truncation layer of the
  # EmergencyCompactor, engaged when structural compaction/overflow recovery falls short.
  #   • 'head_tail' : message head + tail are kept, the middle is dropped (Default)
  #   • 'head_only' : only the message head is kept
  #   • 'tail_only' : only the message tail is kept
  # Invalid values silently fall back to 'head_tail'; it affects only the emergency
  # truncation layer, NOT the structural layer governed by compaction_strategy.
  emergency_truncate_strategy: head_tail
  auto_recover_on_overflow: true
  # Failed/cancelled turns are also written into the conversation window
  # and the session log with the [Turn failed/cancelled/incomplete] stamp; that way
  # the model remembers what was attempted on the next turn. Can be turned off with false.
  log_failed_turns: true

  # Tool chronicle (Plan 85): the most recent tool calls stay summarized in the
  # conversation window so the model remembers its own actions:
  tool_chronicle_in_history: true
  tool_chronicle_max_entries: 15

  # Consecutive tool rows within one turn merge into a single chronicle entry
  # (Plan 85 D-7), capped by the entry limit below:
  merge_turn_tool_history: true
  merge_turn_tool_max_entries: 20

  # Huge-root guidance: when the session root looks like a huge tree (the user
  # home directory, a filesystem root, or a root holding OS data directories),
  # boot prints one guidance notice (suggesting a project root, context.exclude
  # entries, or an explicit `!context scan`) and skips the boot-time warm scan.
  huge_root_notice: true
  # Set true to restore the boot-time warm scan even for such roots; the
  # explicit `!context scan` always scans regardless.
  boot_scan_on_huge_root: false

# ------------------------------------------------------------------------------
# 📺 9. User Interface and Verbosity (Detail Level)
# ------------------------------------------------------------------------------
ui:
  # Live agent monitoring and step output detail level:
  #   • 'quiet'   (0) : zero intermediate noise, only the final answer and errors
  #   • 'normal'  (1) : clean, aesthetic step & tool summary output (Default)
  #   • 'verbose' (2) : detailed JSON arguments, a first-5-lines output preview, and [Thought]
  #   • 'debug'   (3) : full raw tool I/O, millisecond timings, and diagnostics
  verbosity: normal

# ------------------------------------------------------------------------------
# 🏢 10. Multiple Workspaces, External Directories, and Permissions (Workspace Roots)
# ------------------------------------------------------------------------------
workspace:
  # Additional permitted root directories (monorepo, proto, shared-lib)
  additional_roots: []
  # External directories the model may read via sandbox commands (e.g.: /tmp, C:/temp)
  allowed_external_dirs: []
  # External directories the model may WRITE without approval (operator-only).
  # null = unset: every configured allowed_external_dirs entry keeps its legacy
  # read-write default; an explicit [] revokes write access everywhere outside
  # the workspace roots; an explicit list is exact.
  rw_allowed_dirs: null
  # Should writes to the additional root directories be allowed? (false: read-only, true: read-write)
  allow_external_writes: false
  # Seed the OS temp directory (Dir.tmpdir; plus /tmp on macOS when distinct) into the
  # default read-write boundary for both edit tools and run_command so agent scratch,
  # git worktrees, and build artifacts work without a manual `!allow-dir` grant.
  # All other security gates (critical-path blocks, symlink escape checks, command
  # classification, dangerous-root validation) remain active. Operator-only.
  allow_temp_dir: true
  # Session scratch root for throwaway agent files (issue #805). null (default):
  # a unique per-session temp dir is derived under the OS temp dir (created 0700,
  # deleted at session shutdown) and granted to BOTH the edit tools (write_file /
  # replace_file_content) and run_command, so the two guardrails agree. ""
  # (empty string) disables scratch entirely; an explicit path is used as the
  # scratch root as-is (created if missing). Operator-only: agents cannot change it.
  scratch_dir: null
  # Should the additional root directories be included in the AST semantic graph and context index?
  auto_index_additional: true

plugins:
  # Auto-load drop-in plugins from the project and global directories (.rubik/plugins, ~/.rubik/plugins).
  autoload_dropin: true
  # Additional plugin file paths to load at startup (absolute or root-relative):
  load: []
  # Plugin name aliases (alias => real plugin name):
  aliases: {}

skills:
  # Enable the Agent Skills infrastructure (agentskills.io):
  enabled: true
  # Additional discovery directories (absolute or root-relative; .rubik/skills and ~/.rubik/skills
  # are always scanned):
  paths: []
  # Skill names to exclude from discovery:
  disabled: []
  # Character cap for the skill body (SKILL.md body) before it is loaded into context —
  # kept small so it stays under tools.max_output_chars:
  max_body_chars: 8000

# Structured goal ledger (SKILL.state family, 2026-10-10) — the !goal loop's
# ΔΣ state ledger (objective, tasks, findings, decisions, open questions,
# environment notes). The update_goal_ledger tool applies validated JSON
# patches (RFC 6902 subset, rev-guarded); the current Σ survives compaction
# (pinned + reinjected row) and every accepted revision appends a storage
# row under the `goal-ledger` ref. DEFAULT ON (opt-out: enabled: false —
# then the tool, the prompt teaching and the storage rows all go silent):
goal:
  ledger:
    enabled: true
    # Consecutive-rejected update_goal_ledger call budget before the tool
    # answers honestly that the ledger is unchanged (the goal work itself
    # is never blocked):
    # Re-verification (2026-10-10): verify specs on tasks and environment
    # notes are re-checked against the workspace at step boundaries and
    # before reinjection; failures flip the task to stale (internal rev
    # bump + silent :ledger_drift). DEFAULT ON; inert while enabled=false:
    verify: true
    # Observation projection (plan D, 2026-10-10): at compaction time the
    # banked tool results (older than the observe window, before the newest
    # accepted update_goal_ledger call) get a per-row
    # <absorbed_into_ledger rev=... tool=.../> tombstone — rows are NEVER
    # dropped (tool-call pairing survives) and the last observe_window
    # goal-loop turns stay raw. Inert outside a running !goal or while
    # enabled is false (one honest dmesg warn):
    observe_projection: true
    observe_window: 5
    max_patch_retries: 2

project:
  # Test/build command (e.g. "bundle exec rake test"); nil = the adapter auto-detects:
  test_command: null

# ------------------------------------------------------------------------------
# 🧮 10-b. AST Warm-up and Test Runners (AST Warm-up & Test Runners)
# ------------------------------------------------------------------------------
ast:
  # At REPL startup the AST semantic graph is warmed up on a background fiber
  # (repl/lifecycle.rb warm_up!). null = environment-sensitive default (true in
  # production, false under RUBIK_TEST=1); you can force it with true/false:
  async_warm: null

test:
  # Wall-clock ceiling for the run_tests adapter when the caller provides no
  # duration (seconds, adapter/base.rb):
  timeout: 30
  # Per-language test runner override; key = language key
  # (e.g. ruby, python, javascript), value = full command. Empty = Discovery
  # auto-detects (tools/builtins/exec.rb synthesize_adapter):
  runners: {}

# ------------------------------------------------------------------------------
# 🔧 10-c. Adapter Overrides (run_tests backends)
# ------------------------------------------------------------------------------
adapter:
  # Open map: key = adapter name, value = override hash (command, timeout).
  # Empty = the Discovery auto-detection defaults (adapter/base.rb):
  {}

# ------------------------------------------------------------------------------
# 👥 11. Subagent Orchestration and Process Tree
# ------------------------------------------------------------------------------
subagents:
  # Maximum number of subagents that can run concurrently (concurrency guard):
  max_concurrency: 10
  # Maximum nesting depth limit (recursion depth limit):
  max_depth: 2
  # Default maximum step budget per subagent:
  default_max_steps: 88
  # Hard lifetime budget per subagent across its initial allocation and all grants:
  max_total_steps: 256
  # Auto-write the buffer to disk when a subagent completes successfully or before tests:
  auto_apply_buffer: true
  # Automatically wake the idle agent (agent-0) on subagent completion/pause/
  # error/message/question events (reactive wakeup); false = notifications
  # are only seen on the next user turn (legacy behavior):
  reactive_wakeup: true
  # Blocking wait duration for a question a subagent asks the maestro via ask_question
  # (seconds). If no answer arrives via send_message within this window, the subagent
  # resumes from the step it stopped at with "use your best judgment" guidance:
  question_timeout: 300
  # Orderly reaping: a finished (completed/failed) subagent is automatically reaped at the
  # end of this grace period (seconds) — the in-memory history is released, while the
  # durable transcript and storage index persist and the state remains queryable
  # from the tombstone. 0 = auto-reaping off (manual, only via the 'reap' action):
  reap_finished_after: 300
  # Cap on the number of queryable tombstones — once exceeded, the oldest
  # tombstone is evicted FIFO:
  tombstone_limit: 25
  # Foreground task ownership (issue #125): the REPL publishes a cancellation token
  # per turn; subagents spawned during the turn (and their own nested descendants)
  # are owned by it, subagents spawned with detach: true are not. Ctrl+C cancels
  # the token and requests owned workers to stop. This grace period (seconds)
  # bounds waiting for cleanup; pending inverses keep draining on their existing
  # worker and are reported explicitly when the deadline is reached.
  cancel_timeout: 2
  # Retained completed-run results (issue #122): each settled run's result is kept
  # in memory under its execution-specific `rubik://subagent/<storage-id>/result/<run>`
  # reference so the full result stays retrievable (paginated via manage_subagents
  # action 'result') without a redeploy. Redeploy runs never overwrite earlier ones;
  # reads after the TTL return an explicit "expired" response.
  result_archive:
    # Session-scoped retention lifetime (seconds) per retained run:
    ttl_seconds: 3600
    # Newest retained runs kept per execution; older runs are evicted:
    max_runs_per_instance: 8
    # Default characters per bounded result page (cursor pagination; hard cap 40000):
    page_chars: 4000
  # Append-only execution journal (issue #124): every lifecycle, tool-call,
  # tool-result and compaction event is appended to `journal.jsonl` beside the
  # transcript before history pruning, and records are never rewritten — so
  # multiple context compactions cannot erase earlier evidence. Retention is
  # bounded per execution file independently of the model context: once this cap
  # is reached a `journal_truncated` record marks the boundary and further
  # events are not persisted; reserved space keeps the final run outcome or
  # cancellation record after the truncation marker. Payloads are redacted
  # before persistence (Redactor.mask_value) and previewed with explicit output_chars /
  # output_truncated metadata. An interrupted final write is skipped by
  # Journal.read, so earlier valid records stay readable.
  journal:
    # Maximum bytes per execution journal file (default 8 MiB):
    max_bytes: 8388608
  # Maestro gate (user decision 2026-10-01): the maestro is a pure orchestrator in EVERY
  # mode — on the root agent, write_file/replace_file_content/run_command/run_tests and
  # manage_task ('start' only) are REJECTED before execution, and the error result
  # redirects to a subagent. false = the doctrine stays prompt-level only, the runtime
  # gate is off (operator-only: the agent cannot open it by itself, only via !config):
  maestro_gate: true
  # Concurrent provider request gate (ConcurrencyGate) — subagent swarms open at most
  # this many parallel model requests at a time:
  provider_concurrency: 2
  # Grant wait duration on a budget pause (WAITING_BUDGET) (s) — if no extend arrives
  # within this window, the subagent finalizes as budget-exhausted:
  budget_wait_timeout: 180
  # Retry count and exponential backoff base (s) on provider network errors;
  # if the retries run out, the error surfaces:
  network_retry_count: 3
  network_backoff_base: 0.5
  # Automatic wait duration for an error-paused subagent (s) —
  # if no resume arrives within this window, it finalizes as failed:
  error_wait_timeout: 300
  # Auto-resume sweep (issue #800): a subagent parked on a provider error is
  # automatically resumed once it has been parked for at least this many
  # seconds (0 = disabled — only an explicit resume wakes a parked unit,
  # today's behavior). The per-instance resume counter may not exceed
  # max_auto_resumes, so a permanently broken provider cannot spin, and a
  # unit with no budget left for another step is never auto-resumed:
  auto_resume_after: 0
  max_auto_resumes: 3
  # On a network error, put the subagent into an error pause (true); false = drop it outright:
  auto_pause_on_network_error: true
  # Vakanuvis background chronicler (plan 2026-10-04 K1-K9 + v2 2026-10-06) —
  # the subagents.vakanuvis.* family is operator-only (inherits the subagents.*
  # rule above). Content boundary (issue #100 follow-up): notes (annal.*) are
  # the chronicler's evidence layer (annals, recall-gap receipts, scout
  # reports); memory cards are the durable conclusions recalled by default.
  # Hygiene: same topic, same session = one note — update it or retire it
  # with forget (superseded rows keep a trace):
  #   enabled     : whether Plane 1 (deterministic annal/memory/wiki harness) is set up
  #   distiller   : Plane 2 — the birth of an LLM-powered distiller subagent (its token
  #                 ceiling is bound by flush_events x max_steps); in v2 the batch birth
  #                 happens only if durable content (card/page/note row) changed —
  #                 a pure turn flow does not fire the distiller
  #   max_steps   : step budget per distiller
  #   flush_events: flush threshold (sweep + home recompute + distiller birth if dirty)
  #                 once this many events accumulate
  #   model       : distiller model (nil = root provider)
  #   max_digest_jobs: positive integer, queued + in-flight targeted digests (default 100).
  #                 FIFO; duplicates keep their existing slot. At capacity new targets
  #                 are explicitly rejected, never silently dropped. Failed jobs retain
  #                 their slot through harvest and retry at the tail. Completed/rejected
  #                 proposals release the slot. digest_status shows counts and at most
  #                 10 targets per section, followed by +N targets when truncated.
  #   auto_digest : automatically queue targeted digests for touched memory topics at goal completion and shutdown (default true)
  #   retention   : forget policy — supersede (set status+mark, leaves a trace)
  #                 | purge (hard-deletes the row)
  #   root_turns  : should REPL root-turns also be written to the annal (root-turn plan
  #                 2026-10-04; false = the :turn_finished subscription is never set up)
  #   orientation : inject deterministic memory topics orientation at session start
  #                 and right after compaction without touching system prompt (issue #340)
  #   orientation_max_topics: maximum number of active memory topics to include in orientation (default 10)
  # Boot-time snapshot (issue #1040): the harness reads max_steps, flush_events,
  # max_digest_jobs, model and retention once when it is constructed; changing
  # them at runtime does not reconfigure a live harness — restart the session.
  # orientation_max_topics is the exception: orientation reads it live on every
  # injection, so that knob does take effect immediately.
  vakanuvis:
    enabled: true
    distiller: true
    auto_digest: true
    max_steps: 8
    flush_events: 10
    max_digest_jobs: 100
    model: null
    retention: supersede
    root_turns: true
    orientation: true
    orientation_max_topics: 10
  # Context pruner (repl/pruner, 2026-10-09) — semi-deterministic ROOT
  # conversation-window cleanup (LLM proposes a keep/drop/summarize plan;
  # the harness validates it deterministically and applies it at the next
  # turn boundary). DEFAULT ON (2026-10-10; opt-out: enabled: false —
  # kill-switch); the subagents.pruner.* family inherits the operator-only
  # subagents.* rule. The deterministic compaction stack stays the safety
  # net and subagent channels are never managed here:
  #   enabled          : bind the pruner harness (reveals the prune_context
  #                      tool and the !prune command)
  #   trigger_ratio    : auto-fire once the post-turn window estimate reaches
  #                      this share of the effective input ceiling (earlier
  #                      than the blind 0.85 trim so semantic compression
  #                      beats drop-oldest)
  #   target_ratio     : a staged plan applies only if the pruned result
  #                      fits this share of the ceiling
  #   max_steps        : pruner subagent step budget
  #   model            : pruner model (nil = root provider)
  #   min_turns_between: auto-trigger rate limit (turns)
  pruner:
    enabled: true
    trigger_ratio: 0.6
    target_ratio: 0.35
    max_steps: 16
    model: null
    min_turns_between: 5
```

---

## In-band full-text pointer for truncated content

When Rubik truncates content for the model or an agent, the displayed text now
ends with an in-band pointer line so the full copy can be retrieved in band:

```text
[Rubik] Full text: rubik://storage/<project>/note/<id> — read_file(path: ...) retrieves the full, redacted text.
```

The pointer is appended as a separate, newline-prefixed line; the existing
truncation marker text is unchanged. The full copy is persisted as a `note`
entity in `rubik://storage` (an existing entity type, not a new one), tagged
`truncated-full-text`. Redaction runs before persistence: raw tool output is
never written to durable storage — the stored copy is the redacted text.

This seam is best-effort and nil-safe. If no storage store is wired, or
persistence fails, no pointer is appended and a warning is logged through
`Rubik::Log`; the truncated output is otherwise unchanged. No URI is fabricated
on failure — the failure is reported honestly.

The pointer applies to tool results on both orchestrator planes (root and
subagent, via `ResultNormalizer`), to bang-command echo in REPL history, and to
pruned intermediate tool results during context compaction.

Retrieve the full copy with:

```text
read_file(path: "rubik://storage/<project>/note/<id>")
```

or with `!storage`. Storage entities have no TTL today, so the copy persists
until it is deleted — a deliberate trade-off that favors retrievability over
automatic cleanup. No new config key, service, entity type, or error class was
introduced.

## Project identity

By default, a project's storage directory is `<basename>-<digest>`, where
`<digest>` is the first 12 hex characters of the SHA-256 of the absolute
(normalized) worktree root. Two checkouts that share a basename, such as
`/srv/a/app` and `/home/u/other/app`, therefore no longer share one store or
one snapshot directory.

### New checkouts with a legacy basename

This isolation applies once a project uses the digest identity. A brand-new
checkout whose basename matches a pre-digest legacy store cannot be told apart
from the old layout: it reads that legacy store through the fallback until the
canonical store, sessions/transcripts and snapshots replace it. When creating a
new checkout with a common basename (`app`, `main`, `src`), migrate or remove
the legacy directory first, or pin a distinct `storage.project` slug.

Set `storage.project` to pin a human-readable slug. An explicit override
disables the digest (the store uses the slugified override) and has no legacy
fallback.

Stores written by older Rubik versions under the bare basename remain
readable: reads fall back to `<root>/<basename>`, while writes always land in
the canonical `<basename>-<digest>` directory. The first write carries the
legacy meta and the written type over; other types keep reading through the
fallback. Reads never migrate.

### Automatic legacy migration

When `storage.auto_migrate_legacy` is `true` (the default), building the
storage service also migrates the legacy bare-basename project into the
canonical digest-suffixed project before the store is used for its first read
or summary. The migration is **row aware**, not file aware:

- For every `<type>.jsonl` in the legacy `store/`, a type whose canonical file
  is absent is moved as-is (bytes preserved). When both exist, both files are
  parsed into rows keyed by the row `id` and unioned: canonical rows keep their
  order and win field by field, and every legacy-only row is appended in its
  original order. The canonical file is then rewritten atomically and re-read
  to confirm all ids are present before the legacy file is deleted. On any
  doubt nothing is deleted.
- `store/meta.json` merges `refs` (canonical wins per ref name) and merges
  `counts` / `next_row` as the maximum per key, so an already allocated row
  number is never handed out twice. The canonical `created_at` is preserved and
  `updated_at` is refreshed.
- Everything else under the project (`sessions/`, `subagents/`, other entries)
  keeps the file-granular `Layout.merge_legacy_tree` semantics: moved only when
  the target is absent, never overwriting canonical files, and never following
  symlinks.
- The canonical project's `store/.lock` is held for the whole operation, so a
  concurrent writer cannot interleave with the merge.

The migration is idempotent: a second load re-scans, finds nothing left to do
and reports zero work without touching mtimes. It is silent when there is
nothing to migrate, and logs one summary line through the `storage` logger when
something moved. Failures are logged and leave **both** directories intact —
the legacy rows stay readable through the fallback — so an interrupted
migration loses no data. Set `storage.auto_migrate_legacy: false` to keep the
old read-only fallback behavior; an explicitly pinned `storage.project`, a
disabled `storage.enabled`, and a bare `Store.new` never trigger migration.

The legacy read fallback is **kept** after migration. It is a safety net, not
dead code: there is no sunset or removal planned, and automatic migration
simply makes it unreachable in practice because every canonical type file
exists once the union completes.

To clean up the old directory by hand instead, either move it:

```bash
mv ~/.rubik/rubikstorage/<basename> ~/.rubik/rubikstorage/<basename>-<digest>
```

or run `!storage migrate --apply` in the REPL (or `!storage migrate` first for a
dry-run preview). It merges `<type>.jsonl` rows by `id`, merges `meta.json`
refs/counters, moves remaining non-conflicting files into the canonical project
directory, and marks the legacy key as superseded in `index.json`. Conflicting
non-store files stay behind for the read fallback. A second call is a no-op
once the merge is complete. Prefer `!storage migrate --apply` over `mv` when
the canonical directory may already exist.

Legacy files are never deleted by the fallback. The central `index.json` is a
best-effort secondary view, so its old bare-basename entry can remain until
that project is next written or you remove it manually.

---

## Editing a submitted prompt

In a real interactive terminal, free-text prompts wait for
`ui.prompt_grace_window_ms` milliseconds before execution. The default is `1000`.
Use `!config set ui.prompt_grace_window_ms 0` to disable this, or
`!config set ui.prompt_grace_window_ms 2000` for two seconds. Values must be
non-negative integers. Changes apply to the next submission; a running window
keeps its original duration.

While “Gönderiliyor… Esc: düzenlemeye dön” is visible, press Esc to return the
entire prompt to the editor, including multiline text and whitespace. Edit it
and press Enter to submit again with a fresh window. Ctrl+C discards the pending
submission. Neither cancellation starts a task or records a conversation turn.
Normal input, completed paste blocks and heredocs each use one window.

Other keys, including Enter, arrows and function keys, are consumed with a visible
“Tuş yok sayıldı” (key ignored) notice and terminal bell during the window;
they do not edit the pending prompt or carry
over into the next input. Escape-prefixed terminal sequences are distinguished
from a lone Esc using a 30 ms sequence timeout. Press Esc first to edit rather
than typing corrections during the window. Terminal bell visibility/audibility
depends on your terminal settings.

Bang commands, exit commands, piped/programmatic input, replay and automatic
subagent notice turns retain their direct execution behavior. Ctrl+C after
execution starts retains the existing task cancellation behavior.

## 📚 Related Documentation

- 🌌 **Spatiotemporal Composability Protocol:** [`AGENTS.md`](../../AGENTS.md)
- 🏗️ **Core Domains & Architecture Schema:** [Architecture](../explanation/architecture.md)
- 🧰 **Built-in Agent Tools Catalog:** [`TOOLS.md`](../../TOOLS.md)
- 🧬 **LLM Autonomous Self-Evolution Guide:** [Self-evolution guide](../explanation/self-evolution.md)
- 🕹️ **Comprehensive REPL Command Guide:** [REPL command reference](../reference/commands.md)

---

See the [documentation index](../index.md) or return to the [README](../../README.md).
