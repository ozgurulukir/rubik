# frozen_string_literal: true

require "English"
require "fileutils"
require "json"
require_relative "../log"
require_relative "replayer"
require_relative "../llm/message_sanitizer"
require_relative "../prompt/context_compactor"
require_relative "../security/redactor"

module Rubik
  module Session
    class Manager
      PROMPT_EVENT_TYPES = ["prompt", "input", "user_turn", "repl_command"].freeze

      def self.project_sessions_dir(root_dir = Dir.pwd)
        File.join(File.expand_path(root_dir), ".rubik", "sessions")
      end

      # Absorb (storage.absorb_artifacts): storage köküne absorbe edilmiş
      # oturum dizini. Recorder oraya yazdığında eski .rubik/sessions yanında
      # görünür kalır; dizin yoksa Dir.directory? zaten atlar. Config threading
      # (review bulgusu 2): recorder storage.root/project OVERRIDE'una saygı
      # duyarak yazar — okuma tarafı da aynı config'i almalı; bare çağrılar
      # (config nil) varsayılan kökte kalır.
      def self.absorbed_sessions_dir(root_dir = Dir.pwd, config = nil)
        Rubik::Storage::Layout.absorbed_sessions_dir(Rubik::Storage::Layout.storage_root(config),
                                                     Rubik::Storage::Layout.project_slug(root_dir, config))
      end

      def self.global_sessions_dir(home_dir = ENV.fetch("HOME", nil))
        File.join(File.expand_path(home_dir || "."), ".rubik", "sessions")
      end

      # Absorbed session dirs in read-preference order: canonical identity
      # first, then the legacy bare-basename dir (issue #715) so sessions
      # written before the digest change stay visible.
      def self.absorbed_sessions_dirs(root_dir = Dir.pwd, config = nil)
        root = Rubik::Storage::Layout.storage_root(config)
        dirs = [absorbed_sessions_dir(root_dir, config)]
        legacy = Rubik::Storage::Layout.legacy_absorbed_sessions_dir(root, root_dir, config)
        dirs << legacy if legacy
        dirs
      end

      # [dir, scope] pairs for readers that need to label project vs global.
      def self.session_search_dirs(root_dir = Dir.pwd, home_dir = ENV.fetch("HOME", nil), config: nil)
        absorbed_sessions_dirs(root_dir, config).map { |dir| [dir, :project] } +
          [[project_sessions_dir(root_dir), :project], [global_sessions_dir(home_dir), :global]]
      end

      def self.list_sessions(root_dir = Dir.pwd, home_dir = ENV.fetch("HOME", nil), config: nil)
        sessions = []
        root = Rubik::Storage::Layout.storage_root(config)
        legacy_dir = Rubik::Storage::Layout.legacy_absorbed_sessions_dir(root, root_dir, config)
        canonical_dir = absorbed_sessions_dir(root_dir, config)

        session_search_dirs(root_dir, home_dir, config: config).each do |dir, scope|
          next unless File.directory?(dir)

          files = Dir.glob(File.join(dir, "*.jsonl"))
          if legacy_dir && dir == legacy_dir && files.any?
            Rubik::Log.warn_once([:session_legacy, dir], :session,
                                 "reading #{files.size} session(s) from legacy dir #{dir} (canonical #{canonical_dir})")
          end
          files.each do |file|
            meta = parse_session_file(file, scope)
            sessions << meta if meta
          end
        end

        # Sort by mtime descending (most recent first)
        sessions.sort_by { |s| s[:mtime] }.reverse
      end

      def self.find_latest_session(root_dir = Dir.pwd, home_dir = ENV.fetch("HOME", nil), exclude_file: nil, config: nil)
        root = Rubik::Storage::Layout.storage_root(config)
        legacy_dir = Rubik::Storage::Layout.legacy_absorbed_sessions_dir(root, root_dir, config)
        canonical_dir = absorbed_sessions_dir(root_dir, config)
        # Absorbed (project-scope) first, then legacy project, then global.
        session_search_dirs(root_dir, home_dir, config: config).map(&:first).each do |dir|
          latest = latest_jsonl_in(dir, exclude_file)
          next unless latest

          if legacy_dir && dir == legacy_dir
            Rubik::Log.warn_once([:session_legacy, dir], :session,
                                 "reading latest session from legacy dir #{dir} (canonical #{canonical_dir})")
          end
          return latest
        end
        nil
      end

      def self.latest_jsonl_in(dir, exclude_file)
        return nil unless File.directory?(dir)

        files = Dir.glob(File.join(dir, "*.jsonl"))
        files.reject! { |f| File.expand_path(f) == File.expand_path(exclude_file) } if exclude_file
        files.sort_by! { |f| File.mtime(f) }
        files.last
      end

      # Resolve an identifier ONLY against recorded session files. An
      # arbitrary existing path must never be treated as a session: resuming
      # one appends event lines to it and wedges later commands when the
      # file is read-only (issue #687).
      def self.find_session(identifier, root_dir = Dir.pwd, home_dir = ENV.fetch("HOME", nil), config: nil)
        id_str = identifier.to_s.strip
        return nil if id_str.empty?

        all = list_sessions(root_dir, home_dir, config: config)

        exact = all.find { |s| s[:id] == id_str || s[:name] == id_str }
        return exact[:path] if exact

        # Prefer a unique prefix; fall back to a unique substring so legacy
        # short ids (e.g. a timestamp tail) still resolve. Ambiguity is
        # refused rather than silently picking whichever session sorts first.
        matches = all.select { |s| s[:id].start_with?(id_str) || s[:name].start_with?(id_str) }
        matches = all.select { |s| s[:name].include?(id_str) } if matches.empty?
        matches.first[:path] if matches.size == 1
      end

      # Delete recorded session files older than `days`, protecting the
      # currently active session file (exclude_file). Project sessions are
      # pruned by default; pass include_global: true to fold in the
      # ~/.rubik/sessions scope. Dry-run by default (apply: false) so
      # callers can preview the blast radius; pass apply: true to actually
      # unlink. Returns a report hash so callers — and tests — can assert
      # on the outcome without touching the disk.
      def self.prune_sessions(days:, root_dir: Dir.pwd, home_dir: ENV.fetch("HOME", nil),
                              exclude_file: nil, apply: false, include_global: false, config: nil)
        days = days.to_f
        days = 7.0 unless days.positive?
        cutoff = Time.now - (days * 86_400)
        protected = exclude_file && File.expand_path(exclude_file.to_s)

        candidates = []
        protected_skipped = 0
        list_sessions(root_dir, home_dir, config: config).each do |s|
          next if s[:scope] == :global && !include_global

          if protected && same_path?(File.expand_path(s[:path]), protected)
            protected_skipped += 1
            next
          end
          candidates << s if s[:mtime] < cutoff
        end

        bytes = candidates.sum { |s| session_file_size(s[:path]) }

        deleted = []
        if apply
          candidates.each do |s|
            File.delete(s[:path])
            deleted << s[:path]
          rescue StandardError
            # a file raced away between listing and unlink — ignore
          end
        end

        {
          cutoff: cutoff,
          older_than_days: days,
          candidates: candidates.size,
          deleted: deleted.size,
          bytes: bytes,
          applied: apply,
          protected_skipped: protected_skipped,
          sample: candidates.first(5).map { |s| s[:id] }
        }
      end

      def self.session_file_size(path)
        File.size(path)
      rescue SystemCallError
        0
      end

      # Case-insensitive on Windows (its filesystem folds case), exact
      # elsewhere — so the protected active-session comparison can never
      # fail to match on casing and let prune delete the live file.
      def self.same_path?(left, right)
        return false if left.nil? || right.nil?

        Rubik::Platform.windows? ? left.casecmp?(right) : left == right
      end

      def self.restore_session(shell, session_file)
        return { ok: false, error: "Session file not found: #{session_file}" } unless File.exist?(session_file)

        event_count = 0
        turns = []
        last_prompt = nil
        line_number = 0

        File.foreach(session_file, mode: "rb") do |line|
          line_number += 1
          next if line.strip.empty?

          event = begin
            JSON.parse(scrub_line(line))
          rescue JSON::ParserError, EncodingError, ArgumentError => e
            # A corrupt line is dropped from the replayed history — say so
            # instead of losing the row in silence (persistence-path
            # honesty; partial writes after a crash are the normal cause).
            redacted = Rubik::Security::Redactor.redact(e.message.to_s)
            Rubik::Log.warn(:session, "session restore: dropping unparseable line #{line_number} from #{session_file} (#{e.class}: #{redacted.chars.first(80).join})")
            next
          end

          unless event.is_a?(Hash)
            # A valid JSON line that is not an object (null/array/integer —
            # hand edit or foreign writer) previously raised past this loop
            # and failed the whole restore, discarding every good line before
            # it. Skip it: one non-object line must not abort the restore
            # (issue #765). Log the class only — never the content.
            Rubik::Log.warn(:session, "session restore: skipping non-object line #{line_number} from #{session_file} (#{event.class})")
            next
          end

          event_count += 1
          type = event["type"].to_s
          payload = event["payload"]

          case type
          when "user_turn"
            content = event_text(payload.is_a?(Hash) ? payload["content"] : payload)
            content = content.sub(/\A!goal\s+/i, "Goal: ")
            content = content.sub(/\A!plan\s+/i, "plan ")
            turns << { role: "user", content: content }
            last_prompt = content
          when "assistant_response"
            content = event_text(payload.is_a?(Hash) ? payload["content"] : payload)
            turns << { role: "assistant", content: content }
          when "repl_command"
            if payload.is_a?(Hash)
              cmd = payload["command"]
              out = payload["output"]
              if cmd && !cmd.to_s.strip.empty?
                # Bang syntax stays out of the restored LLM context (Plan 53 D-8);
                # the session file itself keeps the literal raw command.
                clean = cmd.to_s.delete_prefix("!")
                turns << { role: "user", content: clean }
                last_prompt = clean
                turns << { role: "assistant", content: out.to_s } if out && !out.to_s.strip.empty?
              end
            end
          when "input", "prompt"
            content = event_text(if payload.is_a?(Hash)
                                   payload["raw"] || payload["content"] || payload["input"] || payload
                                 else
                                   payload
                                 end)
            turns << { role: "user", content: content }
            last_prompt = content
          when "output", "assistant"
            content = event_text(if payload.is_a?(Hash)
                                   payload["content"] || payload["output"] || payload
                                 else
                                   payload
                                 end)
            turns << { role: "assistant", content: content }
          end
        end

        if shell.respond_to?(:conversation_history) && shell.conversation_history
          shell.conversation_history.clear
          # Plan 61 D-6/D-12: merge consecutive same-role turns left by
          # failed/legacy sessions, then fit the window to the model's
          # token budget under the shared conversation-window policy.
          turns = Rubik::LLM::MessageSanitizer.normalize(turns)
          ceiling = begin
            spec = shell.config.model_spec(:default)
            shell.llm_registry.effective_input_limit_for(spec["provider"], spec["name"])
          rescue StandardError => e
            Rubik::Log.warn(:session, "input ceiling lookup failed during restore (#{e.class}: #{e.message}); using nil budget")
            nil
          end
          window = Rubik::Prompt::ContextCompactor.trim_history_to_budget(
            turns, ceiling: ceiling,
                   max_entries: Rubik::Prompt::ContextCompactor::DEFAULT_MAX_CONVERSATION_ENTRIES
          )
          window.each { |t| shell.conversation_history << t }
        end

        shell.recorder.switch_session_file(session_file) if shell.respond_to?(:recorder) && shell.recorder

        {
          ok: true,
          path: session_file,
          turns_hydrated: turns.size,
          event_count: event_count,
          last_prompt: last_prompt || "No prompt",
          replayed_count: turns.size
        }
      rescue StandardError => e
        { ok: false, error: "Failed to restore session: #{e.message}" }
      end

      def self.parse_session_file(file, scope)
        return nil unless File.exist?(file)
        return nil if File.empty?(file)

        event_count = 0
        first_line = nil

        File.open(file, "rb") do |f|
          first_line = f.gets
          return nil unless first_line

          # Byte counting keeps a corrupt UTF-8 line from aborting the count.
          last_byte = first_line.getbyte(-1)
          event_count = first_line.bytes.count(10)
          buf = String.new(encoding: Encoding::BINARY)
          while f.read(65_536, buf)
            event_count += buf.bytes.count(10)
            last_byte = buf.getbyte(-1)
          end
          # Count a final line left unterminated by a truncated write.
          event_count += 1 if last_byte && last_byte != 10
        end

        # A first line that parses to a non-object (hand edit: "[1, 2]") must
        # not poison the listing — the session is still healthy (issue #765).
        first_parsed = parse_event_line(first_line)
        first_event = first_parsed.is_a?(Hash) ? first_parsed : {}

        last_prompt = nil
        chunk_size = 4096

        File.open(file, "rb") do |f|
          size = f.size
          pos = size
          buffer = +""

          while pos.positive? && last_prompt.nil?
            read_len = [pos, chunk_size].min
            pos -= read_len
            f.seek(pos)
            chunk = f.read(read_len)
            buffer.prepend(chunk)

            lines = buffer.split("\n")
            buffer = pos.positive? ? (lines.shift || +"") : +""

            lines.reverse_each do |line|
              next if line.strip.empty?

              ev = parse_event_line(line)
              # Skip non-object lines too: an array/integer line raised a
              # TypeError out of the whole listing before (issue #765).
              next unless ev.is_a?(Hash)

              type = ev["type"].to_s
              next unless PROMPT_EVENT_TYPES.include?(type)

              payload = ev["payload"]
              last_prompt = event_text(if payload.is_a?(Hash)
                                         payload["content"] || payload["command"] || payload["raw"] || payload
                                       else
                                         payload
                                       end)
              break
            end
          end
        end

        start_time = first_event["ts"] || File.mtime(file).iso8601

        {
          id: File.basename(file, ".jsonl"),
          name: File.basename(file),
          path: file,
          scope: scope,
          mtime: File.mtime(file),
          start_time: start_time,
          event_count: event_count,
          last_prompt: (last_prompt || "No prompt")[0..50]
        }
      rescue StandardError
        nil
      end

      # Session lines may be binary-tagged or carry a corrupt byte. Re-tag
      # before scrubbing (ASCII-8BIT is "valid" for any byte) so a single bad
      # line cannot make the whole session invisible to listing/restore.
      def self.scrub_line(line)
        text = line.encoding == Encoding::ASCII_8BIT ? line.dup.force_encoding(Encoding::UTF_8) : line
        text.scrub
      end
      private_class_method :scrub_line

      # Legacy/hand-edited files store turns as content-block arrays; extract
      # their text instead of calling String#sub on an Array during restore.
      def self.event_text(value)
        case value
        when String then value
        when Array
          value.filter_map do |part|
            case part
            when String then part
            when Hash then part["text"] || part["content"]
            end
          end.join
        when Hash then value["text"] || value["content"] || value.to_s
        else value.to_s
        end
      end
      private_class_method :event_text

      def self.parse_event_line(line)
        return nil if line.nil?

        JSON.parse(scrub_line(line))
      rescue JSON::ParserError, EncodingError, ArgumentError
        nil
      end
      private_class_method :parse_event_line
    end
  end
end
