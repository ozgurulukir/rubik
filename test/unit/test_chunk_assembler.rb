# frozen_string_literal: true

require_relative "../test_helper"
require "rubik/llm/chunk_assembler"
require "rubik/llm/provider"

# Plan 61 D-4/D-10: chunk assembly is shared by the live stream manager and
# the BaseProvider#complete batch fallback — both paths must produce
# identical text, tool_calls and usage, and malformed tool-call arguments
# must surface as diagnostics instead of vanishing.
class TestChunkAssembler < Minitest::Test
  def test_text_and_usage_assembly
    chunks = [
      Rubik::LLM::Chunk.new(text_delta: "Hello "),
      Rubik::LLM::Chunk.new(text_delta: "world"),
      Rubik::LLM::Chunk.new(usage: { input_tokens: 7, output_tokens: 3 }, done: true)
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks, streamed: true)
    assert_equal "Hello world", res.text
    assert_equal({ input_tokens: 7, output_tokens: 3 }, res.usage)
    assert_empty res.tool_calls
    assert_equal true, res.streamed
  end

  def test_arguments_delta_accumulation
    chunks = [
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "t1", "name" => "write_file", "arguments_delta" => '{"pat' }),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "arguments_delta" => 'h": "a.rb"}' })
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks)
    assert_equal 1, res.tool_calls.size
    assert_equal "write_file", res.tool_calls[0]["tool"]
    assert_equal({ "path" => "a.rb" }, res.tool_calls[0]["args"])
  end

  def test_wholesale_args_delta_ollama_style
    chunks = [
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "t9", "name" => "finish", "args" => { "message" => "done" } })
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks)
    assert_equal 1, res.tool_calls.size
    assert_equal({ "message" => "done" }, res.tool_calls[0]["args"])
    assert_equal "t9", res.tool_calls[0]["id"]
  end

  def test_malformed_args_json_fires_diagnostic_callback
    received = []
    chunks = [
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "t2", "name" => "run_tests", "arguments_delta" => '{"trunc' })
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks, on_malformed_args: ->(tool, frag) { received << [tool, frag] })
    assert_equal [["run_tests", '{"trunc']], received
    assert_equal({}, res.tool_calls[0]["args"])
    # Issue #55 3.4: the degrade also carries the rejected payload so the
    # executor can echo it back to the model in the error row.
    assert_equal '{"trunc', res.tool_calls[0]["malformed_args"]
  end

  # Plan 85 / InternLM: lmdeploy streaming aynı index'i yeni bir call için
  # yeniden kullanabilir (aynı index, farklı id). Eski davranış arguments'ları
  # tek args_json'e karıştırıp bozuk JSON üretiyordu; farklı id → ayrı slot.
  # Issue #878: split artık yalnızca split_on_new_id: true iken (lmdeploy/
  # InternLM capability'si) açılır; varsayılan merge'dir (bkz. rotation testi).
  def test_same_index_new_call_id_splits_into_two_calls
    chunks = [
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "tA", "name" => "list_files", "arguments_delta" => '{"path":"."}' }),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "tB", "name" => "read_file",   "arguments_delta" => '{"path":"a.rb"' }),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "tB",                          "arguments_delta" => ',"line":10}' })
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks, split_on_new_id: true)
    assert_equal 2, res.tool_calls.size
    assert_equal "list_files", res.tool_calls[0]["tool"]
    assert_equal "read_file", res.tool_calls[1]["tool"]
    # arguments karışmamalı: tB iki delta ile birleşir, tA ayrı kalır.
    assert_equal({ "path" => "." }, res.tool_calls[0]["args"])
    assert_equal({ "path" => "a.rb", "line" => 10 }, res.tool_calls[1]["args"])
  end

  # Issue #876: çoğu OpenAI-compatible stream aynı index'te kalan call'ın
  # id'sini döndürür (rotation). Varsayılan (split_on_new_id: false) ile aynı
  # index + dönen id TEK call'a birleşir: ilk id kazanır, arguments parçaları
  # arka arkaya eklenir ve geçerli JSON'a parse olur. Aynı chunk'lar
  # split_on_new_id: true ile iki call verir (iki polarite de pinli).
  def test_rotated_id_same_index_merges_by_default_and_splits_when_opted_in
    chunks = [
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "r1", "name" => "read_file", "arguments_delta" => '{"path":' }),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "r2", "name" => "read_file", "arguments_delta" => '"a.rb",' }),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "r2", "arguments_delta" => '"line":10}' })
    ]

    merged = Rubik::LLM::ChunkAssembler.build(chunks)
    assert_equal 1, merged.tool_calls.size
    assert_equal "r1", merged.tool_calls[0]["id"], "first id wins on rotation merge"
    assert_equal "read_file", merged.tool_calls[0]["tool"]
    assert_equal({ "path" => "a.rb", "line" => 10 }, merged.tool_calls[0]["args"])

    split = Rubik::LLM::ChunkAssembler.build(chunks, split_on_new_id: true)
    assert_equal 2, split.tool_calls.size
    assert_equal "r1", split.tool_calls[0]["id"]
    assert_equal "r2", split.tool_calls[1]["id"]
  end

  # Issue #881: under the default merge polarity a likely second same-index
  # call (changed id + different tool, or fresh "{" after complete args, or a
  # wholesale args overwrite) fires the diagnostic once; dispatch still
  # merges (first id/tool win) and the split path stays silent.
  def test_suspected_second_call_diagnostic_fires_once_under_merge
    events = []
    on_second = ->(tool, fragment) { events << [tool, fragment] }
    chunks = [
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "a1", "name" => "read_file", "arguments_delta" => '{"a":1}' }),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "b2", "name" => "write_file", "arguments_delta" => '{"b":2}' }),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "b2", "name" => "write_file", "args" => { "b" => 3 } })
    ]

    merged = Rubik::LLM::ChunkAssembler.build(chunks, on_suspected_second_call: on_second)
    assert_equal 1, merged.tool_calls.size
    assert_equal "a1", merged.tool_calls[0]["id"], "merge keeps the first call id (observability only)"
    assert_equal "read_file", merged.tool_calls[0]["tool"]
    assert_equal 1, events.size, "diagnostic fires once per slot, got #{events.inspect}"
    assert_equal "read_file", events[0][0]

    events.clear
    split = Rubik::LLM::ChunkAssembler.build(chunks, split_on_new_id: true, on_suspected_second_call: on_second)
    assert_equal 2, split.tool_calls.size
    assert_empty events, "the opt-in split path must not fire the merge diagnostic"
  end

  def test_legit_rotation_merge_stays_silent
    events = []
    chunks = [
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "r1", "name" => "read_file", "arguments_delta" => '{"path":' }),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "r2", "name" => "read_file", "arguments_delta" => '"a.rb"}' })
    ]

    merged = Rubik::LLM::ChunkAssembler.build(chunks, on_suspected_second_call: ->(t, f) { events << [t, f] })
    assert_equal({ "path" => "a.rb" }, merged.tool_calls[0]["args"])
    assert_empty events
  end

  # Issue #1125: default warn log redacts secrets before truncating at 200 chars.
  def test_suspected_second_call_log_redacts_secrets_before_truncating
    secret = "sk-ant-secretvalue1234567890abcdefghij"
    padding = "x" * 165
    chunks = [
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "a1", "name" => "read_file", "arguments_delta" => '{"a":1}' }),
      Rubik::LLM::Chunk.new(
        tool_use_delta: {
          "index" => 0, "id" => "b2", "name" => "write_file",
          "arguments_delta" => "{\"note\":\"#{padding}\",\"api_key\":\"#{secret}\"}"
        }
      )
    ]

    warnings = []
    Rubik::Log.stub(:warn, ->(channel, msg) { warnings << [channel, msg] }) do
      Rubik::LLM::ChunkAssembler.build(chunks)
    end

    assert_equal 1, warnings.size
    msg = warnings.first.last
    refute_includes msg, "sk-ant-"
    refute_includes msg, "secretvalue"
    assert_includes msg, "***MASKED***"
  end

  # Issue #878 edge: BaseProvider#complete, predicate'i Assembler'a taşır.
  # Adsız/generic provider dönen id'yi birleştirir (1 call); adı "internlm"
  # ya da "lmdeploy" olan provider aynı index'i yeni call sayıp böler (2 call).
  def test_base_provider_complete_merges_rotated_ids_unless_internlm_or_lmdeploy
    rotating_chunks = lambda do
      [
        Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "r1", "name" => "read_file", "arguments_delta" => '{"path":"a.rb"}' }),
        Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "r2", "name" => "read_file", "arguments_delta" => "" })
      ]
    end
    build_provider = lambda do |provider_name|
      chunks = rotating_chunks.call
      Class.new(Rubik::LLM::BaseProvider) do
        define_method(:name) { provider_name } if provider_name
        define_method(:stream_chat) do |_messages, _opts = {}, &block|
          return chunks.to_enum unless block

          chunks.each { |c| block.call(c) }
        end
      end.new
    end

    generic = build_provider.call(nil)
    refute generic.reuses_stream_index_for_new_call?
    assert_equal 1, generic.complete([{ role: "user", content: "hi" }]).tool_calls.size

    internlm = build_provider.call("internlm")
    assert internlm.reuses_stream_index_for_new_call?
    assert_equal 2, internlm.complete([{ role: "user", content: "hi" }]).tool_calls.size

    assert build_provider.call("InternLM").reuses_stream_index_for_new_call?,
           "ProviderKey.derive downcases the explicit name"

    lmdeploy = build_provider.call("lmdeploy")
    assert lmdeploy.reuses_stream_index_for_new_call?,
           "the lmdeploy server name is the other index-reusing spelling"
    assert_equal 2, lmdeploy.complete([{ role: "user", content: "hi" }]).tool_calls.size
  end

  # ID'siz başlayan call'a ID sonradan gelirse, bu yeni bir call değil aynı call'dır
  # — split'e yol açmamalı (umbrella: boş/nil id bir call'ı tanımlamaz).
  def test_late_or_missing_id_does_not_split_same_call
    chunks = [
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "name" => "list_files", "arguments_delta" => '{"path":' }), # id yok
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "tA",           "arguments_delta" => '"."' }),      # id sonradan gelir
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "",             "arguments_delta" => "}" })         # boş string id
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks)
    assert_equal 1, res.tool_calls.size
    assert_equal "list_files", res.tool_calls[0]["tool"]
    assert_equal({ "path" => "." }, res.tool_calls[0]["args"])
  end

  # Issue #885: two id-less streamed calls must both survive — nil ids
  # skip the dedupe step instead of minting random ids that can collide
  # (p≈1/9000 per pair) and silently drop the second call.
  def test_two_id_less_streamed_calls_both_survive_with_nil_ids
    chunks = [
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "name" => "read_file", "arguments_delta" => '{"path":"a.rb"}' }),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 1, "name" => "list_files", "arguments_delta" => '{"path":"."}' })
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks)
    assert_equal 2, res.tool_calls.size
    assert_equal([nil, nil], res.tool_calls.map { |tc| tc["id"] })
    assert_equal(["read_file", "list_files"], res.tool_calls.map { |tc| tc["tool"] })
  end

  # Duplicate-id guard: a gateway can emit the SAME call id at two stream
  # indexes (or via both the delta and raw channels). Two slots with one id
  # make strict Responses-style gateways reject the NEXT request ("Duplicate
  # function_call_output for call_id ... Each function_call must have exactly
  # one matching function_call_output") — first slot wins.
  def test_same_call_id_at_two_indexes_dedupes_to_one_call
    chunks = [
      Rubik::LLM::Chunk.new(raw: {
                              "message" => { "tool_calls" => [
                                { "id" => "call_dup1", "function" => { "name" => "read_file", "arguments" => '{"path":"a.rb"}' } },
                                { "id" => "call_dup1", "function" => { "name" => "read_file", "arguments" => '{"path":"a.rb"}' } }
                              ] }
                            })
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks)
    assert_equal 1, res.tool_calls.size
    assert_equal "call_dup1", res.tool_calls[0]["id"]
    assert_equal({ "path" => "a.rb" }, res.tool_calls[0]["args"])
  end

  def test_same_call_id_via_delta_and_raw_channels_dedupes_to_one_call
    events = []
    chunks = [
      Rubik::LLM::Chunk.new(
        tool_use_delta: [{ "index" => 0, "id" => "call_dup2", "name" => "grep_search", "arguments_delta" => '{"pattern":"x"}' }],
        raw: { "message" => { "tool_calls" => [{ "id" => "call_dup2", "function" => { "name" => "grep_search", "arguments" => '{"pattern":"x"}' } }] } }
      )
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks, on_suspected_second_call: ->(tool, fragment) { events << [tool, fragment] })
    assert_equal 1, res.tool_calls.size
    assert_equal "call_dup2", res.tool_calls[0]["id"]
    assert_empty events, "the same call echoed via a second channel must not fire the suspected-second-call diagnostic"
  end

  # Wire indexes are preserved on the raw path: a delta at index 2 merges
  # into the raw slot at index 2 (junk entries before it do not renumber
  # it), even with nil ids that the duplicate-id guard cannot dedupe.
  def test_raw_tool_call_at_wire_index_merges_into_delta_slot
    chunks = [
      Rubik::LLM::Chunk.new(
        tool_use_delta: [{ "index" => 2, "name" => "calc", "arguments_delta" => '{"x":1}' }]
      ),
      Rubik::LLM::Chunk.new(
        raw: { "message" => { "tool_calls" => [42, nil,
                                               { "function" => { "name" => "calc", "arguments" => '{"x":1}' } }] } }
      )
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks)
    assert_equal 1, res.tool_calls.size
    assert_equal "calc", res.tool_calls.first["tool"]
    assert_equal({ "x" => 1 }, res.tool_calls.first["args"])
  end

  # Issue #1008: an empty wholesale arguments string must not pin the slot
  # and discard later streamed argument deltas.
  def test_empty_raw_arguments_do_not_pin_streamed_argument_deltas
    chunks = [
      Rubik::LLM::Chunk.new(
        raw: { "message" => { "tool_calls" => [{ "id" => "t1", "function" => { "name" => "read_file", "arguments" => "" } }] } }
      ),
      Rubik::LLM::Chunk.new(
        tool_use_delta: [{ "index" => 0, "arguments_delta" => '{"path":' }]
      ),
      Rubik::LLM::Chunk.new(
        tool_use_delta: [{ "index" => 0, "arguments_delta" => '"a.rb"}' }]
      )
    ]

    res = Rubik::LLM::ChunkAssembler.build(chunks)

    assert_equal 1, res.tool_calls.size
    assert_equal({ "path" => "a.rb" }, res.tool_calls.first["args"],
                 "fragmented deltas must accumulate under the argument pin logic")
  end

  # Issue #1008: a raw String argument may be only the first fragment of a
  # streamed payload; it must not pin the slot before later deltas arrive.
  def test_fragmented_raw_arguments_accumulate_with_deltas
    raw = { "message" => { "tool_calls" => [{ "id" => "t3", "function" => { "name" => "read_file", "arguments" => '{"path":' } }] } }
    chunks = [
      Rubik::LLM::Chunk.new(raw: raw),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "arguments_delta" => '"a.rb"}' })
    ]

    res = Rubik::LLM::ChunkAssembler.build(chunks)

    assert_equal 1, res.tool_calls.size
    assert_equal({ "path" => "a.rb" }, res.tool_calls[0]["args"])
  end

  # Red-team B1: tool name'siz ama arguments üretilmiş yarım call, sessizce silinmek
  # yerine args içeriği metne bağlanır — böylece text boş kalmaz (empty response'tan
  # kaçınılır) ve bilgi kaybolmaz.
  def test_tool_name_missing_but_args_surfaces_in_text
    chunks = [
      Rubik::LLM::Chunk.new(raw: {
                              "message" => { "tool_calls" => [{ "id" => "x1", "function" => { "name" => nil, "arguments" => { "path" => "." } } }] }
                            })
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks)
    assert_empty res.tool_calls
    refute res.text.empty?, "yarım tool call args metne bağlanmalı (empty response önlenir)"
    assert_includes res.text, "[Incomplete tool call — arguments:"
  end

  # Red-team B2: content_block_start (Anthropic-style) yolu da aynı index üzerinde
  # farklı id geldiğinde ayrı slot açmalı — tool_use_delta ile tutarlı
  # (issue #878: split_on_new_id: true iken).
  def test_content_block_start_same_index_new_id_splits
    chunks = [
      Rubik::LLM::Chunk.new(raw: { "type" => "content_block_start", "index" => 0,
                                   "content_block" => { "type" => "tool_use", "id" => "cA", "name" => "list_files" } }),
      Rubik::LLM::Chunk.new(raw: { "type" => "content_block_start", "index" => 0,
                                   "content_block" => { "type" => "tool_use", "id" => "cB", "name" => "read_file" } })
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks, split_on_new_id: true)
    assert_equal 2, res.tool_calls.size
    assert_equal "list_files", res.tool_calls[0]["tool"]
    assert_equal "read_file", res.tool_calls[1]["tool"]
  end

  def test_empty_chunks_yield_empty_usage
    res = Rubik::LLM::ChunkAssembler.build([])
    assert_equal "", res.text
    assert_equal({}, res.usage)
    assert_empty res.tool_calls
  end

  def test_estimate_fallbacks_used_without_usage_chunk
    chunks = [Rubik::LLM::Chunk.new(text_delta: "abc")]
    res = Rubik::LLM::ChunkAssembler.build(
      chunks,
      estimate_history: -> { 42 },
      estimate_text: ->(_t) { 5 }
    )
    assert_equal({ input_tokens: 42, output_tokens: 5 }, res.usage)
  end

  # Plan 61 D-4: a stream-only custom provider routed through batch mode
  # used to lose every tool call (tool_calls: []).
  def test_base_provider_complete_fallback_preserves_tool_calls
    provider = Class.new(Rubik::LLM::BaseProvider) do
      def stream_chat(messages, opts = {}, &block)
        return to_enum(:stream_chat, messages, opts) unless block

        block.call(Rubik::LLM::Chunk.new(text_delta: "thinking..."))
        block.call(Rubik::LLM::Chunk.new(
                     tool_use_delta: { "index" => 0, "id" => "t7", "name" => "list_files", "args" => { "path" => "." } },
                     usage: { input_tokens: 11, output_tokens: 4 },
                     done: true
                   ))
      end
    end.new

    res = provider.complete([{ role: "user", content: "list" }])
    assert_equal "thinking...", res.text
    assert_equal 1, res.tool_calls.size
    assert_equal "list_files", res.tool_calls[0]["tool"]
    assert_equal({ "path" => "." }, res.tool_calls[0]["args"])
    assert_equal({ input_tokens: 11, output_tokens: 4 }, res.usage)
  end

  # ── Plan 87 E-2: golden snapshots (pinned BEFORE the incremental
  #    rewrite) + shared fixtures for the build ↔ incremental equivalence ──

  # Fixture A: text + reasoning + split tool args + usage + finish reason.
  def fixture_a_chunks
    [
      Rubik::LLM::Chunk.new(reasoning_delta: "let me "),
      Rubik::LLM::Chunk.new(reasoning_delta: "think"),
      Rubik::LLM::Chunk.new(text_delta: "Listing "),
      Rubik::LLM::Chunk.new(text_delta: "files."),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "g1", "name" => "list_files", "arguments_delta" => '{"path"' }),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "arguments_delta" => ': "."}' }),
      Rubik::LLM::Chunk.new(raw: { "choices" => [{ "finish_reason" => "tool_calls" }] }),
      Rubik::LLM::Chunk.new(usage: { input_tokens: 100, output_tokens: 20 }, done: true)
    ]
  end

  # Fixture B: composite-key slot split on the same index (Red-team B2).
  def fixture_b_chunks
    [
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "tA", "name" => "list_files", "arguments_delta" => '{"path":"."}' }),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "tB", "name" => "read_file", "arguments_delta" => '{"path":"a.rb"' }),
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "tB", "arguments_delta" => ',"line":10}' })
    ]
  end

  # Fixture C: Anthropic content_block_start + wholesale raw message args.
  def fixture_c_chunks
    [
      Rubik::LLM::Chunk.new(raw: { "type" => "content_block_start", "index" => 0,
                                   "content_block" => { "type" => "tool_use", "id" => "cA", "name" => "list_files" } }),
      Rubik::LLM::Chunk.new(raw: { "message" => { "tool_calls" => [{ "id" => "m1",
                                                                     "function" => { "name" => "run_tests", "arguments" => { "suite" => "unit" } } }] } })
    ]
  end

  # Fixture D: finish promotion — finish_reason lives in an earlier chunk
  # while the LAST non-empty raw carries none.
  def fixture_d_chunks
    [
      Rubik::LLM::Chunk.new(text_delta: "Truncated..."),
      Rubik::LLM::Chunk.new(raw: { "choices" => [{ "finish_reason" => "length" }] }),
      Rubik::LLM::Chunk.new(raw: { "model" => "test-model" }, usage: { input_tokens: 10, output_tokens: 4096 }, done: true)
    ]
  end

  # Fixture E: malformed args JSON → diagnostic callback; degenerate
  # (name-less) raw call's args append to text.
  def fixture_e_chunks
    [
      Rubik::LLM::Chunk.new(tool_use_delta: { "index" => 0, "id" => "t2", "name" => "run_tests", "arguments_delta" => '{"trunc' }),
      Rubik::LLM::Chunk.new(raw: {
                              "message" => { "tool_calls" => [{ "id" => "x1", "function" => { "name" => nil, "arguments" => { "path" => "." } } }] }
                            })
    ]
  end

  def test_golden_full_stream_shape
    res = Rubik::LLM::ChunkAssembler.build(fixture_a_chunks, streamed: true)
    assert_equal "Listing files.", res.text
    assert_equal "let me think", res.thought
    assert_equal [{ "id" => "g1", "tool" => "list_files", "args" => { "path" => "." } }], res.tool_calls
    assert_equal({ input_tokens: 100, output_tokens: 20 }, res.usage)
    assert_equal({ "choices" => [{ "finish_reason" => "tool_calls" }] }, res.raw)
    assert_equal true, res.streamed
  end

  def test_golden_composite_key_slot_split
    res = Rubik::LLM::ChunkAssembler.build(fixture_b_chunks, split_on_new_id: true)
    assert_equal [
      { "id" => "tA", "tool" => "list_files", "args" => { "path" => "." } },
      { "id" => "tB", "tool" => "read_file", "args" => { "path" => "a.rb", "line" => 10 } }
    ], res.tool_calls
    assert_equal "", res.text
    assert_nil res.thought
    assert_equal({}, res.usage)
  end

  def test_golden_raw_paths_produce_wholesale_args
    res = Rubik::LLM::ChunkAssembler.build(fixture_c_chunks, split_on_new_id: true)
    assert_equal [
      { "id" => "cA", "tool" => "list_files", "args" => {} },
      { "id" => "m1", "tool" => "run_tests", "args" => { "suite" => "unit" } }
    ], res.tool_calls
  end

  def test_golden_finish_reason_promoted_from_earlier_chunk
    res = Rubik::LLM::ChunkAssembler.build(fixture_d_chunks, streamed: false)
    assert_equal "Truncated...", res.text
    assert_equal "length", res.raw["finish_reason"], "finish_reason from the earlier chunk must be promoted onto the last raw"
    assert_equal "test-model", res.raw["model"]
    assert_equal({ input_tokens: 10, output_tokens: 4096 }, res.usage)
    assert_equal false, res.streamed
  end

  def test_golden_malformed_and_degenerate_paths
    received = []
    res = Rubik::LLM::ChunkAssembler.build(fixture_e_chunks, split_on_new_id: true, on_malformed_args: ->(tool, frag) { received << [tool, frag] })
    assert_equal [["run_tests", '{"trunc']], received
    assert_equal({}, res.tool_calls[0]["args"])
    assert_empty res.tool_calls[1..]
    assert_includes res.text, "[Incomplete tool call — arguments: {\"path\":\".\"}]"
  end

  # Plan 87 E-2 equivalence: build now delegates to the incremental
  # Chunk::Assembler (SSOT), so this comparison is structural — the
  # absolute outputs are pinned independently by the golden tests above.
  def test_incremental_assembler_matches_build_for_all_fixtures
    fixtures = {
      "A: text+reasoning+delta+usage" => fixture_a_chunks,
      "B: composite key split" => fixture_b_chunks,
      "C: raw tool paths" => fixture_c_chunks,
      "D: finish promotion" => fixture_d_chunks,
      "E: malformed+degenerate" => fixture_e_chunks
    }
    fixtures.each do |label, chunks|
      via_build = Rubik::LLM::ChunkAssembler.build(chunks, streamed: true, split_on_new_id: true)
      asm = Rubik::LLM::Chunk::Assembler.new(split_on_new_id: true)
      chunks.each { |c| asm.push(c) }
      via_incremental = asm.finish(streamed: true)

      assert_equal via_build.text, via_incremental.text, "#{label}: text"
      assert_equal via_build.thought, via_incremental.thought, "#{label}: thought"
      assert_equal via_build.tool_calls, via_incremental.tool_calls, "#{label}: tool_calls"
      assert_equal via_build.usage, via_incremental.usage, "#{label}: usage"
      assert_equal via_build.raw, via_incremental.raw, "#{label}: raw"
      assert_equal via_build.streamed, via_incremental.streamed, "#{label}: streamed"
    end
  end

  # Issue #556: Anthropic message_start carries input_tokens while
  # message_delta carries only output_tokens. Last-writer-wins dropped the
  # input count; partial usages must merge with later chunks winning per key.
  def test_partial_usage_hashes_merge_instead_of_last_writer_wins
    chunks = [
      Rubik::LLM::Chunk.new(usage: { input_tokens: 42, output_tokens: 0 }),
      Rubik::LLM::Chunk.new(usage: { output_tokens: 17 })
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks)
    assert_equal({ input_tokens: 42, output_tokens: 17 }, res.usage)
  end

  def test_partial_usage_hashes_merge_with_string_keys
    chunks = [
      Rubik::LLM::Chunk.new(usage: { "input_tokens" => 42, "output_tokens" => 0 }),
      Rubik::LLM::Chunk.new(usage: { "output_tokens" => 17 })
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks)
    assert_equal({ input_tokens: 42, output_tokens: 17 }, res.usage)
  end

  # S8: promoted_raw must not dig through a non-Hash delta/choices value
  # (String#dig does not exist) when promoting the finish reason.
  def test_finish_promotion_tolerates_non_hash_delta
    chunks = [
      Rubik::LLM::Chunk.new(raw: { "choices" => [{ "finish_reason" => "stop" }], "delta" => "weird" }),
      Rubik::LLM::Chunk.new(raw: { "model" => "test-model" }, usage: { input_tokens: 10, output_tokens: 4 }, done: true)
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks)

    assert_equal "stop", res.raw["finish_reason"]
    assert_equal "test-model", res.raw["model"]
  end

  def test_later_usage_value_wins_when_key_reappears
    chunks = [
      Rubik::LLM::Chunk.new(usage: { input_tokens: 10, output_tokens: 2 }),
      Rubik::LLM::Chunk.new(usage: { input_tokens: 12, output_tokens: 5 })
    ]
    res = Rubik::LLM::ChunkAssembler.build(chunks)
    assert_equal({ input_tokens: 12, output_tokens: 5 }, res.usage)
  end
end
