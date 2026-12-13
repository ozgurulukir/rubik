# frozen_string_literal: true

require_relative "../test_helper"

# Structural drift guard for OPERATOR_ONLY_CONFIG_PREFIXES (issue #808).
#
# A prefix that protects nothing is invisible protection: when every key under
# a prefix also lacks a Schema::DEFINITIONS entry, a future refactor can drop
# the prefix line and silently make an undeclared key agent-writable with no
# test failing. The literal issue ask — PREFIXES ⊆ keys(DEFINITIONS) — is
# infeasible today because several protected domains (test.*, linter.*,
# adapter.*, network.*, providers.*, models.*, model.*) are consumed at
# runtime but deliberately not typed (open registries / plugin namespaces /
# untyped sections like adapters and providers), so the guard asserts the
# strongest feasible invariant instead:
#
#   1. an exact-key entry (no trailing dot) MUST have a DEFINITIONS entry;
#   2. a subtree/domain prefix (trailing dot) MUST have at least one
#      DEFINITIONS key under it, OR sit on the allowlist below;
#   3. every allowlisted domain MUST have zero definitions — the moment
#      someone types a key under an allowlisted domain, this test fails and
#      the domain must be removed from the allowlist (and from then on it is
#      covered by assertion 2 on its own).
class TestConfigOperatorOnlyStructural < Minitest::Test
  PREFIXES = Rubik::Config::DeepOps::OPERATOR_ONLY_CONFIG_PREFIXES
  DEFINITIONS = Rubik::Config::Schema::DEFINITIONS

  # Protected domains with no typed key yet. The ONLY sanctioned escape from
  # assertion 2; each entry carries its justification for staying untyped.
  # Adding a DEFINITIONS entry under any of these domains FAILS
  # test_allowlisted_domains_have_no_definitions_until_typed — remove the
  # domain here when you type its first key.
  ALLOWLISTED_DOMAINS = {
    # test.* — asserted via the runtime gate (run_tests timeout/runner
    # overrides); the domain is an open per-language runner map, not typed.
    "test." => "runtime-gated; open per-language runner map, not yet typed",
    # linter.* — consumed by external lint integrations, no boot-time typing.
    "linter." => "no in-repo consumer of typed linter keys yet",
    # adapter.* — plugin/extensible adapter registry (open namespace).
    "adapter." => "open adapter registry namespace, not typeable",
    # network.* — retired domain: network.allow is deprecated in favor of
    # sandbox.allow_network; the prefix only guards stale keys.
    "network." => "retired domain (network.allow deprecation), guard-only",
    # providers.* left the allowlist with issue #886: providers.*.dialect
    # and providers.*.capabilities are typed (wildcard specs), so
    # assertion 2 covers the domain directly; the rest of the namespace
    # stays open and SecretPolicy-guarded at runtime.
    # models.* — open per-role model spec map (providers carry credentials).
    "models." => "open per-role model spec namespace, not yet typed",
    # model.* — legacy single-model section (provider/name/endpoint free-form).
    "model." => "legacy free-form model section, not yet typed"
  }.freeze

  def test_exact_key_prefixes_have_schema_definitions
    missing = PREFIXES.reject { |p| p.end_with?(".") || DEFINITIONS.key?(p) }

    assert_empty missing,
                 "operator-only exact keys without a schema definition are undiscoverable in '!config list' " \
                 "and untyped at the write boundary: #{missing.join(', ')}"
  end

  def test_subtree_and_domain_prefixes_cover_at_least_one_definition
    uncovered = PREFIXES.select do |p|
      p.end_with?(".") && DEFINITIONS.keys.none? { |k| k.start_with?(p) } && !ALLOWLISTED_DOMAINS.key?(p)
    end

    assert_empty uncovered,
                 "operator-only prefixes that cover zero definitions protect nothing typeable; " \
                 "define a key under them or add a justified allowlist entry: #{uncovered.join(', ')}"
  end

  def test_allowlisted_domains_have_no_definitions_until_typed
    premature = ALLOWLISTED_DOMAINS.keys.select do |domain|
      DEFINITIONS.keys.any? { |k| k.start_with?(domain) }
    end

    assert_empty premature,
                 "these allowlisted operator-only domains now have schema definitions — remove them from " \
                 "ALLOWLISTED_DOMAINS in this test so assertion 2 covers them directly: #{premature_detail(premature)}"
  end

  def test_allowlist_covers_exactly_the_verified_zero_definition_domains
    assert_equal ["test.", "linter.", "adapter.", "network.", "models.", "model."],
                 ALLOWLISTED_DOMAINS.keys,
                 "the allowlist is frozen to the verified zero-definition domains; " \
                 "re-verify against Schema::DEFINITIONS before changing it"
  end

  def test_every_prefix_is_either_exact_or_a_dotted_domain
    malformed = PREFIXES.reject { |p| p.end_with?(".") || p.include?(".") }

    assert_empty malformed,
                 "a bare top-level prefix protects the whole section root; write it as a dotted domain " \
                 "or as the exact protected key: #{malformed.join(', ')}"
  end

  private

  def premature_detail(keys)
    keys.map { |k| "#{k} (#{ALLOWLISTED_DOMAINS[k]})" }.join(", ")
  end
end
