# frozen_string_literal: true

require_relative "../test_helper"

# Architectural invariant (Finding 2): the core runtime layers must never
# require back into the REPL layer. lib/rubik/repl is the composition root;
# orchestrator/runtime/tools/llm are its dependencies, not vice versa. The
# coupling tool cannot see method-level coupling, so this guard test is the
# cheap CI enforcement.
class TestArchitecturalBoundaries < Minitest::Test
  LIB = File.expand_path("../../lib/rubik", __dir__)
  TEST_DIR = File.expand_path("..", __dir__)
  REPL_DIR = File.join(LIB, "repl")
  GUARDED_DIRS = ["orchestrator", "runtime", "tools", "llm"].freeze

  def test_no_requires_from_core_dirs_back_into_repl
    violations = []

    GUARDED_DIRS.each do |dir|
      Dir.glob(File.join(LIB, dir, "**", "*.rb")).each do |file|
        File.readlines(file).each_with_index do |line, idx|
          if (m = line.match(/^\s*require_relative\s+["'](.+?)["']/))
            resolved = File.expand_path(m[1], File.dirname(file))
            violations << "#{file}:#{idx + 1}: #{line.strip}" if under_repl?(resolved)
          elsif (m = line.match(/^\s*require\s+["'](.+?)["']/))
            target = m[1]
            violations << "#{file}:#{idx + 1}: #{line.strip}" if target == "rubik/repl" || target.start_with?("rubik/repl/")
          end
        end
      end
    end

    assert_empty violations, "Core dirs must not require back into repl:\n#{violations.join("\n")}"
  end

  # Architectural invariant (review Öneri 4 — ambient root sunset): the
  # ambient globals Rubik.current_shell / Rubik.runtime_manager / Rubik.runtime
  # are in sunset. No code may READ them; the sanctioned access path is the
  # 'shell' coeffect (Rubik::Coeffects::SHELL). Writers are restricted to the
  # composition root (publish in warm_up!, identity-guarded teardown in stop).
  ALLOWED_AMBIENT_FILES = {
    "rubik.rb" => "definition (attr_accessor + deprecated Rubik.runtime bridge)",
    File.join("repl", "lifecycle.rb") => "publisher (warm_up!)",
    File.join("repl", "shell.rb") => "identity-guarded teardown (stop)"
  }.freeze

  def test_no_ambient_global_reads_outside_composition_root
    patterns = [/Rubik\.current_shell/, /Rubik\.runtime_manager/, /Rubik\.runtime\b/]
    violations = []

    Dir.glob(File.join(LIB, "**", "*.rb")).each do |file|
      rel = file.sub("#{LIB}#{File::SEPARATOR}", "")
      next if ALLOWED_AMBIENT_FILES.key?(rel)

      File.readlines(file).each_with_index do |line, idx|
        patterns.each do |pattern|
          violations << "#{file}:#{idx + 1}: #{line.strip}" if line.match?(pattern)
        end
      end
    end

    assert_empty violations,
                 "Ambient globals must not be read outside the composition root:\n#{violations.join("\n")}"
  end

  # Plan 110: the transcript storage root is dependency-injected — every test
  # Supervisor/Instance must pass root_dir: so transcripts land under a
  # per-test temp dir (mint_test_root), never the repo's real .rubik (the
  # 2026-09-27 phantom-subagent incident). Lexical scan: extract the
  # balanced-paren argument block of each Supervisor.new/Instance.new call
  # under test/ and require a root_dir: kwarg inside. Known limitation: the
  # scan cannot see through wrapper constructors (REPL::Shell,
  # Composition.build) — those must forward root_dir themselves — and a
  # pathological source layout could false-positive; fix the extractor then,
  # not the requirement.
  def test_no_test_supervisor_or_instance_without_explicit_root_dir
    violations = []

    Dir.glob(File.join(TEST_DIR, "**", "*.rb")).each do |file|
      src = File.read(file)
      idx = 0
      while (ctor = src.index(/(?:Supervisor|Instance)\.new\(/, idx))
        open_paren = src.index("(", ctor)
        depth = 0
        close = open_paren
        while close < src.length
          depth += 1 if src[close] == "("
          depth -= 1 if src[close] == ")"
          break if depth.zero?

          close += 1
        end
        line_no = src[0...ctor].count("\n") + 1
        block = src[open_paren..close]
        violations << "#{file}:#{line_no}" unless block.include?("root_dir:")
        # Presence is not enough: an explicit root_dir: Dir.pwd still writes
        # into the real workspace's .rubik — the phantom-subagent failure.
        violations << "#{file}:#{line_no}: root_dir: Dir.pwd writes into the real workspace" if block.match?(/root_dir:\s*Dir\.pwd\b/)
        idx = close + 1
      end
    end

    assert_empty violations,
                 "Every test Supervisor/Instance must pass root_dir: (mint_test_root):\n#{violations.join("\n")}"
  end

  # Architectural invariant (review Bulgu 6 — Runtime::Fiber name collision):
  # `Fiber = ComponentFiber` is a backwards-compatibility alias only. Inside
  # lib/, code must name ComponentFiber directly: a bare `Fiber` inside the
  # Rubik::Runtime namespace shadows ::Fiber and corrupts search/grep for the
  # coroutine type. Explicit `::Fiber` stdlib usage stays exempt.
  def test_no_bare_fiber_alias_use_in_lib
    violations = []

    Dir.glob(File.join(LIB, "**", "*.rb")).each do |file|
      File.readlines(file).each_with_index do |line, idx|
        next unless line.match?(/(?<!::)\bFiber\.new\b/) ||
                    line.match?(/<\s+Fiber\b/) ||
                    line.match?(/Runtime::Fiber\b/)

        violations << "#{file}:#{idx + 1}: #{line.strip}"
      end
    end

    assert_empty violations,
                 "lib must use ComponentFiber directly, not the Fiber alias (shadows ::Fiber):\n" \
                 "#{violations.join("\n")}"
  end

  # Architectural invariant (review Bulgu 5 — method-level coupling the static
  # coupling tool cannot see): two cheap source guards close the visibility gap
  # on the Loop/Shell axis (docs/explanation/architecture.md §7.1 rule 4, §7.2 item 2).
  #
  # 1. Collaborators (step_executor, budget_manager, stream_manager, ...) must
  #    reach Loop state only through the ShellDeps facade — a bare `@loop` ivar
  #    in a collaborator is a Law-of-Demeter reach-through that no require- or
  #    file-level analysis can see.
  def test_no_raw_loop_ivar_reach_through_in_collaborators
    violations = []

    Dir.glob(File.join(LIB, "orchestrator", "**", "*.rb")).each do |file|
      next if file.end_with?("shell_deps.rb") # the bridge itself owns @loop
      next if file.end_with?("loop.rb")       # the owner; governed by the @shell allowlist below

      File.readlines(file).each_with_index do |line, idx|
        violations << "#{file}:#{idx + 1}: #{line.strip}" if !line.strip.start_with?("#") && line.match?(/@loop\b/)
      end
    end

    assert_empty violations,
                 "Collaborators must reach Loop state through ShellDeps, not a bare @loop ivar:\n" \
                 "#{violations.join("\n")}"
  end

  # 2. Loop is the only orchestrator file allowed to touch the injected Shell,
  #    and only on a reasoned allowlist. A new touch must justify itself in
  #    review (§7.2) and extend this allowlist explicitly.
  #    (History: the buffer.auto_apply read moved into Orchestrator::AutoApply
  #    with the 2026-09-22 unification; the 2026-10-01 prompt policy seam then
  #    replaced the two duck-typed config/commands ternaries with ONE frozen
  #    Prompt::Services view built at the composition boundary — the net
  #    touch count shrank again: three allowlisted shapes → two.)
  def test_loop_shell_touches_stay_on_the_allowlist
    allowed = [
      /@shell\s*=\s*shell/,                                          # constructor binding
      /\bRubik::Prompt::Services\.from_shell\(@shell,\s*\z/          # composition boundary: the frozen prompt view (candidate 2) — fully qualified + line-anchored
    ].freeze
    violations = []

    loop_file = File.join(LIB, "orchestrator", "loop.rb")
    File.readlines(loop_file).each_with_index do |line, idx|
      next if line.strip.start_with?("#")
      next if allowed.any? { |pattern| line.match?(pattern) }

      violations << "#{idx + 1}: #{line.strip}" if line.match?(/@shell\b/)
    end

    assert_empty violations,
                 "Loop may only touch the injected Shell on the §7.2 allowlist:\n" \
                 "#{violations.join("\n")}"
  end

  # Architectural invariant (wait-hint family, Candidate 03 follow-up): the
  # prompt layer sits BELOW orchestrator (four orchestrator files require
  # ../prompt), so a prompt→orchestrator require is a reverse edge. It is
  # sanctioned ONLY against platform-pure vocabulary leaves — dependency-free
  # files holding shared constants/strings and nothing else:
  #   * orchestrator/subagent/notices.rb      — the *_hint snippet templates
  #   * orchestrator/subagent/workspace_mode.rb — the workspace vocabulary
  # The workspace one is load-bearing for correctness: the archetype XML's
  # `default_workspace` must equal the spawn path's resolution, so the render
  # site and the resolve site have to read one constant. Hardcoding it here
  # instead is what told the maestro that coder was isolated when it was not.
  # Requiring the orchestrator barrel from prompt would risk load-order
  # cycles, hence leaves only. The require-site comment documents the edge;
  # this scan enforces it, and #test_sanctioned_prompt_leaves_are_dependency_free
  # keeps the "leaf" claim honest as files change.
  SANCTIONED_PROMPT_LEAVES = [
    File.join("orchestrator", "subagent", "notices.rb"),
    File.join("orchestrator", "subagent", "workspace_mode.rb")
  ].freeze

  def test_prompt_requires_into_orchestrator_only_sanctioned_leaves
    violations = []

    Dir.glob(File.join(LIB, "prompt", "**", "*.rb")).each do |file|
      File.readlines(file).each_with_index do |line, idx|
        next unless (m = line.match(/^\s*require_relative\s+["'](.+?)["']/))

        # require_relative resolves without the .rb suffix; add it back so
        # the leaf comparison is exact.
        resolved = File.expand_path("#{m[1]}.rb", File.dirname(file))
        next unless resolved.start_with?(File.join(LIB, "orchestrator") + File::SEPARATOR)

        violations << "#{file}:#{idx + 1}: #{line.strip}" unless SANCTIONED_PROMPT_LEAVES.any? do |leaf|
          resolved.end_with?(leaf)
        end
      end
    end

    assert_empty violations,
                 "prompt may require into orchestrator ONLY a sanctioned vocabulary leaf " \
                 "(#{SANCTIONED_PROMPT_LEAVES.join(', ')}):\n#{violations.join("\n")}"
  end

  # A sanctioned leaf earns its exemption by never reaching BACK into the
  # prompt layer: its whole require closure must stay clear of prompt/, so the
  # prompt→orchestrator edge can never close into a load-order cycle. Leaves
  # may import downward (log/events/platform); what they may not do is acquire
  # a transitive path home. This is the assertion that keeps the allowlist
  # above honest as the leaves grow.
  def test_sanctioned_prompt_leaves_never_require_back_into_prompt
    prompt_dir = File.join(LIB, "prompt") + File::SEPARATOR

    SANCTIONED_PROMPT_LEAVES.each do |leaf|
      root = File.join(LIB, leaf)
      assert File.file?(root), "sanctioned prompt leaf is missing: #{leaf}"

      # Breadth-first walk of the leaf's require closure, noting the path that
      # first reached each file so a violation can be reported as a chain.
      seen = {}
      queue = [[root, [root]]]
      until queue.empty?
        path, chain = queue.shift
        next if seen.key?(path)

        seen[path] = chain

        File.readlines(path).each do |line|
          next unless (m = line.match(/^\s*require_relative\s+["'](.+?)["']/))

          resolved = File.expand_path("#{m[1]}.rb", File.dirname(path))
          queue << [resolved, chain + [resolved]] if File.file?(resolved)
        end
      end

      offenders = seen.filter_map do |path, chain|
        next unless path.start_with?(prompt_dir)

        "#{path}\n    via #{chain.join(' -> ')}"
      end

      assert_empty offenders,
                   "sanctioned prompt leaf #{leaf} must not reach back into the prompt layer " \
                   "(that closes the prompt→orchestrator reverse edge into a cycle):\n" \
                   "#{offenders.join("\n")}"
    end
  end

  # Architectural invariant (architecture-review Candidate 04): the
  # step-budget state machine lives in Subagent::Budget. Every other
  # subagent file must reach it through @budget's declared interface — a
  # bare @current_step/@max_steps/@warned_budget ivar anywhere in the
  # subagent dir is a reach-around that reintroduces the unsynchronized
  # worker-vs-grant counter race the extraction closed. The directory scan
  # self-maintains as new subagent files appear.
  def test_budget_counters_live_only_in_the_budget_object
    violations = []

    Dir.glob(File.join(LIB, "orchestrator", "subagent", "*.rb")).each do |file|
      # DeferredSpec (dependency.rb, extracted to deferred_spec.rb) stores the
      # spawn BUDGET (a config value), not a runtime counter.
      next if file.end_with?("budget.rb", "dependency.rb", "deferred_spec.rb")

      File.readlines(file).each_with_index do |line, idx|
        next if line.strip.start_with?("#")

        violations << "#{file}:#{idx + 1}: #{line.strip}" if line.match?(/@(current_step|max_steps|warned_budget)\b/)
      end
    end

    assert_empty violations,
                 "Budget counters must be reached via @budget.<method>, not ivars:\n#{violations.join("\n")}"
  end

  # Architectural invariant (uri-resolver-seam 2026-10-01): the rubik://
  # grammar has a single home. Every regex literal matching rubik:// URIs
  # and every string interpolation BUILDING a rubik:// URI must live in
  # the Rubik::Uris leaf; the UriResolver seam file is allowed alongside
  # it. Prose (tool descriptions, prompts, error strings) stays exempt by
  # construction: a quoted string whose rubik:// mention is not followed
  # by interpolation within the literal neither parses nor builds the
  # grammar. Known blind spots (deliberate — none exist today, grep
  # audited): String#+ concatenation, format strings, Regexp.new, and
  # prefix/interpolation split across lines.
  ALLOWED_URI_GRAMMAR_FILES = [
    "uris.rb",                            # the grammar leaf (patterns + builders)
    File.join("tools", "uri_resolver.rb") # the dispatch seam (adapter match? gates)
  ].freeze

  def test_rubik_uri_grammar_has_a_single_home
    violations = []

    Dir.glob(File.join(LIB, "**", "*.rb")).each do |file|
      rel = file.sub("#{LIB}#{File::SEPARATOR}", "")
      next if ALLOWED_URI_GRAMMAR_FILES.include?(rel)

      File.readlines(file).each_with_index do |line, idx|
        next if line.strip.start_with?("#")

        # A slash-delimited literal cannot contain raw "rubik://" (the "/"
        # would close it) — the escaped form "rubik:\/\/" is what its
        # source text carries, hence the backslash branch.
        builds_grammar = (line.include?("%r") && line.match?(%r{rubik://}i)) ||  # %r{...rubik://...} literal
                         line.match?(%r{rubik:\\/}i) ||                          # /.../ literal (escaped slashes)
                         line.match?(%r{rubik://[a-z0-9_/-]*#\{}i)               # "rubik://...#{...}" interpolation
        violations << "#{file}:#{idx + 1}: #{line.strip}" if builds_grammar
      end
    end

    assert_empty violations,
                 "rubik:// grammar must live only in Rubik::Uris / Tools::UriResolver:\n#{violations.join("\n")}"
  end

  # Issue #1028: raw Process.kill bypasses Platform.kill_tree / kill_process_group
  # and leaves descendant processes orphaned. All lib code must route process
  # termination through Rubik::Platform. The only sanctioned exceptions are
  # the Platform's own kill primitives and the apply-intent-log liveness probe
  # (kill(0), which signals nothing). Tests/dev live outside lib/rubik.
  ALLOWED_RAW_PROCESS_KILL_FILES = [
    File.join("platform", "process.rb"),
    File.join("buffer", "apply_intent_log.rb")
  ].freeze

  def test_no_raw_process_kill_outside_platform
    violations = []

    Dir.glob(File.join(LIB, "**", "*.rb")).each do |file|
      rel = file.sub("#{LIB}#{File::SEPARATOR}", "")
      next if ALLOWED_RAW_PROCESS_KILL_FILES.include?(rel)

      File.readlines(file).each_with_index do |line, idx|
        next if line.strip.start_with?("#")

        violations << "#{rel}:#{idx + 1}: #{line.strip}" if line.match?(/\bProcess\.kill/)
      end
    end

    assert_empty violations,
                 "lib must route process termination through Rubik::Platform, not raw Process.kill:\n" \
                 "#{violations.join("\n")}"
  end

  private

  def under_repl?(path)
    path == REPL_DIR || path == File.join(LIB, "repl.rb") || path.start_with?(REPL_DIR + File::SEPARATOR)
  end
end
