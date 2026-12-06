# frozen_string_literal: true

require "json"
require_relative "../prompt"
require_relative "../prompt/conversation_rows"
require_relative "activity_log"
require_relative "shell_deps"
require_relative "step_executor"
require_relative "budget_manager"
require_relative "stream_manager"
require_relative "provider_resolver"
require_relative "provider_recovery"
require_relative "../llm/session_header"
require_relative "continuation_manager"
require_relative "goal_wait"
require_relative "resume_window"
require_relative "../storage/layout"
require_relative "subagent_notice_inbox"
require_relative "turn_executor"
require_relative "turn_executor/user_channel"
require_relative "tool_call_id"
require_relative "subagent/notices"

module Rubik
  module Orchestrator
    class Loop
      attr_accessor :history, :invalid_tool_count, :last_turn_streamed, :context_warning_emitted, :loop_context
      attr_reader :max_steps, :step_count, :model, :total_tokens, :warn_at_ratio, :runtime_manager, :context_limit, :max_output_tokens, :config
      # Collaborator-facing state (Plan 54 D-5): loop state stays on Loop; collaborators reach it via these accessors.
      attr_reader :provider, :on_step, :tool_registry, :shell, :buffer_manager, :lsp_manager, :step_executor,
                  :budget_manager, :stream_manager, :activity

      # Channel-owned counter (TurnExecutor::NudgePolicy); public reader name is load-bearing.
      def empty_response_count = turn_executor.nudge_policy.count

      def initialize(provider:, tool_registry:, max_steps: 40, warn_at_ratio: 0.75, model: nil, on_step: nil, shell: nil, context_limit: nil,
                     max_output_tokens: nil)
        @provider = provider
        @tool_registry = tool_registry
        @max_steps = (max_steps || 40).to_i
        @warn_at_ratio = (warn_at_ratio || 0.75).to_f
        @model = model
        @on_step = on_step
        # The shell must be STABLE from construction through run(): the
        # ivars below snapshot its services at initialize (execution uses
        # these), while the system prompt re-reads the public readers at
        # run() start (Prompt::Services.from_shell) — a service swapped
        # in between would make prompt and execution disagree.
        @shell = shell
        @buffer_manager = shell&.buffer_manager
        @lsp_manager = shell&.lsp_manager
        @config = shell&.config
        @root_dir = File.expand_path(shell&.buffer_manager&.root_dir || Dir.pwd)
        @runtime_manager = shell&.runtime_manager
        @context_limit = context_limit || 32_768
        @max_output_tokens = (max_output_tokens || Rubik::Storage::Layout.config_get(@config, "llm.default_max_output_tokens", 4_096)).to_i
        @loop_context = nil
        @step_count = 0
        @history = []
        @total_tokens = { input: 0, output: 0 }
        @invalid_tool_count = 0
        @last_turn_streamed = false
        @context_warning_emitted = false
        # Plan 61 D-15: per-run activity ledger feeding the turn summary.
        @activity = ActivityLog.new
        # Plan 87 E-1: collaborators reach loop state only through the
        # ShellDeps façade, not through raw @loop reach-through.
        # Review Öneri 3: provider-config resolution follows the same
        # collaborator-extraction pattern (ProviderResolver, built lazily
        # on first use — see #provider_resolver).
        @shell_deps = ShellDeps.new(self)
        @step_executor = StepExecutor.new(@shell_deps)
        @budget_manager = BudgetManager.new(@shell_deps)
        @stream_manager = StreamManager.new(@shell_deps)
        @continuation_manager = ContinuationManager.new(config: @config)
        @subagent_notice_inbox = SubagentNoticeInbox.new
        @goal_mode = false
        @goal_wait = nil
        @last_prompt_fingerprint = nil
      end

      # §7.2 item 3 (ContinuationManager mold): the notice queue lives in
      # SubagentNoticeInbox; Loop keeps the original public names as
      # delegation shims — repl/lifecycle.rb routes by respond_to?(
      # :enqueue_subagent_notice), so that name is load-bearing.
      def enqueue_subagent_notice(notice) = subagent_notice_inbox.enqueue(notice)

      def drain_subagent_notices_into_history!
        notices = subagent_notice_inbox.drain_all
        return notices if notices.empty?

        merge_notice_block_into_history!(Rubik::Orchestrator::Subagent::Notices.history_block(notices))
        notices
      end

      # The merge policy lives in Prompt::ConversationRows (the row-dialect
      # single home, shared with the REPL injector and the compaction layer).
      def merge_notice_block_into_history!(xml_payload) = Prompt::ConversationRows.append_notice!(@history, xml_payload)

      def subagent_notice_inbox = (@subagent_notice_inbox ||= SubagentNoticeInbox.new)

      # Goal-mode flag (run/continue_loop lifecycle above) and the
      # premature-completion guard collaborator. Lazy so Class#allocate
      # test doubles — which skip initialize — answer goal_mode? false and
      # never build the collaborator off a nil @shell_deps.
      def goal_mode? = @goal_mode == true
      def goal_wait = (@goal_wait ||= GoalWait.new(@shell_deps))
      def continuation_manager = (@continuation_manager ||= ContinuationManager.new(config: @config))

      # Loop-side resume window collaborator (issue #475): owns the
      # ctx.extend lifecycle, the cross-process history prefix and the
      # goal_resumed marker. Lazy like goal_wait — Class#allocate test
      # doubles skip initialize.
      def resume_window = (@resume_window ||= ResumeWindow.new(@shell_deps))

      # Agent-turn-executor plan: response processing is shared with the
      # subagent channel through TurnExecutor; Loop supplies the
      # user-channel adapter. Built lazily on first use, NOT in
      # initialize: several test doubles construct loops via
      # Class#allocate + instance_variable_set (build_knob_loop), which
      # skips initialize.
      def turn_executor = (@turn_executor ||= TurnExecutor.new(channel: TurnExecutor::UserChannel.new(self)))

      def extend_budget(extra_steps) = (@max_steps += extra_steps.to_i)

      def run(task_prompt, model: nil, plan_only: false, goal_mode: false, initial_context: nil, conversation_history: [])
        @step_count = 0
        @history = []
        # Goal-mode marker for the premature-completion guard (GoalWait):
        # set per run so a reused Loop instance cannot inherit the flag;
        # continue_loop deliberately keeps it (same run resumed).
        @goal_mode = goal_mode
        @initial_context = initial_context # the mid-run refresh reuses it (issue #679)
        # Fresh inbox per run, aligned with the history reset; continue_loop
        # deliberately keeps the queue (SubagentNoticeInbox contract docs).
        subagent_notice_inbox.reset_for_new_run!
        @total_tokens = { input: 0, output: 0 }
        @invalid_tool_count = 0
        turn_executor.reset!
        @context_warning_emitted = false
        @activity&.reset!
        continuation_manager&.reset!
        @loop_context = @runtime_manager&.context&.extend

        begin
          target_model = model || @model
          @active_model = target_model
          opts = target_model ? { model: target_model } : {}
          opts[:tools] = @tool_registry.schemas unless plan_only

          mode = loop_mode(plan_only, goal_mode)

          # Prompt view built once at the composition boundary: the
          # orchestrator resolves coeffects (skills index, type registry)
          # and the prompt layer only renders (candidate 2, Phase 2).
          system_prompt = render_system_prompt(mode: mode, plan_only: plan_only,
                                               extra_context: initial_context)

          formatted_task = Rubik::Prompt::ContextBuilder.format_user_task(task_prompt)

          @history << { role: "system", content: system_prompt }
          @last_prompt_fingerprint = prompt_state_fingerprint(plan_only: plan_only)

          # Inject prior dialogue turns if provided (sanitized against unauthorized system injection and unescaped pin tags)
          Array(conversation_history).each do |turn|
            sanitized = Prompt::ConversationRows.sanitize_dialogue_turn(turn)
            @history << sanitized if sanitized
          end

          Rubik::Storage::Vakanuvis::Orientation.inject_session_start!(@history, @runtime_manager, config: @config)
          @history << { role: "user", content: formatted_task }

          execute_steps(opts: opts, plan_only: plan_only)
        ensure
          @loop_context&.dispose
        end
      end

      # auto: unattended auto-extension (!goal auto-continue) — an honest notice, not a fake "User approved".
      def continue_loop(extra_steps = 20, plan_only: false, auto: false)
        # run()'ın ensure'i eski alt bağlamı imha etti; resume_turn! ile aynı
        # disiplin (issue #595-3, §C): bayat bağlamı imha et, taze ctx.extend
        # kur — ResumeWindow tek home (#475 disiplini), koşu sonunda imha et.
        resume_window.reopen_context!
        begin
          subagent_notice_inbox.keep_for_continuation # retention seam: SubagentNoticeInbox#keep_for_continuation
          extend_budget(extra_steps)
          opts = resume_request_opts # keeps run(model:)'s override (issue #679)

          # Plan 61 D-14: notifications travel as their own user message — appending to
          # @history.last may target a tool/tool-less row that formatters mangle.
          approval = auto ? "Step budget auto-extended (unattended continuation, agent.goal_auto_continue_limit)." : "User approved extending step budget by #{extra_steps} steps."
          continuation_msg = "<step_budget_extended extra=\"#{extra_steps}\" new_max=\"#{@max_steps}\" " \
                             "current=\"#{@step_count}\" auto=\"#{auto}\" " \
                             "message=\"#{approval} " \
                             "Continue working toward completion.\" />"
          @history << { role: "user", content: continuation_msg }
          execute_steps(opts: opts, plan_only: plan_only)
        ensure
          resume_window.close_context!
        end
      end

      # ── !goal resume (issue #106) ─────────────────────────────────────
      # İki giriş, tek sözleşme: run() ASLA çağrılmaz (history/sayaçları
      # sıfırlar, @goal_mode'u ezer); ikisi de execute_steps'in devam
      # sözleşmesi üzerinden yürür (continue_loop'un aynı yolu).

      # Süreç-içi resume (Faz 1): hayatta kalan Loop örneğinde history
      # prefix'i nesne-özdeş kalır, yalnızca goal_resumed imzası eklenir.
      # Sub-context ve imza düzeni ResumeWindow işbirlikçisindedir (issue
      # #475): resume_window.reopen_context! askılı koşunun ESKİ alt
      # bağlamını LIFO disipliniyle imha eder, sonra taze bir ctx.extend
      # kurar — yoksa her suspend/resume döngüsü ölü bir çocuk sızdırır (§6).
      def resume!(reason:, suspended_at: nil, attempt: 1)
        resume_window.reopen_context!
        begin
          resume_window.stamp_resume_marker!(reason: reason, suspended_at: suspended_at, attempt: attempt)
          execute_steps(opts: resume_request_opts)
        ensure
          resume_window.close_context!
        end
      end

      # Çapraz-süreç resume (Faz 2a, Σ-only): taze Loop örneğine resume
      # penceresi kurulur — [system-prompt, goal modu] → [task] → [Σ satırı] →
      # [goal_resumed imzası]. @goal_mode resume_from'un KENDİSİ tarafından
      # true set edilir (handler'a sızmaz). Sayaçlar Σ damgasındaki meta'dan
      # mutlak geri yüklenir; ilk kabul YENİ satır yazar (ledger_prev →
      # askı satırı), zincir ve rev monotonluğu mevcut sözleşmeyle sürer.
      def resume_from(goal_text:, ledger:, reason:, suspended_at: nil, attempt: 1, counters: {})
        @goal_mode = true
        restore_resume_counters!(counters)
        resume_window.open_context!
        begin
          system_prompt = render_system_prompt(mode: :goal, plan_only: false, extra_context: nil)
          resume_window.build_cross_process_prefix!(goal_text: goal_text, ledger: ledger,
                                                    system_prompt: system_prompt)
          @last_prompt_fingerprint = prompt_state_fingerprint(plan_only: false)
          resume_window.stamp_resume_marker!(reason: reason, suspended_at: suspended_at, attempt: attempt)
          execute_steps(opts: resume_request_opts)
        ensure
          resume_window.close_context!
        end
      end

      # Serbest-metin turn'i için hata-sonrası devam sözleşmesi: LLM hatasıyla
      # ölen turn aynı Loop örneğinde, aynı @history ve adım bütçesiyle sürer
      # (continue_loop/resume! ile aynı execute_steps yolu; run() ASLA çağrılmaz
      # — sayaçların korunması sözleşmenin özüdür). on_step swap'ı sözleşmenin
      # parçası: ölü turn'in handler'ı eski renderer closure'ını taşır.
      def resume_turn!(reason: "llm_error_recovery", on_step: nil)
        @on_step = on_step if on_step
        # run()'ın ensure'i eski alt bağlamı imha etti; taze ctx.extend kur ve
        # koşu sonunda imha et (§C scoped sub-context disiplini — ResumeWindow
        # üzerinden, tek home).
        resume_window.reopen_context!
        begin
          # Plan 61 D-14 mold: marker kendi user mesajı olarak gider.
          @history << { role: "user", content: "<turn_resumed reason=\"#{Rubik::Platform.xml_escape(reason.to_s)[0, 300]}\" " \
                                               "step=\"#{@step_count}\" max_steps=\"#{@max_steps}\" message=\"The previous turn was interrupted by an LLM error. " \
                                               "Resuming the SAME task with full context and step budget preserved. Continue working toward completion.\" />" }
          execute_steps(opts: resume_request_opts)
        ensure
          resume_window.close_context!
          @loop_context = nil
        end
      end

      # Shared by both request paths (batch + streaming, Plan 63 Faz A):
      # compact the history in place and emit the :emergency_compact event
      # carrying the layer that produced the final history. Public because
      # StreamManager's compact callable drives it through the ShellDeps
      # façade. The compaction body lives in TurnExecutor#emergency_compact!
      # — one home for both channels; the announce is channel-parameterized.
      def emergency_compact_and_notify!(reason)
        turn_executor.emergency_compact!(reason)
      end

      def safe_config(key, default)
        Rubik::Storage::Layout.config_get(@config, key, default)
      rescue KeyError, TypeError, NoMethodError
        default
      end

      # Turn-result contract (public: the user-channel adapter builds every
      # terminal through it; the shell drives continue_loop off loop_instance).
      def turn_result(success:, error: nil, output: nil, reason: nil)
        r = { ok: success, steps: @step_count, tokens: @total_tokens, streamed: @last_turn_streamed == true, loop_instance: self }
        r[:output] = output if output
        r[:error] = error if error
        r[:reason] = reason if reason
        r
      end

      private

      def loop_mode(plan_only, goal)
        return :plan if plan_only

        goal ? :goal : :default
      end

      # run() ile resume_from'un paylaşımlı prompt-view üretimi (candidate 2
      # Phase 2 sözleşmesi): orchestrator coeffect'leri çözer, prompt
      # katmanı yalnız render eder. run()'ın eski satır içi gövdesi birebir.
      def render_system_prompt(mode:, plan_only:, extra_context:)
        services = Rubik::Prompt::Services.from_shell(@shell,
                                                      skills_index: Rubik::Coeffects.get(@runtime_manager&.context, Rubik::Coeffects::SKILL_MANAGER)&.prompt_index,
                                                      type_registry: resolve_type_registry,
                                                      context_limit: @context_limit,
                                                      max_output_tokens: @max_output_tokens,
                                                      root_dir: @root_dir,
                                                      extra_context: extra_context)
        Rubik::Prompt::ContextBuilder.build_system_prompt(
          mode: mode, tool_schemas: plan_only ? [] : @tool_registry.schemas,
          native_tools: !plan_only, services: services
        )
      end

      # Fingerprint of the environment factors affecting the rendered system
      # prompt — avoids regeneration (keeps prompt caching) while unchanged.
      def prompt_state_fingerprint(plan_only: false)
        tools = plan_only ? [] : (@tool_registry&.schemas&.map { |s| s[:name] || s["name"] } || [])
        skills = Rubik::Coeffects.get(@runtime_manager&.context, Rubik::Coeffects::SKILL_MANAGER)&.prompt_index
        subagents = resolve_type_registry.list.map { |t| t.respond_to?(:name) ? t.name : t.to_s } if resolve_type_registry.respond_to?(:list)
        dirty = @buffer_manager.dirty_files if @buffer_manager.respond_to?(:dirty_files)
        dirty = dirty.is_a?(Hash) ? dirty.keys : Array(dirty)
        lsp_diags = @lsp_manager.respond_to?(:all_diagnostics) ? @lsp_manager.all_diagnostics.size : 0
        [tools, skills, subagents, dirty, lsp_diags].hash
      end

      # Updates @history[0] in-place when tools, skills, subagents, dirty files
      # or LSP change mid-execution; keeps the prompt cache intact on no-change.
      def refresh_system_prompt_if_needed!(mode:, plan_only:, extra_context: nil)
        return unless @history&.first && Prompt::ConversationRows.role_of(@history.first) == "system"
        return if (current_fp = prompt_state_fingerprint(plan_only: plan_only)) == @last_prompt_fingerprint

        extra = extra_context || @initial_context
        @history.first[Prompt::ConversationRows.content_key_of(@history.first)] = render_system_prompt(mode: mode, plan_only: plan_only, extra_context: extra)
        @last_prompt_fingerprint = current_fp
      rescue StandardError => e
        Rubik::Log.warn(:orchestrator, "system prompt refresh failed (#{e.class}: #{e.message}); keeping previous system prompt")
      end

      # continue_loop'un opts sözleşmesinin aynısı: model override'ı yok —
      # resume, koşunun başındaki modeliyle sürer.
      def resume_request_opts
        target_model = @active_model || @model
        opts = target_model ? { model: target_model } : {}
        opts[:tools] = @tool_registry.schemas
        opts
      end

      # goal_resumed imza satırı ve sub-context düzeni ResumeWindow'da
      # (issue #475); Loop yalnızca sayaç geri yükleme ve request-opts
      # sözleşmelerini tutar.

      def restore_resume_counters!(counters)
        @step_count = counters[:steps].to_i
        @max_steps = counters[:max_steps].to_i if counters[:max_steps].to_i.positive?
        tokens = counters[:tokens].to_h
        @total_tokens = { input: (tokens[:input] || tokens["input"]).to_i,
                          output: (tokens[:output] || tokens["output"]).to_i }
      end

      # Registry-key + llm.* override resolution lives in ProviderResolver
      # (review Öneri 3). Loop keeps thin private delegates with the
      # original names/signatures so call sites and send()-based tests are
      # untouched.
      def provider_registry_key = provider_resolver.registry_key
      def provider_llm_config(key, default) = provider_resolver.llm_config(key, default)

      # Built lazily on first use, NOT in initialize: several test doubles
      # construct loops via Class#allocate + instance_variable_set
      # (build_knob_loop), which skips initialize. Reading @provider/
      # @config at first use keeps that pattern working. Memoization is
      # safe: the provider reference is immutable for the loop's lifetime
      # and the config object is held by reference (values re-read per
      # fetch — config reactivity preserved).
      def provider_resolver = (@provider_resolver ||= ProviderResolver.new(provider: @provider, config: @config))

      def resolve_type_registry
        if @runtime_manager&.context.respond_to?(:get)
          sup = Rubik::Coeffects.get(@runtime_manager.context, Rubik::Coeffects::SUBAGENT_SUPERVISOR)
          return sup.type_registry if sup&.type_registry
        end

        Rubik::Orchestrator::Subagent::TypeRegistry.new if @tool_registry&.get("invoke_subagent") && defined?(Rubik::Orchestrator::Subagent::TypeRegistry)
      rescue StandardError => e
        Rubik::Platform.debug_warn("type registry resolution failed (#{e.class}: #{e.message}); subagent typing degraded")
        nil
      end

      def execute_steps(opts:, plan_only: false)
        opts[:prompt_caching] = false if safe_config("llm.prompt_caching", "auto").to_s == "off" # #810 item 5: prompt-cache toggle
        @invalid_tool_count = 0
        turn_executor.reset!
        warned = false

        while @step_count < @max_steps
          # Late-notice asymmetry is intentional: notices arriving after the
          # final step drain nowhere — the user channel (turn-end flush) and
          # manage_subagents wait remain their delivery path.
          drain_subagent_notices_into_history!
          @step_count += 1

          refresh_system_prompt_if_needed!(mode: loop_mode(plan_only, goal_mode?), plan_only: plan_only)
          warned = @budget_manager.evaluate_step_budget_warning!(warned)
          verify_goal_ledger! if goal_mode?
          @budget_manager.evaluate_context_compaction!
          refresh_goal_ledger_row!

          opts[:tools] = @tool_registry.schemas unless plan_only

          prov_name = provider_registry_key || "custom"

          @on_step&.call(
            type: :thinking,
            step: @step_count,
            max_steps: @max_steps,
            model: opts[:model] || @model,
            provider: prov_name
          )

          res = send_llm_request_with_recovery(opts)
          result = turn_executor.call(res, plan_only: plan_only)
          return result if result
        end

        { ok: false, error: "Max steps budget exceeded (#{@max_steps})", reason: :budget_exhausted, steps: @step_count, tokens: @total_tokens, loop_instance: self }
      end

      # Goal-ledger adım-baı yenilemesi (goal-ledger planı A): compaction
      # SONRADA, request ÖNCE — refresh her zaman güncel history referansını
      # görür (BudgetManager history'yi yeni diziye bağlar) ve güncel Σ
      # satırı her adımda garanti edilir. GOAL_LEDGER coeffect'i yoksa
      # (knob OFF ya da !goal dışı) tek satırda no-op — davranış değişmez.
      # Goal-ledger yeniden-doğrulama (plan B): :turn_finished goal
      # çalışırken HİÇ fire etmez (senkron bloklamalı !goal) — turn sınırı
      # execute_steps iterasyonudur, bu yüzden doğrudan hook. Hata
      # izolasyonu: doğrulama asla akışı bozmaz.
      def verify_goal_ledger!
        # Coeffect çözümü çağıranındır: Verifier Loop'un iç yüzünü tanımaz.
        ledger = Rubik::Coeffects.get(@runtime_manager&.context, Rubik::Coeffects::GOAL_LEDGER)
        return unless ledger

        Rubik::Orchestrator::GoalLedger::Verifier.verify!(ledger, trigger: :step, root_dir: @root_dir, config: @config)
      rescue StandardError => e
        # Dürüst kanal (Log.warn): doğrulama çöktüğünde drift tespiti
        # sessizce duramaz (sessiz-yutma yasağı; debug_warn ENV-gated no-op).
        Rubik::Log.warn(:orchestrator, "goal ledger verification failed (#{e.class}: #{e.message}); step continues unverified")
      end

      def refresh_goal_ledger_row!
        ledger = Rubik::Coeffects.get(@runtime_manager&.context, Rubik::Coeffects::GOAL_LEDGER)
        ledger&.refresh_in_history!(@history)
      rescue StandardError => e
        Rubik::Log.warn(:orchestrator, "goal ledger refresh failed (#{e.class}: #{e.message}); step continues")
      end

      def send_llm_request_with_recovery(opts)
        streaming_enabled = opts.key?(:stream) ? (opts[:stream] == true) : (provider_llm_config("stream", true) != false)

        # Plan 61 D-1/D-3: share the compaction math with the wire request —
        # Ollama needs context_limit (num_ctx) or it clips the prompt head;
        # strict providers need max_tokens or output falls back to ~1024.
        effective_opts = opts.key?(:on_retry) ? opts.dup : opts.merge(on_retry: @stream_manager.llm_retry_notifier)
        effective_opts[:context_limit] = @context_limit if @context_limit
        effective_opts[:max_tokens] = @max_output_tokens if @max_output_tokens&.positive?
        effective_opts[:stream_timeout] ||= provider_llm_config("stream_timeout", ProviderRecovery::STREAM_REQUEST_TIMEOUT)
        effective_opts[:open_timeout] ||= provider_llm_config("open_timeout", ProviderRecovery::DEFAULT_OPEN_TIMEOUT)
        effective_opts[:timeout] ||= effective_opts[:stream_timeout]
        # llm.* retry knobs join the timeout bridge above (per-call opts win).
        provider_resolver.apply_retry_defaults(effective_opts)
        provider_resolver.apply_reasoning_knobs(effective_opts)
        # Per-provider session header (opencode-style hard-400 gateways): one
        # call before the stream/batch branch covers both wire exits; the
        # identity is the shell coeffect (same anchor as the subagent lane).
        provider_resolver.apply_session_header!(
          effective_opts, Rubik::LLM::SessionHeader.session_key_from_context(@runtime_manager&.context)
        )

        if streaming_enabled && @provider.respond_to?(:stream_chat)
          @stream_manager.execute_streaming_request(effective_opts)
        else
          execute_batch_request(effective_opts)
        end
      end

      def execute_batch_request(opts)
        @last_turn_streamed = false
        ProviderRecovery.with_recovery(config: @config, compact: method(:emergency_compact_and_notify!)) do
          @provider.complete(@history, opts)
        end
      end
    end
  end
end
