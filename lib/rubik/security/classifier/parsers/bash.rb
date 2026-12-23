# frozen_string_literal: true

require_relative "../../../ast/treesitter_extractor"
require_relative "../models"
require_relative "bash_extractors"

module Rubik
  module Security
    module Classifier
      module Parsers
        class Bash
          MAX_AST_DEPTH = 128
          HEREDOC_STRUCTURE_NODES = ["<<", "<<-", "heredoc_start", "heredoc_body", "heredoc_end"].freeze
          LIST_OPERATORS = ["&&", "||"].freeze

          # Grammar-pack API decision (1.x `get_parser` vs 2.x `Pack#parser`)
          # is made once in TreeSitterExtractor.parser_for (issue #871); the
          # parser instance stays memoized in this thread-local.
          def self.parser
            Thread.current[:rubik_ts_bash_parser] ||= Rubik::AST::TreeSitterExtractor.parser_for("bash")
          end

          def self.parse(expression)
            new.parse(expression)
          end

          def parse(expression)
            tree = self.class.parser.parse(expression)
            warnings = []
            warnings << "tree-sitter reported a syntax error in expression: #{expression.inspect}" if tree.root_node.has_error

            invocations = walk_node(tree.root_node, expression, context: "toplevel", operator_before: nil)
            [invocations, warnings]
          end

          private

          def walk_node(node, expression, context:, operator_before:, pipeline_position: 0, pipeline_length: 1, depth: 0)
            raise SystemStackError, "bash AST nesting exceeded maximum depth (#{MAX_AST_DEPTH})" if depth > MAX_AST_DEPTH

            results = []
            case node.kind
            when "program"
              results.concat(walk_children_as_list(node, expression, context: context, depth: depth + 1))
            when "list"
              results.concat(walk_list_node(node, expression, context: context, operator_before: operator_before, depth: depth + 1))
            when "pipeline"
              results.concat(walk_pipeline_node(node, expression, context: context, operator_before: operator_before, depth: depth + 1))
            when "command"
              inv = BashExtractors.extract_command(
                node, expression, context: context, operator_before: operator_before,
                                  pipeline_position: pipeline_position, pipeline_length: pipeline_length
              )
              results << inv if inv
              results.concat(extract_nested_from_command_args(node, expression, depth: depth + 1))
            when "redirected_statement"
              results.concat(walk_redirected_statement(
                               node, expression, context: context, operator_before: operator_before,
                                                 pipeline_position: pipeline_position, pipeline_length: pipeline_length,
                                                 depth: depth + 1
                             ))
            when "subshell"
              results.concat(walk_subshell(node, expression, context: "subshell", operator_before: operator_before, depth: depth + 1))
            when "command_substitution"
              results.concat(walk_compound_inner(node, expression, context: "command_substitution", depth: depth + 1))
            when "process_substitution"
              results.concat(walk_compound_inner(node, expression, context: "process_substitution", depth: depth + 1))
            when "test_command"
              inv = BashExtractors.extract_test_command(
                node, expression, context: context, operator_before: operator_before,
                                  pipeline_position: pipeline_position, pipeline_length: pipeline_length
              )
              results << inv if inv
              # `[ "$(rm -rf /)" ]` parses as one READONLY test builtin; the
              # substitution still executes. Walk it exactly like command args.
              results.concat(extract_nested_from_command_args(node, expression, depth: depth + 1))
            when "negated_command"
              BashExtractors.node_children(node).each do |child|
                next if child.kind == "!"

                results.concat(walk_node(
                                 child, expression, context: context, operator_before: operator_before,
                                                    pipeline_position: pipeline_position, pipeline_length: pipeline_length,
                                                    depth: depth + 1
                               ))
              end
            else
              BashExtractors.node_children(node).each do |child|
                results.concat(walk_node(
                                 child, expression, context: context, operator_before: operator_before,
                                                    pipeline_position: pipeline_position, pipeline_length: pipeline_length,
                                                    depth: depth + 1
                               ))
              end
            end
            results
          end

          def walk_children_as_list(node, expression, context:, depth: 0)
            results = []
            operator_before = nil
            BashExtractors.node_children(node).each do |child|
              if ["\n", ";", "&", ";;"].include?(child.kind)
                if child.kind == ";"
                  operator_before = ";"
                elsif child.kind == "&"
                  mark_last_background(results)
                  operator_before = nil
                end
                next
              end
              results.concat(walk_node(child, expression, context: context, operator_before: operator_before, depth: depth))
              operator_before = nil
            end
            results
          end

          def walk_list_node(node, expression, context:, operator_before:, depth: 0)
            results = []
            curr_op = operator_before
            BashExtractors.node_children(node).each do |child|
              if ["&&", "||", ";"].include?(child.kind)
                curr_op = child.kind
                next
              elsif child.kind == "&"
                mark_last_background(results)
                curr_op = nil
                next
              elsif child.kind == "\n"
                next
              end
              results.concat(walk_node(child, expression, context: context, operator_before: curr_op, depth: depth))
              curr_op = nil
            end
            results
          end

          def walk_pipeline_node(node, expression, context:, operator_before:, depth: 0)
            members = flatten_pipeline_members(node)
            results = []
            members.each_with_index do |cmd_node, i|
              op = (i.zero? ? operator_before : nil)
              results.concat(walk_node(
                               cmd_node, expression, context: context, operator_before: op,
                                                     pipeline_position: i, pipeline_length: members.size,
                                                     depth: depth
                             ))
            end
            results
          end

          def walk_redirected_statement(node, expression, context:, operator_before:, pipeline_position:, pipeline_length:, depth: 0)
            redirects = BashExtractors.extract_redirects_from_node(node, expression)
            body_node = BashExtractors.node_children(node).find do |child|
              !["file_redirect", "heredoc_redirect", "herestring_redirect"].include?(child.kind)
            end
            return [] unless body_node

            followers = heredoc_follower_segments(node)
            followers_pipe_len = followers.sum do |op, child|
              continues_pipeline?(op, child) ? flatten_pipeline_members(child).size : 0
            end
            pipe_len = pipeline_length + followers_pipe_len

            inner = walk_node(
              body_node, expression, context: context, operator_before: operator_before,
                                     pipeline_position: pipeline_position, pipeline_length: pipe_len,
                                     depth: depth
            )

            results = []
            redirects_attached = false
            inner.each do |inv|
              if !redirects_attached && inv.position_in_pipeline == pipeline_position
                inv = inv.with(redirects: (inv.redirects + redirects))
                redirects_attached = true
              end
              results << inv
            end

            results.concat(walk_heredoc_followers(
                             followers, expression, context: context,
                                                    pipeline_position: pipeline_position, pipeline_length: pipe_len
                           ))
            results.concat(walk_redirect_target_substitutions(node, expression, depth: depth))
            results
          end

          # Statement-level redirect targets and here-string words (`ls >
          # "$(id -u)"`, `ls <<< "$(id -u)"`, `ls < <(id -u)`) execute their
          # substitutions exactly like command arguments — walk them so the
          # payload surfaces in the classifier result (issue #738). Heredoc
          # bodies stay data.
          def walk_redirect_target_substitutions(node, expression, depth: 0)
            results = []
            BashExtractors.node_children(node).each do |child|
              next unless ["file_redirect", "herestring_redirect"].include?(child.kind)

              results.concat(BashExtractors.find_nested_substitutions(child, expression) do |inner_node, ctx|
                walk_compound_inner(inner_node, expression, context: ctx, depth: depth)
              end)
            end
            results
          end

          def walk_subshell(node, expression, context:, operator_before:, depth: 0)
            results = []
            BashExtractors.node_children(node).each do |child|
              next if ["(", ")"].include?(child.kind)

              results.concat(walk_node(child, expression, context: context, operator_before: operator_before, depth: depth))
              operator_before = nil
            end
            results
          end

          def walk_compound_inner(node, expression, context:, depth: 0)
            results = []
            BashExtractors.node_children(node).each do |child|
              next if ["$(", ")", "<(", ">(", "`"].include?(child.kind)

              results.concat(walk_node(child, expression, context: context, operator_before: nil, depth: depth))
            end
            results
          end

          def extract_nested_from_command_args(node, expression, depth: 0)
            results = []
            BashExtractors.node_children(node).each do |child|
              if child.kind == "command_name"
                BashExtractors.node_children(child).each do |sub|
                  results.concat(BashExtractors.find_nested_substitutions(sub, expression) do |inner_node, ctx|
                    walk_compound_inner(inner_node, expression, context: ctx, depth: depth)
                  end)
                end
              elsif ["heredoc_redirect", "variable_assignment"].include?(child.kind)
                # Heredoc bodies stay data and pre-command assignment VALUES
                # are classified by the Engine (apply_assignment_payloads) —
                # walking them here would surface the payload twice.
                next
              else
                # Redirect targets and here-string words execute their
                # substitutions (`ls > "$(id -u)"`, `ls < <(id -u)`,
                # `ls 2> >(id -u)`, `ls <<< "$(id -u)"`): arbitrary command
                # execution must not hide behind a READONLY verdict
                # (issue #738).
                results.concat(BashExtractors.find_nested_substitutions(child, expression) do |inner_node, ctx|
                  walk_compound_inner(inner_node, expression, context: ctx)
                end)
              end
            end
            results
          end

          def flatten_pipeline_members(node)
            members = []
            BashExtractors.node_children(node).each do |child|
              next if ["|", "|&"].include?(child.kind)

              if child.kind == "pipeline"
                members.concat(flatten_pipeline_members(child))
              else
                members << child
              end
            end
            members
          end

          def heredoc_follower_segments(node)
            segments = []
            heredocs = BashExtractors.node_children(node).select { |c| c.kind == "heredoc_redirect" }
            heredocs.each do |redirect|
              pending_op = nil
              BashExtractors.node_children(redirect).each do |child|
                next if HEREDOC_STRUCTURE_NODES.include?(child.kind)

                if LIST_OPERATORS.include?(child.kind)
                  pending_op = child.kind
                  next
                end
                segments << [pending_op, child]
                pending_op = nil
              end
            end
            segments
          end

          def continues_pipeline?(operator, child)
            operator.nil? && child.kind == "pipeline"
          end

          def walk_heredoc_followers(segments, expression, context:, pipeline_position:, pipeline_length:)
            results = []
            pos = pipeline_position
            segments.each do |op, child|
              if continues_pipeline?(op, child)
                flatten_pipeline_members(child).each do |member|
                  pos += 1
                  results.concat(walk_node(
                                   member, expression, context: context, operator_before: nil,
                                                       pipeline_position: pos, pipeline_length: pipeline_length
                                 ))
                end
              else
                results.concat(walk_node(child, expression, context: context, operator_before: op))
              end
            end
            results
          end

          def mark_last_background(results)
            return if results.empty?

            results[-1] = results.last.with(is_background: true)
          end
        end
      end
    end
  end
end
