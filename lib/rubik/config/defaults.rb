# frozen_string_literal: true

require_relative "../platform"
require_relative "env_guard"

module Rubik
  class Config
    module Defaults
      include EnvGuard

      # llm.* transport-resilience fallbacks, reused by both orchestrator seams.
      LLM_RETRY_DEFAULTS = { "max_retries" => 2, "max_429_retries" => 5, "backoff_base" => 0.2,
                             "max_wall_clock" => 120, "rate_limit_max_delay" => 60 }.freeze

      DEFAULT_CONFIG = {
        "llm" => {
          "stream" => true, "stream_timeout" => 120, "open_timeout" => 15, "default_max_output_tokens" => 4096,
          "capture_reasoning" => true, "auto_continue_on_length" => true, "max_auto_continues" => 3, "max_transient_auto_continues" => 0,
          # #820 max_transient_auto_continues: unattended main-turn/goal auto-continue cap (0 = operator-typed). #810 prompt_caching: auto|off.
          # Plan 90 bridge (loop.rb): nil = not sent; non-nil reasoning_effort also flips reasoning_model?.
          "thinking_budget_ratio" => nil, # Anthropic thinking budget share (0.0-0.8) -> opts[:thinking_budget_ratio]
          "reasoning_effort" => nil,      # OpenAI reasoning effort "low"|"medium"|"high" -> opts[:reasoning_effort]
          "prompt_caching" => "auto", "headers" => {}, "fallback" => [], "breaker" => { "threshold" => 3, "cooldown_seconds" => 300 },
          **LLM_RETRY_DEFAULTS
        },
        "model" => { "provider" => "ollama", "name" => "qwen2.5-coder:7b", "endpoint" => "http://localhost:11434" },
        "models" => {
          "default" => { "provider" => "ollama", "name" => "qwen2.5-coder:7b", "endpoint" => "http://localhost:11434" },
          "fast" => { "provider" => "ollama", "name" => "qwen2.5-coder:1.5b", "endpoint" => "http://localhost:11434" },
          "advanced" => { "provider" => "ollama", "name" => "qwen2.5-coder:14b", "endpoint" => "http://localhost:11434" }
        },
        "providers" => {},
        "agent" => {
          "max_steps" => 40, "goal_max_steps" => 100, "plan_max_steps" => 15,
          "warn_at_ratio" => 0.75, "ask_continue_on_limit" => true,
          "goal_auto_continue_limit" => 0, "goal_wait_timeout" => 300
        },
        # rubik://storage sanal FS-DB (Rubik::Storage): hedef/plan/bellek/wiki/transcript varlıkları + worktree'yi
        # temiz tutan artifact absorb'u. root "~" içerebilir; project nil ise slug türetilir.
        "storage" => {
          "enabled" => true, "root" => "~/.rubik/rubikstorage", "project" => nil,
          "absorb_artifacts" => true, "auto_migrate_legacy" => true
        },
        "tools" => {
          "circuit_breaker" => { "enabled" => false, "threshold" => 5, "cooldown_seconds" => 60 },
          "max_output_chars" => 12_000,
          "max_output_lines" => 300,
          "truncation_strategy" => "head_tail",
          "timeout_seconds" => 30,
          # Dispatcher-level call budget (seconds); nil = off (inline execution).
          # RUBIK_TOOLS_CALL_TIMEOUT env overrides; a timed-out call is abandoned, not killed.
          "call_timeout" => nil,
          # Grace-then-kill reaper (issue #449): seconds an abandoned worker may
          # run past call_timeout before the reaper kills it; the value IS the grace. nil = off.
          "timeout_kill_after" => nil,
          # Canonical tool name => seconds; 0/false disables for that tool.
          "call_timeout_overrides" => {},
          "native" => "auto"
        },
        "router" => { "mode" => "auto", "sticky" => true },
        "connect" => { "first_run_offer" => true }, # connect wizard first-run offer (repl/lifecycle.rb)
        "repair" => { "max_attempts" => 3 },
        "sandbox" => {
          "enabled" => false,
          "driver" => "bwrap",
          "image" => "rubik-sandbox:latest",
          "timeout_seconds" => 15,
          "memory_limit_mb" => 512,
          "cpus" => "1.0",
          "allow_network" => false,
          "shell" => "auto", # sandbox shell resolution: auto | bash | pwsh | cmd | sh (sandbox/shell_resolver.rb)
          "prompt_on_startup" => true, "isolation_note" => true # append the 🔍 isolation line to run_command output (sandbox/runner.rb)
        },
        "security" => {
          # NOTE: no audit_log_path default — Guard.default_audit_log_path is the single source; call-time resolution avoids pinning require-time HOME.
          "command_allowlist" => [], # operator-managed token-prefix entries (e.g. "node .gitnexus/run.cjs")
          "allow_safe_probes" => true, # `bash --version`-style version/help probes bypass the blocklist
          "allow_project_secrets" => false, # SecretPolicy: project plaintext refused by default; true = legacy
          "approval_mode" => "deny", # #809 gate: deny|ask|auto|allow (unknown value -> deny)
          "auto_approve" => [], # #809 envelope: operator-authored whole-word capabilities (Security::ApprovalBroker)
          "synthesis_preflight_timeout" => 5 # seconds; hard deadline for synthesize_* preflight child/in-process verification
        },
        "buffer" => {
          "auto_apply" => "manual",
          "model_can_apply" => true,
          "prompt_indicator" => true,
          "exit_guard" => true,
          "reminder_interval" => 3,
          "on_external_modification" => "skip"
        },
        "lsp" => {
          "enabled" => true,
          "auto_start" => true,
          "auto_diagnostics" => true,
          "initialize_timeout" => 30, # seconds; cold/large workspaces exceed the legacy 5s handshake deadline
          "feedback_timeout" => 0.5,
          "servers" => {
            "go" => "gopls", "rust" => "rust-analyzer", "zig" => "zls", "c" => "clangd", "cpp" => "clangd",
            "vue" => "vue-language-server --stdio", "python" => "ruff server", "ruby" => "typeprof --lsp --stdio",
            "typescript" => "typescript-language-server --stdio", "javascript" => "typescript-language-server --stdio",
            "bash" => "bash-language-server start", "crystal" => "crystalline", "gleam" => "gleam lsp"
          }
        },
        "mcp" => { "enabled" => true, "servers" => {}, "timeout" => 10, "call_timeout" => 30, "async_load" => nil }, # async_load nil = env-aware; per-server "timeout" overrides
        "ast" => { "async_warm" => nil }, # nil = env-aware default (false under RUBIK_TEST); repl/lifecycle.rb warm_up!
        "context" => {
          "include" => [],
          "exclude" => [],
          "max_tokens" => 32_768, # subagent context-window fallback when the routed model spec carries no context_limit (subagent/instance.rb, subagent/supervisor.rb)
          "compaction_strategy" => "hybrid", # "hybrid", "prune_tool_results", "sliding_window", "off"
          "max_tokens_ratio" => 0.85,
          "tool_result_prune_chars" => 1500,
          "preserve_first_n" => 2,
          "preserve_last_n" => 6,
          "safety_margin_tokens" => 1024,
          "auto_recover_on_overflow" => true,
          "log_failed_turns" => true,
          "tool_chronicle_in_history" => true,  # Plan 85 D-2/D-3
          "tool_chronicle_max_entries" => 15,   # Plan 85 D-2/D-3
          "merge_turn_tool_history" => true,    # Plan 85 D-7
          "merge_turn_tool_max_entries" => 20,  # Plan 85 D-7
          "huge_root_notice" => true,        # one guidance notice for likely-huge session roots (home dir, OS data)
          "boot_scan_on_huge_root" => false, # false skips the boot warm walk on strong huge-root signals; !context scan opts in
          "emergency_truncate_strategy" => "head_tail" # EmergencyCompactor hard-truncate layer: "head_tail" | "head_only" | "tail_only"
        },
        "ui" => {
          "verbosity" => "normal",
          "color" => "auto",
          "glyphs" => "unicode",
          "banner" => true,
          "spinner" => true,
          "spinner_verbs" => [], # empty = built-in verb set (ui/theme.rb from_config)
          "markdown" => "live",
          "statusline" => true,
          "statusline_template" => "{model} · ctx {ctx} · {dirty} · sandbox {sandbox}",
          "input_box" => false,
          "paste_join_window_ms" => 120, # Plan 91: lines arriving within this gap join into one paste turn
          "prompt_grace_window_ms" => 1000,
          "quiet_notices" => false # Plan 105: buffer background notices to inbox until prompt/enter
        },
        "workspace" => {
          "additional_roots" => [],
          "allowed_external_dirs" => [],
          # rw_allowed_dirs (#808): nil = unset (Buffer::Manager keeps the legacy pre-#688 fallback); [] revokes.
          "rw_allowed_dirs" => nil,
          "allow_external_writes" => false,
          "allow_temp_dir" => true, # Seed OS temp dir (Dir.tmpdir) rw into default boundary; operator-only.
          # Session scratch root (issue #805): nil = derived per-session temp
          # dir (0700; derived-off under RUBIK_TEST), "" = off, explicit path.
          "scratch_dir" => nil,
          "auto_index_additional" => true
        },
        "plugins" => {
          "load" => [],
          "aliases" => {},
          "autoload_dropin" => true
        },
        "skills" => {
          "enabled" => true,
          "paths" => [],     # extra skill directories (absolute or root-relative)
          "disabled" => [],  # skill names excluded from discovery
          "max_body_chars" => 8000 # keep below tools.max_output_chars (head_tail would cut the middle)
        },
        "subagents" => {
          "max_concurrency" => 10,
          "max_depth" => 2,
          "default_max_steps" => 88,
          "max_total_steps" => 256, # Hard per-run ceiling across the initial allocation and all grants.
          "provider_concurrency" => 2,
          "budget_wait_timeout" => 180,
          "auto_apply_buffer" => true,
          "network_retry_count" => 3,
          "network_backoff_base" => 0.5,
          "error_wait_timeout" => 300,
          "auto_resume_after" => 0,
          "max_auto_resumes" => 3,
          "question_timeout" => 300,
          # reap_finished_after: grace (sn, 0 = kapalı); tombstone_limit: sorgulanabilir mezar taşı sınırı.
          "reap_finished_after" => 300,
          "tombstone_limit" => 25,
          "cancel_timeout" => 2, # foreground ^C: owned descendants' grace period (s) before force-kill
          # Sonuç arşivi (issue #122): tamamlanan koşular oturum-içi saklanır; redeploy öncekini EZMEZ.
          "result_archive" => { "ttl_seconds" => 3600, "max_runs_per_instance" => 8, "page_chars" => 4000 },
          # Append-only execution journal (issue #124): per-execution JSONL, capped per file.
          "journal" => { "max_bytes" => 8_388_608 },
          # Maestro kapısı: maestro write_file/replace_file_content/run_command/run_tests'ı ÇALIŞTIRAMAZ:
          "maestro_gate" => true,
          "auto_pause_on_network_error" => true,
          "reactive_wakeup" => true,
          # Vakanüvis arka plan kronikçisi (plan 2026-10-04 K1-K9): deterministik annal + wiki derleyicisi.
          # enabled: harness kur/kurulama; distiller: Düzlem 2 LLM doğumu (bütçe: flush_events x max_steps);
          # model: nil = root provider; retention: supersede|purge; root_turns: kök-turn annal'ı;
          # auto_digest: goal bitişinde/kapanışta dokunulan konuların hedefli damıtımı (issue #341).
          "vakanuvis" => {
            "enabled" => true,
            "distiller" => true,
            "auto_digest" => true,
            "max_steps" => 8,
            "flush_events" => 10,
            "max_digest_jobs" => 100,
            "model" => nil,
            "retention" => "supersede",
            "root_turns" => true,
            # Soğuk-başlangıç ve sıkıştırma sonrası yönelim enjeksiyonu (#340): sistem istemi şişirilmeden kök oturuma kısa mem.* özeti eklenir.
            "orientation" => true,
            "orientation_max_topics" => 10
          },
          # Pruner (repl/pruner): yarı deterministik KÖK pencere temizleyicisi, DEFAULT ON (kullanıcı kararı
          # 2026-10-10; kill-switch: enabled=false). trigger_ratio: tahmini girdi tavanının bu oranında LLM
          # budayıcı doğar (kör trim'den ÖNCE anlamsal sıkıştırma); target_ratio: plan sadece sonuca sığıyorsa
          # uygulanır; max_steps/model: budayıcı bütçesi (nil = root provider); min_turns_between: doğum sınırlayıcısı.
          "pruner" => {
            "enabled" => true,
            "trigger_ratio" => 0.6,
            "target_ratio" => 0.35,
            "max_steps" => 16,
            "model" => nil,
            "min_turns_between" => 5
          }
        },
        # Goal ledger (SKILL.state ailesi, plan A): !goal'nun yapılandırılmış ΔΣ defteri — DEFAULT ON (kullanıcı
        # kararı 2026-10-10; opt-out: enabled=false, o zaman araç/prompt/storage yüzü tamamen sessiz).
        # max_patch_retries: ardışık reddedilen update_goal_ledger bütçesi; B/D anahtarları (verify /
        # observe_projection) aynı hash'e eklenir.
        "goal" => {
          "ledger" => { "enabled" => true, "verify" => true, "observe_projection" => true,
                        "observe_window" => 5, "max_patch_retries" => 2 }
        },
        "project" => { "test_command" => nil },
        "test" => { "timeout" => 30, "runners" => {} }, # run_tests timeout (adapter/base.rb); per-language runner overrides (exec.rb)
        "adapter" => {}
      }.freeze

      # Retired config keys (dotted key => guidance): validate_schema emits the tailored deprecation at boot;
      # runtime set() keeps its own warn (config_wiring.rb).
      RETIRED_KEYS = {
        "network.allow" => "[DEPRECATION] Config key 'network.allow' is deprecated and has no effect. Use 'sandbox.allow_network' instead."
      }.freeze

      private

      def validate_schema(config, schema = DEFAULT_CONFIG, prefix = "", strict: false)
        raise ArgumentError, "Configuration must be a Hash, got #{config.class}" unless config.is_a?(Hash)

        config.each do |key, val|
          current_key = prefix.empty? ? key.to_s : "#{prefix}.#{key}"
          # strict:false returns false for a bad typed value; re-validate strictly so callers still receive the actionable message.
          validate_typed_value!(current_key, val, strict: strict) ||
            validate_typed_value!(current_key, val, strict: true)
          if schema.is_a?(Hash) && !schema.key?(key.to_s)
            candidate_keys = schema.keys
            candidates = defined?(Rubik::Tools::FuzzyMatcher) ? Rubik::Tools::FuzzyMatcher.best_matches(key.to_s, candidate_keys) : []

            suggestion_msg = if candidates && !candidates.empty?
                               suggested_full = prefix.empty? ? candidates.first : "#{prefix}.#{candidates.first}"
                               "Unknown config key '#{current_key}'. Did you mean '#{suggested_full}'?"
                             else
                               "Unknown config key '#{current_key}'."
                             end
            # A retired key wins over the generic/fuzzy unknown-key line.
            suggestion_msg = retired_key_warning(current_key, val) || suggestion_msg

            raise ArgumentError, suggestion_msg if strict

            @warnings << suggestion_msg
          elsif schema.is_a?(Hash) && schema[key.to_s].is_a?(Hash) && !schema[key.to_s].empty?
            raise ArgumentError, "#{current_key} must be a Hash, got #{val.inspect}" unless val.is_a?(Hash)

            validate_schema(val, schema[key.to_s], current_key, strict: strict)
          end
        end
      end

      # Tailored deprecation for a retired key (RETIRED_KEYS): an exact dotted hit, or a config-file section whose
      # subtree carries a retired leaf ("network: {allow: true}" lands on unknown top-level 'network').
      # nil falls through to the generic unknown-key line.
      def retired_key_warning(current_key, val)
        return RETIRED_KEYS[current_key] if RETIRED_KEYS.key?(current_key)

        return nil unless val.is_a?(Hash)

        retired_leaves = val.keys.filter_map { |child| RETIRED_KEYS["#{current_key}.#{child}"] }
        return nil if retired_leaves.empty?

        retired_leaves.join(" ")
      end
    end
  end
end
