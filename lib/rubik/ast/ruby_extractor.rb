# frozen_string_literal: true

require_relative "symbol"
require_relative "body_loader"
require_relative "fallback_cleaner"
require_relative "extraction_result"

module Rubik
  module AST
    class RubyExtractor
      EXCLUDED_CALLS = Set.new(["def", "if", "unless", "case", "return", "raise", "puts", "p", "print", "require"]).freeze
      # PERF: Hoist require and excluded call lists to frozen Sets to avoid per-node Array allocations in hot AST walks.
      REQUIRE_CALLS = Set.new(["require", "require_relative"]).freeze
      EXCLUDED_PRISM_CALLS = Set.new(["require", "require_relative", "raise", "puts", "p", "print"]).freeze

      begin
        require "prism"
        PRISM_AVAILABLE = true
      rescue LoadError
        PRISM_AVAILABLE = false
      end

      include BodyLoader

      attr_reader :parse_status, :parse_detail

      def self.extract(file_path, content = nil)
        new(file_path, content).extract
      end

      # Real Prism verdict (issue #627): a broken parse is never a clean :ok.
      def self.extract_result(file_path, content = nil)
        extractor = new(file_path, content)
        symbols = extractor.extract
        ExtractionResult.new(symbols: symbols, status: extractor.parse_status, source: :ruby, detail: extractor.parse_detail)
      rescue SystemStackError => e
        # Prism.parse recurses over deeply nested source; a stack overflow is
        # a failed extraction, never a reason to abort the caller's indexer.
        ExtractionResult.new(symbols: [], status: :failed, source: :ruby,
                             detail: "SystemStackError: #{e.message}")
      end

      def initialize(file_path, content = nil, force_fallback: false)
        @file_path = file_path
        @content = content || (File.exist?(file_path) ? File.read(file_path) : "")
        @lines = nil
        # force_fallback exists so the Prism-less scanner stays testable even
        # on installs where prism is available (PRISM_AVAILABLE cannot be
        # stubbed; it is resolved at require time).
        @use_prism = PRISM_AVAILABLE && !force_fallback
        @code_lines = nil
        @parse_status = :ok
        @parse_detail = nil
      end

      # Line array is materialized on demand: the Prism walk only needs AST
      # locations, so a parse-only session over a file whose bodies are never
      # read never pays for String#lines. The fallback scanner and the lazy
      # body loader share this memo.
      def lines
        @lines ||= @content.lines
      end

      # Quote/comment/heredoc-cleaned view of the source for the fallback
      # scanner only (Plan 54 D-7); body loading keeps reading the raw lines.
      def code_lines
        @code_lines ||= FallbackCleaner.code_lines(lines)
      end

      def extract
        symbols = []
        return symbols if @content.empty?

        @seen_symbols = Set.new
        if @use_prism
          extract_via_prism(symbols)
        else
          extract_via_fallback(symbols)
        end
        share_body_source(symbols)
      end

      private

      def extract_via_prism(symbols)
        # valid_encoding? is true for any byte string tagged ASCII-8BIT, so a
        # binary-tagged source with invalid bytes would be misreported as a
        # syntax error. Reuse the shared scrubber (it re-tags BINARY first).
        source = Symbol.scrub_if_invalid(@content)
        result = Prism.parse(source)
        return unless result.value

        walk_node(result.value, symbols)
        return if result.success?

        # Keep partial symbols as best-effort, but never report :ok: the
        # graph's stale protection and cache writer both key off the status.
        @parse_status = :failed
        @parse_detail = "Prism reported #{result.errors.length} parse error(s)"
      end

      # Iterative walk (issue #695): a recursive walk overflows the stack on
      # deeply nested source. `scope` is a stack of frames — named class/module
      # scopes plus unnamed `class << self` frames — so method names carry the
      # full lexical path and singleton methods use `.` instead of `#`.
      def walk_node(root, symbols)
        stack = [[root, []]]

        while (entry = stack.pop)
          node, scope = entry
          next unless node

          case node
          when Prism::ClassNode, Prism::ModuleNode
            name = node.name.to_s
            kind = node.is_a?(Prism::ClassNode) ? :class : :module
            add_symbol(symbols, name: name, kind: kind, node: node,
                                signature: "#{kind} #{name}")
            push_children(stack, node, scope + [{ name: name, singleton: false }])

          when Prism::SingletonClassNode
            # `class << self` (and `class << obj`): methods defined here are
            # singleton methods of the enclosing scope.
            push_children(stack, node, scope + [{ name: nil, singleton: true }])

          when Prism::DefNode
            method_name = node.name.to_s
            add_symbol(symbols, name: method_name_for(node, scope), kind: :function, node: node,
                                signature: "def #{method_name}",
                                calls: extract_calls_from_node(node, method_name),
                                body_loader: body_loader_for(node.location.start_line, node.location.end_line))
            # Nested defs/classes live under the DefNode and keep the enclosing
            # class scope, matching the fallback scanner.
            push_children(stack, node, scope)

          when Prism::CallNode
            name = node.name.to_s
            # PERF: Fast Set lookup avoids Array allocation on every CallNode
            if REQUIRE_CALLS.include?(name)
              args_node = node.arguments&.arguments
              arg = args_node&.first
              arg = arg&.slice.to_s
              add_symbol(symbols, name: "#{name} #{arg}", kind: :import, node: node,
                                  signature: "#{name} #{arg}")
            end
            push_children(stack, node, scope)

          else
            push_children(stack, node, scope) if node.respond_to?(:compact_child_nodes)
          end
        end
      end

      # Push children in reverse so the LIFO stack visits them in source order.
      def push_children(stack, node, scope)
        node.compact_child_nodes.reverse_each { |child| stack << [child, scope] }
      end

      def qualified_scope(scope)
        names = scope.reject { |frame| frame[:singleton] }.map { |frame| frame[:name] }
        names.empty? ? nil : names.join("::")
      end

      def method_name_for(node, scope)
        name = node.name.to_s
        receiver = node.receiver
        owner = qualified_scope(scope)
        singleton = !receiver.nil? || scope.any? { |frame| frame[:singleton] }

        # An explicit non-self receiver (`def Other.foo`) defines a method on
        # that receiver, not on the lexical scope.
        return "#{receiver.slice}.#{name}" if receiver && !receiver.is_a?(Prism::SelfNode)

        return name unless owner

        singleton ? "#{owner}.#{name}" : "#{owner}##{name}"
      end

      def add_symbol(symbols, name:, kind:, node:, signature:, calls: [], body_loader: nil)
        line_start = node.location.start_line
        # De-duplicate on the qualified name plus its start line: two AST
        # nodes resolving to the same definition must not overwrite each other
        # in the graph's plain symbol map.
        key = [name, line_start]
        return if @seen_symbols.include?(key)

        @seen_symbols << key
        symbols << Symbol.new(
          name: name,
          kind: kind,
          file: @file_path,
          line_start: line_start,
          line_end: node.location.end_line,
          signature: signature,
          calls: calls,
          body_loader: body_loader
        )
      end

      def extract_calls_from_node(node, _self_name)
        calls = []
        queue = [node]

        while (curr = queue.pop)
          if curr.is_a?(Prism::CallNode)
            cname = curr.name.to_s
            if curr.receiver
              receiver = curr.receiver.slice.to_s
              operator = curr.call_operator || "."
              cname = "#{receiver}#{operator}#{cname}"
            end
            # PERF: Fast Set lookup avoids Array allocation per call site in method body
            calls << cname unless EXCLUDED_PRISM_CALLS.include?(cname)
          end
          queue.concat(curr.compact_child_nodes) if curr.respond_to?(:compact_child_nodes)
        end

        calls.uniq
      end

      def extract_via_fallback(symbols)
        # Scope stack of { name:, end_line:, singleton: } frames (issues #600,
        # #1132): entries pop once the scanner moves past their matching `end`,
        # nested `module M; class C` yields `M::C`, and `class << self` switches
        # method scoping to singleton (`.`) without emitting a bogus `Foo::`.
        scopes = []
        i = 0

        while i < code_lines.size
          line_num = i + 1
          scopes.reject! { |frame| line_num > frame[:end_line] }

          stripped = code_lines[i].strip

          if stripped.match?(/\Aclass\s+<</)
            end_line = find_matching_end(i)
            scopes << { name: nil, end_line: end_line, singleton: true }
          elsif stripped.start_with?("class ") || stripped.start_with?("module ")
            kind = stripped.start_with?("class ") ? :class : :module
            name = stripped.split(/\s+/)[1].to_s.split("<").first.to_s.strip
            owner = fallback_scope_name(scopes)
            qualified_name = owner ? "#{owner}::#{name}" : name
            end_line = find_matching_end(i)
            scopes << { name: name, end_line: end_line, singleton: false }

            symbols << Symbol.new(
              name: qualified_name,
              kind: kind,
              file: @file_path,
              line_start: line_num,
              line_end: end_line,
              signature: stripped
            )
          elsif stripped.start_with?("def ")
            method_name = stripped.sub(/^def\s+/, "").split(/[(\s;]/).first.strip
            full_name = fallback_method_name(method_name, scopes)
            end_line = find_matching_end(i)
            calls_src = lines[(line_num - 1)..(end_line - 1)]&.join.to_s
            calls = []
            calls_src.scan(/\b([a-z_][a-zA-Z0-9_]*)\s*\(/) do |m|
              c = m[0]
              calls << c unless EXCLUDED_CALLS.include?(c) || calls.include?(c)
            end

            symbols << Symbol.new(
              name: full_name,
              kind: :function,
              file: @file_path,
              line_start: line_num,
              line_end: end_line,
              signature: stripped,
              calls: calls,
              body_loader: body_loader_for(line_num, end_line)
            )
          elsif stripped.start_with?("require ") || stripped.start_with?("require_relative ")
            symbols << Symbol.new(
              name: stripped,
              kind: :import,
              file: @file_path,
              line_start: line_num,
              line_end: line_num,
              signature: stripped
            )
          end

          i += 1
        end
      end

      def fallback_scope_name(scopes)
        names = scopes.reject { |frame| frame[:singleton] }.filter_map { |frame| frame[:name] }
        names.empty? ? nil : names.join("::")
      end

      def fallback_method_name(method_name, scopes)
        owner = fallback_scope_name(scopes)
        return method_name unless owner

        if method_name.start_with?("self.")
          "#{owner}.#{method_name.delete_prefix('self.')}"
        elsif scopes.any? { |frame| frame[:singleton] }
          "#{owner}.#{method_name}"
        else
          "#{owner}##{method_name}"
        end
      end

      def find_matching_end(start_idx)
        depth = 0
        (start_idx..(code_lines.size - 1)).each do |idx|
          line = code_lines[idx]
          next if line.strip.empty?

          depth += openers_in(line)
          depth -= line.scan(/\bend\b/).size
          return idx + 1 if depth <= 0 && idx >= start_idx
        end
        start_idx + 1
      end

      # End-matching counts end-consuming openers (class/module/def/do/case/
      # begin/for plus statement-position if/unless/while/until) against
      # `end` tokens over FallbackCleaner lines (Plan 54 D-7). Modifier
      # conditionals and endless defs consume no end and are excluded.
      def openers_in(line)
        count = line.scan(/\b(?:class|module|def|do|case|begin|for)\b/).size
        count -= 1 if endless_def?(line)
        count += 1 if line.match?(/\A\s*(?:if|unless|while|until)\b/)
        count += line.scan(/[=;]\s*(?:if|unless|while|until)\b/).size
        # `while cond do` / `until cond do` / `for x in y do` share a single
        # closing `end` rather than two (issue #1132).
        count -= line.scan(/\b(?:while|until|for)\b[^;\n]*\bdo\b/).size
        count
      end

      # `def name = body`, `def name(x) = body`, and `def name = (expr)` consume
      # no end. Setter defs (`def name=(v)`) do consume an end, so a `=` with no
      # leading space followed by `(` is excluded (issue #1132).
      def endless_def?(line)
        m = line.match(/\A\s*def\s+[\w.]+(?:\([^)]*\))?/)
        return false unless m

        rest = line[m[0].size..].to_s
        rest.match?(/\A\s*=\s*\S/) && !rest.match?(/\A=\s*\(/)
      end
    end
  end
end
