require "digest/crc32"
require "./constants"
require "./durability"

module TrashPandaDB::Storage
  # Write-ahead log. Frames are appended sequentially; a commit frame (flag bit 0)
  # makes all preceding unflushed frames durable. The WAL is replayed on open if
  # the previous session crashed before checkpoint.
  #
  # Thread/fiber safety: callers hold the connection mutex; WAL itself is unsynchronized.
  class WAL
    # page_no (1-based) → page bytes for committed frames not yet checkpointed
    getter committed : Hash(UInt32, Bytes)

    # Allocator state (page_count, free_list_head) recorded by the last
    # committed transaction's sentinel during replay, or nil when that
    # transaction carried no state (legacy WALs, or a WAL that has never
    # committed).  The pager treats this as authoritative when present:
    # see Pager#load_header.
    getter committed_state : Tuple(UInt32, UInt32)?
    getter committed_header : Tuple(Int64, Int32, Int32)?
    getter committed_effective_version : UInt32?
    getter poisoned : Bool
    getter valid_end_offset : Int64

    # page_no → page bytes for the current (not yet committed) transaction
    getter dirty : Hash(UInt32, Bytes)

    # Stack of (savepoint_name, snapshot_of_dirty) pairs. Snapshots hold page
    # references, not copies: pages are immutable once staged (write_page
    # copies its input and replaces the entry wholesale), so a later write
    # to a savepointed page allocates a fresh buffer instead of mutating the
    # snapshot's. That is the copy-on-write boundary — pushing a savepoint
    # costs one hash dup, however many pages are dirty.
    @savepoints = Array(Tuple(String, Hash(UInt32, Bytes))).new

    def initialize(@path : String?)
      @committed = Hash(UInt32, Bytes).new
      @committed_state = nil
      @committed_header = nil
      @committed_effective_version = nil
      @poisoned = false
      @valid_end_offset = WAL_HEADER_SIZE.to_i64
      @dirty     = Hash(UInt32, Bytes).new
      @savepoints = Array(Tuple(String, Hash(UInt32, Bytes))).new
      @file      = nil.as(File?)
      @checksummed = true

      if p = @path
        # D-07: see Pager#initialize / Durability.verify_regular_file.
        Durability.reject_symlink(p)
        if File.exists?(p)
          open_existing(p)
        else
          create_new(p)
        end
      end
    end

    # Stage a page write into the current (dirty) transaction.
    def write_page(page_no : UInt32, data : Bytes) : Nil
      copy = Bytes.new(PAGE_SIZE)
      data.copy_to(copy)
      @dirty[page_no] = copy
    end

    # Read the most-recent version of a page: dirty > committed > nil (miss → caller reads main file).
    def read_page(page_no : UInt32) : Bytes?
      @dirty[page_no]? || @committed[page_no]?
    end

    # Read only from committed frames, skipping dirty (for concurrent-reader isolation).
    def read_committed(page_no : UInt32) : Bytes?
      @committed[page_no]?
    end

    # Flush dirty frames to disk and promote to committed.
    # If @path is nil (in-memory) there is no disk I/O.
    #
    # The caller passes its allocator state (page_count, free_list_head) as of
    # this commit; it is stamped into the commit sentinel.  Without it, a
    # transaction that only allocates pages (or allocates beyond the highest
    # page it writes) commits durably but replays with a smaller page_count,
    # and the forgotten page numbers are handed out again.  A sentinel is
    # written even for an empty transaction when state is supplied, so an
    # allocate-only commit is durable too; with no state (legacy callers)
    # an empty commit remains a no-op.
    def commit(page_count : UInt32? = nil, free_list_head : UInt32? = nil,
               user_version : Int64? = nil, application_id : Int32? = nil, schema_version : Int32? = nil,
               effective_version : UInt32? = nil) : Nil
      raise IO::Error.new("WAL is poisoned after a failed commit; reopen the database to recover") if @poisoned
      header_state = nil
      if !user_version.nil? && !application_id.nil? && !schema_version.nil?
        header_state = {user_version.not_nil!, application_id.not_nil!, schema_version.not_nil!}
      end
      eff = effective_version
      # D-08 (write side): never stamp an out-of-range effective version
      # that replay would then reject as corrupt; mirrors the replay
      # validation so a bad in-process caller fails loudly here instead
      # of poisoning the WAL for the next open.
      if eff && (eff < 1 || eff > DB_VERSION)
        raise DB::Error.new("corrupt WAL commit sentinel: effective_version #{eff} out of range 1..#{DB_VERSION}")
      end
      state = page_count && free_list_head ? {page_count.not_nil!, free_list_head.not_nil!} : nil
      return if @dirty.empty? && state.nil? && header_state.nil? && effective_version.nil?
      if f = @file
        start_pos = @valid_end_offset
        begin
          f.seek(start_pos)
          @dirty.each do |page_no, data|
            write_frame(f, page_no, 0_u32, data)
          end
          sentinel = Bytes.new(PAGE_SIZE)
          if st = state
            IO::ByteFormat::LittleEndian.encode(st[0], sentinel[WAL_COMMIT_STATE_PAGE_COUNT_OFFSET, 4])
            IO::ByteFormat::LittleEndian.encode(st[1], sentinel[WAL_COMMIT_STATE_FREELIST_OFFSET, 4])
            WAL_COMMIT_STATE_MAGIC.to_slice.copy_to(sentinel[WAL_COMMIT_STATE_MAGIC_OFFSET, 8])
          end
          if hs = header_state
            IO::ByteFormat::LittleEndian.encode(hs[0], sentinel[WAL_COMMIT_STATE2_USER_VERSION_OFFSET, 8])
            IO::ByteFormat::LittleEndian.encode(hs[1], sentinel[WAL_COMMIT_STATE2_APPLICATION_ID_OFFSET, 4])
            IO::ByteFormat::LittleEndian.encode(hs[2], sentinel[WAL_COMMIT_STATE2_SCHEMA_VERSION_OFFSET, 4])
            WAL_COMMIT_STATE2_MAGIC.to_slice.copy_to(sentinel[WAL_COMMIT_STATE2_MAGIC_OFFSET, 8])
            IO::ByteFormat::LittleEndian.encode(eff || 0_u32, sentinel[WAL_COMMIT_STATE2_EFFECTIVE_VERSION_OFFSET, 4])
            flags2 = WAL_COMMIT_STATE2_FLAG_HEADER
            flags2 |= WAL_COMMIT_STATE2_FLAG_EFFECTIVE if eff
            IO::ByteFormat::LittleEndian.encode(flags2, sentinel[WAL_COMMIT_STATE2_FLAGS_OFFSET, 4])
          elsif eff
            WAL_COMMIT_STATE2_MAGIC.to_slice.copy_to(sentinel[WAL_COMMIT_STATE2_MAGIC_OFFSET, 8])
            IO::ByteFormat::LittleEndian.encode(eff, sentinel[WAL_COMMIT_STATE2_EFFECTIVE_VERSION_OFFSET, 4])
            IO::ByteFormat::LittleEndian.encode(WAL_COMMIT_STATE2_FLAG_EFFECTIVE, sentinel[WAL_COMMIT_STATE2_FLAGS_OFFSET, 4])
          end
          write_frame(f, 0_u32, WAL_FRAME_COMMIT, sentinel)
          f.flush
          Durability.fdatasync(f)
          @valid_end_offset = f.pos
        rescue ex
          begin
            f.truncate(start_pos)
            f.seek(start_pos)
            f.flush
            Durability.fdatasync(f)
          rescue
            @poisoned = true
            raise ex
          end
          raise ex
        end
      end
      @dirty.each { |k, v| @committed[k] = v }
      @dirty.clear
      @savepoints.clear
      @committed_state = state if state
      @committed_header = header_state if header_state
      @committed_effective_version = eff if eff
    end

    def poison! : Nil
      @poisoned = true
    end

    # Discard all dirty (uncommitted) writes.
    def rollback : Nil
      @dirty.clear
      @savepoints.clear
    end

    # ── Savepoint support ──────────────────────────────────────

    def push_savepoint(name : String) : Nil
      @savepoints << {name, @dirty.dup}
    end

    def pop_savepoint(name : String) : Nil
      idx = @savepoints.rindex { |n, _| n == name }
      return unless idx
      _, snap = @savepoints[idx]
      # Dup so later wholesale write_page replacements in @dirty cannot
      # disturb the retained frame (rollback-to keeps the savepoint live).
      @dirty = snap.dup
      @savepoints = @savepoints[0..idx]
    end

    def release_savepoint(name : String) : Nil
      idx = @savepoints.rindex { |n, _| n == name }
      return unless idx
      @savepoints = @savepoints[0...idx]
    end

    # Apply all committed frames to the main DB file and truncate the WAL.
    # After checkpoint committed is cleared.
    def checkpoint(db_file : File) : Nil
      @committed.each do |page_no, data|
        offset = DB_HEADER_SIZE.to_i64 + (page_no - 1).to_i64 * PAGE_SIZE.to_i64
        db_file.seek(offset)
        db_file.write(data)
      end
      db_file.flush
      db_file.fsync
      @committed.clear

      if f = @file
        f.truncate(WAL_HEADER_SIZE.to_i64)
        @checksummed = true
        write_wal_header(f)
        @valid_end_offset = WAL_HEADER_SIZE.to_i64
      end
      @committed_state = nil
      @committed_header = nil
      @committed_effective_version = nil
    end

    # Bytes currently in the WAL file (header + frames), or 0 in-memory.
    # File size, not committed.size: repeated commits to the same page append
    # frames without growing the committed hash, and replay re-reads every
    # frame, so the file size is what bounds crash-recovery work.
    def bytes_on_disk : Int64
      if f = @file
        f.flush
        f.size
      else
        0_i64
      end
    end

    def close : Nil
      @file.try &.close
      @file = nil
    end

    private def create_new(path : String) : Nil
      f = File.open(path, "w+b")
      begin
        Durability.verify_regular_file(f, path)
      rescue ex
        f.close rescue nil
        raise ex
      end
      write_wal_header(f)
      # A commit fdatasyncs the frame bytes, but that says nothing about the
      # directory entry naming the WAL.  If the entry is lost in a crash the
      # file becomes unreachable and every committed frame not yet
      # checkpointed into the DB vanishes with it, so sync the parent dir
      # while we still know the WAL is brand new (write_wal_header fsyncs
      # the header itself).
      Durability.fsync_dir(path)
      @valid_end_offset = WAL_HEADER_SIZE.to_i64
      @file = f
    end

    private def open_existing(path : String) : Nil
      f = File.open(path, "r+b")

      begin
        Durability.verify_regular_file(f, path)
        size = f.size
        if size < WAL_HEADER_SIZE
          # A truncated header holds no frame a commit could have made
          # durable (create_new fsyncs the header before any frame is
          # written), so nothing recoverable is lost by starting over.
          validate_partial_magic(f, path, size)
        else
          magic = Bytes.new(8)
          f.read_fully?(magic)
          unless String.new(magic) == WAL_MAGIC
            raise DB::Error.new("invalid WAL file at #{path}: bad magic")
          end
          replay(f)
        end
      rescue ex
        f.close rescue nil
        raise ex
      end

      @file = f
    end

    private def validate_partial_magic(f : File, path : String, size : Int64) : Nil
      if size > 0
        n = [size, 8_i64].min.to_i
        magic = Bytes.new(n)
        f.read_fully?(magic)
        unless String.new(magic) == WAL_MAGIC[0, n]
          raise DB::Error.new("invalid WAL file at #{path}: bad magic")
        end
      end
      # Reset to a validated empty WAL: truncating and rewriting the header
      # (then fsyncing, per the durability rule) ensures write_frame appends
      # after a real header at WAL_HEADER_SIZE, never after garbage that
      # replay would skip.  Without this, silent data loss follows.
      f.truncate(WAL_HEADER_SIZE.to_i64)
      write_wal_header(f)
      @valid_end_offset = WAL_HEADER_SIZE.to_i64
    end

    # Replay committed frames from an existing WAL into @committed.
    #
    # Replay stops at the first incomplete or invalid frame and discards it
    # together with everything after it: frame writes are not atomic, so a
    # crash can leave a prefix of a frame, a full-sized frame with stale or
    # zeroed bytes, or garbage that happens to decode as a header.  For
    # checksummed (v4) frames the CRC32 covers the header and page data, so
    # any torn frame whose bytes all persisted still fails verification and
    # is never promoted.  Length is exact: a frame is PAGE_SIZE of data and
    # nothing else, so a short read is a torn frame, not a smaller page.
    # Validity rules, applied before a frame is staged: page_no is either
    # the commit sentinel (0) or within 1..WAL_MAX_PAGE_NO, flags carry only
    # the commit bit, and a sentinel must not be staged as a data page.  The
    # sentinel before a torn data frame never promotes that frame, because
    # promotion only happens on a fully valid sentinel read after it.
    private def replay(f : File) : Nil
      # The header version selects the frame size: v4+ frames carry a CRC32,
      # legacy WALs (version <= 3, written before checksumming) do not.
      # Staying legacy on append keeps one WAL in one frame format until a
      # checkpoint rewrites the header, so a later replay reads consistently.
      ver_buf = Bytes.new(4)
      f.seek(8)
      f.read_fully?(ver_buf)
      version = IO::ByteFormat::LittleEndian.decode(UInt32, ver_buf)
      if version == 0 || version > DB_VERSION
        raise DB::Error.new("invalid WAL file at #{@path}: unsupported format version #{version} (this build supports up to #{DB_VERSION})")
      end
      @checksummed = version >= DB_VERSION_WAL_CRC

      f.seek(WAL_HEADER_SIZE.to_i64)
      pending = Hash(UInt32, Bytes).new
      file_size = f.size
      # Offset just past the last commit sentinel.  Anything past it at end
      # of replay (uncommitted frames, a torn/invalid frame, garbage) is
      # truncated below: leaving it would strand every later frame behind
      # bytes replay refuses to cross, so a commit fdatasynced onto them
      # would silently never replay.
      valid_end = WAL_HEADER_SIZE.to_i64

      loop do
        frame_start = f.pos
        # D-03: bound total replayed bytes/pages.  Committed frames are
        # staged whole in @committed/pending, so an unbounded WAL (forged
        # trivially in legacy v<=3 WALs, which carry no checksum) would OOM
        # on open; the per-frame page_no check alone allows ~64 GiB.  In
        # normal operation the pager checkpoints on every commit, so a WAL
        # needing replay is crash residue and stays far below this.
        if frame_start - WAL_HEADER_SIZE.to_i64 > WAL_MAX_REPLAY_BYTES
          raise DB::Error.new("corrupt WAL at #{@path}: replay exceeds maximum of #{WAL_MAX_REPLAY_BYTES} bytes (refusing to stage unbounded frames in memory)")
        end
        remaining = file_size - frame_start
        frame_size = @checksummed ? WAL_FRAME_SIZE : WAL_LEGACY_FRAME_SIZE
        break if remaining < frame_size.to_i64

        header = Bytes.new(WAL_FRAME_HEADER_SIZE.to_i)
        break unless f.read_fully?(header)

        page_no = IO::ByteFormat::LittleEndian.decode(UInt32, header[0, 4])
        flags   = IO::ByteFormat::LittleEndian.decode(UInt32, header[4, 4])

        data = Bytes.new(PAGE_SIZE)
        break unless f.read_fully?(data)

        if @checksummed
          crc_buf = Bytes.new(WAL_FRAME_CHECKSUM_SIZE.to_i)
          break unless f.read_fully?(crc_buf)
          stored = IO::ByteFormat::LittleEndian.decode(UInt32, crc_buf)
          break unless stored == frame_checksum(header, data)
        end

        break unless valid_frame_header?(page_no, flags)

        if page_no == 0
          # Commit sentinel: promote all pending frames.  The sentinel
          # records the allocator state of the LAST committed transaction
          # only: a state-tagged sentinel sets it, an untagged (legacy)
          # sentinel clears it, so the pager falls back to frame/page-1
          # reconciliation for that transaction instead of resurrecting an
          # earlier transaction's state over its frames.
          pending.each { |k, v| @committed[k] = v }
          pending.clear
          if String.new(data[WAL_COMMIT_STATE_MAGIC_OFFSET, 8]) == WAL_COMMIT_STATE_MAGIC
            state_pc = IO::ByteFormat::LittleEndian.decode(UInt32, data[WAL_COMMIT_STATE_PAGE_COUNT_OFFSET, 4])
            state_fl = IO::ByteFormat::LittleEndian.decode(UInt32, data[WAL_COMMIT_STATE_FREELIST_OFFSET, 4])
            if state_pc < 1 || state_pc > WAL_MAX_PAGE_NO
              raise DB::Error.new("corrupt WAL commit sentinel: page_count #{state_pc} out of range 1..#{WAL_MAX_PAGE_NO}")
            end
            if state_fl != 0 && (state_fl == 1 || state_fl > state_pc)
              raise DB::Error.new("corrupt WAL commit sentinel: free_list_head #{state_fl} out of range for page_count #{state_pc}")
            end
            @committed_state = {state_pc, state_fl}
          else
            @committed_state = nil
          end
          if String.new(data[WAL_COMMIT_STATE2_MAGIC_OFFSET, 8]) == WAL_COMMIT_STATE2_MAGIC
            flags2 = IO::ByteFormat::LittleEndian.decode(UInt32, data[WAL_COMMIT_STATE2_FLAGS_OFFSET, 4])
            if (flags2 & WAL_COMMIT_STATE2_FLAG_HEADER) != 0
              @committed_header = {
                IO::ByteFormat::LittleEndian.decode(Int64, data[WAL_COMMIT_STATE2_USER_VERSION_OFFSET, 8]),
                IO::ByteFormat::LittleEndian.decode(Int32, data[WAL_COMMIT_STATE2_APPLICATION_ID_OFFSET, 4]),
                IO::ByteFormat::LittleEndian.decode(Int32, data[WAL_COMMIT_STATE2_SCHEMA_VERSION_OFFSET, 4]),
              }
            else
              @committed_header = nil
            end
            if (flags2 & WAL_COMMIT_STATE2_FLAG_EFFECTIVE) != 0
              eff_ver = IO::ByteFormat::LittleEndian.decode(UInt32, data[WAL_COMMIT_STATE2_EFFECTIVE_VERSION_OFFSET, 4])
              # D-08: a sentinel claiming an out-of-range effective version
              # (0 or > DB_VERSION) is corrupt, like the page_count check
              # above; without this it steers version-dependent pager
              # behaviour unchecked.
              if eff_ver < 1 || eff_ver > DB_VERSION
                raise DB::Error.new("corrupt WAL commit sentinel: effective_version #{eff_ver} out of range 1..#{DB_VERSION}")
              end
              @committed_effective_version = eff_ver
            else
              @committed_effective_version = nil
            end
          else
            @committed_header = nil
            @committed_effective_version = nil
          end
          valid_end = f.pos
        else
          pending[page_no] = data
        end
      end
      # Frames not followed by a commit sentinel are discarded, as is the
      # first invalid/torn frame and everything after it.
      if file_size > valid_end
        f.truncate(valid_end)
        f.flush
        f.fsync
      end
      @valid_end_offset = valid_end
    end

    private def valid_frame_header?(page_no : UInt32, flags : UInt32) : Bool
      return false if (flags & ~WAL_FRAME_COMMIT) != 0
      if page_no == 0
        (flags & WAL_FRAME_COMMIT) != 0
      else
        # D-09: only the page-0 sentinel may carry WAL_FRAME_COMMIT;
        # a data frame with the bit set deviates from constants.cr's
        # contract and is treated as torn/corrupt (replay stops there).
        (flags & WAL_FRAME_COMMIT) == 0 && page_no <= WAL_MAX_PAGE_NO
      end
    end

    private def frame_checksum(header : Bytes, data : Bytes) : UInt32
      # Digest::CRC32#final is the 4-byte big-endian rendering; decode it
      # to the numeric CRC and store little-endian like every other field.
      crc = Digest::CRC32.new
      crc.update(header)
      crc.update(data)
      IO::ByteFormat::BigEndian.decode(UInt32, crc.final)
    end

    # Build the full header in memory and write it with a single write, so a
    # crash cannot leave a partially overwritten magic (e.g. DB_MAGIC on a WAL
    # file) that recovery might mistake for a different file type. Callers rely
    # on this for durability, so flush+fsync here rather than at each site.
    private def write_wal_header(f : File) : Nil
      buf = Bytes.new(WAL_HEADER_SIZE.to_i)
      WAL_MAGIC.to_slice.copy_to(buf[0, 8])
      IO::ByteFormat::LittleEndian.encode(DB_VERSION, buf[8, 4])
      f.seek(0)
      f.write(buf)
      f.flush
      f.fsync
    end

    private def write_frame(f : File, page_no : UInt32, flags : UInt32, data : Bytes) : Nil
      header = Bytes.new(WAL_FRAME_HEADER_SIZE.to_i)
      IO::ByteFormat::LittleEndian.encode(page_no, header[0, 4])
      IO::ByteFormat::LittleEndian.encode(flags,   header[4, 4])
      page = data[0, PAGE_SIZE]
      f.seek(0, IO::Seek::End)
      f.write(header)
      f.write(page)
      if @checksummed
        # Trailing CRC32 over header + page data: a frame torn by a crash
        # whose bytes all persisted still fails replay verification, so it
        # is discarded rather than promoted by a later commit sentinel.
        crc_buf = Bytes.new(WAL_FRAME_CHECKSUM_SIZE.to_i)
        IO::ByteFormat::LittleEndian.encode(frame_checksum(header, page), crc_buf)
        f.write(crc_buf)
      end
    end
  end
end
