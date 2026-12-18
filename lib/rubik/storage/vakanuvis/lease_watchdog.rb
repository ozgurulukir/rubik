# frozen_string_literal: true

module Rubik
  module Storage
    module Vakanuvis
      # Zaman tetikleyici kira sona erdirme (#1053): olay trafiğinden bağımsız
      # tek bir timer thread'i düzenli aralıklarla tick çağırır. Harness, timer'ı
      # başlattığı yerde ctx'ine inverse bağlar (§1A) — dispose/unload thread'i
      # sızdırmadan durdurur. Testler gerçek sleep yerine tick metodunu doğrudan
      # çağırır veya sahte bir ticker enjekte eder.
      module LeaseWatchdog
        # Harness'e dahil edilen yaşam döngüsü kancaları. Tümü private: Worker
        # iskeleti worker_on_stop'u, Harness start!/shutdown'ı kendi içinden çağırır.
        module HarnessSupport
          private

          def start_lease_watchdog!
            @lease_ticker.start { expire_stale_leases_tick! }
            # Inverse'i tam uygulama anında, TEK kez bağla (restart'larda yığınlaşmaz).
            @lease_inverse ||= @context.on_dispose { @lease_ticker.stop } if @context.respond_to?(:on_dispose)
          end

          def stop_lease_watchdog! = @lease_ticker&.stop

          # Tek tick: süresi dolmuş kirayı sona erdirir ve yeniden kuyruğa alınan
          # işi spawn eder. Toplu derleme tetiklemez (batch: false) — yalnız kira onarımı.
          def expire_stale_leases_tick! = stopped? ? nil : @gate.flush_tick(batch: false)

          # Worker'ın durdurma kilidi altında @stopped ile ATOMİK olarak temizlenir:
          # eşzamanlı bir start! ölmekte olan harness'i "başlatılmış" göremez (#1053).
          def worker_on_stop = @monitor.synchronize { @started = false }
        end

        # Gerçek timer: kesilebilir bekleme, bir thread, olay bağımlılığı yok.
        # Sahte ticker enjekte edildiğinde hiç thread/sleep açılmaz.
        class Ticker
          def initialize(interval:)
            @interval = interval.to_f
            @mutex = Mutex.new
            @thread = nil
          end

          def start(&on_tick)
            @mutex.synchronize do
              return self if @thread

              @stop_queue = Queue.new
              @thread = Thread.new { run(@stop_queue, on_tick) }
              @thread.name = "rubik-vakanuvis-lease" if @thread.respond_to?(:name=)
            end
            self
          end

          def stop
            thread, stop_queue = @mutex.synchronize do
              current = @thread
              @thread = nil
              [current, @stop_queue]
            end
            return self unless thread

            stop_queue.push(:stop)
            thread.join(1) || thread.kill
            self
          end

          def running? = @mutex.synchronize { !@thread.nil? }

          private

          def run(stop_queue, on_tick)
            loop do
              break if stop_queue.pop(timeout: @interval) # nil → tick zamanı; :stop → çık

              begin
                on_tick.call
              rescue StandardError => e
                Vakanuvis.log_via(nil, :warn, "lease watchdog tick failed (#{e.class}: #{e.message})")
              end
            end
          end
        end
      end
    end
  end
end
