# frozen_string_literal: true

require "fileutils"
require "json"
require_relative "../platform"
require_relative "../log"

module Rubik
  module Runtime
    # Shared command/tool overlay kind layer: Kind descriptor, sentinels,
    # byte-exact header emission, and the shared save / delete / load_entries
    # persistence skeletons. Eval remains exclusively on OverlayStorage.
    class OverlayKinds
      COMMAND_SENTINEL = "# Rubik Custom Command:"
      TOOL_SENTINEL = "# Rubik Custom Tool:"

      # Per-kind asymmetries it parameterizes: name normalization
      # (name_regex/strip_bang/colon_ok — commands keep ':' in the name but
      # substitute it in the filename), scope→dir selection
      # (global_dir/project_dir; anything but :global is project), byte-exact
      # header emission (sentinel/bang/metadata_lines), and the warn
      # asymmetries (debug_warn on save failure, warn_on_unusable on load).
      Kind = Struct.new(:label, :sentinel, :bang, :name_regex, :strip_bang, :colon_ok, :debug_warn,
                        :warn_on_unusable, :metadata_lines, :global_dir, :project_dir, keyword_init: true) do
        def normalize_name(raw)
          name = raw.to_s.downcase
          name = name.delete_prefix("!") if strip_bang
          name.gsub(name_regex, "_")
        end

        def filename_for(clean_name)
          "#{colon_ok ? clean_name.gsub(':', '_') : clean_name}.rb"
        end

        # Byte-exact header template: frozen-string line, sentinel line, Scope,
        # tool-only Risk/Schema lines around Description, trailing blank line.
        # eval_* parse these lines back and the integrity manifest hashes the
        # whole file, so every byte is contract (pinned by the header-bytes tests).
        def header_lines(name:, scope:, description:, risk:, schema:)
          lines = ["# frozen_string_literal: true",
                   "#{sentinel} #{bang}#{name}",
                   "# Scope: #{scope}"]
          lines << "# Risk: #{risk}" if metadata_lines
          lines << "# Description: #{description}"
          lines << "# Schema: #{schema}" if metadata_lines
          lines << ""
          lines
        end
      end

      COMMAND_KIND = Kind.new(label: "command", sentinel: COMMAND_SENTINEL, bang: "!", name_regex: /[^a-z0-9_:]/,
                              strip_bang: true, colon_ok: true, debug_warn: false, warn_on_unusable: false,
                              metadata_lines: false, global_dir: :global_commands_dir, project_dir: :project_commands_dir).freeze

      TOOL_KIND = Kind.new(label: "tool", sentinel: TOOL_SENTINEL, bang: "", name_regex: /[^a-z0-9_]/,
                           strip_bang: false, colon_ok: false, debug_warn: true, warn_on_unusable: true,
                           metadata_lines: true, global_dir: :global_tools_dir, project_dir: :project_tools_dir).freeze

      def initialize(layout:, manifest_store:, overlay_guard:, integrity:, load_manifest: nil, save_manifest: nil)
        @layout = layout
        @manifest_store = manifest_store
        @overlay_guard = overlay_guard
        @integrity = integrity
        @load_manifest = load_manifest || ->(dir) { @manifest_store.load_manifest(dir) }
        @save_manifest = save_manifest || ->(dir, manifest) { @manifest_store.save_manifest(dir, manifest) }
      end

      # Kind-scoped directory selection: anything but :global lands in the
      # project tree (pre-refactor behavior for both kinds).
      def kind_dir(kind, scope)
        scope.to_sym == :global ? @layout.public_send(kind.global_dir) : @layout.public_send(kind.project_dir)
      end

      # Shared header-field readback (issue #407): both eval paths recover the
      # Description line with the same regex and default text.
      def overlay_description(code, scope, kind_label)
        desc_match = code.match(/# Description:\s*(.*)/)
        desc_match ? desc_match[1].strip : "Custom #{scope} #{kind_label}"
      end

      # Shared save skeleton (issue #407): mkdir → containment check → header →
      # atomic_write → record_hash → { ok:, ... } → rescue { ok:false, error: }.
      def save(kind, name, code, scope:, description:, params_schema: nil, risk: :execute)
        clean_name = kind.normalize_name(name)
        target_dir = kind_dir(kind, scope)
        FileUtils.mkdir_p(target_dir)

        filename = kind.filename_for(clean_name)
        file_path = File.join(target_dir, filename)
        @overlay_guard.ensure_contained_path!(file_path, target_dir)

        # Consent must be checked BEFORE the file appears on disk: recording
        # afterwards on a corrupt manifest would leave an unconsented overlay
        # that the next integrity scan rejects (issue #691).
        @integrity.refuse_corrupt_manifest!(target_dir, :record, filename)

        header = kind.header_lines(name: clean_name, scope: scope, description: description,
                                   risk: risk, schema: params_schema ? JSON.dump(params_schema) : "{}")
        previous = File.file?(file_path) ? File.binread(file_path) : nil
        Platform.atomic_write(file_path, "#{header.join("\n")}\n#{code.strip}\n")
        begin
          @integrity.record_hash(target_dir, filename, scope)
        rescue StandardError
          # Roll back the new bytes so a failed consent never leaves a working
          # overlay in hash drift (AGENTS.md §1.A).
          if previous
            Platform.atomic_write(file_path, previous)
          else
            FileUtils.rm_f(file_path)
          end
          raise
        end
        { ok: true, path: file_path, name: clean_name, scope: scope }
      rescue StandardError => e
        # Audit 1: surfaced to the caller as ok:false; tool kind logs under RUBIK_DEBUG.
        Rubik::Log.warn(:overlay, "[OVERLAY] Failed to save #{kind.label} '#{name}' to #{file_path}: #{e.class}: #{e.message}") if kind.debug_warn && ENV["RUBIK_DEBUG"]
        { ok: false, error: e.message }
      end

      # Shared delete skeleton (issue #407). Symmetric to save for both kinds:
      # same clean_name normalization, scope→dir selection and { ok:, error: }
      # shape. Fail-closed on a corrupt manifest — never wipe it with {}.
      def delete(kind, name, scope:)
        clean_name = kind.normalize_name(name)
        target_dir = kind_dir(kind, scope)
        filename = kind.filename_for(clean_name)
        file_path = File.join(target_dir, filename)
        @overlay_guard.ensure_contained_path!(file_path, target_dir)

        # Re-load and save under the manifest lock: an unlocked cycle erases a
        # consent record another process just wrote, rejecting the overlay as
        # "Unknown overlay file" (issue #748).
        @manifest_store.with_manifest_lock(target_dir) do
          @integrity.refuse_corrupt_manifest!(target_dir, :delete, filename)
          manifest = @load_manifest.call(target_dir)
          manifest.delete(filename)
          @save_manifest.call(target_dir, manifest)
        end

        FileUtils.rm_f(file_path)
        { ok: true, name: clean_name, scope: scope, path: file_path }
      rescue StandardError => e
        { ok: false, error: e.message }
      end

      # Shared load skeleton (issue #407): iterate the verified listing → skip
      # rejected entries → containment check → read → evaluate via the block →
      # collect → rescue+warn.
      def load_entries(kind, entries)
        loaded = []
        entries.each do |meta|
          next if meta[:integrity] == :rejected

          name = meta[:name]
          file_path = meta[:path]
          target_dir = kind_dir(kind, meta[:scope])

          @overlay_guard.ensure_contained_path!(file_path, target_dir)
          code = File.read(file_path)
          if yield(name, code, meta[:scope])
            loaded << name
          elsif kind.warn_on_unusable
            Rubik::Log.warn(:overlay, "[OVERLAY] Custom #{kind.label} '#{name}' from #{file_path} did not evaluate to a usable tool.")
          end
        rescue StandardError => e
          Rubik::Log.error(:overlay, "[OVERLAY] Failed to load custom #{kind.label} '#{name}' from #{file_path}: #{e.class}: #{e.message}")
        end
        loaded
      end
    end
  end
end
