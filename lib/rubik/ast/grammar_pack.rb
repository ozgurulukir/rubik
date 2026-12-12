# frozen_string_literal: true

begin
  require "tree_sitter_language_pack"
  TREE_SITTER_AVAILABLE = true
rescue LoadError
  TREE_SITTER_AVAILABLE = false
end

module Rubik
  module AST
    # Single resolution point for the tree_sitter_language_pack API surface
    # (issue #871): the 2.x line removed the process-global `get_parser` in
    # favor of an opaque `Pack` handle built via `pack_with_config`. Every
    # grammar-pack call site (the AST extractor plus the security classifier
    # parsers, which route through TreeSitterExtractor.parser_for) resolves
    # here so the API decision lives in exactly one place.
    #
    # `parser` hands out a fresh parser instance per call on 2.x, so
    # instance memoization stays the callers' job (thread-locals); only the
    # opaque handle itself is cached here, mutex-guarded and resettable.
    module GrammarPack
      @mutex = Mutex.new
      @pack_handle = nil

      class << self
        # Accept either API generation; the injectable `pack` lets tests pin
        # the contract with doubles exposing only one of the two methods.
        def available?(pack = default_pack)
          !pack.nil? && (pack.respond_to?(:pack_with_config) || pack.respond_to?(:get_parser))
        end

        def parser(lang_name)
          pack_handle.parser(lang_name)
        end

        # Drops the memoized handle so stubbed factories take effect in tests
        # and a failed build can be retried.
        def reset!
          @mutex.synchronize { @pack_handle = nil }
        end

        private

        def pack_handle
          @mutex.synchronize { @pack_handle ||= build_pack }
        end

        def build_pack
          pack_module = default_pack
          raise "tree_sitter_language_pack is not loaded" if pack_module.nil?

          if pack_module.respond_to?(:pack_with_config)
            pack_module.pack_with_config({})
          else
            LegacyPack.new
          end
        end

        def default_pack
          defined?(TreeSitterLanguagePack) ? TreeSitterLanguagePack : nil
        end
      end

      # Adapts the 1.x process-global `get_parser` to the 2.x `pack.parser`
      # interface so callers keep a single call shape.
      class LegacyPack
        def parser(lang_name)
          TreeSitterLanguagePack.get_parser(lang_name)
        end
      end
    end
  end
end
