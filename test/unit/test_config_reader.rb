# frozen_string_literal: true

require_relative "../test_helper"

class TestConfigReader < Minitest::Test
  def test_get_reads_config_instances_hashes_and_nil
    cfg = Rubik::Config.new
    cfg.set("subagents.max_depth", 3)

    assert_equal 3, Rubik::Config.get(cfg, "subagents.max_depth", 2)
    assert_equal 2, Rubik::Config.get(cfg, "subagents.missing", 2)

    flat = { "subagents.max_depth" => 4 }
    assert_equal 4, Rubik::Config.get(flat, "subagents.max_depth", 2)
    assert_equal 2, Rubik::Config.get(flat, "subagents.missing", 2)

    nested = { "subagents" => { "max_depth" => 5 } }
    assert_equal 5, Rubik::Config.get(nested, "subagents.max_depth", 2)

    assert_equal 2, Rubik::Config.get(nil, "subagents.max_depth", 2),
                 "an unset config reads as the default"
  end

  def test_get_passes_false_through_and_folds_nil_to_the_default
    assert_equal false, Rubik::Config.get({ "k" => false }, "k", true),
                 "false is a present value, not a missing one"
    assert_equal 7, Rubik::Config.get({ "k" => nil }, "k", 7)
    assert_equal 7, Rubik::Config.get({ "other" => 1 }, "k", 7)
  end

  def test_get_int_coerces_with_lenient_legacy_semantics
    assert_equal 4, Rubik::Config.get_int({ "n" => "4" }, "n", 1)
    assert_equal 3, Rubik::Config.get_int({ "n" => 3.7 }, "n", 1)
    assert_equal 0, Rubik::Config.get_int({ "n" => "abc" }, "n", 1)
    assert_equal 1, Rubik::Config.get_int({ "n" => false }, "n", 1),
                 "false is not an integer; the default replaces it (legacy || semantics)"
    assert_equal 2, Rubik::Config.get_int({}, "n", 2)
    assert_equal 2, Rubik::Config.get_int(nil, "n", 2)
  end

  def test_get_int_reads_config_instances_through_the_dotted_key
    cfg = Rubik::Config.new
    cfg.set("subagents.max_concurrency", 6)

    assert_equal 6, Rubik::Config.get_int(cfg, "subagents.max_concurrency", 10)
    assert_equal 10, Rubik::Config.get_int(cfg, "subagents.missing", 10)
  end
end
