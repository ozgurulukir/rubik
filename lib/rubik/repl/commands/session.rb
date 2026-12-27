# frozen_string_literal: true

require_relative "base"
require_relative "../../session"

module Rubik
  module REPL
    module Commands
      module Session
        extend Base

        # Whole-command synopsis: shared by the spine registration (usage:)
        # and the unknown-subcommand fallback branch, so the two cannot drift.
        USAGE_SESSION = "Usage: !session <list | resume [id] | save <name> | info | prune [days] [--apply] [--all]>"
        PRUNE_DEFAULT_DAYS = 7
        DEFAULT_HISTORY_LIMIT = 20

        def self.register(shell)
          shell.register_command("history", description: "List recent session history", audience: :both) do |args, ctx|
            run_history(args, ctx)
          end

          # Plan 91 — explicit multi-line paste mode: collects lines until a
          # lone "." line, then dispatches the joined text as one prompt turn.
          shell.register_command("paste", description: "Multi-line paste mode (finish with lone '.')", interactive: true) do |_args, ctx|
            run_paste(ctx)
          end

          shell.register_command("replay", description: "Replay session file", interactive: true) do |args, ctx|
            run_replay(args, ctx)
          end

          shell.register_command("session", description: "Manage recorded sessions (list|resume|info|prune)",
                                            usage: USAGE_SESSION) do |args, ctx|
            dispatch_session(args, ctx)
          end
        end

        class << self
          def run_history(args, ctx)
            raw_limit = args.first
            if raw_limit.nil?
              limit = DEFAULT_HISTORY_LIMIT
            else
              # Issue #761: a non-positive or non-numeric limit used to
              # reach read_history bare — `-1` raised ArgumentError
              # (negative array size) out of the dispatch, garbage printed
              # nothing. Report usage and fall back to the default.
              limit = Base.parse_context_limit(raw_limit)
              if limit.nil?
                ctx.out.puts "Usage: !history [count] (count must be a positive integer; " \
                             "defaults to #{DEFAULT_HISTORY_LIMIT})"
                limit = DEFAULT_HISTORY_LIMIT
              end
            end
            hist = ctx.recorder.read_history(limit)
            hist.each_with_index do |item, idx|
              ctx.out.puts " #{idx + 1}: #{item['payload']}"
            end
          end

          def run_paste(ctx)
            ctx.request_paste!
            ctx.out.puts "[Rubik] Paste mode will begin on the next prompt."
          end

          def run_replay(args, ctx)
            path = args.first
            replayer = ctx.session_replayer
            if replayer.replay_file(path)
              ctx.out.puts "Replay completed."
            else
              ctx.out.puts "Session file not found: #{path}"
            end
          end

          def dispatch_session(args, ctx)
            # Issue #985: subcommand through ProviderKey.normalize —
            # padded spellings match, blank/invalid falls to usage.
            sub = args.first.nil? ? "list" : Rubik::LLM::ProviderKey.normalize(args.first)
            root_d = ctx.buffer_manager&.root_dir || Dir.pwd
            home_d = ctx.config&.home_dir || ENV.fetch("HOME", nil)

            case sub
            when "list"
              run_list(ctx, root_d, home_d)
            when "resume", "continue", "load"
              run_resume(args[1], ctx)
            when "info"
              run_info(ctx)
            when "prune", "clean", "cleanup"
              run_prune(args.drop(1), ctx)
            when "save"
              run_save(args[1], ctx, root_d)
            else
              ctx.out.puts USAGE_SESSION
            end
          end

          def run_list(ctx, root_d, home_d)
            sessions = Rubik::Session::Manager.list_sessions(root_d, home_d, config: ctx.config)
            if sessions.empty?
              ctx.out.puts "No recorded sessions found for this workspace."
            else
              ctx.out.puts "=== Recorded Sessions (#{sessions.size}) ==="
              sessions.each_with_index do |s, idx|
                mark = s[:path] == ctx.recorder.session_file ? " [CURRENT]" : ""
                safe_id = Rubik::UI::Capability.strip_ansi(s[:id].to_s)
                safe_scope = Rubik::UI::Capability.strip_ansi(s[:scope].to_s)
                safe_prompt = Rubik::UI::Capability.strip_ansi(s[:last_prompt].to_s)
                ctx.out.puts "  #{idx + 1}. #{safe_id} (#{safe_scope}) - #{s[:event_count]} events - Last: \"#{safe_prompt}\"#{mark}"
              end
            end
          end

          def run_resume(target_id, ctx)
            if target_id.nil?
              picked = interactive_session_pick(ctx)
              if picked == :picker_cancelled
                ctx.out.puts "[Rubik::Session] Resume cancelled."
                return
              end
              target_id = picked || :latest
            end
            res = ctx.resume_session(target_id)
            ctx.out.puts "Resume failed: #{res[:error]}" unless res[:ok]
          rescue StandardError => e
            # A corrupt session must not wedge the interactive loop.
            ctx.out.puts "Resume failed: #{e.class}: #{e.message}"
          end

          def run_info(ctx)
            ctx.out.puts "Active Session File: #{ctx.recorder.session_file}"
            ctx.out.puts "Total Events in Session: #{ctx.recorder.events.size}"
          end

          def run_save(target_name, ctx, root_d)
            # Issue #985: Unicode trim for the blank check and safe_name
            # (case preserved — names are case-sensitive); invalid -> usage.
            trimmed_name = Rubik::LLM::ToolCallId.trim_unicode_whitespace(target_name.to_s)
            if trimmed_name.nil? || trimmed_name.empty?
              ctx.out.puts "Usage: !session save <name>"
              return
            end

            safe_name = File.basename(trimmed_name.sub(/\.jsonl$/, ""))
            if safe_name.empty? || safe_name.start_with?(".")
              ctx.out.puts "Error: Invalid session name '#{target_name}'."
              return
            end

            target_dir = File.join(root_d, ".rubik", "sessions")
            FileUtils.mkdir_p(target_dir)
            target_file = File.join(target_dir, "#{safe_name}.jsonl")

            current_file = ctx.recorder.session_file
            if current_file && File.expand_path(current_file) == File.expand_path(target_file)
              # Saving twice must not FileUtils.cp a file onto itself.
              ctx.recorder.flush
              ctx.out.puts "[Rubik::Session] Session already saved to #{target_file}"
              return
            end
            if File.exist?(target_file)
              ctx.out.puts "Error: Session '#{safe_name}' already exists at #{target_file}; choose another name."
              return
            end

            # Durability barrier before the copy so the copied JSONL can
            # never carry a torn tail from the recorder's append stream
            # (issue #598). Both branches write the same JSONL content; the
            # fallback only fires when no live file exists yet, in which
            # case @events holds the same (recent) events.
            ctx.recorder.flush
            if ctx.recorder.session_file && File.exist?(ctx.recorder.session_file)
              FileUtils.cp(ctx.recorder.session_file, target_file)
            else
              File.open(target_file, "w") do |f|
                ctx.recorder.events.each { |ev| f.puts(JSON.dump(ev)) }
              end
            end
            # Provenance: the saved copy's parent is the session it was
            # copied FROM (captured before the switch), not the target's
            # own basename (issue #598).
            ctx.recorder.switch_session_file(target_file, cleanup_empty_current: false,
                                                          parent_session_id: ctx.recorder.session_id)
            ctx.out.puts "[Rubik::Session] Session saved to #{target_file}"
          end

          # `!session prune [days] [--apply] [--all]` — dry-run by default:
          # prints the blast radius of files that WOULD be deleted and only
          # unlinks once the operator passes --apply. The active session file
          # is always protected. `--all` widens scope to ~/.rubik/sessions.
          def run_prune(rest, ctx)
            # Issue #985: gate flags and the day token through
            # ProviderKey.normalize — a padded day must capture the
            # normalized string ("30".to_f on the raw padded token is 0.0).
            apply = rest.any? { |a| ["--apply", "--yes", "-y", "apply", "delete"].include?(Rubik::LLM::ProviderKey.normalize(a)) }
            include_global = rest.any? { |a| ["--all", "-a", "all", "global"].include?(Rubik::LLM::ProviderKey.normalize(a)) }
            day_arg = rest.map { |a| Rubik::LLM::ProviderKey.normalize(a) }.find { |a| a =~ /\A\d+(\.\d+)?\z/ }
            days = day_arg ? day_arg.to_f : PRUNE_DEFAULT_DAYS
            days = PRUNE_DEFAULT_DAYS unless days.positive?

            root_d = ctx.buffer_manager&.root_dir || Dir.pwd
            home_d = ctx.config&.home_dir || ENV.fetch("HOME", nil)
            active = ctx.recorder&.session_file

            report = Rubik::Session::Manager.prune_sessions(
              days: days, root_dir: root_d, home_dir: home_d,
              exclude_file: active, apply: apply, include_global: include_global, config: ctx.config
            )

            scope_label = include_global ? "project + global" : "project"
            size_mb = report[:bytes] / 1_048_576.0

            if report[:candidates].zero?
              ctx.out.puts "[Rubik::Session] No #{scope_label} sessions older than #{format_days(days)} to prune."
              return
            end

            verb = apply ? "Deleted" : "Would delete"
            ctx.out.puts "[Rubik::Session] #{verb} #{report[:candidates]} #{scope_label} session(s) " \
                         "older than #{format_days(days)} (#{format('%.1f', size_mb)} MB)."
            unless report[:sample].empty?
              ctx.out.puts "  e.g. #{report[:sample].join(', ')}#{', …' if report[:candidates] > report[:sample].size}"
            end
            ctx.out.puts "  [CURRENT] active session protected: #{File.basename(active.to_s)}" if report[:protected_skipped].positive?

            ctx.out.puts "  Dry run — nothing removed. Re-run with '--apply' to delete." unless apply
          end

          def format_days(days)
            days == days.to_i ? "#{days.to_i}d" : "#{days.round(1)}d"
          end

          # Interactive session picker (Antigravity /resume style): arrow-key
          # selection over recorded sessions on capable TTYs. Returns the
          # session id, :picker_cancelled on Ctrl+C (caller aborts the
          # resume), or nil in pipes/tests so `resume` falls back to :latest.
          def interactive_session_pick(ctx)
            return nil unless Rubik::UI::Capability.interactive?(input: ctx.input, output: ctx.output)

            root_d = ctx.buffer_manager&.root_dir || Dir.pwd
            home_d = ctx.config&.home_dir || ENV.fetch("HOME", nil)
            sessions = Rubik::Session::Manager.list_sessions(root_d, home_d, config: ctx.config)
            return nil if sessions.empty?

            prompt = Rubik::UI::Approvals.build_prompt(ctx)
            prompt.select("Select the session to resume:") do |menu|
              sessions.first(15).each do |s|
                safe_id = Rubik::UI::Capability.strip_ansi(s[:id].to_s)
                safe_prompt = Rubik::UI::Capability.strip_ansi(s[:last_prompt].to_s)[0, 40]
                menu.choice "#{safe_id} · #{s[:event_count]} events · \"#{safe_prompt}\"", s[:id]
              end
              menu.choice "← latest session (:latest)", :latest
            end
          rescue Interrupt
            Rubik::UI::InterruptHandler.restore_console_after_interrupt
            :picker_cancelled
          rescue StandardError => e
            Rubik::Log.warn(:repl, "session picker failed (#{e.class}: #{e.message}); resume selection skipped")
            nil
          end
        end
      end
    end
  end
end
