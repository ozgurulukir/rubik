# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/repl/commands/agent_execution"
require "stringio"
require "tmpdir"

# Issue #760: for an agent caller, !format used to pass only the
# critical-path policy (verify_path_write! — critical paths ONLY, no
# workspace containment) and then let the adapter's formatter rewrite the
# target straight to disk: a target outside the root but inside a sandbox
# directory was written ("1 offense corrected"), and an in-workspace target
# bypassed the buffer entirely (no dirty flag, no !diff entry) — the review
# flow the maestro gate exists for. Agent targets are now resolved through
# Buffer::Manager#sanitize_path (the single containment authority), refused
# for directories/missing files, and the formatted result is staged in the
# buffer with the disk untouched until !apply.
class TestAgentFormatContainment < Minitest::Test
  ORIGINAL = "x = 1\ny = 2\n"
  FORMATTED = "x = 1\ny = 2 # formatted\n"

  # Formatter stand-in: mutates the file it is HANDED (formatters rewrite
  # in place) and records the path it was given. The fix must hand it a
  # scratch copy — handing it the live target re-appears in the assertions.
  class RecordingFormatterAdapter
    attr_reader :calls

    def initialize(replacement: FORMATTED)
      @calls = []
      @replacement = replacement
    end

    def format_code(file_path)
      @calls << file_path
      File.binwrite(file_path, @replacement)
      { ok: true, output: "1 offense corrected", duration: 0.01, exit_code: 0 }
    rescue StandardError => e
      { ok: false, output: "#{e.class}: #{e.message}", duration: 0.0, exit_code: 1 }
    end
  end

  class StubRegistry
    def initialize(adapter)
      @adapter = adapter
    end

    def get(_lang)
      @adapter
    end
  end

  # Closed ctx duck for the !format handler (CommandContext surface subset).
  class FormatCtx
    attr_reader :out, :buffer_manager, :guard, :adapter_registry, :agent_caller

    def initialize(buffer_manager:, guard:, adapter:, agent_caller:)
      @out = StringIO.new
      @buffer_manager = buffer_manager
      @guard = guard
      @adapter_registry = StubRegistry.new(adapter)
      @agent_caller = agent_caller
    end
  end

  # Records register_command calls without wiring a real Shell (the
  # test_agent_execution_commands mold): the module under test only needs
  # the registration surface.
  class RecordingShell
    attr_reader :handlers

    def initialize
      @handlers = {}
    end

    def register_command(name, **_opts, &block)
      @handlers[name.to_s.downcase] = block
      true
    end
  end

  def setup
    @root = Dir.mktmpdir("rubik_fmt_root")
    @home = Dir.mktmpdir("rubik_fmt_home")
    @sandbox = Dir.mktmpdir("rubik_fmt_sandbox")
    @guard = Rubik::Security::Guard.new(audit_log_path: File.join(@home, "audit.log"))
    @adapter = RecordingFormatterAdapter.new
    @shell = RecordingShell.new
    Rubik::REPL::Commands::AgentExecution.register(@shell)
  end

  def teardown
    remove_temp_dir(@root)
    remove_temp_dir(@home)
    remove_temp_dir(@sandbox)
    remove_temp_dir(@ext) if @ext
  end

  def manager(allowed_external_dirs: [], allow_external_writes: false, config: nil)
    Rubik::Buffer::Manager.new(root_dir: @root, allowed_external_dirs: allowed_external_dirs,
                               allow_external_writes: allow_external_writes, guard: @guard, config: config)
  end

  def contained_file(rel = "lib/x.rb")
    full = File.expand_path(rel, @root)
    FileUtils.mkdir_p(File.dirname(full))
    File.binwrite(full, ORIGINAL)
    full
  end

  def run_format(args, ctx)
    @shell.handlers.fetch("format").call(args, ctx)
  end

  def test_agent_format_outside_every_root_is_refused
    victim = File.join(@sandbox, "victim.rb")
    File.binwrite(victim, ORIGINAL)
    ctx = FormatCtx.new(buffer_manager: manager, guard: @guard, adapter: @adapter, agent_caller: true)

    run_format([victim], ctx)

    assert_equal ORIGINAL, File.binread(victim), "the out-of-workspace target must stay untouched"
    assert_empty @adapter.calls, "the formatter must never be handed the escaped path"
    refute ctx.buffer_manager.dirty?, "nothing may be staged for an escaped path"
    assert_includes ctx.out.string, "Security Error", "the refusal must be explicit"
  end

  def test_agent_format_contained_path_stages_in_the_buffer
    target = contained_file
    ctx = FormatCtx.new(buffer_manager: manager, guard: @guard, adapter: @adapter, agent_caller: true)

    run_format([target], ctx)

    assert_equal 1, @adapter.calls.size, "the formatter runs once"
    scratch = @adapter.calls.first
    refute_equal target, scratch, "the formatter must work on a scratch copy, not the live target"
    assert_equal File.dirname(target), File.dirname(scratch),
                 "the scratch copy keeps the target's directory (formatter config discovery)"
    assert_equal File.extname(target), File.extname(scratch),
                 "the scratch copy keeps the target's extension so formatters can infer the parser"
    assert_equal ORIGINAL, File.binread(target), "the disk target stays untouched until !apply"
    rel = "lib/x.rb"
    assert ctx.buffer_manager.dirty_files.key?(rel), "the staged edit sets the dirty flag"
    assert_equal FORMATTED, ctx.buffer_manager.read(rel), "the formatted content is staged in the buffer"
    assert_equal Digest::SHA256.hexdigest(ORIGINAL), ctx.buffer_manager.instance_variable_get(:@original_hashes)[rel],
                 "the diff baseline is the ORIGINAL disk content"
    assert_includes ctx.out.string, "staged", "the report names the staging honestly"
  end

  def test_agent_format_no_change_reports_honestly_and_stages_nothing
    target = contained_file
    @adapter = RecordingFormatterAdapter.new(replacement: ORIGINAL)
    ctx = FormatCtx.new(buffer_manager: manager, guard: @guard, adapter: @adapter, agent_caller: true)

    run_format([target], ctx)

    assert_equal 1, @adapter.calls.size
    refute ctx.buffer_manager.dirty?, "an unchanged format stages nothing"
    assert_includes ctx.out.string, "unchanged", "the no-op must be reported honestly"
  end

  def test_agent_format_refuses_directories
    dir = File.join(@root, "lib")
    FileUtils.mkdir_p(dir)
    ctx = FormatCtx.new(buffer_manager: manager, guard: @guard, adapter: @adapter, agent_caller: true)

    run_format([dir], ctx)

    assert_empty @adapter.calls, "a directory is never handed to the formatter"
    assert_includes ctx.out.string, "directory"
  end

  def test_agent_format_refuses_missing_files
    ctx = FormatCtx.new(buffer_manager: manager, guard: @guard, adapter: @adapter, agent_caller: true)

    run_format([File.join(@root, "lib", "ghost.rb")], ctx)

    assert_empty @adapter.calls
    assert_includes ctx.out.string, "not found"
  end

  def test_agent_format_still_blocks_critical_paths
    target = File.join(@root, ".env")
    File.binwrite(target, "SECRET=1\n")
    ctx = FormatCtx.new(buffer_manager: manager, guard: @guard, adapter: @adapter, agent_caller: true)

    run_format([target], ctx)

    assert_empty @adapter.calls, "the critical-path policy still runs first"
    assert_includes ctx.out.string, "critical path"
    assert_equal "SECRET=1\n", File.binread(target)
  end

  def test_agent_format_declines_when_the_buffer_already_holds_the_file
    target = contained_file
    ctx = FormatCtx.new(buffer_manager: manager, guard: @guard, adapter: @adapter, agent_caller: true)
    ctx.buffer_manager.write("lib/x.rb", "pending human edit\n")

    run_format([target], ctx)

    assert_empty @adapter.calls, "a pending buffer edit must not be clobbered by a disk-based format"
    assert_includes ctx.out.string, "unapplied changes"
    assert_equal "pending human edit\n", ctx.buffer_manager.read("lib/x.rb")
  end

  def test_agent_format_external_allowed_dir_without_rw_grant_is_refused_before_the_formatter
    ext_root = Dir.mktmpdir("rubik_fmt_ext")
    @ext = ext_root
    target = File.join(ext_root, "ext.rb")
    File.binwrite(target, ORIGINAL)
    # The legacy default grants rw to every allowed external dir; withhold
    # the grant explicitly so the read-only case is exercised.
    config = Rubik::Config.new(root_dir: @root, home_dir: @home)
    config.set("workspace.rw_allowed_dirs", [], persist: false)
    ctx = FormatCtx.new(buffer_manager: manager(allowed_external_dirs: [ext_root], config: config), guard: @guard,
                        adapter: @adapter, agent_caller: true)

    run_format([target], ctx)

    assert_empty @adapter.calls, "the read-only external grant is checked BEFORE the formatter runs"
    assert_equal ORIGINAL, File.binread(target)
    refute ctx.buffer_manager.dirty?
    assert_includes ctx.out.string, "Security Error"
  end

  def test_human_format_path_unchanged
    target = contained_file
    ctx = FormatCtx.new(buffer_manager: manager, guard: @guard, adapter: @adapter, agent_caller: false)

    run_format([target], ctx)

    assert_equal [target], @adapter.calls, "the human path keeps the legacy direct behavior"
    assert_equal FORMATTED, File.binread(target)
  end
end
