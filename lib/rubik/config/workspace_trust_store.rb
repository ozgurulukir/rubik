# frozen_string_literal: true

require "yaml"
require_relative "../platform"

module Rubik
  class Config
    # Read/write side of the workspace trust store (issue #772, relocated under
    # Config in issue #1187). One home for "is this workspace trusted?" that
    # core code (Config's untrusted-project config filter) can consult without
    # loading the interactive CLI module or reaching into security — previously
    # the filter was gated on `defined?(Rubik::CLI::WorkspaceTrust)`, so a
    # plain `require "rubik"` booted unfiltered and a repo-declared MCP server
    # could auto-start in an untrusted workspace. Rubik::CLI::WorkspaceTrust
    # owns the prompt and delegates both its read and its write here, so the
    # two cannot drift.
    #
    # Writes land through Platform.atomic_write (issue #807): YAML::Store's
    # save rewrote the file in place (rewind + write + truncate), so a crash
    # mid-write tore the document and the fail-closed `trusted?` silently
    # demoted every workspace at once.
    module WorkspaceTrustStore
      TRUSTED_WORKSPACES_KEY = "trusted_workspaces"

      module_function

      def default_store_path
        File.join(Rubik::Platform.home_dir, ".rubik", "trusted_workspaces.yml")
      end

      # Fail-closed by contract: a missing, corrupt, torn, or unreadable store
      # returns false — it must never promote a workspace. RUBIK_TRUST_WORKSPACE
      # stays an explicit operator override scoped to the default store path.
      def trusted?(workspace, store_path: default_store_path)
        return true if ENV["RUBIK_TRUST_WORKSPACE"] == "1" && store_path == default_store_path
        return false unless File.file?(store_path)

        Array(read_table(store_path)[TRUSTED_WORKSPACES_KEY]).include?(File.realpath(workspace))
      rescue Psych::Exception, SystemCallError
        false
      end

      # Crash-durable write side of the trust store (issue #807). Reads the
      # current table, merges the workspace, and lands the whole document
      # through Platform.atomic_write (O_EXCL temp + rename) instead of
      # YAML::Store's in-place truncating save, so a crash mid-write can only
      # lose the in-flight update — never the previously trusted list. The
      # on-disk shape is unchanged (a plain {"trusted_workspaces" => [...]}
      # YAML document, byte-format-identical to what YAML::Store dumped), so
      # stores written by older Rubik versions stay readable and vice versa.
      # atomic_write carries the target's existing permission bits onto the
      # temp file before the rename, so a store pre-created at 0600 by
      # Rubik::CLI::WorkspaceTrust.ensure_owner_only_store! stays owner-only;
      # a brand-new store inherits the temp file's 0600. A corrupt store
      # raises here (via read_table) rather than silently rebuilding the
      # operator's trust list from an empty baseline — the interactive
      # authorize! flow surfaces it as "could not be established".
      def add_trusted_workspace(workspace, store_path: default_store_path)
        workspace_path = File.realpath(workspace)
        paths = Array(read_table(store_path)[TRUSTED_WORKSPACES_KEY])
        updated = (paths + [workspace_path]).uniq
        Rubik::Platform.atomic_write(store_path, YAML.dump(TRUSTED_WORKSPACES_KEY => updated))
        updated
      end

      # Parses the store document as a plain YAML hash. A missing file (no
      # store yet, or a pre-created empty placeholder) reads as empty, exactly
      # like the legacy YAML::Store did. Raises Psych::Exception on unparseable
      # (e.g. torn) content so callers can distinguish "empty, nothing trusted
      # yet" from "store is corrupt"; a parseable non-Hash document cannot
      # prove trust and reads as empty.
      def read_table(store_path)
        return {} unless File.file?(store_path)

        content = File.read(store_path)
        table = YAML.safe_load(content, permitted_classes: [Symbol])
        table.is_a?(Hash) ? table : {}
      end

      private_class_method :read_table
    end
  end
end
