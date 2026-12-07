# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../../lib/rubik/security/classifier/database"
require_relative "../../lib/rubik/security/classifier/matcher"
require_relative "../../lib/rubik/security/classifier/models"

# These binaries are genuinely safe but were absent from the classifier
# database, so every invocation fell to UNKNOWN and was fail-closed blocked.
# These tests pin that each one now resolves to its intended classification
# instead of the UNKNOWN fallback (see the safe-tools rule additions).
class TestCommandClassifierSafeTools < Minitest::Test
  Database = Rubik::Security::Classifier::CommandDatabase
  Matcher = Rubik::Security::Classifier::Matcher
  CommandInvocation = Rubik::Security::Classifier::CommandInvocation

  # binary => expected classification for a plain, read-only invocation
  READONLY_TOOLS = ["uuidgen", "base64", "xxd", "od", "tree", "fd", "lsof"].freeze

  def setup
    @db = Database.new
  end

  def classify(argv)
    warns = []
    Matcher.match_command(CommandInvocation.new(argv: argv), @db, warns)
  end

  def test_tools_are_present_in_database
    (READONLY_TOOLS + ["mktemp"]).each do |name|
      refute_nil @db[name], "CommandDatabase must define a rule for #{name}"
    end
  end

  def test_readonly_tools_no_longer_fall_to_unknown
    READONLY_TOOLS.each do |name|
      refute_nil @db[name], "#{name} must have a rule file"

      result = classify([name])
      refute_equal :unknown, result.classification,
                   "#{name} must not fall back to UNKNOWN (fail-closed block)"
      assert_equal :readonly, result.classification, "#{name} should be READONLY"
    end
  end

  def test_mktemp_is_local_effects
    refute_equal :unknown, classify(["mktemp"]).classification,
                 "mktemp must not fall back to UNKNOWN (fail-closed block)"
    assert_equal :local_effects, classify(["mktemp"]).classification
    assert_equal :local_effects, classify(["mktemp", "-d"]).classification,
                 "mktemp -d still creates a directory"
  end

  def test_representative_option_invocations_stay_non_unknown
    cases = {
      "uuidgen -r" => :readonly,
      "uuidgen -n 5" => :readonly,
      "base64 -d archive.b64" => :readonly,
      "base64 -w 0 archive.bin" => :readonly,
      "xxd -l 16 dump.bin" => :readonly,
      # -r reads hex back into binary on stdout (boolean flag, does not take a value)
      "xxd -r dump.hex" => :readonly,
      "xxd -r -p dump.hex" => :readonly,
      "od -An -t x1 dump.bin" => :readonly,
      "mktemp -p /tmp -t foo.XXXX" => :local_effects,
      "tree -L 2" => :readonly,
      "tree -I node_modules ." => :readonly,
      "fd -e rb" => :readonly,
      "fd -t f -d 2 src" => :readonly,
      "fd -E vendor --base-directory src" => :readonly,
      "lsof -p 1234" => :readonly,
      "lsof -t -i :8080" => :readonly,
      "lsof +D /tmp" => :readonly
    }

    cases.each do |cmdline, expected|
      result = classify(cmdline.split)
      refute_equal :unknown, result.classification,
                   "#{cmdline} must not fall back to UNKNOWN (fail-closed block)"
      assert_equal expected, result.classification, "#{cmdline} classification"
    end
  end

  def test_output_flags_are_modeled_as_local_effects
    # -o/--output writes to a file, so it must not stay READONLY.
    assert_equal :local_effects, classify(["base64", "-o", "out.b64", "in.txt"]).classification
    assert_equal :local_effects, classify(["base64", "--output", "out.b64", "in.txt"]).classification
    assert_equal :local_effects, classify(["tree", "-o", "out.txt"]).classification
    assert_equal :local_effects, classify(["uuidgen", "-o", "out.uuid"]).classification
  end

  def test_fd_exec_delegates_like_find_exec
    # `fd -x/-X` runs an arbitrary command, mirroring find's -exec treatment:
    # the inner command is classified and elevates the outer result.
    assert_equal :readonly, classify(["fd", "-x", "echo", "{}"]).classification
    refute_equal :readonly, classify(["fd", "-x", "rm", "-rf", "{}"]).classification
    refute_equal :readonly, classify(["fd", "-X", "rm", "{}"]).classification
  end

  def test_fdfind_alias_resolves_to_fd
    assert_equal :readonly, classify(["fdfind", "-e", "rb"]).classification
    refute_equal :unknown, classify(["fdfind"]).classification,
                 "fdfind (Debian alias of fd) must not fall back to UNKNOWN"
  end
end
