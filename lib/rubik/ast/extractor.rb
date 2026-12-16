# frozen_string_literal: true

require "digest"
require_relative "../log"
require_relative "extraction_result"
require_relative "ruby_extractor"
require_relative "go_extractor"
require_relative "rust_extractor"
require_relative "zig_extractor"
require_relative "c_extractor"
require_relative "python_extractor"
require_relative "typescript_extractor"
require_relative "treesitter_extractor"

module Rubik
  module AST
    class Extractor
      FALLBACK_EXTRACTORS = {
        ".rb" => RubyExtractor,
        ".go" => GoExtractor,
        ".rs" => RustExtractor,
        ".zig" => ZigExtractor,
        ".c" => CExtractor,
        ".h" => CExtractor,
        ".cpp" => CExtractor,
        ".hpp" => CExtractor,
        ".py" => PythonExtractor,
        ".pyi" => PythonExtractor,
        ".ts" => TypeScriptExtractor,
        ".tsx" => TypeScriptExtractor,
        ".mts" => TypeScriptExtractor,
        ".js" => TypeScriptExtractor,
        ".jsx" => TypeScriptExtractor,
        ".mjs" => TypeScriptExtractor,
        ".cc" => CExtractor,
        ".cxx" => CExtractor,
        ".hxx" => CExtractor
      }.freeze

      # Extensionless Ruby entry points (Rakefile, bin/*, …) are real source
      # files even though their name carries no language hint.
      RUBY_BASENAMES = ["Rakefile", "Gemfile", "Guardfile", "Rantfile", "Vagrantfile", "Podfile", "Brewfile", "Thorfile", "Capfile", "Berksfile"].freeze
      RUBY_EXTRA_EXTENSIONS = [".rake", ".gemspec", ".thor", ".ru"].freeze

      EXTENSIONS = FALLBACK_EXTRACTORS

      def self.extract(file_path, content = nil)
        extract_result(file_path, content).symbols
      end

      # Structured outcome (issue #147): symbols plus status/source/detail, so
      # a failed extraction is distinguishable from a legitimately empty file
      # and from a degraded regex fallback. Status vocabulary lives in
      # AST::ExtractionResult.
      def self.extract_result(file_path, content = nil)
        ext = File.extname(file_path).downcase
        content = read_content(file_path, content)
        result = result_for(file_path, ext, content)
        # Content identity at extraction time: the cache writer only persists
        # these symbols while the file still hashes to this digest.
        result.content_digest = content && Digest::SHA256.hexdigest(content)
        result
      rescue StandardError, ScriptError, SystemStackError => e
        Rubik::Log.warn(:ast, "Extraction failed for #{file_path}: #{e.class}: #{e.message}") if ENV["RUBIK_DEBUG"]
        ExtractionResult.new(symbols: [], status: :failed, source: :none, detail: "#{e.class}: #{e.message}")
      end

      def self.read_content(file_path, content)
        return content unless content.nil?

        File.exist?(file_path) ? File.read(file_path) : ""
      end

      def self.result_for(file_path, ext, content)
        # 1. Ruby files: always use Prism-powered RubyExtractor first
        return RubyExtractor.extract_result(file_path, content) if ext == ".rb" || ruby_path?(file_path, content)

        # 2. Polyglot files: use the Tree-Sitter AST extractor if available
        if TreeSitterExtractor.available? && TreeSitterExtractor.supports?(ext)
          ts = TreeSitterExtractor.extract_result(file_path, content)
          if ts.trustworthy?
            return ExtractionResult.new(symbols: ts.symbols, status: ts.status,
                                        source: :tree_sitter, detail: ts.detail)
          end

          # An unavailable parser is NOT a successful parse. Keep the legacy
          # fallback symbols, but never promote the result to :ok — otherwise
          # callers/cache treat an empty outline as authoritative (issue #1005).
          return fallback_result(file_path, content, ext, status: :unavailable, detail: ts.detail) if ts.status == :unavailable

          # The language parser failed (crash / unparsable): the regex
          # fallback is best-effort only, and the status says so.
          return fallback_result(file_path, content, ext, status: :failed, detail: ts.detail) if ts.failed?
        end

        # 3. Graceful fallback: the legacy regex extractor — the primary path
        # in environments without the tree-sitter pack or for extensions no
        # language extractor claims (:unavailable, legacy Ruby parse).
        fallback_result(file_path, content, ext)
      end
      private_class_method :result_for, :read_content

      def self.fallback_result(file_path, content, ext, status: nil, detail: nil)
        extractor = FALLBACK_EXTRACTORS[ext]
        status ||= extractor ? :ok : :unavailable
        symbols = (extractor || RubyExtractor).extract(file_path, content)
        ExtractionResult.new(symbols: symbols, status: status, source: :fallback, detail: detail)
      end

      def self.supported_extensions
        EXTENSIONS.keys
      end

      # Warm-up uses this instead of a bare extension list so extensionless
      # Ruby entry points are indexed too (issue #695).
      def self.supports_path?(file_path)
        supported_extensions.include?(File.extname(file_path).downcase) || ruby_path?(file_path)
      end

      def self.ruby_path?(file_path, content = nil)
        base = File.basename(file_path.to_s)
        return true if RUBY_BASENAMES.include?(base)
        return true if RUBY_EXTRA_EXTENSIONS.include?(File.extname(base).downcase)

        # each_line reads only until the first newline (unlike lines, which
        # materializes every line) and, unlike a regex, tolerates invalid
        # UTF-8 bytes in model-generated or on-disk source.
        shebang = content.to_s.each_line.first
        shebang ||= begin
          File.open(file_path, "rb") { |f| f.gets("\n", 4096) } if File.file?(file_path)
        rescue StandardError
          nil
        end
        shebang.to_s.start_with?("#!") && shebang.to_s.include?("ruby")
      end
    end
  end
end
