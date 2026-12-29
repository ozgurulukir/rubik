# frozen_string_literal: true

module Rubik
  module AST
    # Single resolution point for the tree_sitter_language_pack API surface
    # (issue #871): the 2.x line removed the process-global `get_parser` in
    # favor of an opaque `Pack` handle built via `pack_with_config`. Every
    # grammar-pack call site (the AST extractor plus the security classifier
    # parsers, which route through TreeSitterExtractor.parser_for) resolves
    # here so the API decision lives in exactly one place.
    #
    # The gem (and transitive sorbet-runtime) is required lazily on first
    # availability check or parser request so CLI/REPL boot does not pay its
    # require cost (#1301).
    #
    # `parser` hands out a fresh parser instance per call on 2.x, so
    # instance memoization stays the callers' job (thread-locals); only the
    # opaque handle itself is cached here, mutex-guarded and resettable.
    module GrammarPack
      @mutex = Mutex.new
      @pack_handle = nil
      @load_mutex = Mutex.new
      @load_attempted = false
      @load_available = false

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

        # Lazily requires tree_sitter_language_pack once under a mutex.
        # Caches LoadError so absent environments do not rescan $LOAD_PATH.
        def load_gem
          return @load_available if @load_attempted

          @load_mutex.synchronize do
            next if @load_attempted

            @load_available = require_tree_sitter
            @load_attempted = true
          end
          @load_available
        end

        private

        def require_tree_sitter
          require "tree_sitter_language_pack"
          true
        rescue LoadError
          false
        end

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
          # Always serialize through load_gem so concurrent callers wait for an
          # in-progress require to finish instead of observing a partially
          # defined TreeSitterLanguagePack constant.
          load_gem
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
