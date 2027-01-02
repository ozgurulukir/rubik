# frozen_string_literal: true

require "stringio"
require_relative "../api"

module Rubik
  module API
    # Headless `!`-command surface (issue #1375, first cut). Deliberately
    # independent of REPL::Shell / REPL::CommandRegistry so a contract client
    # never loads repl/ or the line editor; embedders may register their own commands via
    # #register, and a future REPL adapter can bridge the full command table.
    #
    # Returns JSON-serializable {handled:, command:, output:, status:, error:}.
    class CommandHost
      Context = Struct.new(:out, :core, :dmesg, :config, :session_id, keyword_init: true) do
        def puts(*) = out.puts(*)
        def print(*) = out.print(*)
      end

      attr_reader :commands

      def initialize(core:, dmesg:, config:)
        @core = core
        @dmesg = dmesg
        @config = config
        @commands = {}
        register_builtins
      end

      def register(name, description: "", &handler)
        key = Rubik::API.validate_command!(name)
        raise Rubik::API::ContractError, "Command handler required for !#{key}" unless handler.respond_to?(:call)

        @commands[key] = { description: description, handler: handler }
        true
      end

      def run(bang_line)
        line = bang_line.to_s.strip
        return result(command: nil, status: "not_command", error: "Blank command line") if line.empty?
        return result(command: nil, status: "not_command", error: nil) unless line.start_with?("!")

        tokens = begin
          require "shellwords"
          Shellwords.split(line.delete_prefix("!"))
        rescue ArgumentError
          line.delete_prefix("!").split(/\s+/)
        end
        return result(command: nil, status: "not_command", error: "Blank command name") if tokens.empty?

        key = Rubik::API.validate_command!(tokens.shift)
        entry = @commands[key]
        return result(command: key, status: "unknown", error: "Unknown command: !#{key}") unless entry

        output = StringIO.new
        ctx = Context.new(out: output, core: @core, dmesg: @dmesg, config: @config, session_id: @core.session_id)
        begin
          entry[:handler].call(tokens, ctx)
          result(command: key, status: "ok", output: output.string)
        rescue StandardError => e
          result(command: key, status: "error", output: output.string, error: "#{e.class}: #{e.message}")
        end
      end

      private

      def register_builtins
        register("help", description: "List headless contract commands") do |_args, ctx|
          @commands.each { |name, meta| ctx.puts "!#{name} - #{meta[:description]}" }
        end

        register("status", description: "Show core session status") do |_args, ctx|
          snap = @core.snapshot
          ctx.puts "session=#{snap['session_id']} seq=#{snap['seq']} active_turn_id=#{snap['active_turn_id']} " \
                   "pending_approvals=#{snap['pending_approvals'].size}"
        end

        register("dmesg", description: "Inspect the kernel event ring buffer (includes api_event records)") do |args, ctx|
          run_dmesg(args, ctx)
        end

        register("events", description: "Show recent versioned contract events") do |args, ctx|
          limit = (args[0] || "20").to_i
          @core.snapshot["recent_events"].last(limit).each { |ev| ctx.puts Rubik::API.json_safe(ev).inspect }
        end
      end

      # Mirrors !dmesg flags (-n/--limit, -l/--level, -s/--subsystem, --since,
      # clear) against the core's Kernel::Dmesg ring.
      def run_dmesg(args, ctx)
        if ["clear", "-c", "--clear"].include?(args.first)
          ctx.dmesg.clear!
          ctx.puts "Kernel dmesg buffer cleared."
          return
        end

        opts = { limit: 50, level: nil, subsystem: nil, since_seq: nil }
        i = 0
        while i < args.size
          arg = args[i]
          case arg
          when "-n", "--limit", "--count" then i += 1
                                               opts[:limit] = args[i].to_i if args[i]
          when "-l", "--level" then i += 1
                                    opts[:level] = args[i] if args[i]
          when "-s", "--subsystem" then i += 1
                                        opts[:subsystem] = args[i] if args[i]
          when "--since" then i += 1
                              opts[:since_seq] = args[i].to_i if args[i]
          end
          i += 1
        end
        records = ctx.dmesg.tail(opts[:limit], level: opts[:level], subsystem: opts[:subsystem], since_seq: opts[:since_seq])
        ctx.puts(records.empty? ? "Kernel dmesg log buffer is empty." : ctx.dmesg.formatted(records, color: false))
      end

      def result(command:, status:, output: "", error: nil)
        { "handled" => ["ok", "error"].include?(status), "command" => command,
          "output" => output.to_s, "status" => status, "error" => error }
      end
    end
  end
end
