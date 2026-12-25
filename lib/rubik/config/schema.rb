# frozen_string_literal: true

require_relative "tool_call_id"
require_relative "key_path"
require_relative "numeric_scalar"

module Rubik
  class Config
    # Typed schema definition, boundary validation, and scalar coercion engine
    # (AGENTS.md & Plan Remedy Phase 3). Eliminates primitive obsession across
    # subsystems while preserving fail-soft backward compatibility.
    module Schema
      DEFINITIONS = {
        "llm.stream" => { type: :boolean },
        "llm.stream_timeout" => { type: :integer, min: 1 },
        "llm.open_timeout" => { type: :integer, min: 1 },
        "llm.default_max_output_tokens" => { type: :integer, min: 1 },
        "llm.capture_reasoning" => { type: :boolean },
        "llm.auto_continue_on_length" => { type: :boolean },
        "llm.max_auto_continues" => { type: :integer, min: 0 },
        # Issue #820: hard ceiling on unattended main-turn auto-continues after
        # a transient provider error. 0 = today's operator-typed `continue`.
        "llm.max_transient_auto_continues" => { type: :integer, min: 0, max: 10 },
        # HTTP transport retry budgets (llm/client.rb post_json). 0 disables
        # a budget; backoff_base is seconds; max_wall_clock bounds all retries.
        "llm.max_retries" => { type: :integer, min: 0 },
        "llm.max_429_retries" => { type: :integer, min: 0 },
        "llm.backoff_base" => { type: :float, min: 0.0 },
        "llm.max_wall_clock" => { type: :integer, min: 0 },
        "llm.rate_limit_max_delay" => { type: :integer, min: 0 },
        # Issue #890: provider failover list ("provider/model" strings,
        # tried after the primary exhausts its retry budget on transient
        # errors) and the per-provider circuit breaker knobs.
        "llm.fallback" => { type: :array, element_type: :string },
        "llm.breaker.threshold" => { type: :integer, min: 1 },
        "llm.breaker.cooldown_seconds" => { type: :integer, min: 0 },
        "llm.thinking_budget_ratio" => { type: :float, min: 0.0, max: 0.8, nullable: true },
        "llm.reasoning_effort" => { type: :enum, allowed: ["low", "medium", "high"], nullable: true },
        # Issue #810 item 5: prompt-cache breakpoints (Anthropic cache_control).
        # "auto" = emit where the provider supports it; "off" = never.
        "llm.prompt_caching" => { type: :enum, allowed: ["auto", "off"] },
        # Free-form header name => value map, credential-masked on display
        # (Redactor) and merged over providers.<key>.headers (session_header).
        "llm.headers" => { type: :hash },
        # Issue #886: per-provider capability selection under the open
        # providers map. The "*" segment matches any provider key
        # (spec_for); dialect names a built-in LLM profile and
        # capabilities is its per-field override hash. Issue #899:
        # RUBIK_PROVIDERS_<KEY>_DIALECT / _CAPABILITIES[_<FIELD>] env vars
        # reach the same keys through EnvLoader's whitelist branch.
        "providers.*.dialect" => { type: :string },
        "providers.*.capabilities" => { type: :hash },
        # No "providers.*.capabilities.*" leaf spec on purpose: capability
        # leaves are typed (Integer/Boolean/String) by
        # Profiles.normalize_overrides at consumption, so a string spec here
        # would make EnvGuard delete typed JSON values at boot.
        "agent.max_steps" => { type: :integer, min: 1 },
        "agent.goal_max_steps" => { type: :integer, min: 1 },
        "agent.plan_max_steps" => { type: :integer, min: 1 },
        "agent.warn_at_ratio" => { type: :float, min: 0.0, max: 1.0 },
        "agent.ask_continue_on_limit" => { type: :boolean },
        "tools.timeout_seconds" => { type: :integer, min: 1 },
        "tools.max_output_chars" => { type: :integer, min: 100 },
        "tools.max_output_lines" => { type: :integer, min: 10 },
        "tools.truncation_strategy" => { type: :enum, allowed: ["head_tail", "head_only", "tail_only"] },
        # min 0: 0 is a documented disable value (tool_timeout treats <=0 as off).
        "tools.call_timeout" => { type: :integer, min: 0, nullable: true },
        # Grace-then-kill reaper (issue #449): seconds an abandoned tool worker
        # may keep running past its call_timeout budget before the reaper kills
        # it. nil = off (pure abandonment). Non-positive is treated as off.
        "tools.timeout_kill_after" => { type: :integer, min: 0, nullable: true },
        "tools.native" => { type: :enum, allowed: ["auto", "on", "off"] },
        "router.mode" => { type: :enum, allowed: ["auto", "manual", "fast", "advanced"] },
        "router.sticky" => { type: :boolean },
        "connect.first_run_offer" => { type: :boolean },
        # String-typed keys the scalar parser must not touch (issue #774):
        # "0.5" is a shell command and "{a} {b}" is a template, not a Float /
        # a Hash. nullable so an explicit nil clears the key back to default.
        "project.test_command" => { type: :string, nullable: true },
        "ui.statusline_template" => { type: :string, nullable: true },
        "repair.max_attempts" => { type: :integer, min: 0 },
        "sandbox.enabled" => { type: :boolean },
        # Free-form: the driver registry is dynamically extensible (plugins
        # register drivers at runtime), so the value space is not closed.
        "sandbox.driver" => { type: :string },
        "sandbox.timeout_seconds" => { type: :integer, min: 1 },
        "sandbox.memory_limit_mb" => { type: :integer, min: 16 },
        "sandbox.allow_network" => { type: :boolean },
        "sandbox.shell" => { type: :enum, allowed: ["auto", "bash", "pwsh", "cmd", "sh"] },
        "security.allow_safe_probes" => { type: :boolean },
        "security.command_allowlist" => { type: :array },
        # Storage redirect must stay a plain string (~ is expanded by
        # Layout.storage_root); redirecting it into a Hash would silently
        # .to_s into garbage (issue #808 operator-only coverage).
        "storage.root" => { type: :string },
        # Escape hatch for SecretPolicy: plaintext provider secrets in the
        # PROJECT config are refused by default (leak vector via commits);
        # this opt-in restores the legacy behavior per workspace.
        "security.allow_project_secrets" => { type: :boolean },
        # Issue #809 selectable permission gate. The enum keeps a typo'd mode
        # fail-closed (the broker re-normalizes unknown values to deny at read
        # time); auto_approve is the operator-authored envelope of whole-word
        # capabilities Security::ApprovalBroker may admit in auto/allow modes.
        # Both keys are operator-only via the "security." prefix.
        "security.approval_mode" => { type: :enum, allowed: ["deny", "ask", "auto", "allow"] },
        "security.auto_approve" => { type: :array },
        "security.synthesis_preflight_timeout" => { type: :integer, min: 1 },
        "buffer.auto_apply" => { type: :enum, allowed: ["manual", "on_test", "on_finish", "always"] },
        "buffer.model_can_apply" => { type: :boolean },
        "buffer.prompt_indicator" => { type: :boolean },
        "buffer.exit_guard" => { type: :boolean },
        "buffer.reminder_interval" => { type: :integer, min: 0 },
        "ui.verbosity" => { type: :enum, allowed: ["quiet", "normal", "verbose", "debug", "trace", "0", "1", "2", "3"] },
        "ui.color" => { type: :enum, allowed: ["auto", "always", "never"] },
        "ui.glyphs" => { type: :enum, allowed: ["unicode", "ascii"] },
        "ui.banner" => { type: :boolean },
        "ui.spinner" => { type: :boolean },
        "ui.markdown" => { type: :enum, allowed: ["live", "off"] },
        "ui.statusline" => { type: :boolean },
        "ui.prompt_grace_window_ms" => { type: :integer, min: 0 },
        "workspace.allow_external_writes" => { type: :boolean },
        "workspace.allow_temp_dir" => { type: :boolean },
        # Session scratch root (issue #805): nil = derived temp dir, "" =
        # disabled, otherwise the scratch root path (workspace/scratch_root.rb).
        "workspace.scratch_dir" => { type: :string, nullable: true },
        "workspace.auto_index_additional" => { type: :boolean },
        # Issue #808: the three workspace root lists were consumed (service
        # catalog, sandbox runner, Buffer::Manager) and/or operator-protected
        # (DeepOps) without a schema entry, so a scalar survived the write
        # boundary and detonated mid-session at Array(...)/.each. element_type
        # pins each member, not just the container. rw_allowed_dirs is
        # nullable: nil means "unset" and keeps the legacy pre-#688 fallback
        # (Buffer::Manager derives it from allowed_external_dirs); an explicit
        # [] revokes.
        "workspace.additional_roots" => { type: :array, element_type: :string },
        "workspace.allowed_external_dirs" => { type: :array, element_type: :string },
        "workspace.rw_allowed_dirs" => { type: :array, element_type: :string, nullable: true },
        "subagents.max_concurrency" => { type: :integer, min: 1 },
        "subagents.provider_concurrency" => { type: :integer, min: 1 },
        "subagents.max_depth" => { type: :integer, min: 1 },
        "subagents.default_max_steps" => { type: :integer, min: 1 },
        "subagents.max_total_steps" => { type: :integer, min: 1 },
        "subagents.cancel_timeout" => { type: :float, min: 0.05, max: 30.0 },
        # Feature toggles read through config.fetch. Without a spec the
        # universal env loader leaves "false" as a truthy String, so disabling
        # a subsystem via RUBIK_<NAME>_ENABLED silently fails to take effect.
        "storage.enabled" => { type: :boolean },
        "storage.absorb_artifacts" => { type: :boolean },
        "storage.auto_migrate_legacy" => { type: :boolean },
        "tools.circuit_breaker.enabled" => { type: :boolean },
        "tools.circuit_breaker.threshold" => { type: :integer, min: 1 },
        "tools.circuit_breaker.cooldown_seconds" => { type: :float, min: 0.0 },
        "sandbox.prompt_on_startup" => { type: :boolean },
        "sandbox.isolation_note" => { type: :boolean },
        "lsp.enabled" => { type: :boolean },
        "lsp.auto_start" => { type: :boolean },
        "lsp.auto_diagnostics" => { type: :boolean },
        "lsp.initialize_timeout" => { type: :integer, min: 1 },
        "mcp.enabled" => { type: :boolean },
        "mcp.async_load" => { type: :boolean, nullable: true },
        "ast.async_warm" => { type: :boolean, nullable: true },
        "context.auto_recover_on_overflow" => { type: :boolean },
        "context.log_failed_turns" => { type: :boolean },
        "context.tool_chronicle_in_history" => { type: :boolean },
        "context.merge_turn_tool_history" => { type: :boolean },
        "context.huge_root_notice" => { type: :boolean },
        "context.boot_scan_on_huge_root" => { type: :boolean },
        "ui.input_box" => { type: :boolean },
        "ui.quiet_notices" => { type: :boolean },
        "plugins.autoload_dropin" => { type: :boolean },
        "skills.enabled" => { type: :boolean },
        # Operator-only (DeepOps): extra discovery directories re-read on every
        # reload! (skills/manager.rb); a scalar here would crash discovery.
        "skills.paths" => { type: :array, element_type: :string },
        "subagents.auto_apply_buffer" => { type: :boolean },
        "subagents.maestro_gate" => { type: :boolean },
        "subagents.auto_pause_on_network_error" => { type: :boolean },
        "subagents.reactive_wakeup" => { type: :boolean },
        # Auto-resume sweep (issue #800): delay before a parked-on-error unit
        # is auto-resumed (0 = off, today's explicit-only contract) and the
        # per-instance automatic-resume cap.
        "subagents.auto_resume_after" => { type: :float, min: 0.0 },
        "subagents.max_auto_resumes" => { type: :integer, min: 0 },
        "subagents.question_timeout" => { type: :float, min: 0.0 },
        "subagents.error_wait_timeout" => { type: :float, min: 0.0 },
        "subagents.budget_wait_timeout" => { type: :float, min: 0.0 },
        "subagents.vakanuvis.enabled" => { type: :boolean },
        "subagents.vakanuvis.distiller" => { type: :boolean },
        "subagents.vakanuvis.auto_digest" => { type: :boolean },
        "subagents.vakanuvis.root_turns" => { type: :boolean },
        "subagents.vakanuvis.orientation" => { type: :boolean },
        # Issue #1040: the non-boolean vakanuvis knobs were untyped, so a typo
        # like retention "purg" silently degraded to supersede at the consumer
        # and a zero queue/budget survived the write boundary. Typed bounds
        # keep the write boundary honest; the harness reads them once at boot.
        "subagents.vakanuvis.max_steps" => { type: :integer, min: 1, max: 1000 },
        "subagents.vakanuvis.flush_events" => { type: :integer, min: 1, max: 1_000_000 },
        "subagents.vakanuvis.max_digest_jobs" => { type: :integer, min: 1, max: 100_000 },
        "subagents.vakanuvis.orientation_max_topics" => { type: :integer, min: 1, max: 1000 },
        "subagents.vakanuvis.max_queue" => { type: :integer, min: 1, max: 100_000 },
        "subagents.vakanuvis.retention" => { type: :enum, allowed: ["supersede", "purge"] },
        "subagents.vakanuvis.model" => { type: :string, nullable: true },
        "subagents.pruner.enabled" => { type: :boolean },
        "goal.ledger.enabled" => { type: :boolean },
        "goal.ledger.verify" => { type: :boolean },
        "goal.ledger.observe_projection" => { type: :boolean }
      }.freeze

      module_function

      # Exact DEFINITIONS hit first, then a single-segment wildcard
      # pattern ("providers.*.dialect", issue #886) — "*" matches exactly
      # one dotted segment.
      def spec_for(key)
        dotted = key.to_s
        return DEFINITIONS[dotted] if DEFINITIONS.key?(dotted)

        DEFINITIONS.each do |pattern, spec|
          return spec if wildcard_key?(pattern, dotted)
        end
        nil
      end

      def wildcard_key?(pattern, dotted)
        pattern_segments = pattern.split(".")
        key_segments = dotted.split(".")
        return false unless pattern_segments.length == key_segments.length

        pattern_segments.zip(key_segments).all? { |segment, key_segment| segment == "*" || segment == key_segment }
      end

      # `spec` may be passed explicitly (the env layer validates inferred
      # specs against keys with no DEFINITIONS entry, issue #774); otherwise
      # the schema definition for the key is used.
      def validate_value!(key, val, strict: false, spec: nil)
        spec ||= spec_for(key)
        return true unless spec

        return true if val.nil? && spec[:nullable]

        case spec[:type]
        when :boolean
          unless [true, false].include?(val)
            msg = "#{key} must be a boolean (true or false), got #{val.inspect}"
            raise ArgumentError, msg if strict

            return false
          end
        when :integer
          unless val.is_a?(Integer) && (!spec[:min] || val >= spec[:min]) && (!spec[:max] || val <= spec[:max])
            min_str = spec[:min] ? " >= #{spec[:min]}" : ""
            max_str = spec[:max] ? " <= #{spec[:max]}" : ""
            msg = "#{key} must be an integer#{min_str}#{max_str}, got #{val.inspect}"
            raise ArgumentError, msg if strict

            return false
          end
        when :float
          val_f = val.is_a?(Numeric) ? val.to_f : nil
          unless val_f&.finite? && (!spec[:min] || val_f >= spec[:min]) && (!spec[:max] || val_f <= spec[:max])
            msg = "#{key} must be a float between #{spec[:min]} and #{spec[:max]}, got #{val.inspect}"
            raise ArgumentError, msg if strict

            return false
          end
        when :enum
          # Issue #991: leaf trim (invalid → nil → not allowed) instead of
          # ASCII downcase/strip, which raised ArgumentError with no key
          # context — strict callers now get the keyed message below and
          # non-strict callers get false.
          val_str = Rubik::Config::ToolCallId.trim_unicode_whitespace(val.to_s)&.downcase
          unless val_str && spec[:allowed].include?(val_str)
            msg = "#{key} must be one of #{spec[:allowed].inspect}, got #{val.inspect}"
            raise ArgumentError, msg if strict

            return false
          end
        when :string
          unless val.is_a?(String)
            msg = "#{key} must be a string, got #{val.inspect}"
            raise ArgumentError, msg if strict

            return false
          end
        when :array
          unless val.is_a?(Array)
            msg = "#{key} must be an Array, got #{val.inspect}"
            raise ArgumentError, msg if strict

            return false
          end
          if (el_type = spec[:element_type]) && (bad_idx = val.index { |el| !element_matches?(el_type, el) })
            msg = "#{key}[#{bad_idx}] must be a #{el_type}, got #{val[bad_idx].inspect}"
            raise ArgumentError, msg if strict

            return false
          end
        when :hash
          unless val.is_a?(Hash)
            msg = "#{key} must be a Hash, got #{val.inspect}"
            raise ArgumentError, msg if strict

            return false
          end
        end
        true
      end

      # Issue #808: element_type narrows an :array container to homogeneous
      # members, naming the offending index in the error ("key[1] must be a
      # string, got 42") so an operator can jump straight to the YAML line.
      def element_matches?(type, val)
        case type
        when :string then val.is_a?(String)
        when :integer then val.is_a?(Integer)
        when :float then val.is_a?(Numeric)
        when :boolean then [true, false].include?(val)
        when :symbol then val.is_a?(Symbol)
        when :hash then val.is_a?(Hash)
        when :array then val.is_a?(Array)
        else true
        end
      end

      # Coerce schema-backed scalar leaves inside a whole-section Hash write
      # (e.g. set("ui", {...})) so nested string values get the same
      # coercion the dotted-key path enjoys before strict validation.
      def coerce_nested!(hash, prefix = "")
        hash.each do |key, val|
          full = prefix.empty? ? key.to_s : "#{prefix}.#{key}"
          if val.is_a?(Hash)
            coerce_nested!(val, full)
          elsif (spec = spec_for(full))
            hash[key] = coerce(full, val, spec)
          end
        end
        hash
      end

      # `spec` is overridable so the env loader can infer a type from the
      # default value for keys that have no explicit DEFINITIONS entry.
      def coerce(key, val, spec = DEFINITIONS[key.to_s])
        return val unless spec && val.is_a?(String)

        # Issue #997: the trim leaf transcodes non-UTF-8 with :replace, so
        # BINARY "x\xFF" would coerce to ["x�"] (array) or a mangled enum
        # instead of passing through to keyed strict validation. Bytes
        # that cannot be strictly transcoded stay untouched; valid
        # Latin-1 still coerces normally below.
        return val if Rubik::Config::KeyPath.strict_transcode_utf8(val).nil?

        # Issue #991: route through the Unicode trim leaf instead of
        # ASCII strip — invalid UTF-8 counts as uncoercible and passes
        # through untouched, so strict validation raises the keyed
        # ArgumentError instead of Encoding::CompatibilityError from
        # inside the coercion. Valid values get Unicode-edge trimming
        # (NBSP-padded scalars now coerce, matching parse_scalar_value).
        trimmed = Rubik::Config::ToolCallId.trim_unicode_whitespace(val)
        return val if trimmed.nil?

        case spec[:type]
        when :boolean
          case trimmed.downcase
          when "true", "yes", "1", "on" then true
          when "false", "no", "0", "off" then false
          else val
          end
        when :integer
          # One grammar for every spelling; only an Integer result is accepted.
          parsed = NumericScalar.parse_numeric(trimmed)
          parsed.is_a?(Integer) ? parsed : val
        when :float
          # Accept leading-dot (.2), trailing-dot (2.) and exponent (1e-3,
          # -2.5E+2) forms that Ruby's Float() understands.
          NUMERIC_SCALAR_RE.match?(trimmed) ? trimmed.to_f : val
        when :array
          # Comma-separated env values (e.g. "ls,cat") become a typed list;
          # blank entries are dropped so trailing commas stay harmless.
          # Elements come from a valid string, so per-element leaf trims
          # cannot nil — `.to_s` is belt-and-braces.
          trimmed.split(",").map { |el| Rubik::Config::ToolCallId.trim_unicode_whitespace(el).to_s }.reject(&:empty?)
        when :enum
          trimmed.downcase
        else
          val
        end
      end
    end
  end
end
