# frozen_string_literal: true

require "uri"

module Rubik
  module Platform
    # Path resolution, normalization, URI conversion and path safety checks.
    # Extracted from lib/rubik/platform.rb (Plan 86 D-4).
    module Path
      def self.included(base)
        base.extend self
      end

      # Pure-Ruby cross-platform binary resolver
      def which(cmd)
        return nil if cmd.nil? || cmd.to_s.strip.empty?

        cmd_str = cmd.to_s.strip.split.first
        return nil if cmd_str.nil? || cmd_str.empty?

        # Windows shell builtins (e.g. echo, dir, cls)
        return cmd_str if windows? && Rubik::Platform::WINDOWS_SHELL_BUILTINS.include?(cmd_str.downcase)

        # If full/relative path is provided
        if cmd_str.include?("/") || (windows? && cmd_str.include?("\\"))
          return File.expand_path(cmd_str).gsub("\\", "/") if File.file?(cmd_str) && executable_file?(cmd_str)

          if windows?
            pathext.each do |ext|
              candidate = "#{cmd_str}#{ext}"
              return File.expand_path(candidate).gsub("\\", "/") if File.file?(candidate) && executable_file?(candidate)
            end
          end
          return nil
        end

        # Search in PATH
        paths = (ENV["PATH"] || "").split(File::PATH_SEPARATOR)
        exts = if windows?
                 ext = File.extname(cmd_str)
                 ext.empty? ? pathext : ([""] + pathext).uniq
               else
                 [""]
               end

        paths.each do |dir|
          next if dir.empty? || !File.directory?(dir)

          exts.each do |ext|
            target = File.join(dir, "#{cmd_str}#{ext}")
            return File.expand_path(target).gsub("\\", "/") if File.file?(target) && executable_file?(target)
          end
        end
        nil
      end

      def pathext
        (ENV["PATHEXT"] || ".COM;.EXE;.BAT;.CMD;.VBS;.JS;.WS;.MSC;.PS1").split(";").map(&:downcase)
      end

      def executable_file?(path)
        return false unless File.file?(path)

        windows? || File.executable?(path)
      end

      # Every byte except unreserved path characters and "/" is percent-encoded
      # (issue #697). Spaces, "%", "+" and "#" in a filename must not reach a
      # strict language server raw — URI.parse rejects them and the server
      # silently truncates the path, which looks like "no diagnostics".
      URI_PATH_UNSAFE = %r{[^A-Za-z0-9\-._~/]}

      # RFC 8089 Compliant File URI (e.g. file:///C:/path/file vs file:///path/file)
      def to_file_uri(path)
        normalized = normalize_path_raw(path)
        if (windows? || windows_shaped?(normalized)) && normalized =~ %r{^([a-zA-Z]):/(.*)$}
          "file:///#{::Regexp.last_match(1)}:/#{encode_uri_path(::Regexp.last_match(2))}"
        else
          prefix = normalized.start_with?("/") ? "file://" : "file:///"
          "#{prefix}#{encode_uri_path(normalized)}"
        end
      end

      # Inverse of from_file_uri's CGI.unescape for the characters we encode.
      def encode_uri_path(path)
        URI::DEFAULT_PARSER.escape(path, URI_PATH_UNSAFE)
      end

      def from_file_uri(uri)
        str = uri.to_s.sub(%r{\Afile://}, "")
        str = CGI.unescape(str)
        if windows? || str.match?(%r{\A/?[a-zA-Z]:/})
          # Handles file:///C:/... and file://C:/... — keyed by SHAPE, so
          # the same drive URIs resolve identically on a posix host (#103).
          if str =~ %r{\A/?([a-zA-Z]:/.*)\z}
            ::Regexp.last_match(1)
          else
            str
          end
        elsif str.start_with?("/")
          str
        else
          "/#{str}"
        end
      end

      # Windows path SHAPE: a drive-letter root (C:/ or C:\). Host OS and
      # path shape are independent — a windows-shaped path can reach a
      # posix host (LSP payloads, fixtures, mounted drives) and its drive
      # semantics must not depend on where the process happens to run
      # (#103). Only drive-rooted paths count: a backslash is a legal
      # character in a posix filename, so it never triggers windows
      # semantics on its own.
      def windows_shaped?(path)
        path.to_s.match?(%r{\A[a-zA-Z]:[/\\]})
      end

      # File.expand_path is host-OS-driven: on a posix host a drive-rooted
      # windows path is treated as a RELATIVE name and mangled under cwd.
      # A windows-shaped path carries its own root, so expansion is a no-op
      # and only the separators normalize. Posix-shaped inputs and windows
      # hosts take the stock path, byte-for-byte — including its TYPE
      # strictness: callers' error paths depend on File.expand_path raising
      # on non-strings, so never coerce here.
      def expand_path(path, base = nil)
        return path.tr("\\", "/") if !windows? && windows_shaped?(path)

        ::File.expand_path(path, base)
      end

      def normalize_path_raw(path)
        expand_path(path.to_s).gsub("\\", "/")
      end

      # Normalizes separators and casing for comparison
      def normalize_path(path)
        raw = normalize_path_raw(path)
        windows? ? raw.downcase : raw
      end

      def path_equal?(lhs, rhs)
        normalize_path(lhs) == normalize_path(rhs)
      end

      def path_under?(child, parent)
        n_child = normalize_path(child)
        n_parent = normalize_path(parent)
        return true if n_child == n_parent

        clean_parent = n_parent.chomp("/")
        clean_child = n_child.chomp("/")
        return true if clean_child == clean_parent

        n_child.start_with?("#{clean_parent}/")
      end

      # Realpath for security-boundary containment decisions ONLY (stored
      # buffer keys and every other comparison stay lexical). The deepest
      # EXISTING ancestor is resolved and the not-yet-existing tail is
      # re-attached lexically — a plain missing component cannot be a
      # symlink, and File.expand_path has already collapsed ".." lexically.
      # Symlink components (live or dangling) stop the walk: a dangling link
      # must not be reattached as if it could never resolve.
      # If strict: true (used in containment checks), IO resolution failure
      # returns nil so resolved_path_under? fails closed (unprovable containment).
      # If strict: false, falls back to lexical path for display/diagnostics.
      def resolved_path(path, strict: false)
        expanded = File.expand_path(path.to_s)
        begin
          File.realpath(expanded)
        rescue Errno::ENOENT, Errno::ENOTDIR
          begin
            dir = expanded
            tail = []
            # File.symlink? in the walk condition: a DANGLING link reads as
            # "missing" to File.exist?, but the OS write that follows DOES
            # traverse it — stop there and let realpath's ENOENT fail closed
            # (strict) instead of reattaching it lexically as if it could
            # never be a link.
            until dir == File.dirname(dir) || File.exist?(dir) || File.symlink?(dir)
              tail.unshift(File.basename(dir))
              dir = File.dirname(dir)
            end
            base = File.realpath(dir)
            tail.empty? ? base : File.join(base, *tail)
          rescue SystemCallError => e
            debug_warn "resolved_path: ancestor walk failed for #{expanded}: #{e.message}"
            return nil if strict

            expanded
          end
        rescue SystemCallError => e
          debug_warn "resolved_path: resolution failed for #{expanded}: #{e.message}"
          return nil if strict

          expanded
        end
      end

      # Best-effort variant for read-only / display / diagnostics (never fails closed)
      def resolved_path_best_effort(path)
        resolved_path(path, strict: false)
      end

      # Drop-in twin of path_under? that resolves symlinks/junctions on BOTH
      # sides before the prefix comparison. Security boundaries (Buffer
      # containment, Sandbox chdir checks) must use this variant.
      # Fail-closed invariant (W1): IO/permission failure returns false (containment unprovable).
      def resolved_path_under?(child, parent)
        r_child = resolved_path(child, strict: true)
        return false if r_child.nil?

        r_parent = resolved_path(parent, strict: true)
        return false if r_parent.nil?

        path_under?(r_child, r_parent)
      end

      def dangerous_system_roots
        roots = ["/", "/root", "/home", "/etc", "/usr", "/var", "/bin", "/sbin", "/lib", "/lib64", "/opt", "/boot", "/dev", "/proc", "/sys"]
        if windows?
          # Add expanded Unix root equivalents on current drive (e.g. C:/etc, C:/usr)
          roots += roots.map { |r| File.expand_path(r) }
          roots += ["c:/", "c:/windows", "c:/windows/system32", "c:/program files", "c:/program files (x86)", "c:/users", "c:/programdata"]
          roots << ENV["SystemRoot"] if ENV["SystemRoot"]
          roots << ENV["ProgramFiles"] if ENV["ProgramFiles"]
          roots << ENV["ProgramFiles(x86)"] if ENV["ProgramFiles(x86)"]
          roots << ENV["CommonProgramFiles"] if ENV["CommonProgramFiles"]
          roots << ENV["USERPROFILE"] if ENV["USERPROFILE"]
          roots << "#{ENV['SystemDrive']}/" if ENV["SystemDrive"]
        end
        roots << home_dir
        roots.compact.map { |r| normalize_path(r) }.uniq
      end

      def drive_root?(path)
        return false unless windows?

        # Purely lexical: a bare drive-relative "D:" expands to the CURRENT
        # directory on that drive, so expanding first would make "is this a
        # drive root?" depend on the process cwd (which drive the workspace
        # lives on). Security callers pass already-expanded absolute paths;
        # compare the literal form here.
        cleaned = path.to_s.tr("\\", "/").downcase
        cleaned = cleaned.delete_suffix("/") while cleaned.end_with?("/")
        cleaned =~ /^[a-z]:$/
      end
    end
  end
end
