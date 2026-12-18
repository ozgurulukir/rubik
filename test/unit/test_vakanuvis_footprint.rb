# frozen_string_literal: true

require_relative "../test_helper"
require "delegate"
require "digest"

# Issue #1044: the compile-footprint was recomputed from every record on every
# flush tick, turning a long session into O(n²) store reads. These tests pin
# the incremental cache to the original full-scan output byte-for-byte and
# assert that only changed rows are re-read.
class TestVakanuvisFootprint < Minitest::Test
  FP = Rubik::Storage::Vakanuvis::DistillGate::Footprint
  ANNAL_TAGS = Rubik::Storage::Vakanuvis::Vocabulary::ANNAL_TAGS
  TRIM_MARKER = Rubik::Storage::Vakanuvis::AnnalWriter::TRIM_MARKER

  class CountingStore < SimpleDelegator
    attr_reader :get_calls

    def initialize(store)
      super
      @get_calls = 0
    end

    def get(**kwargs)
      @get_calls += 1
      super
    end
  end

  def setup
    @root = Dir.mktmpdir("rubik_vakanuvis_footprint")
    @store = Rubik::Storage::Store.new(root: @root, project: "footprint")
  end

  def teardown
    FileUtils.remove_entry(@root) if @root && Dir.exist?(@root)
  end

  def test_incremental_footprint_matches_full_scan_byte_for_byte
    seed_records
    assert_equal reference_footprint(@store), FP.new.compute(@store),
                 "the cache must not change the dirty-mark input (digest replay determinism)"
  end

  def test_clean_recompute_re_reads_nothing_and_one_write_costs_one_get
    counting = CountingStore.new(@store)
    tracker = FP.new
    seed_records(counting)
    tracker.compute(counting)
    baseline = counting.get_calls
    assert_operator baseline, :>=, 1

    tracker.compute(counting)
    assert_equal baseline, counting.get_calls, "an unchanged session must not re-read any record"

    counting.put(type: "memory", title: "fresh card", body: "a durable lesson")
    tracker.compute(counting)
    assert_equal baseline + 1, counting.get_calls, "only the changed row is re-read"
  end

  def test_long_session_scales_linearly_not_quadratically
    counting = CountingStore.new(@store)
    tracker = FP.new
    tracker.compute(counting) # empty seed
    baseline = counting.get_calls

    30.times do |i|
      counting.put(type: "note", title: "annal #{i}", body: "- [#{i}] turn (event=turn.#{i}.x)")
      tracker.compute(counting)
    end

    extra = counting.get_calls - baseline
    assert_operator extra, :<=, 60,
                    "one changed row per tick means O(n) re-reads (30), not O(n²) (~465)"
  end

  def test_annal_dedup_ignores_mid_line_markers_and_keeps_suffix_semantics
    ref = "annal.session.dedup"
    first = "- [1] turn 1 kind=text prompt=see (event=decoy) (event=turn.1.text)"
    @store.put(type: "note", title: "annal", body: first, tags: ANNAL_TAGS, ref: ref)

    # Same trailing key with different free text must be deduplicated; a line
    # whose ONLY "(event=...)" is mid-line must still be appended (the key is
    # the suffix, never a substring scan).
    lines = [["turn.1.text", "- [2] turn 1 kind=text prompt=changed (event=turn.1.text)"],
             ["turn.2.text", "- [3] turn 2 kind=text prompt=see (event=turn.2.text) trailing"]]
    Rubik::Storage::Vakanuvis::AnnalWriter.append(@store, ref: ref, title: "annal", lines: lines)

    body = @store.get(type: "note", id: ref)["body"]
    assert_includes body, "(event=turn.2.text) trailing"
    refute_includes body, "prompt=changed", "a settled trailing key must suppress the redelivery"
    assert_equal 2, body.lines.size
  end

  private

  def seed_records(store = @store)
    12.times do |i|
      store.put(type: "memory", title: "card #{i}", body: "durable lesson #{i}")
      store.put(type: "wiki", title: "page #{i}", body: "compiled page #{i}")
      store.put(type: "note", title: "annal #{i}",
                body: "- [#{i}] turn #{i} kind=text prompt=p (event=turn.#{i}.text)\n" \
                      "- [#{i}] subagent s#{i} role=Coder state=completed (event=subagent.s#{i}.completed)",
                tags: ANNAL_TAGS)
    end
  end

  # The pre-optimization Gate#footprint, verbatim, as the byte-level oracle.
  def reference_footprint(store)
    ["memory", "wiki", "note"].flat_map do |type|
      store.list(type: type).sort_by(&:id).map do |summary|
        record = store.get(type: type, id: summary.id)
        next [type, summary.id, nil] unless record

        hash = record["hash"]
        if type == "note" && (ANNAL_TAGS - Array(record["tags"])).empty?
          body = record["body"].to_s.lines.grep_v(/\A- \[\d+\] turn .*\(event=turn\.\d+\.[^)]*\)\s*\z/)
                               .reject { |line| line.strip == TRIM_MARKER }.join.rstrip
          hash = Digest::SHA256.hexdigest([record["title"], body, record["tags"], record["links"]].to_json)
        end
        [type, summary.id, hash, record["status"]]
      end
    end
  end
end
