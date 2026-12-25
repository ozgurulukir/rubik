# frozen_string_literal: true

require "zlib"
require "json"
require "fileutils"
require "securerandom"
require "monitor"
require_relative "../log"
require_relative "../platform"
require_relative "../security/audit_log"
require_relative "../security/path_policy"
require_relative "../uris"
require_relative "apply_intent_log"

module Rubik
  module Buffer
    class Snapshot
      # JSON cannot emit invalid UTF-8, so binary buffer contents are tagged
      # and hex-encoded before deflate (issue #628 + #629).
      BINARY_MARKER = "__rubik_binary_hex_v1__"
      HEX_PATTERN = /\A(?:[0-9a-fA-F]{2})*\z/
      # A persisted snapshot is loaded synchronously at startup. Bound the
      # inflate output so a small malicious file cannot exhaust memory.
      MAX_SNAPSHOT_BYTES = 8 * 1024 * 1024
      INFLATE_CHUNK_BYTES = 64 * 1024

      attr_reader :id, :timestamp, :files, :created_at

      def initialize(id: nil, timestamp: nil, files: {}, created_at: nil)
        now = Time.now
        @id = id || SecureRandom.hex(6)
        @timestamp = timestamp || now.to_i
        # Sub-second creation time orders undo steps made in the same second
        # (issue #629); older files without it fall back to their timestamp.
        @created_at = created_at || (timestamp ? timestamp.to_f : now.to_f)
        @files = files
      end

      def to_h
        {
          "id" => @id,
          "timestamp" => @timestamp,
          "created_at" => @created_at,
          "files" => @files
        }
      end

      def self.from_h(hash)
        new(
          id: hash["id"],
          timestamp: hash["timestamp"],
          created_at: hash["created_at"],
          files: hash["files"] || {}
        )
      end

      def compress
        payload = to_h
        payload["files"] = @files.transform_values { |content| encode_file_content(content) }
        json = JSON.dump(payload)
        raise Zlib::DataError, "snapshot exceeds #{MAX_SNAPSHOT_BYTES} bytes" if json.bytesize > MAX_SNAPSHOT_BYTES

        Zlib::Deflate.deflate(json)
      end

      def self.decompress(binary_data)
        inflater = Zlib::Inflate.new
        out = +"".b
        begin
          offset = 0
          until inflater.finished? || offset >= binary_data.bytesize
            chunk = binary_data.byteslice(offset, INFLATE_CHUNK_BYTES)
            offset += chunk.bytesize
            out << inflater.inflate(chunk)
            raise Zlib::DataError, "snapshot exceeds #{MAX_SNAPSHOT_BYTES} bytes" if out.bytesize > MAX_SNAPSHOT_BYTES
          end
          loop do
            tail = inflater.inflate("")
            break if tail.empty? || inflater.finished?

            out << tail
            raise Zlib::DataError, "snapshot exceeds #{MAX_SNAPSHOT_BYTES} bytes" if out.bytesize > MAX_SNAPSHOT_BYTES
          end
          raise Zlib::DataError, "snapshot stream is truncated" unless inflater.finished?
        ensure
          inflater.close
        end

        payload = JSON.parse(out)
        payload["files"] = (payload["files"] || {}).transform_values { |value| decode_file_content(value) }
        from_h(payload)
      end

      def encode_file_content(content)
        return content unless content.is_a?(String)
        return content if content.encoding == Encoding::UTF_8 && content.valid_encoding?

        # Binary-tagged content can still hold valid UTF-8 bytes. Hex-tag it
        # too so JSON.dump never re-encodes it and the encoding round-trips.
        { BINARY_MARKER => content.b.unpack1("H*") }
      end

      def self.decode_file_content(value)
        return value unless value.is_a?(Hash) && value.key?(BINARY_MARKER)

        hex = value[BINARY_MARKER]
        return value unless hex.is_a?(String) && hex.match?(HEX_PATTERN)

        [hex].pack("H*").force_encoding(Encoding::BINARY)
      end
    end

    class SnapshotStore
      attr_reader :storage_dir, :snapshots

      # Issue #589: in-memory snapshots stay per-edit (undo granularity is
      # untouched), but the whole-buffer deflate+disk persist is debounced to
      # at most one write per interval — the IO is the expensive part. The
      # files are durability artifacts: load_snapshots restores them at
      # startup so undo/rollback survive a restart (issue #629).
      # 0 disables debouncing (the historical per-write persistence, still
      # the default so standalone/test stores keep exact per-edit durability).
      DEFAULT_MIN_INTERVAL = 0.0
      # On-disk retention cap: once exceeded, the oldest snapshot files are
      # rotated away (their undo reach is lost, same as an expired redo
      # tail). Keeps a long session from accumulating unbounded snapshot
      # files (issue #589).
      DEFAULT_MAX_SNAPSHOTS = 200
      # Ids minted by Snapshot#initialize are SecureRandom.hex(6). Refuse any
      # other shape on load so a crafted .zdeflate cannot steer file deletion.
      SNAPSHOT_ID_PATTERN = /\A[0-9a-f]{12}\z/

      # @param guard [#verify_path_write!, nil] path verifier; defaults to a
      #   narrow Security::PathPolicy + Security::AuditLog when omitted.
      def initialize(storage_dir: File.join(Rubik::Platform.home_dir, ".rubik", "snapshots", "default"),
                     min_interval: DEFAULT_MIN_INTERVAL,
                     max_snapshots: DEFAULT_MAX_SNAPSHOTS,
                     legacy_storage_dir: nil,
                     guard: nil)
        @storage_dir = storage_dir
        @legacy_storage_dir = normalized_legacy_dir(legacy_storage_dir, storage_dir)
        @min_interval = min_interval.to_f
        @max_snapshots = [max_snapshots.to_i, 1].max
        @guard = guard || Rubik::Security::PathPolicy.new(audit: Rubik::Security::AuditLog.new)
        @snapshots = []
        # id => path for snapshots restored from disk, so rotation can clean
        # up a legacy-directory file instead of looking only canonical.
        @loaded_paths = {}
        @current_index = -1
        @last_file_write_at = nil
        # The store is written from the manager's write path (outside the
        # manager monitor, issue #589) and read by undo/rollback; guard its
        # own index/file state independently.
        @monitor = Monitor.new
        # The state undo-to-beginning restores. Defaults to a clean
        # buffer; consumers that snapshot a pre-existing dirty buffer
        # (e.g. Repair::Loop) record that state explicitly so an aborted
        # operation restores the pending edits instead of wiping them
        # (issue #544).
        @baseline = {}
        FileUtils.mkdir_p(@storage_dir)
      end

      # Records the state that a full undo should restore. Call once,
      # before the first snapshot, when the buffer already holds edits
      # that must survive an aborted operation.
      def record_baseline(buffer_manager)
        @monitor.synchronize do
          @baseline = buffer_manager.snapshot_state
        end
      end

      # Restores persisted snapshots so undo/rollback work after a restart
      # (issue #629). Called once from the composition root at startup.
      # Defensive: a corrupt or incompatible file is skipped with a warning,
      # never allowed to break buffer startup. Idempotent.
      #
      # @return [Integer] number of snapshots restored
      def load_snapshots
        @monitor.synchronize do
          return @snapshots.size if @snapshots.any?

          canonical_paths = glob_snapshots(@storage_dir)
          legacy_paths = @legacy_storage_dir ? glob_snapshots(@legacy_storage_dir) : []
          if @legacy_storage_dir
            Rubik::Log.debug(:buffer,
                             "snapshot scan: canonical=#{@storage_dir} (#{canonical_paths.size}), " \
                             "legacy=#{@legacy_storage_dir} (#{legacy_paths.size})")
            if legacy_paths.any?
              Rubik::Log.warn_once([:snapshot_legacy, @legacy_storage_dir], :buffer,
                                   "reading #{legacy_paths.size} snapshot(s) from legacy dir #{@legacy_storage_dir} " \
                                   "(canonical #{@storage_dir})")
            end
          end
          entries = (canonical_paths + legacy_paths).filter_map do |path|
            snapshot = load_snapshot_file(path)
            [path, snapshot] if snapshot
          end
          entries = dedupe_by_id(entries) if @legacy_storage_dir
          # Second-resolution timestamps tie for rapid edits and glob order
          # follows random hex ids. created_at carries sub-second precision.
          # Every loaded value is validated numeric by load_snapshot_file, so
          # one malformed file can never abort startup here.
          entries.sort_by! { |_path, snapshot| [snapshot.created_at, snapshot.timestamp] }

          excess = entries.size - @max_snapshots
          if excess.positive?
            dropped = entries.shift(excess)
            dropped.each do |entry|
              path = entry[0]
              File.delete(path)
            rescue SystemCallError => e
              Rubik::Log.warn(:buffer, "could not remove excess snapshot #{safe_basename(path)}: #{e.class}")
            end
          end

          @loaded_paths = entries.to_h { |path, snapshot| [snapshot.id, path] }
          @snapshots = entries.map { |_path, snapshot| snapshot }
          @current_index = @snapshots.empty? ? -1 : @snapshots.size - 1
          # Issue #811 step 4: boot replay — recover an apply interrupted by a crash.
          recover_interrupted_apply
          @snapshots.size
        end
      end

      def create_snapshot(buffer_manager, force: false)
        @monitor.synchronize do
          return nil unless buffer_manager.dirty?

          snapshot = Snapshot.new(files: buffer_manager.snapshot_state)

          # Persist BEFORE any list mutation (issue #476 tranche 2): a failed
          # disk write must leave the in-memory snapshot list untouched.
          # Persistence is debounced (issue #589) — a skip inside the window
          # costs only crash-durability granularity, never an undo step.
          # Issue #811 step 3: `force` bypasses the debounce for the pre-apply
          # snapshot, so a crash mid-apply always has a known-good restore point.
          persist_snapshot(snapshot, force: force)

          # Clamp the redo truncation: with @current_index == -1 the range
          # [0..-1] is the WHOLE array, so a fresh snapshot after undoing
          # to empty would be appended after stale snapshots and a later
          # undo would resurrect the discarded edit (issue #544).
          if @current_index < @snapshots.size - 1
            @snapshots = @current_index.negative? ? [] : @snapshots[0..@current_index]
          end

          @snapshots << snapshot
          @current_index = @snapshots.size - 1

          rotate_expired_snapshots
          snapshot
        end
      end

      # Debounced persistence (issue #589): at most one deflate+binwrite per
      # interval. Undo/rollback run from the in-memory snapshot list, so a
      # skipped persist costs only crash-durability granularity, never an
      # undo step.
      def persist_snapshot(snapshot, force: false)
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return false if !force && @min_interval.positive? && @last_file_write_at && now - @last_file_write_at < @min_interval

        # Naming reflects the actual codec: this is Zlib::Deflate (RFC 1951),
        # NOT Zstandard despite the "z" prefix. "zst" was misleading and could
        # fool a tool into trying a zstd decompressor. Kept short to preserve
        # the existing file layout.
        File.binwrite(File.join(@storage_dir, "#{snapshot.id}.zdeflate"), snapshot.compress)
        @last_file_write_at = now
        true
      rescue Zlib::DataError => e
        Rubik::Log.warn(:buffer, "snapshot not persisted: #{e.class}: #{e.message}")
        false
      end

      # Retention cap (issue #589): drop the oldest snapshots beyond the cap
      # and unlink their files. Only undo-unreachable entries may be dropped:
      # @current_index is shifted so it keeps pointing at the same logical
      # snapshot, and a shift below zero folds into the baseline restore.
      def rotate_expired_snapshots
        excess = @snapshots.size - @max_snapshots
        return if excess <= 0

        dropped = @snapshots.shift(excess)
        @current_index -= excess
        @current_index = -1 if @current_index.negative?
        dropped.each do |snapshot|
          path = snapshot_file_path(snapshot.id)
          File.delete(path) if path
        rescue SystemCallError
          nil
        end
      end

      def undo(buffer_manager)
        @monitor.synchronize do
          return false if @current_index.negative?

          if @current_index.zero?
            buffer_manager.restore_snapshot_state(@baseline)
            @current_index = -1
            return true
          end

          @current_index -= 1
          prev_snapshot = @snapshots[@current_index]
          buffer_manager.restore_snapshot_state(prev_snapshot.files)
          true
        end
      end

      def rollback(snapshot_id, buffer_manager)
        @monitor.synchronize do
          target_idx = @snapshots.index { |s| s.id == snapshot_id }
          return false unless target_idx

          target_snapshot = @snapshots[target_idx]
          buffer_manager.restore_snapshot_state(target_snapshot.files)
          @current_index = target_idx
          true
        end
      end

      # Issue #811 step 4: boot recovery for an interrupted multi-file apply.
      # Only a HARD crash (the owning process is gone) leaves an incomplete
      # log; Ruby-level failures write finish!. Recovery replays exactly the
      # recorded pre-apply snapshot's intended, not-yet-settled paths, so it
      # never overwrites an external modification (skip/conflict) or a dirty
      # file the caller did not target. Returns true when a recovery ran.
      def recover_interrupted_apply
        log = ApplyIntentLog.new(@storage_dir)
        return false unless log.recoverable?

        root_dir = log.root_dir
        snapshot = snapshot_for_recovery(log.snapshot_id)
        if snapshot.nil? || root_dir.nil? || !File.directory?(root_dir)
          Rubik::Log.warn(:buffer,
                          "interrupted apply found but no usable pre-apply snapshot/root; leaving files as-is")
          log.clear!
          return false
        end

        settled = log.settled_paths
        intended = log.intended_paths.empty? ? snapshot.files.keys : log.intended_paths
        (intended - settled).each do |rel_path|
          content = snapshot.files[rel_path]
          next if content.nil?
          next unless safe_recovery_path?(rel_path, root_dir)

          Rubik::Platform.atomic_write(File.expand_path(rel_path, root_dir), content)
        end
        log.clear!
        true
      rescue StandardError => e
        Rubik::Log.warn(:buffer, "interrupted-apply recovery failed: #{e.class}: #{e.message}")
        false
      end

      private

      # Recover only the exact snapshot recorded at apply start. A missing id
      # (or a failed persist) means there is no known-good restore point — do
      # not fall back to @snapshots.last, which could be stale.
      def snapshot_for_recovery(id)
        return nil if id.nil?

        @snapshots.find { |snapshot| snapshot.id == id }
      end

      # Recovery writes to the workspace root recorded in the log, so re-verify
      # containment: reject absolute paths, parent traversal, and anything that
      # resolves outside the root (a symlinked intermediate dir included).
      def safe_recovery_path?(rel_path, root_dir)
        rel = rel_path.to_s
        return false if rel.empty? || File.absolute_path?(rel)
        return false if rel.split(%r{[/\\]}).include?("..")
        # A virtual URI key can reach a snapshot through a prefixed spelling
        # (e.g. `./rubik://...`), which the write seam normalises but apply!
        # skips. Recovery must not replay it into a literal `rubik:` dir.
        return false if Rubik::Uris::VIRTUAL_PATH.match?(rel.strip)

        full_path = File.expand_path(rel, root_dir)
        return false unless Rubik::Platform.resolved_path_under?(full_path, root_dir)

        @guard.verify_path_write!(full_path)
        true
      rescue StandardError
        false
      end

      # Issue #715: legacy bare-basename snapshot dirs are still readable.
      # nil when absent or identical to the canonical dir.
      def normalized_legacy_dir(candidate, canonical)
        return nil if candidate.nil?
        return nil if File.expand_path(candidate.to_s) == File.expand_path(canonical.to_s)

        candidate
      end

      def glob_snapshots(dir)
        Dir.exist?(dir) ? Dir.glob(File.join(dir, "*.zdeflate")) : []
      end

      # The same snapshot id can exist in both dirs. Keep the newest
      # created_at; canonical is listed first so it wins an exact tie.
      def dedupe_by_id(entries)
        by_id = {}
        entries.each do |path, snapshot|
          current = by_id[snapshot.id]
          if current
            if current[1].created_at >= snapshot.created_at
              Rubik::Log.debug(:buffer, "snapshot dedupe: dropped #{path} in favor of #{current[0]} (id #{snapshot.id})")
              next
            end
            Rubik::Log.debug(:buffer, "snapshot dedupe: dropped #{current[0]} in favor of #{path} (id #{snapshot.id})")
          end

          by_id[snapshot.id] = [path, snapshot]
        end
        by_id.values
      end

      def load_snapshot_file(path)
        snapshot = Snapshot.decompress(File.binread(path))
        return nil unless snapshot.is_a?(Snapshot) && snapshot.files.is_a?(Hash)
        return nil unless snapshot.id.is_a?(String) && snapshot.id.match?(SNAPSHOT_ID_PATTERN)
        return nil unless snapshot.created_at.is_a?(Numeric) && snapshot.timestamp.is_a?(Numeric)
        return nil unless snapshot.files.all? { |key, value| key.is_a?(String) && value.is_a?(String) }

        snapshot
      rescue StandardError => e
        Rubik::Log.warn(:buffer, "skipping unreadable snapshot #{safe_basename(path)}: #{e.class}: #{safe_message(e)}")
        nil
      end

      # Deletion target for a loaded id: valid shape, resolved under the
      # storage root. Returns nil for anything else (defense in depth).
      def snapshot_file_path(id)
        return nil unless id.is_a?(String) && id.match?(SNAPSHOT_ID_PATTERN)
        return @loaded_paths[id] if @loaded_paths.key?(id)

        path = File.expand_path(File.join(@storage_dir, "#{id}.zdeflate"))
        root = File.expand_path(@storage_dir) + File::SEPARATOR
        path if path.start_with?(root)
      end

      # Snapshot filenames/messages are attacker-influenced; strip control
      # chars so a crafted file cannot forge or repaint a warning line.
      def safe_basename(path)
        File.basename(path.to_s).gsub(/[[:cntrl:]]/, "?")[0, 120]
      end

      def safe_message(error)
        error.message.to_s.gsub(/[[:cntrl:]]/, " ")[0, 200]
      end
    end
  end
end
