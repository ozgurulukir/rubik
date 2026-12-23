# frozen_string_literal: true

require "shellwords"
require_relative "process"
require_relative "../errors"
require_relative "../storage/layout"
require_relative "../platform"
require_relative "../runtime/discovery"
require_relative "../runtime/diagnostic_engine"
require_relative "../security/guard" unless defined?(Rubik::Security::Guard)

module Rubik
  module Adapter
    class BaseAdapter
      attr_reader :name, :binary_name
      attr_accessor :custom_test_cmd, :custom_format_cmd, :config

      def initialize(name, binary_name)
        @name = name.to_s.downcase
        @binary_name = binary_name
        @custom_test_cmd = nil
        @custom_format_cmd = nil
        @config = nil
      end

      def available?
        !Rubik::Platform.which(@binary_name).nil?
      end

      # Adapters whose check runs against the project (e.g. cargo check)
      # cannot verify a scratch file handed by Repair::Loop.
      def verifies_file_path?
        true
      end

      def check_syntax(_file_path)
        return unavailable_result unless available?

        raise NotImplementedError
      end

      # Compilation is an optional capability: interpreted languages ride this
      # no-op default and only compiled-language adapters override it.
      def compile(_root_dir)
        { ok: true, output: "#{@name} requires no compilation", duration: 0.0, exit_code: 0 }
      end

      # Exit signature of "the selected runner itself is missing" — e.g.
      # `cargo nextest run` on a machine without cargo-nextest (cargo exits
      # 101 with "error: no such command: `nextest`" on STDERR and no test
      # output). Stderr-only + empty stdout keeps a genuine failing suite
      # that merely prints the phrase from triggering the fallback.
      MISSING_RUNNER_PATTERN = /(?:\bno such (?:command|subcommand)\b|\A\s*binary not found:)/i

      def run_tests(root_dir, path: nil, timeout: nil)
        return unavailable_result unless available?

        cmd = resolve_test_cmd(root_dir, path: path)
        unless cmd && Runtime::Discovery.binary_available?(cmd)
          candidates = if @config
                         Runtime::Discovery.test_runner_candidates(@name, root_dir: root_dir, config: @config)
                       else
                         Runtime::Discovery.test_runner_candidates(@name, root_dir: root_dir)
                       end
          reason = if candidates.any?
                     "No test runner found for #{@name} (tried: #{candidates.join(', ')}). Install one or set custom_test_cmd."
                   else
                     "No test runner found for #{@name}. Install one or set custom_test_cmd."
                   end
          return unavailable_result(reason: reason)
        end

        eff_timeout = (timeout || Rubik::Storage::Layout.config_get(@config, "test.timeout", 30) || 30).to_i
        work_dir = test_working_dir(root_dir, path)
        res = ProcessRunner.run(cmd, timeout: eff_timeout, chdir: work_dir)

        if missing_runner_failure?(res)
          tried = [cmd, resolve_test_cmd(root_dir)].compact
          attempts = []
          loop do
            fallback = next_test_runner_candidate(root_dir, exclude: tried)
            break unless fallback

            tried << fallback
            fallback_cmd = if !path.nil? && !path.to_s.strip.empty?
                             targeted_test_cmd(fallback, path.to_s.strip)
                           else
                             fallback
                           end
            tried << fallback_cmd unless tried.include?(fallback_cmd)
            retry_res = ProcessRunner.run(fallback_cmd, timeout: eff_timeout, chdir: work_dir)
            attempts << fallback_cmd
            next if missing_runner_failure?(retry_res)

            retry_res[:output] = "[Test runner fallback] '#{cmd}' could not run (runner missing) — " \
                                 "retried with #{attempts.join(', ')}.\n#{retry_res[:output]}"
            res = retry_res
            cmd = fallback_cmd
            break
          end
          if attempts.any? && !res[:output].to_s.include?("[Test runner fallback]")
            # The ladder is exhausted: keep the ORIGINAL failure, but record
            # every attempt so the dead end is never silent.
            res[:output] = "[Test runner fallback] #{attempts.join(', ')} also reported a missing runner — " \
                           "no candidate left. Original failure follows.\n#{res[:output]}"
          end
        end

        res[:diagnostic] = Runtime::DiagnosticEngine.analyze_process_result(res, cmd: cmd) unless res[:ok]
        res
      end

      # Working directory for the test run. Default: the session root.
      # Adapters override when the runner must execute from a build root it
      # discovers on disk (Crystal: nearest shard.yml ancestor).
      def test_working_dir(root_dir, _path)
        root_dir
      end

      def format_code(file_path)
        cmd = resolve_format_cmd(file_path)
        return unavailable_result unless cmd && Runtime::Discovery.binary_available?(cmd)

        res = ProcessRunner.run(cmd)
        res[:diagnostic] = Runtime::DiagnosticEngine.analyze_process_result(res, cmd: cmd) unless res[:ok]
        res
      end

      def resolve_test_cmd(root_dir = Dir.pwd, path: nil)
        base = if @custom_test_cmd && !@custom_test_cmd.strip.empty?
                 validate_custom_command!(@custom_test_cmd)
                 @custom_test_cmd
               else
                 discovered = if @config
                                Runtime::Discovery.discover_test_runners(root_dir: root_dir, lang: @name, config: @config)
                              else
                                Runtime::Discovery.discover_test_runners(root_dir: root_dir, lang: @name)
                              end
                 discovered.first || default_test_cmd
               end
        return nil unless base
        return base if path.nil? || path.to_s.strip.empty?

        targeted_test_cmd(base, path.to_s.strip)
      end

      # Public, validated mutation seam for operator-supplied custom commands.
      # Lifecycle promotion previously reached into protected
      # validate_custom_command! and wrote the generated setter from outside;
      # this method keeps validation and assignment together so an
      # unvalidated value cannot be installed on the adapter.
      #
      # Returns the previous value so callers can register an exact rollback.
      # Only the two known command fields are accepted — unknown fields are
      # rejected before validation or mutation.
      CUSTOM_COMMAND_FIELDS = [:custom_test_cmd, :custom_format_cmd].freeze

      # `validate: false` is reserved for rollback of a value that was
      # already validated when installed; a blocking rollback must never be
      # prevented by a re-classification of the old command.
      def apply_custom_command!(field, cmd, config: nil, validate: true)
        key = field.to_s.to_sym
        raise Rubik::Error, "Unknown custom command field: #{field.inspect}" unless CUSTOM_COMMAND_FIELDS.include?(key)

        validate_custom_command!(cmd) if validate
        old_value = custom_command(key)
        self.config ||= config if config
        case key
        when :custom_test_cmd then self.custom_test_cmd = cmd
        when :custom_format_cmd then self.custom_format_cmd = cmd
        end
        old_value
      end

      # Explicit readers for the two known fields — callers must not build
      # setter names from untrusted input.
      def custom_command(field)
        key = field.to_s.to_sym
        case key
        when :custom_test_cmd then @custom_test_cmd
        when :custom_format_cmd then @custom_format_cmd
        else raise Rubik::Error, "Unknown custom command field: #{field.inspect}"
        end
      end

      def targeted_test_cmd(base_cmd, path)
        clean_path = path.to_s.tr("\\", "/")
        if base_cmd.include?("%s")
          format(base_cmd, Shellwords.escape(clean_path))
        elsif base_cmd.include?("rake test")
          "#{base_cmd} TEST=#{Shellwords.escape(clean_path)}"
        else
          "#{base_cmd} #{Shellwords.escape(clean_path)}"
        end
      end

      def resolve_format_cmd(file_path)
        if @custom_format_cmd && !@custom_format_cmd.strip.empty?
          validate_custom_command!(@custom_format_cmd)
          if @custom_format_cmd.include?("%s")
            format(@custom_format_cmd, Shellwords.escape(file_path))
          else
            "#{@custom_format_cmd} #{Shellwords.escape(file_path)}"
          end
        else
          discovered = Runtime::Discovery.discover_formatters(root_dir: File.dirname(file_path), lang: @name)
          if discovered.first
            "#{discovered.first} #{Shellwords.escape(file_path)}"
          else
            default_format_cmd(file_path)
          end
        end
      end

      protected

      # Validate a custom command string through the Security::Guard before it
      # is ever interpolated into a shell string or executed. These commands
      # are operator-supplied arbitrary shell commands; running them without
      # classification is the exact RCE surface the adapters used to expose.
      # Fail-closed: an unclassifiable or dangerous string raises
      # BlockedWriteError rather than running. A subclass may pre-seed
      # @validation_guard with the shared session guard (operator policy);
      # the fresh fallback (silent audit, zero policy) serves standalone/test
      # constructions only.
      def validate_custom_command!(cmd_str, shell: nil)
        return true if cmd_str.nil? || cmd_str.to_s.strip.empty?

        (@validation_guard ||= Rubik::Security::Guard.new(audit_log_path: nil)).verify_command_safety!(cmd_str, shell: shell)
        true
      end

      def default_test_cmd
        nil
      end

      # Runner-missing shape: the phrase comes from the RUNNER WRAPPER on
      # stderr while the suite produced no output at all — a genuine failing
      # suite that merely prints the phrase (e.g. CLI error-path tests) has
      # stdout content and is never misread as a missing runner.
      def missing_runner_failure?(res)
        return false if res[:ok]

        res[:stdout].to_s.strip.empty? && res[:stderr].to_s.match?(MISSING_RUNNER_PATTERN)
      end

      # Next available Discovery candidate for this language, minus the
      # commands already tried — the fallback ladder for a missing runner.
      def next_test_runner_candidate(root_dir, exclude:)
        candidates = if @config
                       Runtime::Discovery.test_runner_candidates(@name, root_dir: root_dir, config: @config)
                     else
                       Runtime::Discovery.test_runner_candidates(@name, root_dir: root_dir)
                     end
        candidates.find do |c|
          next false if exclude.include?(c)

          Runtime::Discovery.binary_available?(c, root_dir: root_dir)
        end
      end

      def default_format_cmd(_file_path)
        nil
      end

      def unavailable_result(binary = nil, reason: nil)
        bin = binary || @binary_name
        msg = reason || "#{bin} is unavailable on system"
        { ok: false, output: msg, duration: 0.0, exit_code: 127 }
      end
    end
  end
end
