# frozen_string_literal: true

module Rubik
  class Config
    # Issue #772: the project config file is repo-controlled, so it must never
    # be followed through a symlink. A crafted repository can ship
    # `.rubik/config.yml -> <victim>.yml` (or `rubik.yml -> ~/.rubik/config.yml`):
    # `File.exist?` followed the link and `YAML::Store` writes through the
    # target, so the operator's next `--project` write chose the content while
    # the attacker's symlink chose the target — reachable from `rubik connect
    # --project` without a trust prompt. Candidates that are symlinks (lstat)
    # or resolve outside the workspace root (realpath containment, which also
    # catches a symlinked ancestor directory) are refused: skipped for the
    # read/write path, and when both candidates are refused the project layer
    # is treated as absent and project-scope saves fail closed.
    module PathGuard
      # Resolution order mirrors the legacy rule (an existing safe candidate
      # wins; the dot-rubik path is the fresh-create default), with unsafe
      # candidates skipped: prefer an existing safe file, then a creatable
      # path, then fall back to the canonical dot-rubik path for display.
      def project_config_path
        candidates = project_config_candidates
        existing = candidates.find { |candidate| safe_existing_project_config_file?(candidate) }
        return existing if existing

        creatable = candidates.find { |candidate| creatable_project_config_path?(candidate) }
        return creatable if creatable

        candidates.first
      end

      # True when every candidate exists but was refused (symlink or escape).
      # The dot-rubik path is then returned by project_config_path for
      # display only; reads yield nothing and project saves fail closed.
      def project_config_path_refused?
        project_config_candidates.all? { |candidate| !safe_project_config_candidate?(candidate) }
      end

      private

      def project_config_candidates
        [File.join(@root_dir, ".rubik", "config.yml"), File.join(@root_dir, "rubik.yml")]
      end

      def safe_existing_project_config_file?(path)
        File.exist?(path) && safe_project_config_candidate?(path)
      end

      # A not-yet-existing target is only creatable when its nearest existing
      # ancestor (following symlinks) resolves back inside the workspace root.
      # Without the ancestor check a repo-shipped `.rubik -> /outside` symlink
      # with no `config.yml` inside passed as "creatable" and the first save
      # wrote through the symlink outside the workspace.
      def creatable_project_config_path?(path)
        return false if File.symlink?(path) || File.exist?(path)

        ancestor = File.dirname(path)
        until File.exist?(ancestor) || File.symlink?(ancestor)
          parent = File.dirname(ancestor)
          break if parent == ancestor

          ancestor = parent
        end
        within_workspace_root?(File.realpath(ancestor), File.realpath(@root_dir))
      rescue SystemCallError
        false
      end

      # A candidate is usable when it does not exist yet (fresh create) or
      # resolves, without any symlink hop, back inside the workspace root.
      def safe_project_config_candidate?(path)
        return true if creatable_project_config_path?(path)

        link = File.lstat(path)
        return false if link.symlink?

        within_workspace_root?(File.realpath(path), File.realpath(@root_dir))
      rescue SystemCallError
        false
      end

      # The separator is required: without it "/tmp/root_foo" would pass a
      # "/tmp/root" containment check on a bare-prefix string comparison.
      def within_workspace_root?(real_path, real_root)
        return true if real_path == real_root

        separators = [File::SEPARATOR]
        separators << File::ALT_SEPARATOR if File::ALT_SEPARATOR
        separators.any? { |sep| real_path.start_with?("#{real_root}#{sep}") }
      end
    end
  end
end
