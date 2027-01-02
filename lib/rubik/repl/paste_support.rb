# frozen_string_literal: true

require_relative "../config_reader"
require_relative "console_io_errors"

module Rubik
  module REPL
    # Multi-line paste desteği (Plan 91): terminaller yapıştırılan bloğu
    # satır-satır ENTER'larla gönderir; Windows konsolunda Reline'in
    # bracketed-paste'i bulunmadığından her satır ayrı bir turn olarak
    # yürütülür. Bu mixin burst algılama (zamanlama + IOGate#in_pasting?)
    # ve explicit `!paste` modunu sağlar. Durum Shell'de yaşar
    # (@config, @reline, @output); burada yalnızca politika kodlanır.
    module PasteSupport
      # Plan 91 — set by the !paste command, consumed once by
      # read_and_process_line to enter explicit paste mode. The named API
      # (not an ivar poke) is what keeps the commands layer out of Shell
      # internals.
      def request_paste!
        @paste_requested = true
      end

      # Bir yapıştırma bloğunun satırlarının "aynı burst" sayılması için
      # iki readline dönüşü arasındaki maksimum süre (ms).
      def paste_join_window_ms
        @config ? Rubik::Config.get(@config, "ui.paste_join_window_ms", 120).to_f : 120.0
      end

      # Monotonic saniye sayacı; testler singleton ile ezebilir.
      def paste_clock
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # Yapıştırma sürerken giriş tamponunda bekleyen bayt var mı?
      # SADECE gerçek interaktif konsolda güvenilirdir: TTY olmayan
      # ortamlarda (test harness, pipe) Windows/ANSI gate'in in_pasting?
      # yanıltıcı true döndürebildiğinden interactive_input? şarttır.
      def paste_pending?
        return false unless interactive_input?

        gate = @reline.const_defined?(:IOGate) ? @reline::IOGate : nil
        return false unless gate.respond_to?(:in_pasting?)

        gate.in_pasting? == true
      rescue StandardError
        false
      end

      def paste_line_fast?(last_line_at, now)
        return false if last_line_at.nil?

        ((now - last_line_at) * 1000.0) <= paste_join_window_ms
      end

      # Burst collection only makes sense on a real interactive console:
      # with stubbed/piped readline (tests, RUBIK_TEST=1, non-TTY stdin)
      # every stubbed line arrives "instantly", so an ungated collector
      # swallows consecutive scripted lines into one turn. Test harnesses
      # stub this method to exercise the collector deterministically.
      def paste_burst_eligible?
        interactive_input?
      end

      # Explicit paste modu: satırları '.' satırına (veya EOF'a) kadar okur,
      # birleşik metni döndürür. ^C Interrupt olarak yukarı sızar
      # (read_and_process_line'in mevcut rescue'su iptali zaten ele alır).
      # Plan 109: koleksiyon with_collecting içinde — reaktif bir uyandırma
      # Enter'ı yapıştırılan metne boş satır eklemez.
      def read_paste_block
        ConsoleIoErrors.notice_write(:paste_banner) do
          @output.puts "[Rubik] Paste mode: paste the text, type '.' on its own to finish (Ctrl+C to cancel)."
        end
        lines = []
        failed = false
        collector = lambda do
          loop do
            line = respond_to?(:safe_readline) ? safe_readline("paste > ", add_history: false) : read_paste_fallback("paste > ")
            if line == ConsoleIoErrors::CONSOLE_FAILED
              failed = true
              break
            end
            break if line.nil? # EOF -> elimizdekiyle bitir
            break if ["\x04", "\x1a"].include?(line)
            break if line.strip == "."
            break if line == ConsoleIoErrors::WAKE_RESULT # late wake: defer to regular prompt

            lines << line
          end
        end
        if @terminal_guard.respond_to?(:with_collecting)
          @terminal_guard.with_collecting(&collector)
        else
          collector.call
        end
        return ConsoleIoErrors::CONSOLE_FAILED if failed

        lines.join("\n")
      end

      private

      def read_paste_fallback(prompt)
        @reline.readline(prompt, false)
      rescue StandardError => e
        raise unless ConsoleIoErrors.transient?(e)

        ConsoleIoErrors.log_once(:paste_readline, e)
        nil
      end
    end
  end
end
