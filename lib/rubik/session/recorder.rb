# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require_relative "../log"
require_relative "../platform"
require_relative "../redactor"

module Rubik
  module Session
    class Recorder
      MASK_PATTERNS = Rubik::Redactor::PATTERNS

      MAX_RECENT_EVENTS = 500
      MAX_SESSION_FILE_BYTES = 32 * 1024 * 1024

      attr_reader :session_file, :events

      # The session identity spelled everywhere else (parent_session_id
      # stamps, session listings, LLM session-header derivation): the file
      # basename without extension. Single-homed so a filename-scheme
      # change cannot silently fork downstream spellings.
      def session_id
        File.basename(@session_file.to_s, ".jsonl")
      end

      def initialize(sessions_dir: nil, session_name: nil, root_dir: Dir.pwd, home_dir: ENV.fetch("HOME", nil), max_file_bytes: MAX_SESSION_FILE_BYTES) # rubocop:disable Lint/UnusedMethodArgument -- arayüz kwarg'i korunuyor
        @sessions_dir = sessions_dir || File.join(root_dir, ".rubik", "sessions")
        @max_file_bytes = max_file_bytes
        begin
          FileUtils.mkdir_p(@sessions_dir)
        rescue SystemCallError => e
          Rubik::Log.warn(:session, "Failed to create sessions directory #{@sessions_dir}: #{e.message}") if ENV["RUBIK_DEBUG"]
        end

        filename = sanitized_session_name(session_name) ||
                   "session_#{Time.now.strftime('%Y%m%d_%H%M%S')}_#{Process.pid}_#{(Time.now.to_f * 1000).to_i % 1000}.jsonl"
        @session_file = File.join(@sessions_dir, filename)
        @events = []
        @write_warning_emitted = false
      end

      def record(type, payload)
        masked_payload = mask_payload(payload)
        event = {
          "ts" => Time.now.iso8601,
          "type" => type.to_s,
          "payload" => masked_payload
        }

        push_event(event)
        write_event(event)
        event
      end

      def record_user_turn(text)
        record("user_turn", { "role" => "user", "content" => text })
      end

      # Plan 61: streamed records whether the text was displayed live as
      # chunks — session files become diagnosable when someone later asks
      # "did the answer stream or not?".
      def record_assistant_response(text, tokens: nil, streamed: nil)
        payload = { "role" => "assistant", "content" => text, "tokens" => tokens, "streamed" => streamed }.compact
        record("assistant_response", payload)
      end

      def record_tool_call(tool_name, args, call_id: nil)
        payload = { "tool" => tool_name, "args" => args, "call_id" => call_id }.compact
        record("tool_call", payload)
      end

      def record_tool_result(tool_name, output, status: :ok, call_id: nil)
        payload = { "tool" => tool_name, "output" => output, "status" => status, "call_id" => call_id }.compact
        record("tool_result", payload)
      end

      def record_repl_command(cmd, output)
        record("repl_command", { "command" => cmd, "output" => output })
      end

      # Durability barrier for copies of the live JSONL (issue #598): records
      # are opened, written and closed per event, so there is no buffered
      # writer to flush — this fsync barrier guarantees a save copy taken
      # afterwards never observes a torn tail.
      def flush
        return unless @session_file && File.exist?(@session_file)

        File.open(@session_file, "a", &:fsync)
      rescue StandardError => e
        # The fsync barrier is flush's entire durability promise (a save copy
        # taken afterwards must never observe a torn tail); a failed barrier
        # silently voids it, so the failure can never be invisible.
        Rubik::Log.warn(:session, "[Session] fsync barrier failed for #{@session_file}: #{e.class}: #{e.message}")
        nil
      end

      # Issue #1256: a boot that only typed !quit/!exit must not leave a
      # permanent 1-line session file behind. Discards ONLY this recorder's
      # own session file, and only when every line is positively trivial
      # (exit-command bookkeeping); any doubt — malformed JSON, non-object
      # lines, unknown event types, dialogue/tool events, read errors —
      # keeps the file. Never raises: stop-time finalization runs inside
      # Shell's failure-isolated teardown, and a direct call must be just
      # as safe. Returns true only when the file was deleted.
      def discard_if_empty!
        return false unless @session_file && File.file?(@session_file)
        return false if File.symlink?(@session_file)

        # Canonical-path hygiene: the file itself must not be a link out of
        # its directory. The lexical dirname is resolved too, so a symlinked
        # parent directory (e.g. /tmp -> /private/tmp) still compares equal
        # while a file-level link to elsewhere does not. Containment under
        # @sessions_dir is deliberately NOT required: after a resume/save
        # switch @session_file legitimately points at absorbed/legacy dirs.
        resolved = Rubik::Platform.resolved_path(@session_file, strict: true)
        resolved_dir = resolved && Rubik::Platform.resolved_path(File.dirname(@session_file), strict: true)
        return false if resolved.nil? || resolved_dir.nil? || File.dirname(resolved) != resolved_dir

        File.foreach(@session_file) do |line|
          return false unless trivial_session_line?(line)
        end
        # Re-check after the scan so a link swapped in mid-scan is not followed.
        return false if File.symlink?(@session_file)

        File.delete(@session_file)
        @events = []
        true
      rescue StandardError => e
        Rubik::Log.warn(:session, "[Session] discard_if_empty failed for #{@session_file}: #{e.class}: #{e.message}")
        false
      end

      def switch_session_file(target_file, cleanup_empty_current: true, parent_session_id: nil)
        if cleanup_empty_current && @session_file && File.exist?(@session_file) && File.expand_path(@session_file) != File.expand_path(target_file)
          begin
            lines = File.readlines(@session_file).reject { |l| l.strip.empty? }
            is_empty_or_only_start = lines.empty? || (lines.size == 1 && (
              begin
                ev = JSON.parse(lines.first)
                ev["type"] == "session_start"
              rescue JSON::ParserError
                false
              end
            ))
            File.delete(@session_file) if is_empty_or_only_start
          rescue StandardError => e
            Rubik::Log.warn(:session, "session-file cleanup failed for #{@session_file}: #{e.class}: #{e.message}")
          end
        end

        @session_file = target_file
        @events = []
        if File.exist?(@session_file)
          File.foreach(@session_file) do |line|
            next if line.strip.empty?

            parsed = begin
              JSON.parse(scrub_line(line))
            rescue JSON::ParserError, EncodingError, ArgumentError => e
              # The message would quote session content; log the class only.
              Rubik::Log.debug(:session, "skipped malformed session line (#{e.class})")
              next
            end
            # A valid JSON line that is not an object pushed a nil/array into
            # @events and read_history raised on every later call — skip it
            # like a malformed line (issue #765; class only, never content).
            if parsed.is_a?(Hash)
              push_event(parsed)
            else
              Rubik::Log.debug(:session, "skipped non-object session line (#{parsed.class})")
            end
          end
        end

        record("session_resumed", {
                 "parent_session_id" => parent_session_id || File.basename(target_file, ".jsonl"),
                 "resumed_at" => Time.now.iso8601
               })
      end

      def mask_text(text)
        Rubik::Redactor.redact(text)
      end

      def read_history(limit = 20)
        inputs = @events.select { |e| ["input", "command", "prompt", "user_turn", "repl_command"].include?(e["type"]) }
        inputs.last(limit)
      end

      private

      # !session save rejects traversal and dotfiles; the constructor takes
      # the same care so a caller-supplied name cannot write outside the dir.
      def sanitized_session_name(name)
        return nil if name.nil?

        base = File.basename(name.to_s)
        base unless base.empty? || base.start_with?(".")
      end

      # An unwritable sessions directory must not abort every input: the
      # constructor already degrades on mkdir failure, so recording does too.
      # The event stays in @events; flush/save is where durability is reported.
      def write_event(event)
        rotate_if_oversized!
        File.open(@session_file, "a", 0o600) do |f|
          begin
            f.chmod(0o600)
          rescue SystemCallError => e
            # A chmod failure must not abort the turn; best-effort matches
            # Config::Store#ensure_owner_only! and the secret store.
            Rubik::Log.debug(:session, "could not enforce owner-only session file: #{e.class}: #{e.message}")
          end
          f.puts(Rubik::Platform.safe_json_dump(event))
        end
      rescue SystemCallError, IOError => e
        unless @write_warning_emitted
          @write_warning_emitted = true
          Rubik::Log.warn(:session, "[Session] cannot record to #{@session_file} (#{e.class}: #{e.message}); keeping events in memory")
        end
        nil
      end

      def rotate_if_oversized!
        return unless @max_file_bytes&.positive? && File.exist?(@session_file)
        return unless File.size(@session_file) >= @max_file_bytes

        backup = "#{@session_file}.1"
        # Windows File.rename uses MoveFile, which raises Errno::EEXIST when
        # the backup already exists; clear it first so rotation keeps working.
        FileUtils.rm_f(backup)
        File.rename(@session_file, backup)
        begin
          File.chmod(0o600, backup)
        rescue SystemCallError
          nil
        end
      rescue SystemCallError => e
        Rubik::Log.debug(:session, "could not rotate session file #{@session_file}: #{e.class}: #{e.message}")
      end

      # One raw JSONL line is trivial only when it parses strictly (no
      # scrubbing: a masked-up corrupt line must stay corrupt) as an object
      # whose type is exit bookkeeping. A "command" line qualifies only
      # when its payload is exactly !quit/!exit — anything else (a lone
      # !status, a hash-shaped command payload, repl_command/user_turn/
      # tool lines) keeps the whole file.
      def trivial_session_line?(line)
        parsed = JSON.parse(line)
        return false unless parsed.is_a?(Hash)

        type = parsed["type"]
        return false unless ["command", "session_resumed", "session_start"].include?(type)
        return true unless type == "command"

        payload = parsed["payload"]
        payload.is_a?(String) && ["!quit", "!exit"].include?(payload.strip.downcase)
      rescue JSON::ParserError, EncodingError, ArgumentError
        false
      end

      # Binary-tagged lines are "valid" for any byte, so re-tag as UTF-8
      # before scrubbing; one corrupt line must not hide the whole session.
      def scrub_line(line)
        text = line.encoding == Encoding::ASCII_8BIT ? line.dup.force_encoding(Encoding::UTF_8) : line
        text.scrub
      end

      def push_event(event)
        @events << event
        @events.shift while @events.size > MAX_RECENT_EVENTS
        event
      end

      # SSOT: the subagent channel masks with Redactor.mask_value, so the
      # session recorder must delegate to the very same routine — a second
      # copy of the key vocabulary drifts (camelCase, counter exclusions,
      # env-style assignments) the moment one side is hardened (issue #542).
      def mask_payload(payload)
        Rubik::Redactor.mask_value(payload)
      end
    end
  end
end
