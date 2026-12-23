# frozen_string_literal: true

require "json"
require "rbconfig"
require "stringio"
require "timeout"
require "tmpdir"

require_relative "../log"
require_relative "../platform"
require_relative "../security/errors"
require_relative "../runtime/synthesized_tool_context"

module Rubik
  module Tools
    # Runs synthesized handler code in a short-lived child ruby process with a
    # hard kill deadline (AGENTS.md §3.4 Session Isolation).
    #
    # Why a subprocess: Timeout.timeout relies on Thread.raise, which cannot
    # preempt C extensions or uninterruptible blocking syscalls — a runaway
    # handler could hang the whole REPL past its budget. A child process can
    # always be killed. When spawning is impossible (exotic embeddings, strict
    # sandboxes) the runner reports :spawn_failed so callers can fall back to
    # the in-process Timeout path.
    module PreflightRunner
      DEFAULT_TIMEOUT = 5
      MAX_OUTPUT_BYTES = 1024 * 1024

      # Child evaluator: reads {code:, args:, mode:} from stdin, calls the
      # handler, prints a single JSON verdict line. Single-quoted heredoc —
      # never interpolated into the parent's source.
      CHILD_SCRIPT = <<~'RUBY'
        require "json"
        require "stringio"
        begin
          payload = JSON.parse($stdin.read)
          handler = eval(payload["code"], Object.new.instance_eval { binding }, __FILE__, __LINE__)
          raise "code did not evaluate to a callable Proc" unless handler.respond_to?(:call)
          # 2-arity command handlers receive the live CommandContext at
          # dispatch; preflight mirrors its OUTPUT VIEW (out/puts/print/
          # flush delegate to a throwaway StringIO) without the repl/
          # require. Service reads fail loudly here — such handlers should
          # declare 3-arity and be verified with the raw shell instead.
          command_view = Struct.new(:out) do
            def puts(*args)
              out.puts(*args)
            end

            def print(*args)
              out.print(*args)
            end

            def flush
              out.flush if out.respond_to?(:flush)
            end

            def coeffect(_name)
              nil
            end
          end
          case payload["mode"]
          when "tool"
            tool_ctx = Struct.new(:dummy) do
              def require(_name); nil; end
              def get(_name, default = nil); default; end
              def has?(_name); false; end
              def satisfied?(_deps); true; end
              def coeffect(_name); nil; end
            end.new
            pos_params = handler.respond_to?(:parameters) ? handler.parameters.select { |t, _| [:req, :opt, :rest].include?(t) } : []
            accepts_ctx = if pos_params.empty?
                            handler.respond_to?(:arity) && handler.arity == 2
                          else
                            pos_params.count { |t, _| t == :req } <= 2 && pos_params.size >= 2
                          end
            if handler.respond_to?(:arity) && handler.arity == 0
              handler.call
            elsif accepts_ctx
              handler.call(payload["args"], tool_ctx)
            else
              handler.call(payload["args"])
            end
          else
            view = command_view.new(StringIO.new)
            case handler.arity
            when 1 then handler.call(payload["args"])
            when 2 then handler.call(payload["args"], view)
            else handler.call(payload["args"], view.out, nil)
            end
          end
          STDOUT.puts "\n" + JSON.dump(ok: true)
        rescue Exception => e # rubocop:disable Lint/RescueException -- child boundary: any uncaught exception must emit the failure verdict
          # A handler that prints a fake {"ok":true} and then raises ANYTHING
          # (SystemExit, ScriptError, or a bare Exception) would otherwise
          # leave the fake as the last output line with a clean status — the
          # parent's reverse scan would accept it as the verdict. The genuine
          # failure verdict printed here is the LAST line instead.
          STDOUT.puts "\n" + JSON.dump(ok: false, error: "#{e.class}: #{e.message}")
        end
      RUBY

      module_function

      # Parent-side coeffect pre-check. The child's duck-typed context makes
      # require -> nil, so a genuinely absent coeffect would otherwise pass
      # preflight. Only `require` is validated (it raises); get/has?/satisfied?
      # stay non-raising optional probes. Names come from the AST, so a string
      # or comment merely mentioning require is not a false positive. Checked
      # on the REAL sealed context before spawning; child isolation unchanged.
      def validate_required_coeffects!(code, context)
        return if context.nil?

        sealed = Rubik::Runtime::SynthesizedToolContext.wrap(context)
        required_coeffect_names(code).each { |name| sealed.require(name) }
      end

      def required_coeffect_names(code)
        ast = parse_for_coeffects(code)
        return [] if ast.nil?

        names = []
        collect = lambda do |node|
          next unless node.respond_to?(:type)

          type = node.type.to_s.downcase.to_sym
          case type
          when :call, :qcall, :attrasgn
            names << string_arg(node.children[2]) if node.children[1] == :require
          when :fcall
            names << string_arg(node.children[1]) if node.children[0] == :require
          end
          node.children.compact.each { |child| collect.call(child) if child.respond_to?(:type) }
        end
        collect.call(ast)
        names.compact.uniq
      end

      def parse_for_coeffects(code)
        RubyVM::AbstractSyntaxTree.parse(code.to_s)
      rescue ArgumentError, SyntaxError
        nil
      end

      def string_arg(node)
        return nil unless node.respond_to?(:type)

        case node.type.to_s.downcase.to_sym
        when :str then node.children[0]
        when :list then node.children.filter_map { |child| string_arg(child) }.first
        end
      end

      # Reads the operator-configured preflight deadline, falling back to the
      # hardcoded default when config is absent or the value is malformed.
      def timeout_from(config)
        value = config&.fetch("security.synthesis_preflight_timeout", nil)
        value.is_a?(Integer) && value.positive? ? value : DEFAULT_TIMEOUT
      end

      def required_params?(schema)
        required = schema["required"] || schema[:required]
        !Array(required).empty?
      end

      def verification_note(test_args, defaulted)
        return "Pre-flight verification skipped (no test_args provided)." if test_args.nil?
        return "Pre-flight verified with default {} arguments (no required params)." if defaulted

        "Pre-flight verified with provided test_args in an isolated sub-context."
      end

      # Executes +code+ (a self-contained lambda) with +args+ in an isolated
      # child process. mode: :tool mirrors the ToolWrapper contract (exactly
      # one argument); :command mirrors the REPL arity dispatch (args, out,
      # nil shell — the real shell is unavailable in the child).
      #
      # The child process has no Rubik loaded, so payload["code"] cannot be
      # verified there — the ONLY verification it can rely on is whatever
      # the parent proved BEFORE spawning. guard is a REQUIRED kwarg on
      # purpose: a future caller cannot skip the spawn-boundary check
      # silently (ArgumentError at the call site).
      #
      # Returns nil on success, an error-detail String on failure, or
      # :spawn_failed when the child infrastructure is unusable.
      def run(code, args, guard:, mode: :command, timeout: DEFAULT_TIMEOUT, context: nil)
        # Shared gate at the spawn boundary: the duck-typed downgrade (a
        # test-double affordance — production guards always define
        # verify_synthesis_safety!) warns loudly at the single seam instead
        # of silently skipping the AST deny surface here too.
        Rubik::Security::Guard.run_synthesis_gate(guard, code)
        # A genuinely absent coeffect must fail before the child's mocked
        # context can silently satisfy require with nil (issue #1031/#1000).
        validate_required_coeffects!(code, context)
        payload = JSON.dump(code: code, args: args || {}, mode: mode.to_s)
        run_subprocess(payload, timeout)
      rescue Rubik::Security::BlockedWriteError => e
        # Must precede the generic rescue: BlockedWriteError is a
        # StandardError, and a block verdict downgraded to :spawn_failed
        # would make the caller's in-process fallback run the blocked code.
        "security verification failed: #{e.message}"
      rescue TypeError, JSON::GeneratorError, SystemCallError
        # Non-JSON-serializable args (TypeError/GeneratorError) or any other
        # payload problem — caller falls back to in-process.
        :spawn_failed
      end

      # In-process fallback (subprocess unavailable). Yields the caller's
      # verification block under a Timeout guard. Returns nil on success or
      # an error-detail String. Same caveat as before: Timeout cannot preempt
      # C extensions or uninterruptible syscalls.
      def verify_in_process(timeout: DEFAULT_TIMEOUT, &)
        Timeout.timeout(timeout, &)
        nil
      rescue Timeout::Error
        "execution timed out after #{timeout} seconds"
      rescue SystemExit => e
        # Same spoof class as the child rescue above: an in-process handler
        # that prints a fake success and calls exit must not terminate the
        # host verification run as a clean pass.
        "SystemExit raised during verification: #{e.message}"
      rescue StandardError, ScriptError => e
        "#{e.class}: #{e.message}"
      end

      # Parent-side mirror of the child evaluator's dispatch (see CHILD_SCRIPT).
      # Keeps the fallback path semantically identical to the subprocess path.
      def call_handler(handler, args, mode: :command, shell: nil, context: nil)
        if mode == :tool
          if handler.respond_to?(:arity) && handler.arity.zero?
            handler.call
          elsif Rubik::Runtime::SynthesizedToolContext.accepts_context?(handler)
            tool_ctx = if context.nil?
                         Struct.new(:dummy) do
                           def require(_name) = nil
                           def get(_name, default = nil) = default
                           def has?(_name) = false
                           def satisfied?(_deps) = true
                           def coeffect(_name) = nil
                         end.new
                       else
                         Rubik::Runtime::SynthesizedToolContext.wrap(context)
                       end
            handler.call(args, tool_ctx)
          else
            handler.call(args)
          end
        else
          command_view = Struct.new(:out) do
            def puts(*)
              out.puts(*)
            end

            def print(*)
              out.print(*)
            end

            def flush
              out.flush if out.respond_to?(:flush)
            end

            def coeffect(_name)
              nil
            end
          end
          view = command_view.new(StringIO.new)
          case handler.arity
          when 1 then handler.call(args)
          when 2 then handler.call(args, view)
          else handler.call(args, view.out, shell)
          end
        end
      end

      def run_subprocess(payload, timeout)
        rd_in = wr_in = rd_out = wr_out = nil
        rd_in, wr_in = IO.pipe
        rd_out, wr_out = IO.pipe
        pid = Process.spawn(Rubik::Platform.credential_free_env, RbConfig.ruby, "-e", CHILD_SCRIPT,
                            in: rd_in, out: wr_out, err: File::NULL, chdir: Dir.tmpdir)
        pid_identity = Rubik::Platform.process_identity(pid)
        rd_in.close
        wr_out.close
        wr_in.write(payload)
        wr_in.close

        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        output = +""
        loop do
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if remaining <= 0
            kill_child(pid, identity: pid_identity)
            return "execution timed out after #{timeout} seconds (subprocess killed)"
          end
          # wait_readable returning false (deadline slice elapsed) must NOT
          # break: the deadline check above is what kills a runaway child.
          next unless rd_out.wait_readable(remaining)

          chunk = rd_out.read_nonblock(4096, exception: false)
          break if chunk.nil? # EOF — child finished
          next if chunk == :wait_readable

          output << chunk
          if output.bytesize > MAX_OUTPUT_BYTES
            kill_child(pid, identity: pid_identity)
            return "output exceeded #{MAX_OUTPUT_BYTES}-byte limit (subprocess killed)"
          end
        end
        begin
          Process.wait(pid)
        rescue StandardError
          nil
        end
        parse_verdict(output)
      rescue StandardError => e
        # The spawn→in-process downgrade is a weaker isolation level (the
        # caller re-executes the same code in this process), so the
        # infrastructure failure must never vanish without a trace.
        Rubik::Log.warn(:tools, "[Preflight] subprocess verification failed (#{e.class}: #{e.message}); falling back to in-process")
        kill_child(pid, identity: defined?(pid_identity) ? pid_identity : nil) if defined?(pid) && pid
        :spawn_failed
      ensure
        [rd_in, wr_in, rd_out, wr_out].each do |io|
          io.close unless io.nil? || io.closed?
        rescue StandardError
          nil
        end
      end

      def kill_child(pid, identity: nil)
        # kill_tree (not a bare KILL): handler code under verification may
        # have spawned subprocesses that a direct-child-only kill would
        # orphan (issue #597).
        Rubik::Platform.kill_tree(pid, identity: identity)
        Process.wait(pid)
      rescue StandardError
        nil
      end

      def parse_verdict(output)
        verdict = nil
        output.lines.reverse_each do |raw_line|
          line = raw_line.strip
          next unless line.include?('"ok"')

          # Direct parse for clean lines enclosed in braces
          if line.start_with?("{") && line.end_with?("}")
            begin
              candidate = JSON.parse(line)
              if candidate.is_a?(Hash) && candidate.key?("ok")
                verdict = candidate
                break
              end
            rescue JSON::ParserError
              # Fall through to substring extraction below
            end
          end

          # In-line substring extraction for chatter sharing the line
          start_idx = line.rindex(/\{\s*"ok"\s*:/)
          end_idx = line.rindex("}")
          next unless start_idx && end_idx && end_idx > start_idx

          begin
            candidate = JSON.parse(line[start_idx..end_idx])
            if candidate.is_a?(Hash) && candidate.key?("ok")
              verdict = candidate
              break
            end
          rescue JSON::ParserError
            next
          end
        end

        return "subprocess produced no verdict" unless verdict

        # Strict boolean pin: a forged or malformed verdict like {"ok":"false"}
        # or {"ok":1} is truthy in Ruby and must not read as success. The
        # child only ever emits a real boolean via JSON.dump.
        return nil if verdict["ok"] == true

        err = verdict["error"].to_s
        err.empty? ? "subprocess execution failed" : err
      end
    end
  end
end
