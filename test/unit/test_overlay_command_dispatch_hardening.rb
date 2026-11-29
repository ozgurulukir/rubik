# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"

# Overlay commands decide between a raw operator-trusted shell and a sealed
# context. That decision must be syntactic, not a substring match, and a
# variadic handler must never be mistaken for the explicit 3-arity escape
# hatch (issues #690 and #691).
class CapturingDispatchShell
  attr_reader :commands, :output

  def initialize(output = StringIO.new)
    @commands = {}
    @output = output
  end

  def register_command(name, description: nil, **_opts, &handler)
    @commands[name.to_s.downcase.delete_prefix("!")] = { handler: handler, description: description }
    true
  end

  def shell_tag
    "capturing-shell"
  end
end

DispatchCtx = Struct.new(:out)

class TestOverlayCommandDispatchHardening < Minitest::Test
  def setup
    @temp_dir = Dir.mktmpdir("rubik_overlay_dispatch")
    @storage = Rubik::Runtime::OverlayStorage.new(root_dir: @temp_dir, home_dir: @temp_dir)
    @shell = CapturingDispatchShell.new
  end

  def teardown
    remove_temp_dir(@temp_dir)
  end

  def dispatch_ctx
    @dispatch_ctx ||= DispatchCtx.new(StringIO.new)
  end

  def handler_for(name)
    entry = @shell.commands.fetch(name)
    entry[:handler]
  end

  def test_bare_body_containing_proc_word_loads_and_keeps_sealed_output
    result = @storage.save_command("proc_word", 'output.puts "processing dependencies..."', scope: :project)
    assert result[:ok], result[:error]

    loaded = @storage.load_all(@shell)
    assert_includes loaded, "proc_word"

    handler_for("proc_word").call([], dispatch_ctx)
    assert_includes dispatch_ctx.out.string, "processing dependencies..."
  end

  def test_variadic_handler_receives_sealed_context_not_raw_shell
    result = @storage.save_command("splat_cmd", "->(args, ctx, *rest) { ctx.out.puts ctx.class.name }", scope: :project)
    assert result[:ok], result[:error]
    assert_includes @storage.load_all(@shell), "splat_cmd"

    handler_for("splat_cmd").call([], dispatch_ctx)

    assert_includes dispatch_ctx.out.string, "SynthesizedCommandContext"
  end

  def test_explicit_three_arity_handler_keeps_raw_shell_escape_hatch
    result = @storage.save_command("raw_cmd", "->(args, out, shell) { out.puts shell.shell_tag }", scope: :project)
    assert result[:ok], result[:error]
    assert_includes @storage.load_all(@shell), "raw_cmd"

    handler_for("raw_cmd").call([], dispatch_ctx)

    assert_includes dispatch_ctx.out.string, "capturing-shell"
  end
end
