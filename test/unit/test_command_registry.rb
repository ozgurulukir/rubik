# frozen_string_literal: true

require_relative "../test_helper"
require "open3"
require "stringio"
require "rubik/repl/command_registry"
require "rubik/repl/command_runner"

# Issue #1257: the UI-agnostic CommandRegistry/CommandRunner contract —
# standalone registration storage with TTY-capability metadata, structured
# headless dispatch, and Shell delegation to the same registry (SSOT).
class TestCommandRegistry < Minitest::Test
  class FakeHost
    Ctx = Struct.new(:out)

    attr_reader :contexts, :swapped

    def initialize(interactive: false, aliases: {})
      @interactive = interactive
      @aliases = aliases
      @contexts = []
      @swapped = []
    end

    def interactive?
      @interactive
    end

    def build_context(output)
      Ctx.new(output).tap { |ctx| @contexts << ctx }
    end

    def with_output(io)
      @swapped << io
      yield
    end

    def resolve_alias(name)
      @aliases.fetch(name, name)
    end
  end

  def setup
    @registry = Rubik::REPL::CommandRegistry.new
  end

  def runner_for(host)
    Rubik::REPL::CommandRunner.new(registry: @registry, host: host)
  end

  # ── Registry semantics (identical to the pre-extraction Shell rules) ──

  def test_register_normalizes_bang_and_padded_names
    assert @registry.register_command("!Status", description: "s") { |_a, _c| nil }

    assert @registry.key?("status")
    assert @registry.key?("!status")
    assert_equal ["status"], @registry.names
  end

  def test_custom_command_never_replaces_a_builtin
    @registry.register_command("status", description: "builtin") { |_a, _c| nil }

    refute @registry.register_command("status", description: "override", custom: true) { |_a, _c| nil }
    assert_equal "builtin", @registry.lookup("status")[:description]
  end

  def test_audience_defaults_and_validation
    @registry.register_command("built", description: "b") { |_a, _c| nil }
    @registry.register_command("mine", description: "m", custom: true) { |_a, _c| nil }

    assert_equal :human, @registry.lookup("built")[:audience]
    assert_equal :both, @registry.lookup("mine")[:audience]
    assert_raises(ArgumentError) do
      @registry.register_command("bad", description: "x", audience: :everyone) { |_a, _c| nil }
    end
  end

  def test_interactive_flag_defaults_false_and_validates
    @registry.register_command("plain", description: "p") { |_a, _c| nil }
    @registry.register_command("tty", description: "t", interactive: true) { |_a, _c| nil }

    refute @registry.lookup("plain")[:interactive]
    assert @registry.lookup("tty")[:interactive]
    assert_raises(ArgumentError) do
      @registry.register_command("bad", description: "x", interactive: :yes) { |_a, _c| nil }
    end
  end

  def test_unregister_returns_removed_entry_and_lookup_misses_cleanly
    @registry.register_command("gone", description: "g") { |_a, _c| nil }

    removed = @registry.unregister_command("!gone")

    assert_equal "g", removed[:description]
    assert_nil @registry.lookup("gone")
    assert_nil @registry.unregister_command("gone")
  end

  def test_to_h_is_a_copy_but_entries_is_the_live_hash
    @registry.register_command("one", description: "1") { |_a, _c| nil }

    refute_same @registry.entries, @registry.to_h
    assert_same @registry.entries, @registry.entries
    assert_equal({ "one" => @registry.lookup("one") }, @registry.to_h)
  end

  # ── Runner: structured headless dispatch ──────────────────────────────

  def test_runner_executes_headless_command_and_captures_output
    @registry.register_command("echo", description: "e", audience: :both) { |args, ctx| ctx.out.puts "echo:#{args.join(' ')}" }

    result = runner_for(FakeHost.new).run("!echo hello world")

    assert result[:handled]
    assert_equal :ok, result[:status]
    assert_equal "echo", result[:command]
    assert_includes result[:output], "echo:hello world"
    assert_nil result[:error]
  end

  def test_runner_unknown_and_not_command_are_structured_misses
    runner = runner_for(FakeHost.new)

    unknown = runner.run("!nosuchcmd")
    refute unknown[:handled]
    assert_equal :unknown, unknown[:status]
    assert_includes unknown[:error], "nosuchcmd"

    plain = runner.run("just some text")
    refute plain[:handled]
    assert_equal :not_command, plain[:status]
  end

  def test_runner_blocks_tty_only_commands_on_headless_hosts_without_invoking
    called = false
    @registry.register_command("wizard", description: "w", interactive: true) { |_a, _c| called = true }

    result = runner_for(FakeHost.new(interactive: false)).run("!wizard")

    refute result[:handled]
    assert_equal :unsupported, result[:status]
    assert_includes result[:error], "interactive TTY"
    refute called
  end

  def test_runner_runs_tty_only_commands_on_interactive_hosts
    @registry.register_command("wizard", description: "w", interactive: true) { |_a, ctx| ctx.out.puts "done" }

    result = runner_for(FakeHost.new(interactive: true)).run("!wizard")

    assert_equal :ok, result[:status]
    assert_includes result[:output], "done"
  end

  def test_runner_reports_handler_errors_and_interrupts_without_raising
    @registry.register_command("boom", description: "b") { |_a, _c| raise ArgumentError, "kaboom" }
    @registry.register_command("stop", description: "s") { |_a, _c| raise Interrupt }

    runner = runner_for(FakeHost.new)
    errored = runner.run("!boom")
    assert_equal :error, errored[:status]
    assert_kind_of ArgumentError, errored[:error]
    assert errored[:handled]

    interrupted = runner.run("!stop")
    assert_equal :interrupted, interrupted[:status]
    assert_kind_of Interrupt, interrupted[:error]
  end

  def test_runner_strips_ansi_on_headless_hosts_and_preserves_it_on_interactive_ones
    @registry.register_command("paint", description: "p") { |_a, ctx| ctx.out.puts "\e[31mred\e[0m" }

    headless = runner_for(FakeHost.new(interactive: false)).run("!paint")
    refute_includes headless[:output], "\e["

    interactive = runner_for(FakeHost.new(interactive: true)).run("!paint")
    assert_includes interactive[:output], "\e[31m"
  end

  def test_runner_resolves_host_aliases_and_accepts_parsed_input
    @registry.register_command("echo", description: "e") { |args, ctx| ctx.out.puts args.join(" ") }
    runner = runner_for(FakeHost.new(aliases: { "e" => "echo" }))

    aliased = runner.run("!e hi")
    assert_equal :ok, aliased[:status]
    assert_equal "echo", aliased[:command]

    parsed = Rubik::REPL::CommandParser.parse("!echo parsed")
    assert_equal :ok, runner.run(parsed)[:status]
  end

  # ── Layering: no upward dependencies, standalone load ─────────────────

  def test_registry_and_runner_have_no_shell_or_ui_dependency
    ["command_registry.rb", "command_runner.rb"].each do |file|
      src = File.read(File.expand_path("../../lib/rubik/repl/#{file}", __dir__))
      code = src.lines.reject { |line| line.strip.start_with?("#") }.join

      refute_includes code, "REPL::Shell", "#{file} must not reference Shell"
      refute_includes code, "Rubik::UI", "#{file} must not reference UI"
      refute_includes code, 'require_relative "shell"', "#{file} must not require shell"
      refute_includes code, 'require_relative "../ui/', "#{file} must not require ui/"
    end
  end

  def test_registry_and_runner_load_standalone_without_shell_or_ui
    lib = File.expand_path("../../lib", __dir__)
    script = <<~RUBY
      require "rubik/repl/command_registry"
      require "rubik/repl/command_runner"
      leaked = $LOADED_FEATURES.select { |f| f.include?("/rubik/repl/shell") || f.include?("/rubik/ui/") }
      abort("leaked: \#{leaked.inspect}") unless leaked.empty?
      print "ok"
    RUBY

    out, status = Open3.capture2e(RbConfig.ruby, "-I#{lib}", "-e", script)

    assert status.success?, out
    assert_includes out, "ok"
  end

  # ── Shell delegation: one registry SSOT behind the interactive REPL ───

  def test_shell_delegates_registration_to_the_registry
    Dir.mktmpdir do |root|
      Dir.mktmpdir do |home|
        shell = Rubik::REPL::Shell.new(
          config: Rubik::Config.new(root_dir: root, home_dir: home),
          output: StringIO.new, root_dir: root
        )
        begin
          assert_same shell.command_registry.entries, shell.commands

          assert shell.register_command("probe1257", description: "probe", custom: true) { |_a, ctx| ctx.out.puts "pong" }
          assert shell.command_registry.key?("probe1257")

          shell.execute_input("!probe1257")
          assert_includes shell.output.string, "pong"

          removed = shell.unregister_command("probe1257")
          assert_equal "probe", removed[:description]
          refute shell.command_registry.key?("probe1257")
        ensure
          shell.stop
        end
      end
    end
  end

  def test_shell_marks_tty_only_builtins_interactive
    Dir.mktmpdir do |root|
      Dir.mktmpdir do |home|
        shell = Rubik::REPL::Shell.new(
          config: Rubik::Config.new(root_dir: root, home_dir: home),
          output: StringIO.new, root_dir: root
        )
        begin
          ["quit", "exit", "paste", "replay", "connect", "plan", "goal", "verbose", "verbosity"].each do |name|
            assert shell.command_registry.lookup(name)[:interactive], "!#{name} must be registered interactive: true"
          end
          refute shell.command_registry.lookup("status")[:interactive]
        ensure
          shell.stop
        end
      end
    end
  end
end
