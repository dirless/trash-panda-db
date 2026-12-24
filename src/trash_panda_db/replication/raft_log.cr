require "json"
require "digest/crc32"
require "./log_entry"

module TrashPandaDB::Replication
  # On-disk shape of raft_log_meta.json. It used to be the only record of the
  # log's base index; since LOG_FORMAT 2 the log file carries the base itself
  # and this file is a derived copy, still written (and still read) so that
  # directories created by older versions keep working.
  struct RaftLogMeta
    include JSON::Serializable

    getter base_index : Int64
    getter base_term : Int64

    def initialize(@base_index : Int64, @base_term : Int64); end
  end

  # Append-only log persisted as JSONL (one entry per line).
  # Index is offset by @base_index: @entries[0] is the sentinel at index @base_index,
  # @entries[1] is at index @base_index+1, etc. When base_index=0 (no snapshot),
  # the sentinel is at index 0 with term=0, used for prev-log checks.
  #
  # The log file is self-describing: its first line is a header record that
  # carries the base as a sentinel (index/term), followed by the entries at
  # base_index+1 …. Older files (format 1) have no header and get their base
  # from raft_log_meta.json; they are migrated on open.
  #
  # Why the base lives in the file: installing a snapshot replaces every entry
  # below the new base. When the base was only in the metadata file, the write
  # order decided what a crash left behind — writing the base first left the new
  # base pointing at a file full of pre-snapshot entries, and replay slotted
  # those at base_index+1, base_index+2, … , i.e. entry_at answered with
  # entries that were never at those indices. With the base inside the log file,
  # that file is always internally consistent, and the metadata can be stale
  # without consequence.
  #
  # Threading: every read and every mutation of @entries / @base_index /
  # @base_term / @file goes through @mu. The log is mutated from several fibers
  # (connection fibers appending entries, the apply fiber compacting it after a
  # snapshot), and a rewrite swaps the whole entry array and the file handle;
  # without one lock a concurrent append can land in the array being discarded
  # or write to the handle that is being closed and reopened. A single lock on
  # the log itself — rather than the node's @mu — makes the class safe for any
  # caller, and the lock ordering is always node @mu → log @mu because the log
  # never calls back into the node.
  #
  # @mu is not reentrant: public methods take it and then call the private
  # `*_unlocked` helpers, never each other.
  class RaftLog
    # Raised when the log or its metadata on disk cannot be trusted. A node
    # must not run on a mis-indexed log: it would vote and replicate on entries
    # it never agreed to.
    class CorruptError < Exception
    end

    # Bumped only when the layout of raft_log.jsonl changes.
    #   1 — bare entry lines, base index in raft_log_meta.json
    #   2 — the same entry lines preceded by a header line
    #   3 — every entry line carries a trailing `,"crc":"xxxxxxxx"` field: the
    #       CRC32 (8 lowercase hex digits) of the entry JSON without that
    #       field. A line whose CRC is missing or wrong in a format-3 file is
    #       a torn/corrupted record: replay skips it (exactly like an
    #       unparseable line) and rewrites the file without it, so a torn
    #       tail healed by a crash can never be silently accepted as a valid
    #       entry with altered SQL. Format 1/2 files need no CRC field and
    #       are rewritten as format 3 on open; a format-3 file is NOT
    #       downgraded by older builds (they refuse log_format > 2 rather
    #       than guessing), so upgrading is a one-way door for the log file.
    LOG_FORMAT = 3

    # R-08 (#218): receive-path bounds on AppendEntries, applied in
    # append_entries before any mutation. The sender-side caps in
    # raft_node.cr (MAX_ENTRIES_PER_RPC=200, MAX_BATCH_BYTES=3 MiB of
    # entry JSON per RPC) bound only an honest leader; without a bound
    # here a spoofed leader streams entries forever and the retained
    # log (in memory and raft_log.jsonl on disk) grows without limit.
    #
    # Per-entry sql: 3 MiB, deliberately mirroring the sender's
    # MAX_BATCH_BYTES and the apply-side MAX_REPLICATED_SQL_BYTES
    # (raft_node.cr) so the three bounds agree. A legitimate entry is a
    # single client statement with args inlined; the 1 MiB client line
    # is NOT the right ceiling — it caps the whole JSON envelope
    # (sql + args), and inlining a blob arg hex-expands it 2x (X'…'),
    # so legitimate inlined SQL can exceed 1 MiB. No legitimate entry
    # can exceed 3 MiB: the sender breaks an empty batch rather than
    # emit one larger than MAX_BATCH_BYTES of entry JSON, so an entry
    # over this cap is one no honest leader ever sent.
    #
    # Retained log: 100_000 entries / 256 MiB of sql (see
    # retained_sql_bytes). Compaction flow: ONLY the leader compacts
    # locally — apply_committed_unlocked calls take_snapshot once
    # @last_applied - @snapshot_last_index >= SNAPSHOT_INTERVAL (256),
    # which compact_to's everything up to the snapshot (or the leader
    # forces a snapshot to serve a lagging follower). A follower never
    # compacts on its own: its log shrinks only when the leader sends
    # InstallSnapshot (install_snapshot). So a follower legitimately
    # accumulates every entry since its last installed snapshot, and a
    # long-lived follower that never falls behind the leader's base
    # never compacts at all — retained growth is structural, not a
    # sign of attack. The bounds are therefore set orders of magnitude
    # above the leader's ~256-entry snapshot window (~400x / ~1000x
    # the interval) and well above any catch-up burst (sender batches
    # of 200 entries), while still capping the damage: an attacker
    # must stop at 256 MiB / 100k entries instead of filling the disk.
    # 256 MiB is also 256x the per-entry cap, so it binds only on
    # entry COUNT (many small entries), and 100k entries at the 3 MiB
    # per-entry max would be 300 GiB — in practice the byte cap binds
    # first for large entries, the count cap for floods of tiny ones.
    #
    # Exceeding a bound rejects the whole batch (returns false, no
    # mutation) — the same contract as the other append_entries
    # rejections, which the leader reads as "back up / resend", and
    # handle_append_entries reports it via the usual conflict hint.
    # The conciliation path is a snapshot: once the real leader's
    # InstallSnapshot lands (install_snapshot replaces the prefix),
    # retained drops back under the bound and replication resumes.
    # The bound is computed on the NET effect of the batch (see
    # append_entries): heartbeats, idempotent resends, and batches
    # that truncate a conflicting suffix on an already-full log stay
    # admissible, since they do not grow the retained log.
    MAX_ENTRY_SQL_BYTES   = 3 * 1024 * 1024
    MAX_RETAINED_ENTRIES  = 100_000
    MAX_RETAINED_SQL_BYTES = 256 * 1024 * 1024

    @base_index : Int64
    @base_term : Int64
    @path : String?
    @meta_path : String?
    @file : File?
    @entries : Array(LogEntry)
    @mu = Mutex.new

    def initialize(data_dir : String? = nil)
      @base_index = 0_i64
      @base_term = 0_i64
      if dir = data_dir
        @path = File.join(dir, "raft_log.jsonl")
        @meta_path = File.join(dir, "raft_log_meta.json")
        Dir.mkdir_p(dir)
        meta = read_log_meta
        @entries = [LogEntry.new(0_i64, 0_i64, "")]
        needs_rewrite = replay(meta)
        if needs_rewrite
          # Format-1 file or a torn tail: rewrite once, so that every later
          # append lands in a self-describing file.
          rewrite_file
          write_log_meta
        elsif meta.nil? || meta.base_index != @base_index || meta.base_term != @base_term
          # The file is authoritative; refresh the derived copy. The expected
          # cause is a crash between the log rename and the metadata rename in
          # install_snapshot, which is precisely the window this design makes
          # harmless.
          write_log_meta
        end
        @file ||= File.open(@path.not_nil!, "a")
      else
        @entries = [LogEntry.new(0_i64, 0_i64, "")]
      end
    end

    def entries : Array(LogEntry)
      @mu.synchronize { @entries.dup }
    end

    def base_index : Int64
      @mu.synchronize { @base_index }
    end

    def base_state : Tuple(Int64, Int64)
      @mu.synchronize { {@base_index, @base_term} }
    end

    def last_index : Int64
      @mu.synchronize { last_index_unlocked }
    end

    private def last_index_unlocked : Int64
      @base_index + @entries.size - 1
    end

    def last_term : Int64
      @mu.synchronize { @entries.last.term }
    end

    def term_at(index : Int64) : Int64
      @mu.synchronize { term_at_unlocked(index) }
    end

    # Slot of log `index` in @entries, or nil when the index names no slot:
    # below the base, beyond the last entry, or so far beyond the base that
    # the offset cannot fit the Int32 slot arithmetic (R-11, issue #221).
    # Every hostile-index entry point goes through here so an attacker-
    # supplied index can never raise OverflowError from an unchecked
    # `to_i32` mid-handler; callers translate nil into their documented
    # out-of-range result (0 / nil / false / empty). The bounds are
    # compared in Int64 before any narrowing: @base_index >= 0 and
    # @entries.size fits Int32, so `index - @base_index` cannot overflow
    # once `index <= last_index_unlocked` is established.
    private def slot_at(index : Int64) : Int32?
      return nil if index < @base_index
      return nil if index > last_index_unlocked
      (index - @base_index).to_i32
    end

    private def term_at_unlocked(index : Int64) : Int64
      slot = slot_at(index)
      return 0_i64 if slot.nil?
      @entries[slot].term
    end

    # First index carrying `term`, or last_index + 1 when the log holds no
    # entry of that term. The AppendEntries conflict hint (issue #101):
    # a leader probing at prev_log_index can jump straight to the start of
    # the follower's conflicting term instead of stepping back one RPC
    # window at a time. Snapshot-compacted prefixes are invisible here: if
    # the term only exists at or below the base, the base sentinel's term
    # is compared, so the answer never goes below base_index.
    def first_index_of_term(term : Int64) : Int64
      @mu.synchronize do
        slot = @entries.index { |e| e.term == term }
        slot ? @base_index + slot.to_i64 : last_index_unlocked + 1
      end
    end

    # Highest index in the log carrying a term <= `term` (a leader may hold
    # that term at or after the conflicting index), or base_index when no
    # entry qualifies. Pairs with first_index_of_term so the leader can
    # skip a whole follower term the leader never held (Raft §5.3-style
    # fast backup, cf. MIT 6.824 lab guidance).
    def last_index_at_least(term : Int64) : Int64
      @mu.synchronize do
        slot = @entries.rindex { |e| e.term <= term }
        slot ? @base_index + slot.to_i64 : @base_index
      end
    end

    def entry_at(index : Int64) : LogEntry?
      @mu.synchronize { entry_at_unlocked(index) }
    end

    private def entry_at_unlocked(index : Int64) : LogEntry?
      slot = slot_at(index)
      return nil if slot.nil?
      @entries[slot]
    end

    # Append a SQL (or no-op) entry and persist it.
    def append(term : Int64, sql : String) : LogEntry
      @mu.synchronize do
        idx = last_index_unlocked + 1
        entry = LogEntry.sql_entry(term, idx, sql)
        begin
          persist(entry)
        rescue ex
          rewrite_file rescue nil
          raise CorruptError.new("failed to persist Raft log entry #{idx}: #{ex.message}")
        end
        @entries << entry
        entry
      end
    end

    # Append a membership-change entry and persist it.
    def append_add_node(term : Int64, node_id : String, raft_addr : String, client_addr : String, members : Array(LogEntry::Member)? = nil) : LogEntry
      @mu.synchronize do
        idx = last_index_unlocked + 1
        entry = LogEntry.add_node(term, idx, node_id, raft_addr, client_addr, members)
        begin
          persist(entry)
        rescue ex
          rewrite_file rescue nil
          raise CorruptError.new("failed to persist Raft log entry #{idx}: #{ex.message}")
        end
        @entries << entry
        entry
      end
    end

    # Append a full-configuration entry (used to cancel an abandoned add).
    def append_config(term : Int64, members : Array(LogEntry::Member)) : LogEntry
      @mu.synchronize do
        idx = last_index_unlocked + 1
        entry = LogEntry.config(term, idx, members)
        begin
          persist(entry)
        rescue ex
          rewrite_file rescue nil
          raise CorruptError.new("failed to persist Raft log entry #{idx}: #{ex.message}")
        end
        @entries << entry
        entry
      end
    end

    # Append entries from a leader, truncating any conflicting suffix.
    # One fsync covers the entire batch rather than one per entry.
    # Returns true if any entries were newly appended.
    def append_entries(prev_index : Int64, prev_term : Int64, new_entries : Array(LogEntry), leader_term : Int64? = nil) : Bool
      @mu.synchronize do
        return false if prev_index < @base_index
        return false if term_at_unlocked(prev_index) != prev_term
        # prev_index beyond the last entry has no slot: term_at_unlocked
        # returns 0 there, so a hostile prev_term of 0 would otherwise
        # pass the check above and then fail (or wrap) at the slot cast
        # below. The sentinel at base_index is the lowest valid prev.
        return false if prev_index > last_index_unlocked
        # R-11/R-04 defense in depth: a leader may only append entries
        # from its own term or earlier, never from a future term it does
        # not hold. Callers that know the RPC term pass it; nil (direct
        # log/test callers) skips the check, leaving prev_term as the
        # only gate.
        if lt = leader_term
          return false if new_entries.any? { |e| e.term > lt }
        end

        new_entries.each_with_index do |entry, i|
          return false if entry.index != prev_index + 1 + i.to_i64
        end

        # R-08 (#218): per-entry sql bound (see MAX_ENTRY_SQL_BYTES).
        # Judged on bytesize, not size: sql is UTF-8 and the disk/Lex
        # cost scales with bytes. Checked for every entry in the
        # batch even one that would be an idempotent skip below — an
        # oversize entry must not enter (or be reported as already
        # held in) the log, and rejecting the whole batch keeps the
        # no-partial-mutation contract.
        return false if new_entries.any? { |e| e.sql.bytesize > MAX_ENTRY_SQL_BYTES }

        # R-08 (#218): retained-log bound (see MAX_RETAINED_*). Computed
        # on the batch's NET effect, mirroring the conflict-truncation
        # walk below: slots at/after the first term conflict are
        # dropped and replaced, slots that already match this leader's
        # term are skipped. Only the entries this batch would actually
        # leave behind count, so heartbeats (empty batch), idempotent
        # resends, and a truncation that SHRINKS an at-bound log all
        # pass; a batch that would push the retained log over the
        # bound is rejected whole (no mutation), and the leader must
        # reconcile via InstallSnapshot to shrink below the bound.
        unless batch_within_retained_bounds?(prev_index, new_entries)
          return false
        end

        needs_sync = false
        original_entries = @entries.dup
        begin
        base_slot = slot_at(prev_index).not_nil!
        new_entries.each_with_index do |entry, i|
          slot = (base_slot + 1 + i).to_i32
          if slot < @entries.size
            if @entries[slot].term != entry.term
              truncate_from(slot)   # rewrites + fsyncs the prefix
              @entries << entry
              write_to_file(entry)
              needs_sync = true
            end
            # else: already have this entry, skip
          else
            @entries << entry
            write_to_file(entry)
            needs_sync = true
          end
        end
        sync_file if needs_sync
        rescue ex
          @entries = original_entries
          rewrite_file rescue nil
          raise ex
        end
        true
      end
    end

    # R-08 (#218): total bytesize of the `sql` field over the retained
    # entries (everything after the base sentinel). The sentinel's sql
    # is "" by construction. Summed live from @entries so there is no
    # second counter to keep in sync across append/truncate/compact/
    # install_snapshot; the walk is the same O(retained) shape as
    # entries_from's slice and append_entries already holds @mu.
    private def retained_sql_bytes : Int64
      total = 0_i64
      @entries.each_with_index do |e, i|
        next if i == 0
        total += e.sql.bytesize.to_i64
      end
      total
    end

    # R-08 (#218): would appending `new_entries` after a verified
    # prev_index (prev_index <= last_index, contiguous indices — both
    # already checked by the caller) leave the retained log within
    # MAX_RETAINED_ENTRIES / MAX_RETAINED_SQL_BYTES? Walks the batch
    # the way append_entries below will: a slot whose existing term
    # differs truncates the suffix (those bytes stop counting) and
    # the incoming entry counts instead; a slot whose term matches is
    # an idempotent resend and counts nothing new; slots past the
    # current end count in full. An already-over-bound log (written
    # before this bound, or grown via the local append path) therefore
    # still admits heartbeats, resends, and shrinking truncations,
    # and rejects only net growth — it recovers as soon as a snapshot
    # (install_snapshot / compact_to) brings it back under the bound,
    # with no operator intervention.
    private def batch_within_retained_bounds?(prev_index : Int64, new_entries : Array(LogEntry)) : Bool
      return true if new_entries.empty?
      base_slot = slot_at(prev_index).not_nil!
      before_bytes = retained_sql_bytes

      # Slots [base_slot+1, first_conflict) already hold this leader's
      # entries (matching term): idempotent resends, no growth. The
      # first conflicting slot truncates the suffix (truncate_from):
      # every pre-batch entry from there on is dropped, and every
      # incoming entry from there on is newly appended. Entries past
      # the old end are all newly appended.
      first_new = new_entries.size # index into new_entries
      new_entries.each_with_index do |entry, i|
        slot = base_slot + 1 + i
        if slot >= @entries.size
          first_new = i
          break
        end
        if @entries[slot].term != entry.term
          first_new = i
          break
        end
      end
      return true if first_new == new_entries.size

      added = new_entries[first_new..]
      trunc_slot = base_slot + 1 + first_new
      dropped_count = trunc_slot < @entries.size ? @entries.size - trunc_slot : 0
      dropped_bytes = 0_i64
      (trunc_slot...@entries.size).each { |s| dropped_bytes += @entries[s].sql.bytesize.to_i64 } if dropped_count > 0
      added_bytes = 0_i64
      added.each { |e| added_bytes += e.sql.bytesize.to_i64 }

      return false if (@entries.size - 1) - dropped_count + added.size > MAX_RETAINED_ENTRIES
      return false if before_bytes - dropped_bytes + added_bytes > MAX_RETAINED_SQL_BYTES
      true
    end

    # Entries from (start+1) to last_index, inclusive.
    # Optional limit caps the slice so AppendEntries messages stay small.
    def entries_from(start : Int64, limit : Int32 = Int32::MAX) : Array(LogEntry)
      @mu.synchronize do
        # start below the base names entries already compacted away:
        # clamp to the base sentinel so the slice starts at base+1
        # instead of wrapping a negative slot to the array tail (wrong
        # entries, R-11). start at/after last_index has nothing to send.
        return [] of LogEntry if start >= last_index_unlocked
        first_index = (start < @base_index ? @base_index : start) + 1
        slot = slot_at(first_index)
        return [] of LogEntry if slot.nil?
        return [] of LogEntry if limit <= 0
        slice = @entries[slot..]
        limit < slice.size ? slice[0, limit] : slice
      end
    end

    # Returns all entries strictly after the given index.
    def entries_after(index : Int64) : Array(LogEntry)
      @mu.synchronize do
        # Same lower-bound clamp as entries_from: an index below (or far
        # below) the base yields the retained suffix from base+1, never a
        # negative slot wrapping to the tail, and an index at/after the
        # last entry yields nothing instead of raising on the cast.
        return [] of LogEntry if index >= last_index_unlocked
        first_index = (index < @base_index ? @base_index : index) + 1
        slot = slot_at(first_index)
        return [] of LogEntry if slot.nil?
        @entries[slot..]
      end
    end

    # Replace the entire log with a snapshot sentinel plus the entries that
    # follow it. Returns once both the log file and its metadata are durable.
    #
    # The ordering here is the whole point: the log file is rewritten first,
    # and it carries the new base index in its header. A crash between the two
    # writes leaves a log file describing the new base next to a stale
    # raft_log_meta.json, which replays correctly because the file wins. Doing
    # it the other way round (base first) left old entries slotted after a new
    # sentinel — the bug this replaces.
    def install_snapshot(snapshot_index : Int64, snapshot_term : Int64, remaining_entries : Array(LogEntry)) : Nil
      @mu.synchronize do
        install_snapshot_unlocked(snapshot_index, snapshot_term, remaining_entries)
      end
    end

    # Compact the log to a snapshot boundary in a single atomic step: keep the
    # entries after snapshot_index, replace everything up to it with a single
    # sentinel at the snapshot boundary, and rewrite the file.
    #
    # The snapshot caller must use this rather than entries_after +
    # install_snapshot: between those two calls a connection fiber could append
    # (or truncate) the log, and installing the already-captured remainder
    # would silently drop the new entries. Returns false, changing nothing,
    # when the boundary no longer matches — a concurrent AppendEntries
    # truncation or a newer installed snapshot won the race, and the caller
    # must not advance its snapshot/applied markers.
    def compact_to(snapshot_index : Int64, snapshot_term : Int64) : Bool
      @mu.synchronize do
        return false if snapshot_index < @base_index
        slot = slot_at(snapshot_index)
        return false if slot.nil?
        return false unless @entries[slot].term == snapshot_term

        remaining = @entries[(slot + 1)..]
        before_replace_hook
        @base_index = snapshot_index
        @base_term = snapshot_term
        @entries = [LogEntry.new(snapshot_term, snapshot_index, "")] + remaining
        rewrite_file
        write_log_meta
        true
      end
    end

    private def install_snapshot_unlocked(snapshot_index : Int64, snapshot_term : Int64, remaining_entries : Array(LogEntry)) : Nil
      @base_index = snapshot_index
      @base_term = snapshot_term
      sentinel = LogEntry.new(snapshot_term, snapshot_index, "")
      @entries = [sentinel] + remaining_entries
      rewrite_file
      write_log_meta
    end

    private def truncate_from(slot : Int32)
      @entries = @entries[0...slot]
      rewrite_file
    end

    # Test seams, invoked while @mu is held so a spec can prove that a
    # concurrent append cannot interleave with a log rewrite (a correct mutex
    # parks that append until the rewrite is done). Nil in production. A hook
    # must not call back into the log it was invoked from: @mu is not
    # reentrant.
    @@before_replace_hook : Proc(Nil)? = nil
    @@after_close_hook : Proc(Nil)? = nil

    def self.before_replace_hook=(hook : Proc(Nil)?)
      @@before_replace_hook = hook
    end

    def self.after_close_hook=(hook : Proc(Nil)?)
      @@after_close_hook = hook
    end

    private def before_replace_hook
      @@before_replace_hook.try &.call
    end

    private def after_close_hook
      @@after_close_hook.try &.call
    end

    # Load the log file. Returns true when the file must be rewritten: it is a
    # format-1 file, it does not exist yet, or it holds a torn record.
    private def replay(meta : RaftLogMeta?) : Bool
      path = @path.not_nil!
      needs_rewrite = false
      truncated_tail = false
      format = 0

      if File.exists?(path)
        File.open(path, "r") do |file|
        file.each_line do |raw|
          line = raw.strip
          next if line.empty?
          next if truncated_tail

          if format == 0
            if header = parse_log_header(line)
              # parse_log_header leaves the on-disk version in @file_format:
              # 2 = legacy unchecksummed file (rewrite as v3 on open);
              # 3 = checksummed entries (verify every line's CRC below).
              format = @file_format
              needs_rewrite = true if format < LOG_FORMAT
              @base_index = header.base_index
              @base_term = header.base_term
              @entries = [LogEntry.new(@base_term, @base_index, "")]
              next
            end
            # No header: the file predates LOG_FORMAT 2, so its first line is
            # the entry after the sentinel and the base lives in the metadata.
            format = 1
            needs_rewrite = true
            @base_index = meta.try(&.base_index) || 0_i64
            @base_term = meta.try(&.base_term) || 0_i64
            @entries = [LogEntry.new(@base_term, @base_index, "")]
          end

          if format >= LOG_FORMAT && !valid_entry_crc?(line)
            # Format-3 line with a missing/wrong CRC32: torn or corrupted
            # record. Treat it exactly like an unparseable line below --
            # skip it (later lines still carry the indices this slot
            # expects, and the index check below still applies to every
            # accepted entry) and rewrite the file to drop it. Verifying
            # the CRC before parsing means bit-rot that leaves valid JSON
            # with altered SQL is caught here instead of replayed.
            needs_rewrite = true
            truncated_tail = true
            next
          end

          entry = LogEntry.from_json(line) rescue nil
          if entry.nil?
            # Appends are fsynced in batches, so a crash can leave one
            # partially written line. Truncate the suffix so later records
            # cannot be misplaced behind a dropped line.
            needs_rewrite = true
            truncated_tail = true
            next
          end

          if format == 1 && entry.index <= @base_index
            # A format-1 directory caught by the crash this format exists to
            # remove: the metadata advanced to the snapshot boundary but the
            # file still holds the pre-snapshot entries. They are at or below
            # the base, i.e. outside the log, so drop them instead of letting
            # them shift the entries above them.
            needs_rewrite = true
            next
          end

          expected = last_index_unlocked + 1
          unless entry.index == expected
            raise CorruptError.new(
              "raft_log.jsonl is inconsistent: found entry #{entry.index} where index #{expected} belongs " \
              "(base_index=#{@base_index}, format #{format}). Replay would place entries at the wrong indices."
            )
          end
          @entries << entry
        end
        end
      end

      # format 0 means the file was absent or held no records: write it with a
      # header so the base index is recoverable from the file alone.
      needs_rewrite || format == 0
    end

    # On-disk version of the file currently being replayed (2 or 3 once a
    # header was parsed); set by parse_log_header, read by replay.
    @file_format : Int32 = 0

    # The first line of a LOG_FORMAT 2+ file, or nil for a line that is an entry
    # (format-1 file). The header is sentinel-shaped, so its "index"/"term" are
    # the base index/term. A line that does not parse at all is left to
    # `replay`, which treats it as a torn record; a format this build does not
    # know is refused rather than guessed at.
    private def parse_log_header(line : String) : RaftLogMeta?
      json = JSON.parse(line)
      return nil unless json.as_h?.try(&.has_key?("log_format"))
      version = json["log_format"].as_i
      if version > LOG_FORMAT
        raise CorruptError.new("raft_log.jsonl uses log format #{version}; this build reads up to #{LOG_FORMAT}")
      end
      @file_format = version.to_i32
      RaftLogMeta.new(json["index"].as_i64, json["term"].as_i64)
    rescue ex : CorruptError
      raise ex
    rescue
      nil
    end

    # CRC32 (8 lowercase hex digits) of an entry's JSON without the crc
    # field. The writers below produce exactly one shape --
    # `<json-without-closing-brace>,"crc":"xxxxxxxx"}` -- so verification
    # strips that fixed suffix rather than re-serializing (re-serialization
    # would have to reproduce field order/escaping byte-for-byte).
    private def entry_crc32(json_without_crc : String) : String
      crc = Digest::CRC32.new
      crc.update(json_without_crc.to_slice)
      IO::ByteFormat::BigEndian.decode(UInt32, crc.final).to_s(16).rjust(8, '0')
    end

    # The on-disk line for an entry: its JSON with the CRC32 field appended
    # before the closing brace.
    private def entry_line(entry : LogEntry) : String
      json = entry.to_json
      body = json.ends_with?("}") ? json[0...-1] : json
      %(#{body},"crc":"#{entry_crc32(json)}"})
    end

    # True iff `line` is `<body>,"crc":"xxxxxxxx"}` with a CRC32 matching
    # `body`. Any other shape (no field, non-hex, truncated) is invalid.
    private def valid_entry_crc?(line : String) : Bool
      return false unless line.ends_with?("}")
      suffix_size = 18
      return false if line.bytesize <= suffix_size
      # Slice by bytes: suffix_size is an ASCII byte count, and character
      # indexing on a corrupt multi-byte line could raise IndexError here.
      body = line.byte_slice(0, line.bytesize - suffix_size)
      suffix = line.byte_slice(line.bytesize - suffix_size, suffix_size)
      return false unless suffix.starts_with?(",\"crc\":\"") && suffix.ends_with?("\"}")
      hex = suffix.byte_slice(8, 8)
      return false unless hex.bytesize == 8
      hex == entry_crc32(body + "}")
    rescue
      false
    end

    private def write_to_file(entry : LogEntry)
      if f = @file
        f.puts(entry_line(entry))
        f.flush
      end
    end

    private def sync_file
      if f = @file
        f.fsync
      end
    end

    private def persist(entry : LogEntry)
      write_to_file(entry)
      sync_file
    end

    # Replace the log file with the in-memory log: temp file, fsync, atomic
    # rename over the old file, parent-dir fsync. A crash therefore leaves
    # either the whole old file or the whole new one, never a mix of the two.
    private def rewrite_file
      if f = @file
        f.close
      end
      after_close_hook
      if path = @path
        tmp = path + ".tmp"
        File.open(tmp, "w") do |file|
          file.puts(log_header_json)
          @entries.each_with_index do |e, i|
            next if i == 0  # the sentinel is the header line
            file.puts(entry_line(e))
          end
          file.fsync
        end
        File.rename(tmp, path)
        fsync_dir(path)
        @file = File.open(path, "a")
      end
    end

    # ── Log metadata persistence ──────────────────────────────────────────────

    # Header line of the log file: the sentinel itself plus a format marker, so
    # the base index survives even if raft_log_meta.json does not (or is stale).
    # It carries "index"/"term" so that tools which assume every line of
    # raft_log.jsonl is an entry still read something meaningful.
    private def log_header_json : String
      %({"type":"sentinel","term":#{@base_term},"index":#{@base_index},"sql":"","log_format":#{LOG_FORMAT}})
    end

    private def write_log_meta
      mpath = @meta_path || return
      write_json_atomic(mpath, RaftLogMeta.new(@base_index, @base_term).to_json)
    end

    private def write_json_atomic(path : String, json : String) : Nil
      tmp = path + ".tmp"
      File.open(tmp, "w") { |f| f.print(json); f.fsync }
      File.rename(tmp, path)
      fsync_dir(path)
    end

    private def fsync_dir(path : String) : Nil
      File.open(File.dirname(path), "r") { |f| f.fsync }
    end

    # The metadata is derived from the log file, but a file we cannot parse
    # means the directory is not what we think it is: raise rather than
    # silently pretend base_index/base_term are 0, which would drop the
    # snapshot boundary and make the node replicate entries at wrong indices.
    # An absent file is legitimate (no snapshot installed yet, and format-1
    # logs may predate the metadata file).
    private def read_log_meta : RaftLogMeta?
      mpath = @meta_path || return nil
      return nil unless File.exists?(mpath)
      RaftLogMeta.from_json(File.read(mpath))
    rescue ex
      raise CorruptError.new(
        "cannot read #{mpath}: #{ex.message || ex.class.name}. " \
        "Delete it only if the first line of raft_log.jsonl carries a log_format marker."
      )
    end

    def close
      @mu.synchronize { @file.try &.close }
    end
  end
end
