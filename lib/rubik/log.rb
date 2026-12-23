# frozen_string_literal: true

# Central leveled logging core (G6 early slice): one seam for runtime
# diagnostics, replacing ad-hoc Kernel#warn call sites as they are triaged
# (bare-rescue/warn migration tracked in _plan/59-cekirdek-guvenligi-sentez-
# sandbox-bare-rescue-ve-moduler-testler.md and future audits). Single-line format
# follows the repo's [rubik] prefix convention. Emit is error-isolated: a
# logger must never raise, least of all from inside a rescue body.
#
# warn/error always print at the DEFAULT level. debug/info/warn are all
# filtered by RUBIK_LOG_LEVEL (default "warn") — an operator running at
# "error" also silences :warn, by design. The RUBIK_DEBUG-gated debug_warn
# stays a separate mechanism and is NOT migrated by this slice.
module Rubik
  module Log
    LEVELS = { debug: 0, info: 1, warn: 2, error: 3 }.freeze
    WARN_ONCE_MUTEX = Mutex.new
    MAX_WARN_ONCE_KEYS = 1024
    @warned_keys = {}

    module_function

    def level
      LEVELS.fetch(ENV.fetch("RUBIK_LOG_LEVEL", "warn").downcase.to_sym, LEVELS[:warn])
    end

    def debug(subsystem, message) = emit(:debug, subsystem, message)
    def info(subsystem, message) = emit(:info, subsystem, message)
    def warn(subsystem, message) = emit(:warn, subsystem, message)
    def error(subsystem, message) = emit(:error, subsystem, message)

    def warn_once(key, subsystem, message)
      should_emit = WARN_ONCE_MUTEX.synchronize do
        next false if @warned_keys[key]
        next false if @warned_keys.size >= MAX_WARN_ONCE_KEYS

        @warned_keys[key] = true
        true
      end
      warn(subsystem, message) if should_emit
    end

    def reset_warn_once!
      WARN_ONCE_MUTEX.synchronize { @warned_keys.clear }
    end

    def emit(level_name, subsystem, message)
      return if LEVELS.fetch(level_name) < level

      # $stderr.puts, not Kernel#warn: warn is silenced when $VERBOSE is nil
      # (bundler/rake -W0), which would make logging vanish in test and
      # bundler contexts.
      $stderr.puts "[rubik] #{level_name} #{subsystem}: #{message}" # rubocop:disable Style/StderrPuts
    rescue StandardError
      nil
    end

    # Logger-object shim for classes whose dependency-injected logger kwarg
    # historically defaulted to Logger.new($stderr) built at require time.
    # The forwarder routes through Rubik::Log instead, so the configured
    # RUBIK_LOG_LEVEL filter and the single-line format apply to those
    # defaults too. Injecting a real ::Logger instance still works.
    class Forwarder
      def initialize(subsystem)
        @subsystem = subsystem
      end

      [:debug, :info, :warn, :error].each do |level_name|
        define_method(level_name) do |*args, &block|
          return if LEVELS.fetch(level_name) < Rubik::Log.level

          message = block ? block.call : args.first
          Rubik::Log.emit(level_name, @subsystem, message.to_s) unless message.nil?
        end
      end
    end

    def self.forwarder(subsystem)
      Forwarder.new(subsystem)
    end
  end
end
