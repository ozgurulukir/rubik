# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "shellwords"
require_relative "base"
require_relative "../../storage/layout"
require_relative "../../runtime"
require_relative "../../sandbox"
require_relative "../../tools/diagnostic_reporter"
require_relative "../../orchestrator/auto_apply"
require_relative "../../orchestrator/goal_session"

module Rubik
  module REPL
    module Commands
      module AgentExecution
        extend Base

        # Whole-command synopses: shared by the spine registration (usage:)
        # and the empty-args branches that print them, so the two cannot drift.
        USAGE_PLAN = "Usage: !plan <task description>"
        USAGE_GOAL = "Usage: !goal [--steps N|-s N] <goal description>  |  !goal resume  |  !goal list"

        # The !goal run lifecycle (start/suspend/resume/terminal mapping) is
        # the Orchestrator::GoalSession domain (issue #404); this module keeps
        # only command registration, argument parsing and usage rendering.
        def self.register(shell)
          register_plan_command(shell)
          register_goal_command(shell)
          register_test_command(shell)
          register_lint_command(shell)
          register_format_command(shell)
          register_sh_command(shell)
          register_sandbox_command(shell)
        end

        private_class_method def self.register_plan_command(shell)
          shell.register_command("plan", description: "Formulate step-by-step plan for a task and ask for confirmation",
                                         usage: USAGE_PLAN) do |args, ctx|
            task = Rubik::LLM::ToolCallId.trim_unicode_whitespace(args.join(" ")).to_s
            if task.empty?
              ctx.out.puts USAGE_PLAN
              next
            end

            plan_steps = Rubik::Storage::Layout.config_get(ctx.config, "agent.plan_max_steps", 15).to_i
            routed = ctx.router.route(task_type: :plan, prompt: task)
            ctx.runtime_manager.provide(:llm_client, routed[:provider]) if routed[:provider]
            orchestrator = ctx.orchestrator_loop(
              provider: routed[:provider],
              model: routed[:model],
              max_steps: plan_steps,
              context_limit: routed[:context_limit],
              max_output_tokens: routed[:max_output_tokens],
              on_step: ->(step_info) { ctx.render_step_event(step_info) }
            )

            ctx.out.puts "[Rubik::Plan] Generating plan using #{routed[:role]} model (#{routed[:model]})..."
            res = orchestrator.run(task, plan_only: true)

            if res[:ok]
              ctx.out.puts "\n=== Proposed Plan ==="
              ctx.out.puts res[:output]
              ctx.out.puts "=====================\n"
              # Fail closed: ask_yes_no returns the default on Ctrl+C/EOF, so
              # "y" would execute an unapproved plan on a non-interactive turn.
              ans = ctx.ask_yes_no("[Rubik::Plan] Should the plan be applied?", default: "n")
              if ["y", "yes", "evet"].include?(ans)
                ctx.out.puts "[Rubik::Act] Executing approved plan..."
                ctx.execute_free_text("Execute the following approved plan step by step:\n#{res[:output]}")
              else
                ctx.out.puts "[Rubik] Plan cancelled."
              end
            else
              ctx.out.puts "Plan could not be generated: #{res[:error]}"
            end
          end
        end

        private_class_method def self.register_goal_command(shell)
          shell.register_command("goal", description: "Run long-running autonomous goal loop (the maestro supervises a subagent pipeline) until all tests pass",
                                         usage: USAGE_GOAL) do |args, ctx|
            # Askı alt-komutları (issue #106): !goal resume | !goal list.
            # Tek-argüman şartı: "Resume the deployment" gibi hedef metinleri
            # alt-komut olarak yakalanamaz.
            # Issue #985: sub through ProviderKey.normalize — a padded
            # single-arg resume/list must not fall through to execute_goal.
            sub = Rubik::LLM::ProviderKey.normalize(args.first)
            next Rubik::Orchestrator::GoalSession.resume_suspended_goal(ctx) if args.length == 1 && sub == "resume"
            next Rubik::Orchestrator::GoalSession.list_suspended_goals(ctx) if args.length == 1 && sub == "list"

            parsed = parse_goal_args(args)
            if !parsed[:valid]
              ctx.out.puts USAGE_GOAL
              ctx.out.puts "⚠️ [Rubik::Goal] --steps expects a positive integer (e.g. !goal --steps 200 <goal>)"
              next
            elsif parsed[:goal_text].empty?
              ctx.out.puts USAGE_GOAL
              next
            end

            Rubik::Orchestrator::GoalSession.execute_goal(ctx, parsed[:goal_text], parsed[:custom_steps])
          end
        end

        private_class_method def self.parse_goal_args(args)
          custom_steps = nil
          bad_steps = false
          filtered_args = []
          i = 0
          while i < args.length
            arg = args[i]
            # Issue #985: flag token through ProviderKey.normalize for the
            # --steps match; flag branches consume the token, only
            # non-flag args flow into the goal text below.
            normalized_arg = Rubik::LLM::ProviderKey.normalize(arg)
            if (m = normalized_arg.match(/\A--steps=(\d+)\z/))
              custom_steps = m[1].to_i
            elsif normalized_arg.start_with?("--steps=")
              # --steps=X ama X sayı değil: flag metne sızmasın.
              bad_steps = true
            elsif ["--steps", "-s"].include?(normalized_arg)
              normalized_next = i + 1 < args.length ? Rubik::LLM::ProviderKey.normalize(args[i + 1]) : ""
              if normalized_next =~ /\A\d+\z/
                custom_steps = normalized_next.to_i
                i += 1
              else
                # Değersiz/sayı-olmayan değer: kullanım hatası (sessiz
                # yanlış koşu yerine).
                bad_steps = true
              end
            else
              filtered_args << arg
            end
            i += 1
          end

          # Issue #985: Unicode trim — an NBSP-only goal is blank (usage
          # upstream), not execute_goal(NBSP); invalid counts as blank.
          goal_text = Rubik::LLM::ToolCallId.trim_unicode_whitespace(filtered_args.join(" ")).to_s
          valid = !bad_steps && (custom_steps.nil? || custom_steps >= 1)
          { custom_steps: custom_steps, goal_text: goal_text, valid: valid }
        end

        private_class_method def self.register_test_command(shell)
          shell.register_command("test", description: "Run test suite via active language adapter") do |args, ctx|
            Base.pre_execution_apply(ctx, "test run", "Tests")
            adapter = Base.adapter_for(ctx, args.first)
            res = adapter.run_tests(Dir.pwd)
            ctx.out.puts res[:output]
            Base.render_diagnostic(ctx, res, tip: "Tip: Use `repair_runtime_service` (or `fix_service`) to adapt test runners dynamically.")
          end
        end

        private_class_method def self.register_lint_command(shell)
          shell.register_command("lint", description: "Run linter/syntax check", audience: :both) do |args, ctx|
            target = args.first || "lib/rubik.rb"
            adapter = Base.adapter_for(ctx)
            res = adapter.check_syntax(target)
            ctx.out.puts res[:output]
            Base.render_diagnostic(ctx, res)
          end
        end

        private_class_method def self.register_format_command(shell)
          shell.register_command("format", description: "Format target file", audience: :both) do |args, ctx|
            target = args.first
            next unless target

            if ctx.agent_caller
              resolved = resolve_agent_format_target!(target, ctx)
              format_agent_target!(resolved, ctx) if resolved
            else
              adapter = Base.adapter_for(ctx)
              res = adapter.format_code(target)
              ctx.out.puts res[:output]
              Base.render_diagnostic(ctx, res)
            end
          end
        end

        # Issue #760: for an agent caller the only check used to be the
        # critical-path policy (verify_path_write! — critical paths ONLY) and
        # format_code then rewrote the target straight to disk: a path
        # outside the root but inside a sandbox dir sailed through, and an
        # in-workspace target bypassed the buffer (no dirty flag, no !diff
        # entry) — the review flow the maestro gate exists for. Agent targets
        # are now resolved through Buffer::Manager#sanitize_path (the single
        # containment authority: primary root + additional roots + allowed
        # external dirs, symlinks resolved on both sides), directories and
        # missing files are refused, and the write grants are pre-flighted
        # BEFORE the formatter runs. Returns the sanitized path or nil after
        # printing the refusal.
        private_class_method def self.resolve_agent_format_target!(target, ctx)
          return refuse("Security Error: no buffer manager bound — agent formatting is refused.", ctx) unless ctx.buffer_manager

          ctx.guard.verify_path_write!(target)
          rel = ctx.buffer_manager.sanitize_path(target)
          full = File.expand_path(rel, ctx.buffer_manager.root_dir)
          if File.directory?(full)
            refuse("Security Error: formatting a directory is refused: #{target}", ctx)
          elsif !File.file?(full)
            refuse("File not found: #{target} (nothing formatted).", ctx)
          elsif ctx.buffer_manager.dirty_files.key?(rel)
            refuse("Format declined: the buffer already holds unapplied changes for '#{rel}' — review with !diff, " \
                   "then !apply or !discard first.", ctx)
          else
            # Write-grant pre-flight: an external root/dir without --rw must
            # be refused before the formatter touches anything (write() would
            # only raise after it).
            ctx.buffer_manager.sanitize_path(rel, for_write: true)
            rel
          end
        rescue Rubik::Security::BlockedWriteError => e
          refuse("Security Error: formatting critical path blocked: #{e.message}", ctx)
        rescue Rubik::Buffer::InvalidPathError => e
          refuse("Security Error: formatting '#{target}' refused: #{e.message}", ctx)
        end

        private_class_method def self.refuse(message, ctx)
          ctx.out.puts message
          nil
        end

        # Issue #760: the agent format run. The formatter executes on a
        # scratch COPY of the target (same directory — formatter config
        # discovery is unchanged), so the live file is never touched; the
        # formatted result is staged into the buffer (dirty flag, baseline =
        # the original disk content) and the human reviews it through
        # !diff / !apply / !discard like every other agent edit. A format
        # that changes nothing stages nothing.
        private_class_method def self.format_agent_target!(rel, ctx)
          buffer = ctx.buffer_manager
          full = File.expand_path(rel, buffer.root_dir)
          original = buffer.read(rel, from_disk: true)
          scratch = create_format_scratch!(full, original)
          begin
            adapter = Base.adapter_for(ctx)
            res = adapter.format_code(scratch)
            ctx.out.puts res[:output]
            Base.render_diagnostic(ctx, res)
            return unless res[:ok]

            formatted = File.binread(scratch)
            if formatted.nil? || formatted == original
              ctx.out.puts "[Rubik] Formatter left '#{rel}' unchanged; nothing staged."
              return
            end
            buffer.write(rel, formatted)
            ctx.out.puts "[Rubik] Formatted content staged in the buffer for '#{rel}' (disk untouched): " \
                         "review with !diff, save with !apply."
          ensure
            FileUtils.rm_f(scratch)
          end
        rescue Errno::EACCES => e
          ctx.out.puts Rubik::Tools::DiagnosticReporter.render_permission_denied(rel, operation: "format", reason: e.message)
        rescue StandardError => e
          ctx.out.puts "[Rubik] Format staging failed (target untouched, nothing staged): #{e.class}: #{e.message}"
        end

        # The scratch keeps the target's extension so extension-driven
        # formatters (prettier/biome) can infer the parser — with the old
        # trailing `.rubik-format-*` extension prettier refused the file with
        # "No parser could be inferred". O_EXCL also means a symlink planted
        # in the (repo-controlled) target directory fails the create instead
        # of receiving the write.
        private_class_method def self.create_format_scratch!(full, content)
          dir = File.dirname(full)
          ext = File.extname(full)
          base = File.basename(full, ext)
          scratch = File.join(dir, ".#{base}.rubik-format-#{Process.pid}-#{SecureRandom.hex(8)}#{ext}")
          begin
            File.open(scratch, File::WRONLY | File::CREAT | File::EXCL | File::BINARY) { |file| file.write(content) }
          rescue StandardError
            FileUtils.rm_f(scratch)
            raise
          end
          scratch
        end

        private_class_method def self.register_sh_command(shell)
          shell.register_command("sh", description: "Execute shell command via sandbox runner") do |args, ctx|
            Base.pre_execution_apply(ctx, "command execution", "Commands")

            # CommandParser already consumed the quotes via Shellwords.split;
            # rebuild a shell-safe command so `!sh grep "foo bar" file` keeps
            # its single argument — both for execution and for the safety
            # gate (issue #557).
            cmd = Shellwords.shelljoin(args)
            ctx.guard.verify_command_safety!(cmd)
            runner = ctx.sandbox_runner || Rubik::Sandbox::Runner.new(root_dir: Dir.pwd, config: ctx.config, guard: ctx.guard)
            res = runner.run(cmd, verified: true)
            ctx.out.puts res[:output]
          end
        end

        private_class_method def self.register_sandbox_command(shell)
          shell.register_command("sandbox", description: "Inspect or configure sandbox isolation (bwrap/docker/podman)") do |args, ctx|
            scope, clean_args = Base.parse_scope(args)
            # Issue #985: subcommand through ProviderKey.normalize —
            # padded status/on match, blank/invalid falls to unknown.
            subcmd = Rubik::LLM::ProviderKey.normalize(clean_args.first)

            registered_map = Rubik::Sandbox::Driver.registered_drivers
            registered_keys = registered_map.keys.uniq

            if clean_args.empty? || subcmd == "status"
              enabled = Rubik::Storage::Layout.config_get(ctx.config, "sandbox.enabled", false)
              state_str = enabled ? "Enabled" : "Disabled - direct safe execution"
              driver_name = ctx.sandbox_runner&.driver&.name || Rubik::Storage::Layout.config_get(ctx.config, "sandbox.driver", "bwrap")
              net_str = Rubik::Storage::Layout.config_get(ctx.config, "sandbox.allow_network", false) ? "allowed" : "blocked"

              ctx.out.puts "=== Sandbox Status ==="
              ctx.out.puts "Status:        #{state_str}"
              ctx.out.puts "Active Driver: #{driver_name}"
              ctx.out.puts "Network:       #{net_str}"
              ctx.out.puts "Registered:    #{registered_keys.join(', ')}"
            elsif subcmd == "on"
              # Enabling must preserve an explicitly configured driver; the
              # dedicated `!sandbox <driver>` branch is the only place that
              # changes it (issue #688).
              res = ctx.config.set("sandbox.enabled", true, persist: scope)
              next if Base.report_persist_failure(ctx, res, scope)

              ctx.out.puts "[Sandbox] Enabled (#{ctx.sandbox_runner&.driver&.name || 'default'})."
            elsif subcmd == "off"
              res = ctx.config.set("sandbox.enabled", false, persist: scope)
              next if Base.report_persist_failure(ctx, res, scope)

              ctx.out.puts "[Sandbox] Disabled (direct safe execution active)."
            elsif registered_map.key?(subcmd)
              ctx.out.puts "⚠️ [Sandbox] 'bwrap' is only supported on Linux." if ["bwrap", "bubblewrap"].include?(subcmd) && !Rubik::Platform.linux?
              res = ctx.config.set("sandbox.enabled", true, persist: scope)
              driver_res = ctx.config.set("sandbox.driver", subcmd, persist: scope)
              next if Base.report_persist_failure(ctx, res, scope)
              next if Base.report_persist_failure(ctx, driver_res, scope)

              ctx.out.puts "[Sandbox] Driver set to '#{subcmd}' (enabled)."
            else
              ctx.out.puts "[Sandbox] Unknown subcommand or driver: '#{subcmd}'. Registered drivers: #{registered_keys.join(', ')}"
            end
          end
        end
      end
    end
  end
end
