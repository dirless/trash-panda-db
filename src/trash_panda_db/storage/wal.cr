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
      @dirty     = Hash(UInt32, Bytes).new
      @savepoints = Array(Tuple(String, Hash(UInt32, Bytes))).new
      @file      = nil.as(File?)

      if p = @path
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
    def commit(page_count : UInt32? = nil, free_list_head : UInt32? = nil) : Nil
      state = page_count && free_list_head ? {page_count.not_nil!, free_list_head.not_nil!} : nil
      return if @dirty.empty? && state.nil?
      if f = @file
        # Write ALL dirty frames with flags=0
        @dirty.each do |page_no, data|
          write_frame(f, page_no, 0_u32, data)
        end
        # Write a commit sentinel frame with page_no=0, carrying the
        # allocator state (untagged payload on legacy no-state commits).
        sentinel = Bytes.new(PAGE_SIZE)
        if st = state
          IO::ByteFormat::LittleEndian.encode(st[0], sentinel[WAL_COMMIT_STATE_PAGE_COUNT_OFFSET, 4])
          IO::ByteFormat::LittleEndian.encode(st[1], sentinel[WAL_COMMIT_STATE_FREELIST_OFFSET, 4])
          WAL_COMMIT_STATE_MAGIC.to_slice.copy_to(sentinel[WAL_COMMIT_STATE_MAGIC_OFFSET, 8])
        end
        write_frame(f, 0_u32, WAL_FRAME_COMMIT, sentinel)
        f.flush
        LibC.fdatasync(f.fd)
      end
      # Promote ALL dirty pages to committed. Savepoints end with the
      # transaction: keeping them would resurrect pre-commit pages into a
      # fresh @dirty on a later pop (mirrors the pager clearing its
      # allocator snapshots in Pager#commit).
      @dirty.each { |k, v| @committed[k] = v }
      @dirty.clear
      @savepoints.clear
      @committed_state = state if state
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
    def checkpoint(db_file : File, page_count : UInt32) : Nil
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
        f.seek(0)
        write_wal_header(f)
        f.flush
        f.fsync
      end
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
      write_wal_header(f)
      f.flush
      # A commit fdatasyncs the frame bytes, but that says nothing about the
      # directory entry naming the WAL.  If the entry is lost in a crash the
      # file becomes unreachable and every committed frame not yet
      # checkpointed into the DB vanishes with it, so sync the header and the
      # parent dir while we still know the WAL is brand new.
      f.fsync
      Durability.fsync_dir(path)
      @file = f
    end

    private def open_existing(path : String) : Nil
      f = File.open(path, "r+b")

      begin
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
      f.flush
      f.fsync
    end

    # Replay committed frames from an existing WAL into @committed.
    private def replay(f : File) : Nil
      f.seek(WAL_HEADER_SIZE.to_i64)
      pending = Hash(UInt32, Bytes).new

      loop do
        header = Bytes.new(8)
        break unless f.read_fully?(header)

        page_no = IO::ByteFormat::LittleEndian.decode(UInt32, header[0, 4])
        flags   = IO::ByteFormat::LittleEndian.decode(UInt32, header[4, 4])

        data = Bytes.new(PAGE_SIZE)
        break unless f.read_fully?(data)

        if page_no == 0 && (flags & WAL_FRAME_COMMIT) != 0
          # Commit sentinel: promote all pending frames.  The sentinel
          # records the allocator state of the LAST committed transaction
          # only: a state-tagged sentinel sets it, an untagged (legacy)
          # sentinel clears it, so the pager falls back to frame/page-1
          # reconciliation for that transaction instead of resurrecting an
          # earlier transaction's state over its frames.
          pending.each { |k, v| @committed[k] = v }
          pending.clear
          if String.new(data[WAL_COMMIT_STATE_MAGIC_OFFSET, 8]) == WAL_COMMIT_STATE_MAGIC
            @committed_state = {
              IO::ByteFormat::LittleEndian.decode(UInt32, data[WAL_COMMIT_STATE_PAGE_COUNT_OFFSET, 4]),
              IO::ByteFormat::LittleEndian.decode(UInt32, data[WAL_COMMIT_STATE_FREELIST_OFFSET, 4]),
            }
          else
            @committed_state = nil
          end
        else
          pending[page_no] = data
        end
      end
      # Frames not followed by a commit sentinel are discarded
    end

    private def write_wal_header(f : File) : Nil
      f.seek(0)
      f.write(DB_MAGIC.to_slice)  # reuse constant for magic template
      # Actually write WAL_MAGIC
      f.seek(0)
      f.write(WAL_MAGIC.to_slice)
      ver_buf = Bytes.new(4)
      IO::ByteFormat::LittleEndian.encode(DB_VERSION, ver_buf)
      f.write(ver_buf)
      f.write(Bytes.new(WAL_HEADER_SIZE.to_i - 12))  # reserved
    end

    private def write_frame(f : File, page_no : UInt32, flags : UInt32, data : Bytes) : Nil
      header = Bytes.new(8)
      IO::ByteFormat::LittleEndian.encode(page_no, header[0, 4])
      IO::ByteFormat::LittleEndian.encode(flags,   header[4, 4])
      f.seek(0, IO::Seek::End)
      f.write(header)
      f.write(data[0, PAGE_SIZE])
    end
  end
end
