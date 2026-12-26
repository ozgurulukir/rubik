# frozen_string_literal: true

require_relative "models"
require_relative "path_policy"

module Rubik
  module Security
    module Classifier
      # Expression-level result aggregation and mutating-pipeline elevation
      # extracted from Classifier::Engine (issue #1232).
      class ExpressionAssembler
        # How many mutating pipeline participants an expression-level danger
        # reason names before eliding the rest — a hint, not a transcript.
        EXPRESSION_MUTATOR_CAP = 3

        def initialize(path_policy:, extract_paths:, inner_redirects:)
          @path_policy = path_policy
          @extract_paths = extract_paths
          @inner_redirects = inner_redirects
        end

        def build_expression_result(expression, command_results, all_redirects, parse_warnings)
          directories = collect_directories(command_results)
          all_writes = (command_results.flat_map(&:write_paths).compact +
                        collect_inner_write_paths(command_results)).uniq
          all_reads = command_results.flat_map(&:read_paths).compact

          if command_results.empty? && parse_warnings.any?
            overall = Classification::UNKNOWN
            overall_risk = Risk::HIGH
          elsif command_results.any?
            overall = Classification.max_severity(command_results.map(&:classification))
            overall_risk = Risk.max_severity(command_results.map(&:risk))
          else
            overall = Classification::READONLY
            overall_risk = Risk::LOW
          end

          expression_reason = nil
          if overall != Classification::DANGEROUS &&
             directories.any? { |d| dangerous_directory?(d) } &&
             mutating_pipeline?(command_results)
            overall = Classification::DANGEROUS
            overall_risk = Risk::HIGH
            expression_reason = expression_danger_reason(command_results, directories)
          end

          ExpressionResult.new(
            expression: expression, classification: overall, risk: overall_risk,
            directories: directories, write_paths: all_writes, read_paths: all_reads,
            commands: command_results, redirects: all_redirects, parse_warnings: parse_warnings,
            classification_reason: expression_reason
          )
        end

        private

        def dangerous_directory?(dir)
          dir == PathPolicy::UNRESOLVED_CD_TARGET ||
            @path_policy.system_path?(dir) ||
            @path_policy.dangerous_path_token?(dir)
        end

        # Expression-level elevation needs evidence too: without a composed
        # reason the guard falls back to "dangerous_ast" and guidance blames
        # an unnamed pattern instead of the pipeline that trips the gate.
        def expression_danger_reason(command_results, directories)
          mutators = command_results.select { |r| mutator?(r) }
                                    .map { |r| r.command.join(" ") }.uniq
          named = mutators.first(EXPRESSION_MUTATOR_CAP)
          named << "..." if mutators.size > EXPRESSION_MUTATOR_CAP
          named = "a mutating command" if named.empty?
          dir = directories.find { |d| dangerous_directory?(d) }
          target = dir == PathPolicy::UNRESOLVED_CD_TARGET ? "a dynamically resolved directory" : "system directory #{dir}"
          "mutating pipeline (#{named.join(', ')}) touches #{target}"
        end

        def mutator?(result)
          Classification.severity(result.classification) >= Classification.severity(Classification::LOCAL_EFFECTS) ||
            result.inner_commands.any? { |i| Classification.severity(i.classification) >= Classification.severity(Classification::LOCAL_EFFECTS) }
        end

        def mutating_pipeline?(command_results)
          command_results.any? { |r| mutator?(r) }
        end

        def collect_directories(results)
          dirs = []
          results.each do |r|
            dirs.concat(r.directories) if r.directories
            dirs.concat(@path_policy.extract_argv_directories(r.command, r.argv))
            dirs.concat(collect_inner_directories(r.inner_commands))
          end
          dirs.compact.uniq
        end

        def collect_inner_directories(inners)
          dirs = []
          inners.each do |inner|
            dirs.concat(@path_policy.extract_argv_directories(inner.command, inner.argv))
            dirs.concat(collect_inner_directories(inner.inner_commands))
          end
          dirs
        end

        # Inner redirects were invisible to the top-level aggregation; their
        # write targets bucket with the same redirect-write semantics as
        # top-level ones.
        def collect_inner_write_paths(results)
          results.flat_map do |r|
            writes, = @extract_paths.call(@inner_redirects.call(r))
            writes + collect_inner_write_paths(Array(r.inner_commands))
          end
        end
      end
    end
  end
end
