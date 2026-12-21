# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "tmpdir"

# Issue #1084: truncated content shown to the model carries an in-band
# pointer to a full, redacted copy in rubik://storage. The seam is nil-safe —
# with no store wired every output stays byte-identical — so existing
# truncation contracts (and their tests) keep holding.
class TestFullTextPointer < Minitest::Test
  BIG = "line of tool output\n" * 1_000
  SECRET = "sk-abcdefghijklmnopqrstuvwxyz0123456789"

  def setup
    @temp_dir = Dir.mktmpdir("rubik-full-text-pointer-")
    @store = Rubik::Storage::Store.new(root: File.join(@temp_dir, "store"), project: "pointer-test")
  end

  def teardown
    remove_temp_dir(@temp_dir)
  end

  def trunc(text, truncated: true)
    { text: text, truncated: truncated }
  end

  def test_attach_persists_redacted_full_text_and_returns_recovery_uri
    full_text = "public header\napi_key=supersecret-1234567890\n#{SECRET}\n" + ("body line\n" * 40)
    pointer = Rubik::Tools::FullTextPointer.attach(store: @store, full_text: full_text, trunc: trunc("preview"), title: "tool output: probe")

    assert_includes pointer, "rubik://storage/pointer-test/note/"
    assert_includes pointer, "[Rubik] Full text:"
    assert_includes pointer, "read_file(path: ...)"

    id = pointer.match(%r{rubik://storage/pointer-test/note/(\S+)})[1]
    stored = @store.get(type: "note", id: id)
    assert_equal Rubik::Security::Redactor.redact(full_text), stored["body"]
    refute_includes stored["body"], SECRET, "the raw secret must never be persisted"
    refute_includes stored["body"], "supersecret-1234567890"
    assert_equal ["truncated-full-text"], stored["tags"]
  end

  def test_attach_is_nil_without_a_store_or_without_truncation
    assert_nil Rubik::Tools::FullTextPointer.attach(store: nil, full_text: "x", trunc: trunc("x"), title: "t")
    assert_nil Rubik::Tools::FullTextPointer.attach(store: @store, full_text: "x", trunc: trunc("x", truncated: false), title: "t")
  end

  def test_attach_is_a_noop_when_full_text_already_carries_a_pointer
    pointer_bearing = "header\n#{Rubik::Tools::FullTextPointer::MARKER} rubik://storage/pointer-test/note/note.1.abc\n"
    notes_before = @store.list(type: "note").size

    result = Rubik::Tools::FullTextPointer.attach(store: @store, full_text: pointer_bearing, trunc: trunc("preview"), title: "t")

    assert_nil result
    assert_equal notes_before, @store.list(type: "note").size, "pointer-bearing full text must not create a nested note"
  end

  def test_normalize_then_compact_keeps_one_pointer_and_the_original_full_copy
    full_text = "public header\napi_key=supersecret-1234567890\n#{SECRET}\n" + ("body line\n" * 1_000)
    normalized = Rubik::Tools::ResultNormalizer.normalize(full_text, tool_name: "probe", store: @store)

    assert normalized.truncated
    assert_equal 1, normalized.output.scan(Rubik::Tools::FullTextPointer::MARKER).size

    history = [
      { role: "system", content: "System" },
      { role: "user", content: "Run analysis" },
      { role: "assistant", content: "Calling", tool_calls: [{ "id" => "c1", "name" => "probe" }] },
      { role: "tool", tool_call_id: "c1", content: normalized.output },
      { role: "assistant", content: "Done" }
    ]
    config = { "compaction_strategy" => "prune_tool_results", "tool_result_prune_chars" => 200, "preserve_first_n" => 2, "preserve_last_n" => 1 }

    compacted = Rubik::Prompt::ContextCompactor.compact_history(
      history, context_limit: 1_000, max_output_tokens: 0, safety_margin: 0, config: config, force: true, store: @store
    )

    tool_row = compacted.find { |m| m[:role] == "tool" }

    assert tool_row, "the intermediate tool row must survive pruning"
    assert_equal 1, tool_row[:content].scan(Rubik::Tools::FullTextPointer::MARKER).size, "compaction must not append a second pointer"
    assert_equal normalized.output, tool_row[:content], "an already-pointered row must be left intact"

    notes = @store.list(type: "note")

    assert_equal 1, notes.size, "compaction must not create a second note"
    note = @store.get(type: "note", id: notes.first.id)

    assert_equal Rubik::Security::Redactor.redact(full_text), note["body"], "the full copy must be the original redacted text, not the truncated window"
    refute_includes note["body"], Rubik::Tools::FullTextPointer::MARKER
  end

  def test_attach_swallows_store_failures_and_logs_a_warning
    broken = Object.new
    broken.define_singleton_method(:put) { |**_kwargs| raise "disk exploded" }
    warns = []
    result = nil
    Rubik::Log.stub(:warn, ->(*args) { warns << args }) do
      result = Rubik::Tools::FullTextPointer.attach(store: broken, full_text: "x", trunc: trunc("x"), title: "t")
    end

    assert_nil result
    assert(warns.any? { |(_channel, msg)| msg.include?("full-text pointer not saved") }, "a store failure must be reported, not swallowed silently")
  end

  def test_root_plane_result_carrier_carries_pointer_and_preserves_fields
    carrier = Rubik::Tools::Result.new(tool_name: "gen", status: :ok, output: BIG, exit_code: 0, duration_ms: 1, metadata: { "k" => "v" })
    result = Rubik::Tools::ResultNormalizer.normalize(carrier, tool_name: "probe", call_id: "call-9", duration_ms: 7.5, store: @store)

    assert_includes result.output, "[Rubik] Full text:"
    assert_equal :ok, result.status
    assert_equal "call-9", result.call_id
    assert_equal({ "k" => "v" }, result.metadata)
    assert_equal 0, result.exit_code
    assert result.truncated
  end

  def test_subagent_plane_plain_string_carrier_carries_pointer
    result = Rubik::Tools::ResultNormalizer.normalize(BIG, tool_name: "probe", store: @store)

    assert_includes result.output, "[Rubik] Full text:"
    assert_includes result.output, "rubik://storage/pointer-test/note/"
    assert result.truncated
  end

  def test_without_a_store_normalization_stays_byte_identical_to_truncation
    oracle = Rubik::Tools::Truncator.truncate(BIG)
    result = Rubik::Tools::ResultNormalizer.normalize(BIG, tool_name: "probe")

    assert_equal oracle[:text], result.output
    refute_includes result.output, "[Rubik] Full text:"
    assert_includes result.output, "Truncated:"
  end

  def test_compacted_tool_result_carries_an_in_band_pointer
    large_tool_output = "tool payload line\n" * 400
    history = [
      { role: "system", content: "System" },
      { role: "user", content: "Run analysis" },
      { role: "assistant", content: "Calling", tool_calls: [{ "id" => "c1", "name" => "probe" }] },
      { role: "tool", tool_call_id: "c1", content: large_tool_output },
      { role: "assistant", content: "Done" }
    ]
    config = { "compaction_strategy" => "prune_tool_results", "tool_result_prune_chars" => 200, "preserve_first_n" => 2, "preserve_last_n" => 1 }

    compacted = Rubik::Prompt::ContextCompactor.compact_history(
      history, context_limit: 1_000, max_output_tokens: 0, safety_margin: 0, config: config, force: true, store: @store
    )

    tool_row = compacted.find { |m| m[:role] == "tool" }
    assert tool_row, "the intermediate tool row must survive pruning"
    assert_includes tool_row[:content], "[Rubik] Full text:"
    assert_includes tool_row[:content], "rubik://storage/pointer-test/note/"
  end

  def test_bang_command_echo_carries_pointer_when_store_is_wired
    output = StringIO.new
    config = Rubik::Config.new(root_dir: @temp_dir, home_dir: File.join(@temp_dir, "home"))
    shell = Rubik::REPL::Shell.new(config: config, output: output, root_dir: @temp_dir)

    context = Rubik::Runtime::Context.new
    context.provide(Rubik::Coeffects::STORAGE_STORE, @store)
    runtime_manager = Object.new
    runtime_manager.define_singleton_method(:context) { context }
    runtime_manager.define_singleton_method(:dispose!) { nil }
    shell.instance_variable_set(:@runtime_manager, runtime_manager)

    shell.register_command("echobig", description: "echo a large payload") do |_args, ctx|
      ctx.out.print("echo line\n" * 2_000)
    end
    shell.execute_input("!echobig")

    assistant = shell.conversation_history.last
    assert_equal "assistant", assistant[:role]
    assert_includes assistant[:content], "[Rubik] Full text:"
    assert_includes assistant[:content], "rubik://storage/pointer-test/note/"
  ensure
    shell&.stop
  end
end
