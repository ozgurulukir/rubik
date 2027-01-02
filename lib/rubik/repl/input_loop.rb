# frozen_string_literal: true

require_relative "prompt_grace"
require_relative "console_io_errors"
require_relative "terminal_guard"
require_relative "../log"
require_relative "../provider_key"
require_relative "../config_reader"
require_relative "../ui/interrupt_handler"

module Rubik
  module REPL
    # Öneri 3 (Kademe 1): Shell'den ayrılan girdi döngüsü sorumluluğu.
    # Hem interaktif (Reline) hem stream (pipeline) koşumunun satır düzeyi
    # ayrıştırması: çoklu-satır tamponu, heredoc modu ve EOF/^C davranışı.
    # Durum Shell'de yaşar (@running, @reline, @input, @output); bu modül
    # yalnızca döngü politikasını kodlar.
    module InputLoop
      # Issue #1354: bound in-memory Reline history so long REPL sessions do
      # not grow the global history array without limit.
      MAX_HISTORY_ENTRIES = 1000

      # Opener shape shared by heredoc detection and the paste-burst gate: a
      # pasted `<< EOF` must enter heredoc mode, never join a burst (#684).
      HEREDOC_OPENER = /\A[ \t]*(?:![a-zA-Z0-9_.-]+[ \t]+)?<<[-~]?[ \t]+['"]?([A-Za-z0-9_]+)['"]?[ \t]*\z/

      # Issue #755: honest refusal for a paste block that starts with a bang
      # command but mixes in non-command lines.
      MIXED_BANG_BLOCK_REFUSAL = "[Rubik] Refusing pasted block: it starts with a bang command but also contains " \
                                 "non-command lines. Run the bang commands one at a time, or paste prompts " \
                                 "without a leading '!'."

      def run_stream(stream)
        stream.each_line do |line|
          break unless @running

          process_multiline_or_line(line.chomp)
        end
      ensure
        # #686: quiet notices have no interactive prompt in stream mode; the
        # bounded inbox must still be drained at the end of the run.
        begin
          @terminal_guard&.flush_notices!
        rescue StandardError => e
          Rubik::Log.warn(:repl, "[rubik] stream notice flush failed: #{e.class}: #{e.message}")
        end
      end

      def run_interactive
        @running = true
        @interactive_prompt_loop = true
        @console_failed = false
        multiline_buffer = []
        heredoc_delimiter = nil
        last_line_at = nil
        completed = false
        print_banner
        maybe_offer_connect_wizard! if respond_to?(:maybe_offer_connect_wizard!)
        maybe_check_for_updates! if respond_to?(:maybe_check_for_updates!)
        Rubik::UI::InterruptHandler.with_handler do
          while @running
            result = read_and_process_line(multiline_buffer, heredoc_delimiter, last_line_at: last_line_at)
            if result[:console_failed]
              @console_failed = true
              break
            end
            break if result[:stop]

            multiline_buffer = result[:buffer]
            heredoc_delimiter = result[:delimiter]
            last_line_at = result[:last_line_at] if result.key?(:last_line_at)
          end
        end
        completed = true
        @console_failed ? ConsoleIoErrors::CONSOLE_FAILED : true
      ensure
        @interactive_prompt_loop = false
        stop(unwinding: !completed)
      end

      def console_failed?
        @console_failed == true
      end

      # Plan 91 — Explicit paste mode: `!paste` starts a line-collector
      # (PasteSupport#read_paste_block); the joined text is dispatched
      # through the normal prompt path. Executed INSIDE run_interactive
      # (not read_and_process_line) so the paste reader fully replaces
      # readline-based collection while the mode is active.
      def run_paste_mode
        text = read_paste_block
        return console_failed_status if text == ConsoleIoErrors::CONSOLE_FAILED
        return { stop: false, buffer: [], delimiter: nil } if text.strip.empty?

        submit_interactive_prompt(text)
        { stop: false, buffer: [], delimiter: nil }
      end

      # Processes one line of interactive input. Returns a hash with:
      #   stop:      true if the REPL should exit
      #   buffer:    updated multiline buffer
      #   delimiter: updated heredoc delimiter (nil if not in heredoc mode)
      #   last_line_at: monotonic timestamp of this accepted line (Plan 91)
      def read_and_process_line(multiline_buffer, heredoc_delimiter, last_line_at: nil)
        # Plan 91 fix: capture-then-reset BEFORE the early return. Resetting
        # only on the fall-through path leaked the flag when paste mode was
        # taken, so every subsequent prompt re-entered run_paste_mode and a
        # test/piped readline returning nil spun the loop forever.
        paste_mode = @paste_requested
        @paste_requested = false
        return run_paste_mode if paste_mode && heredoc_delimiter.nil? && multiline_buffer.empty?

        # #684: the line that ENDS a burst was already consumed by the
        # collector at the "paste…" prompt. Re-feed it through the same path
        # as a freshly read line instead of silently dropping the user's next
        # command; carry its timestamp for the following burst check.
        if @pending_line
          line = @pending_line
          now = @pending_line_at
          @pending_line = @pending_line_at = nil
          return process_accepted_line(line, multiline_buffer, heredoc_delimiter, now)
        end

        restored_submission = false
        line = nil
        begin
          flush_subagent_notices! if respond_to?(:flush_subagent_notices!)
          @terminal_guard&.flush_notices!
          current_prompt, boxed = prepare_prompt_line(!heredoc_delimiter.nil?)
          restored_submission = !@prompt_restore.nil?
          # Issue #754 / #1372: notices stranded at turn end are already queued
          # before the fresh prompt reads; run the notice turn directly instead
          # of waiting for a keystroke. Heredoc/multiline content defers it.
          if heredoc_delimiter.nil? && multiline_buffer.empty? && wake_notices_pending?
            begin
              execute_subagent_notice_turn!
              return { stop: false, buffer: [], delimiter: nil, last_line_at: paste_clock }
            rescue StandardError => e
              ConsoleIoErrors.log_once(:pre_read_notice_turn, e)
            end
          end
          line = safe_readline(current_prompt, add_history: false)
          return console_failed_status(multiline_buffer, heredoc_delimiter, last_line_at) if line == ConsoleIoErrors::CONSOLE_FAILED

          @output.puts box_bottom_border if boxed
        rescue StandardError => e
          raise unless ConsoleIoErrors.transient?(e)

          # Flush/prepare failures are not readline reads, so restore+retry
          # does not apply here: go straight to the giving-up path so the
          # caller marks the console failed instead of exiting silently.
          ConsoleIoErrors.report_failure(e, attempt: 1, max_attempts: 1)
          give_up_on_console_failure(e, attempts: 1)
          return console_failed_status(multiline_buffer, heredoc_delimiter, last_line_at)
        end
        return handle_eof(multiline_buffer, heredoc_delimiter) if line.nil? || line == "\x04" || line == "\x1a"

        # #1372: WakeSignal unwound out of readline — run exactly one notice
        # turn directly (no ^C echo, no empty-line semantics). A spurious wake
        # with an empty queue was already absorbed by safe_readline.
        if line == ConsoleIoErrors::WAKE_RESULT
          begin
            execute_subagent_notice_turn!
            return { stop: false, buffer: [], delimiter: nil, last_line_at: paste_clock }
          rescue StandardError => e
            # Same degrade as the pre-read path: notice stays queued for the
            # next prompt's pre-read check; go straight back to reading.
            ConsoleIoErrors.log_once(:wake_result_notice_turn, e)
            return { stop: false, buffer: [], delimiter: nil, last_line_at: paste_clock }
          end
        end

        # Plan 91 — paste-burst collection: when lines arrive faster than
        # ui.paste_join_window_ms apart (or Reline reports in_pasting?), the
        # pasted lines are buffered and submitted as ONE prompt turn instead
        # of one turn per line. First line still executes immediately if the
        # burst stops; a lone line typed by hand (or Enter pressed in an
        # empty prompt) executes as before.
        #
        # Gated to REAL interactive consoles only: with stubbed/piped readline
        # (tests, RUBIK_TEST=1, non-TTY stdin) every stubbed line arrives
        # "instantly", so an ungated collector would swallow consecutive test
        # lines like "x = a << 1" + "exit" into one turn (seen in test_repl).
        now = paste_clock
        if !restored_submission && paste_burst_eligible? && !line.strip.empty? && !heredoc_opener_match(line) &&
           !heredoc_delimiter && multiline_buffer.empty? &&
           (paste_line_fast?(last_line_at, now) || paste_pending?)
          return collect_paste_burst(line)
        end

        process_accepted_line(line, multiline_buffer, heredoc_delimiter, now)
      rescue Interrupt
        ConsoleIoErrors.notice_write(:interrupt_echo) { @output.puts "^C" }
        Rubik::UI::InterruptHandler.restore_console_after_interrupt
        { stop: false, buffer: [], delimiter: nil, last_line_at: last_line_at }
      rescue StandardError => e
        ConsoleIoErrors.notice_write(:repl_error_report) do
          @output.puts "[REPL Error] #{e.class}: #{e.message}"
        end
        Rubik::Log.error(:repl, "prompt loop error: #{ConsoleIoErrors.describe(e)}")
        { stop: false, buffer: [], delimiter: nil, last_line_at: last_line_at }
      end

      # Shared tail of read_and_process_line: history, reactive wake and
      # heredoc/normal dispatch. A re-fed burst terminator goes through the
      # exact same path as a freshly read line (#684).
      def process_accepted_line(line, multiline_buffer, heredoc_delimiter, now)
        # Push non-empty command to history
        push_history_entry(line) unless prompt_grace_interactive?

        # Plan 109 — reactive wake-up: a user's Enter on an empty line is
        # an ordinary empty line again; #1372 delivers the wake via WakeSignal
        # (ConsoleIoErrors::WAKE_RESULT) or the pre-read check above, never
        # by overloading :empty.

        result = if heredoc_delimiter
                   process_heredoc_line(line, multiline_buffer, heredoc_delimiter)
                 else
                   process_normal_line(line, multiline_buffer)
                 end
        result[:last_line_at] = now
        result
      end

      # Opener detection used by both the burst gate and normal dispatch.
      def heredoc_opener_match(line)
        return nil if line.to_s.strip.start_with?("#")

        line.to_s.match(HEREDOC_OPENER)
      end

      # Plan 91 — burst collector: keeps reading lines while they arrive
      # within ui.paste_join_window_ms of each other (or Reline reports
      # pending paste input); submits the joined block as a single prompt
      # turn. EOF/Ctrl+D flushes what was collected. Guarded against slow
      # stdin consumers (run_stream-style piping unaffected — this path
      # only runs for interactive readline input).
      def collect_paste_burst(first_line)
        lines = [first_line]
        last_at = paste_clock
        # Plan 109: collection runs with_collecting so a reactive wake is
        # deferred until the next regular prompt, never into pasted text.
        failed = false
        collector = lambda do
          loop do
            line = safe_readline("paste… ", add_history: false)
            if line == ConsoleIoErrors::CONSOLE_FAILED
              failed = true
              break
            end

            now = paste_clock
            break if line.nil? || line == "\x04" || line == "\x1a" # EOF flushes the block
            break if line == ConsoleIoErrors::WAKE_RESULT # late wake: defer to the next regular prompt

            in_paste = paste_line_fast?(last_at, now) || paste_pending?
            last_at = now
            unless in_paste
              # #684: this line was already read at the "paste…" prompt. It is
              # the user's next command, not part of the block — hand it back
              # to the normal loop instead of discarding it.
              @pending_line = line
              @pending_line_at = now
              break
            end

            lines << line
          end
        end
        if @terminal_guard.respond_to?(:with_collecting)
          @terminal_guard.with_collecting(&collector)
        else
          collector.call
        end
        return console_failed_status if failed

        text = lines.join("\n")
        submit_interactive_prompt(text)
        # Return the final line timestamp so a following paste burst chain
        # (copy #2 right after copy #1) is still detected as fast lines.
        { stop: false, buffer: [], delimiter: nil, last_line_at: last_at }
      end

      def console_failed_status(multiline_buffer = [], heredoc_delimiter = nil, last_line_at = nil)
        { stop: true, console_failed: true, buffer: multiline_buffer, delimiter: heredoc_delimiter, last_line_at: last_line_at }
      end

      # Restore the console before printing the give-up line so raw mode does
      # not swallow it; persist the final crash entry and flush stdout for the
      # visible-line guarantee. Best-effort: a broken restore must never mask
      # the console failure.
      def give_up_on_console_failure(error, attempts: ConsoleIoErrors::MAX_READ_ATTEMPTS)
        begin
          Rubik::UI::InterruptHandler.restore_console_after_interrupt
        rescue StandardError
          nil
        end
        ConsoleIoErrors.report_giving_up(error, attempts: attempts)
      end

      # Issue #1376: a stale console handle is transient, never EOF. Reset
      # Reline's editor between attempts and retry up to 2 times; when the
      # retries are exhausted, report the class, persist the backtraces, and
      # return a distinct sentinel so the shell exits non-zero. Non-transient
      # errors still escape so real bugs stay visible.
      def safe_readline(prompt, add_history: false)
        max_attempts = ConsoleIoErrors::MAX_READ_ATTEMPTS
        attempt = 0
        loop do
          attempt += 1
          begin
            break read_restored_prompt(prompt) if @prompt_restore

            line = if @terminal_guard
                     @terminal_guard.with_reading { @reline.readline(prompt, add_history) }
                   else
                     @reline.readline(prompt, add_history)
                   end
            break line
          rescue Rubik::REPL::WakeSignal
            # #1372: before read_and_process_line's ^C Interrupt branch so the
            # notice turn never looks like a user cancel. Restore console state
            # (Reline unwound raw mode/echo on Interrupt), then hand back the
            # wake sentinel. A late/spurious wake with an empty queue resumes
            # reading without consuming a turn; Ctrl+C still raises Interrupt.
            draft = @reline.respond_to?(:line_buffer) ? @reline.line_buffer.to_s : ""
            begin
              Rubik::UI::InterruptHandler.restore_console_after_interrupt
            rescue Rubik::REPL::WakeSignal
              # A surplus wake landing on the restore handler is the same wake;
              # release the claim before retrying restore, then clear it again below.
              @terminal_guard&.clear_wake_inflight
              Rubik::UI::InterruptHandler.restore_console_after_interrupt
            end
            # Release the claim after restore so the next read can accept a fresh wake.
            @terminal_guard&.clear_wake_inflight
            unless draft.strip.empty?
              # A wake that raced with typing: preserve the in-progress line
              # through the editor reset and defer the notice turn until the
              # user submits (a real turn consumes the wake debt).
              @prompt_restore = draft
              attempt = 0
              next
            end
            break ConsoleIoErrors::WAKE_RESULT if wake_notices_pending?

            attempt = 0
            next
          rescue StandardError => e
            raise unless ConsoleIoErrors.transient?(e)

            ConsoleIoErrors.report_failure(e, attempt: attempt, max_attempts: max_attempts)
            break give_up_on_console_failure(e) if attempt >= max_attempts

            begin
              Rubik::UI::InterruptHandler.restore_console_after_interrupt
            rescue StandardError
              # A failed restore must not mask the original console error nor
              # skip the remaining attempts; the next read surfaces the state.
              nil
            end
          end
        end
      end

      def wake_notices_pending?
        respond_to?(:pending_wake_notices?) && pending_wake_notices?
      end

      def handle_eof(multiline_buffer, heredoc_delimiter)
        if heredoc_delimiter
          ConsoleIoErrors.notice_write(:multiline_cancel_notice) do
            @output.puts "\n[Rubik] Multiline input cancelled."
          end
          { stop: false, buffer: [], delimiter: nil }
        else
          stop
          { stop: true, buffer: multiline_buffer, delimiter: heredoc_delimiter }
        end
      end

      def process_heredoc_line(line, multiline_buffer, heredoc_delimiter)
        if line.strip == heredoc_delimiter
          full_text = multiline_buffer.join("\n")
          submit_interactive_prompt(full_text, heredoc_submission: true)
          { stop: false, buffer: [], delimiter: nil }
        else
          multiline_buffer << line
          { stop: false, buffer: multiline_buffer, delimiter: heredoc_delimiter }
        end
      end

      def process_normal_line(line, _multiline_buffer)
        # Only trigger heredoc if line explicitly opens a multiline block
        # (e.g. `<< EOF`, `!plan << EOF`). Whitespace after `<<` is required:
        # `array <<item` is an inline append operator, not a heredoc (#557).
        heredoc_match = heredoc_opener_match(line)
        if heredoc_match
          delimiter = heredoc_match[1]
          prefix = line.sub(/<<[-~]?[ \t]+['"]?#{Regexp.escape(delimiter)}['"]?\s*$/, "").strip
          buffer = prefix.empty? ? [] : [prefix]
          { stop: false, buffer: buffer, delimiter: delimiter }
        # Issue #985: ProviderKey.normalize (Unicode trim + downcase,
        # invalid counts as "") — NBSP-padded exit/quit still stops.
        elsif ["exit", "quit", "!exit", "!quit"].include?(Rubik::ProviderKey.normalize(line))
          # Design note (#557): interactive mode stops the REPL here, while
          # stream mode (execute_input) sends the same tokens to the model.
          # This divergence is deliberate — piped scripts use the model as
          # the interpreter — so do not "align" it without a product decision.
          stop
          { stop: true, buffer: [], delimiter: nil }
        else
          submit_interactive_prompt(line)
          { stop: false, buffer: [], delimiter: nil }
        end
      end

      def process_multiline_or_line(line)
        execute_input(line)
      end

      def prompt_grace_interactive?
        @interactive_prompt_loop && !@replaying && interactive_input?
      end

      def submit_interactive_prompt(text, heredoc_submission: false)
        # Issue #755: a pasted block whose lines are all bang commands must
        # never ride one command turn — the parser inspects only the first
        # character, so every following line became an argument of the first
        # (a pasted "!sh a / !sh b" ran a single `sh a !sh b`). Dispatch such
        # blocks line by line; a bang-first block mixing prose is refused
        # outright (joined it would swallow the prose as arguments, split it
        # would fire the prose as prompt turns). Prompt-first pastes keep the
        # single-turn design, and heredoc submissions hand their body to the
        # command as one argument text by design (#684).
        unless heredoc_submission
          if CommandParser.bang_command_block?(text)
            CommandParser.command_block_lines(text).each { |line| submit_interactive_prompt(line) }
            return
          elsif CommandParser.bang_mixed_block?(text)
            ConsoleIoErrors.notice_write(:mixed_bang_block_refusal) do
              @output.puts MIXED_BANG_BLOCK_REFUSAL
            end
            return
          end
        end
        return execute_input(text) unless prompt_grace_interactive?

        if CommandParser.parse(text).type == :prompt
          milliseconds = Rubik::Config.get(@config, "ui.prompt_grace_window_ms", 0)
          outcome = PromptGrace.new(input: @input, output: @output,
                                    context: @runtime_manager&.context).wait(milliseconds)
          if outcome == :edit
            @prompt_restore = text
            return
          end
          return if outcome == :cancel
        end
        push_history_entry(text)
        execute_input(text)
      end

      def push_history_entry(entry)
        return if entry.nil? || entry.strip.empty?

        history = @reline::HISTORY
        return if history_last_entry(history) == entry

        history.push(entry)
        overflow = history.size - max_history_entries
        history.shift(overflow) if overflow.positive?
      rescue StandardError
        nil
      end

      def history_last_entry(history)
        history.empty? ? nil : history[-1]
      rescue StandardError
        nil
      end

      def max_history_entries
        MAX_HISTORY_ENTRIES
      end

      def clear_input_history
        return unless @reline&.const_defined?(:HISTORY, false)

        @reline::HISTORY.clear
      rescue StandardError
        nil
      end

      def read_restored_prompt(prompt)
        text = @prompt_restore
        @prompt_restore = nil
        previous = @reline.pre_input_hook
        scope = @runtime_manager ? @runtime_manager.context.extend : Rubik::Runtime::Context.new
        scope.on_dispose { @reline.pre_input_hook = previous }
        @reline.pre_input_hook = lambda {
          previous&.call
          @reline.insert_text(text)
        }
        reader = -> { @reline.readmultiline(prompt, false) { true } }
        if @terminal_guard
          # A reactive wake is deferred while Reline resets an apparently
          # empty buffer before the restoration hook fills it.
          @terminal_guard.with_collecting { @terminal_guard.with_reading(&reader) }
        else
          reader.call
        end
      ensure
        begin
          scope&.dispose
        rescue StandardError => e
          ConsoleIoErrors.log_once(:restored_prompt_dispose, e)
        end
      end
    end
  end
end
