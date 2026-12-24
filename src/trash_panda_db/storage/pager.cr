require "db"

require "./constants"
require "./durability"
require "./wal"

module TrashPandaDB::Storage
  # Manages page I/O, the WAL, and the in-memory page cache.
  #
  # Page numbers are 1-based.  Page 0 is reserved / invalid.
  # Layout on disk:
  #   [DB header 64 bytes][page 1][page 2]…
  #
  # Read priority: dirty WAL > committed WAL > page cache > disk > zeroed new page
  class Pager
    private class ProcessLock
      property refs : Int32
      getter file : File
      getter pid : Int64

      def initialize(@file : File, @refs : Int32 = 1, @pid : Int64 = Process.pid)
      end
    end

    @@process_locks = Hash(String, ProcessLock).new
    @@process_locks_mu = Mutex.new
    @lock_key : String? = nil

    getter page_count : UInt32
    getter wal : WAL
    getter path : String?
    # Pages currently in the clean cache (test/diagnostic introspection).
    def cache_size : UInt32
      @cache.size.to_u32
    end
    # Head of the free-page chain.  Mirrored in catalog page 1 bytes 9..12
    # (flagged by byte 13) whenever it changes, so the value is WAL-protected:
    # a rollback discards the dirty page 1 together with the freed/allocated
    # pages, and the head can never point at a page the rollback made live
    # again.  The DB-header copy is rewritten at checkpoint time only.
    getter free_list_head : UInt32
    # PRAGMA user_version, persisted in reserved DB-header bytes 20..27.
    getter user_version : Int64
    def user_version=(v : Int64); @user_version = v; end
    getter application_id : Int32
    def application_id=(v : Int32); @application_id = v; end
    getter schema_version : Int32
    def schema_version=(v : Int32); @schema_version = v; end
    getter stamped_version : UInt32
    # Highest format version whose page layouts are fully reflected in the
    # current (main+WAL) image.  Starts as the header stamp; a WAL sentinel
    # may raise it (H-11/H-12).  write_header stamps DB_VERSION only when
    # effective == DB_VERSION, otherwise it re-stamps effective.
    getter effective_version : UInt32
    @effective_version = DB_VERSION
    # Header fields as last written to disk (see header_dirty?).  The setters
    # above only change the in-memory copies; checkpoint is what persists
    # them, so an empty-WAL checkpoint with changed fields still owes a
    # header write even though there are no frames to merge.
    @persisted_user_version = 0_i64
    @persisted_application_id = 0_i32
    @persisted_schema_version = 0_i32
    @persisted_page_count = 1_u32
    @persisted_free_list_head = 0_u32
    @free_pages : Set(UInt32)? = nil

    # Number of pages on the free list; walks the chain written by free_page
    # (next pointer at bytes 1..4 of each free page). Stops at page_count so
    # a corrupt/cyclic chain cannot loop forever.
    # Validate the chain reachable from @free_list_head (cycle, bounds,
    # page-1/catalog, wrong type). Raises DB::Error on corruption (M-13).
    def validate_free_chain : Nil
      @free_pages = nil
      free_pages_set
      nil
    end

    # Cached membership of the free chain. Built (and validated) once by
    # walking from the head, then kept in sync by allocate_page/free_page, so
    # allocate/free are O(1) instead of re-walking the chain on every call.
    # write_page/rollback/savepoint-pop clear it whenever they could change
    # the chain out from under the cache.
    private def free_pages_set : Set(UInt32)
      if set = @free_pages
        return set
      end
      set = Set(UInt32).new
      page_no = @free_list_head
      while page_no != 0
        raise DB::Error.new("corrupt free list: head/out-of-bounds page #{page_no} (page_count #{@page_count})") if page_no > @page_count
        raise DB::Error.new("corrupt free list: cycle at page #{page_no}") if set.includes?(page_no)
        raise DB::Error.new("corrupt free list: page #{page_no} is the catalog page") if page_no == 1_u32
        set << page_no
        page = read_page(page_no)
        # FREE==0 collides with zeroed unwritten pages; a live btree/catalog
        # page in the chain has a nonzero type and is rejected.
        raise DB::Error.new("corrupt free list: page #{page_no} has live type #{page[0]}, expected free") if page[0] == BTREE_PAGE_LEAF || page[0] == BTREE_PAGE_INTERNAL || page[0] == BTREE_PAGE_CATALOG || page[0] == BTREE_PAGE_CATALOG_CONT || page[0] == BTREE_PAGE_OVERFLOW
        page_no = IO::ByteFormat::LittleEndian.decode(UInt32, page[1, 4])
      end
      @free_pages = set
    end

    def freelist_count : Int64
      count = 0_i64
      seen = Set(UInt32).new
      page_no = @free_list_head
      while page_no != 0 && page_no <= @page_count
        return -1_i64 if seen.includes?(page_no)
        seen << page_no
        page = read_page(page_no)
        page_no = IO::ByteFormat::LittleEndian.decode(UInt32, page[1, 4])
        count += 1
      end
      count
    end

    @file : File? = nil
    @closed = true
    @opened_wal : WAL? = nil
    @wal : WAL = WAL.new(nil)

    def initialize(path : String?)
      @path           = path
      @page_count     = 1_u32
      @free_list_head = 0_u32
      @committed_page_count     = 1_u32
      @committed_free_list_head = 0_u32
      @committed_user_version = 0_i64
      @committed_application_id = 0_i32
      @committed_schema_version = 0_i32
      @committed_effective_version = DB_VERSION
      @savepoint_states = Array(Tuple(String, UInt32, UInt32, Int64, Int32, Int32, UInt32)).new
      @user_version   = 0_i64
      @application_id = 0_i32
      @schema_version = 0_i32
      @stamped_version = DB_VERSION
      @effective_version = DB_VERSION
      @cache          = Hash(UInt32, Bytes).new
      @cache_order    = Hash(UInt32, Nil).new
      @closed         = false
      @free_pages     = nil
      begin
        if p = path
          # D-07: refuse a symlinked DB path and verify the opened fd is a
          # regular file. The DB directory must not be attacker-writable
          # (see Durability.verify_regular_file); Crystal File.open has no
          # O_NOFOLLOW mode.
          Durability.reject_symlink(p)
          if File.exists?(p)
            begin
              @file = File.open(p, "r+b")
              # D-07: on a verify failure the rescue below closes @file;
              # if the open itself failed, @file is still nil.
              Durability.verify_regular_file(@file.not_nil!, p)
            rescue ex
              begin; @file.try(&.close); rescue; nil; end
              @file = nil
              raise ex
            end
            acquire_process_lock(p)
            if delete_stale_vacuum_tmp(p)
              Durability.fsync_dir(p)
            end
            validate_main_header_for_wal(@file.not_nil!)
            @wal = WAL.new("#{p}-wal"); @opened_wal = @wal
            load_header
          else
            file = File.open(p, "w+b")
            @file = file
            Durability.verify_regular_file(file, p)
            acquire_process_lock(p)
            if delete_stale_vacuum_tmp(p)
              Durability.fsync_dir(p)
            end
            write_header(file)
            file.fsync
            Durability.fsync_dir(p)
            @wal = WAL.new("#{p}-wal"); @opened_wal = @wal
          end
        else
          @wal  = WAL.new(nil); @opened_wal = @wal
          @file = nil.as(File?)
        end
        @closed = false
      rescue ex
        # L-05: close every opened resource before re-raising.
        begin; @opened_wal.try(&.close); rescue; nil; end
        begin; @file.try(&.close); rescue; nil; end
        release_process_lock
        @closed = true
        raise ex
      end
    end

    # Cross-process exclusion on the database file. Same-process opens share
    # one OS lock via a refcounted registry so existing code that reopens a
    # path before closing the previous pager keeps working.
    private def acquire_process_lock(path : String) : Nil
      key = File.expand_path(path)
      @@process_locks_mu.synchronize do
        if entry = @@process_locks[key]?
          if entry.pid == Process.pid
            entry.refs += 1
            @lock_key = key
            return
          end
        end
        lock_file = File.open(key, "r+b")
        begin
          {% unless flag?(:win32) %}
            begin
              lock_file.flock_exclusive(blocking: false)
            rescue ex : IO::Error
              raise DB::Error.new("database is locked by another process: #{path} (#{ex.message})")
            end
          {% end %}
        rescue ex
          lock_file.close rescue nil
          raise ex
        end
        @@process_locks[key] = ProcessLock.new(lock_file)
        @lock_key = key
      end
    end

    private def release_process_lock : Nil
      key = @lock_key
      return unless key
      @lock_key = nil
      @@process_locks_mu.synchronize do
        if entry = @@process_locks[key]?
          entry.refs -= 1
          if entry.refs <= 0
            @@process_locks.delete(key)
            entry.file.flock_unlock rescue nil
            entry.file.close rescue nil
          end
        end
      end
    end

    # Return a copy of page data. Allocates the page if page_no > @page_count.
    def read_page(page_no : UInt32) : Bytes
      read_page_impl(page_no, committed_only: false)
    end

    # Read a page skipping dirty WAL — used by concurrent readers during a transaction.
    def read_page_committed(page_no : UInt32) : Bytes
      read_page_impl(page_no, committed_only: true)
    end

    # Stage a dirty write for page_no. If page_no > @page_count, page_count is extended.
    def write_page(page_no : UInt32, data : Bytes) : Nil
      raise ArgumentError.new("invalid page_no 0") if page_no == 0
      raise ArgumentError.new("data must be #{PAGE_SIZE} bytes") unless data.size == PAGE_SIZE
      raise DB::Error.new("page number #{page_no} exceeds maximum #{WAL_MAX_PAGE_NO}") if page_no > WAL_MAX_PAGE_NO

      @wal.write_page(page_no, data)
      cache_delete(page_no)
      if set = @free_pages
        @free_pages = nil if set.includes?(page_no)
      end
      @page_count = page_no if page_no > @page_count
    end

    # Allocate a new page and return its number.
    # Checks the free list first; if empty, extends page_count.
    def allocate_page : UInt32
      if @free_list_head != 0
        set = free_pages_set
        no = @free_list_head
        page = read_page(no)
        @free_list_head = IO::ByteFormat::LittleEndian.decode(UInt32, page[1, 4])
        set.delete(no)
        write_free_list_head_page
        no
      else
        raise DB::Error.new("database page limit exceeded (maximum page number #{WAL_MAX_PAGE_NO})") if @page_count >= WAL_MAX_PAGE_NO
        @page_count += 1
        @page_count
      end
    end

    # Mark a page as free and add it to the free list.
    def free_page(page_no : UInt32) : Nil
      raise ArgumentError.new("cannot free page 0") if page_no == 0
      raise ArgumentError.new("cannot free catalog page 1") if page_no == 1_u32
      raise DB::Error.new("corrupt free list: cannot free page #{page_no} beyond page_count #{@page_count}") if page_no > @page_count
      # Double-free detection via chain membership (an allocated-but-unwritten
      # zero page has type FREE=0, so type alone would false-positive).
      set = free_pages_set
      raise DB::Error.new("corrupt free list: double free of page #{page_no}") if set.includes?(page_no)
      page = Bytes.new(PAGE_SIZE.to_i)
      page[0] = BTREE_PAGE_FREE
      IO::ByteFormat::LittleEndian.encode(@free_list_head, page[1, 4])
      write_page(page_no, page)
      @free_list_head = page_no
      set << page_no
      write_free_list_head_page
    end

    # Commit the current transaction: fdatasync the WAL frames (that sync is
    # what makes the commit durable), then checkpoint only once the WAL has
    # grown past WAL_AUTO_CHECKPOINT_BYTES. Below the threshold the frames
    # stay in the WAL and replay on open; explicit checkpoint() callers
    # (flush_and_checkpoint, VACUUM, close) always merge immediately.
    def commit : Nil
      @wal.commit(@page_count, @free_list_head, @user_version, @application_id, @schema_version, @effective_version)
      @committed_page_count = @page_count
      @committed_free_list_head = @free_list_head
      @committed_user_version = @user_version
      @committed_application_id = @application_id
      @committed_schema_version = @schema_version
      @committed_effective_version = @effective_version
      # A commit ends every savepoint scope; stale snapshots would otherwise
      # resurrect pre-commit allocator state on a later pop.
      @savepoint_states.clear
      checkpoint if should_checkpoint?
    end

    # Roll back all dirty (uncommitted) writes, including the allocator state:
    # the free-list head returns to its committed value so a page freed by the
    # rolled-back transaction (live again after rollback) is never handed out,
    # and pages allocated only inside it are forgotten.
    def rollback : Nil
      @wal.rollback
      @page_count = @committed_page_count
      @free_list_head = @committed_free_list_head
      @user_version = @committed_user_version
      @application_id = @committed_application_id
      @schema_version = @committed_schema_version
      @effective_version = @committed_effective_version
      @free_pages = nil
      @savepoint_states.clear
    end

    # Advance the effective format version only after the caller has
    # rewritten all affected pages in the new format and committed them
    # (H-11/H-12).  The next commit's sentinel records it durably.
    def advance_effective_version!(v : UInt32) : Nil
      @effective_version = v if v > @effective_version
    end

    # Force WAL → main file and clear the WAL.
    #
    # Early-returns when there is nothing to merge, so redundant calls
    # (e.g. flush_and_checkpoint right after a commit that already
    # checkpointed, or Pager#close on an already-merged DB) do not rewrite
    # the header, truncate the WAL, and fsync for nothing.  The exceptions
    # are the header writes callers rely on as checkpoint side effects:
    # restamping a legacy @stamped_version to DB_VERSION (#24/#27/#28
    # migrations), and header-only fields (page_count/free_list_head and
    # the PRAGMA user/application/schema versions) changed since the last
    # header write.  When only the header is owed, write just it and leave
    # the (empty) WAL alone.  VACUUM's prepare step and Pager#close need
    # the empty-WAL case to be a no-op in exactly this way: their data is
    # already in the main file, so skipping the truncate/fsync loses
    # nothing, while a needed restamp still lands before they copy,
    # rename, or delete files around it.
    def checkpoint : Nil
      return if @closed
      if @wal.committed.empty?
        return if @file.nil?
        f = @file.not_nil!
        stamp = @effective_version >= DB_VERSION ? DB_VERSION : @effective_version
        if @stamped_version != stamp || header_dirty?
          ensure_file_capacity(f)
          write_header(f)
          f.flush
          f.fsync
        end
        # Sentinel-only commits leave the WAL longer than its header with no
        # data frames in @wal.committed; truncate them once the header above
        # carries the committed state so the WAL cannot grow without bound.
        if @wal.bytes_on_disk > WAL_HEADER_SIZE.to_i64
          @wal.checkpoint(f)
        end
        return
      end
      if f = @file
        ensure_file_capacity(f)
        write_header(f)
        # Refresh already-cached committed pages BEFORE wal.checkpoint clears
        # @committed.  Without this, a read_page_committed call during an active
        # transaction may have populated @cache with the pre-transaction on-disk
        # page; after checkpoint writes the new data to disk and clears
        # @committed, a subsequent read_page would hit that stale entry.
        # Refreshing (not inserting) keeps the cache bounded: uncached pages
        # simply re-read from the file checkpoint just wrote.
        cached_committed = @wal.committed.dup
        @wal.checkpoint(f)
        cached_committed.each do |page_no, data|
          cache_insert(page_no, data) if @cache.has_key?(page_no)
        end
        f.flush
      else
        # In-memory: committed pages have no file backing, so they must never
        # move into the bounded cache (eviction would lose data) and WAL
        # checkpoint is a no-op on disk.  They stay in @wal.committed, which is
        # unbounded by necessity in this mode; read_page serves
        # dirty > committed > cache, so data stays correct under cache churn.
        nil
      end
    end

    def close : Nil
      return if @closed
      # Checkpoint the tail so the main file is self-contained at shutdown:
      # callers like VACUUM and snapshot install close the pager and then
      # copy/rename/delete the main file (with the WAL), and would silently
      # lose everything that only lived in the WAL. A crash never reaches
      # here, which is exactly the case WAL replay covers. checkpoint() is
      # a no-op for an empty WAL and no-ops when @closed, hence the ordering.
      error : Exception? = nil
      begin
        checkpoint
      rescue ex
        error = ex
      end
      @closed = true
      begin
        @wal.close
      rescue ex
        error ||= ex
      end
      if f = @file
        begin
          f.flush
        rescue ex
          error ||= ex
        end
        begin
          f.close
        rescue ex
          error ||= ex
        end
        @file = nil
      end
      release_process_lock
      raise error if error
    end

    # Discard remnants of a VACUUM that crashed before its final rename.
    # Returns true when the parent directory changed (there was a file to
    # remove), which tells the caller it owes the directory an fsync.
    private def delete_stale_vacuum_tmp(path : String) : Bool
      deleted = false
      {".vacuum-tmp", ".vacuum-tmp-wal"}.each do |suffix|
        stale = "#{path}#{suffix}"
        next unless File.exists?(stale)
        deleted = true
        # Best effort, as before: a file that vanished under us is already gone.
        File.delete(stale) rescue nil
      end
      deleted
    end

    # Shared read path for read_page / read_page_committed. The only difference
    # is the WAL lookup: dirty+committed vs committed-only. Cache and disk
    # fallback, copies returned, bounds error, and zero-fill for new or
    # in-memory pages are identical, as is the LRU promotion in cache_lookup.
    private def read_page_impl(page_no : UInt32, committed_only : Bool) : Bytes
      raise ArgumentError.new("invalid page_no 0") if page_no == 0

      wal_page = committed_only ? @wal.read_committed(page_no) : @wal.read_page(page_no)
      if wal_page
        copy = Bytes.new(PAGE_SIZE)
        wal_page.copy_to(copy)
        return copy
      end

      if cached = cache_lookup(page_no)
        copy = Bytes.new(PAGE_SIZE)
        cached.copy_to(copy)
        return copy
      end

      if page_no <= @page_count
        if f = @file
          if buf = read_page_from_file(f, page_no)
            cache_insert(page_no, buf)
            copy = Bytes.new(PAGE_SIZE)
            buf.copy_to(copy)
            return copy
          end
        end
      end

      # New / in-memory page — return zeroed buffer.
      Bytes.new(PAGE_SIZE)
    end

    # Bounded clean-page cache (file-backed pages read from the main file).
    #
    # Invariants:
    #   * Only pages whose durable home is the main DB file may live here.
    #     Dirty pages live in @wal.dirty and uncheckpointed committed pages in
    #     @wal.committed; reads consult the WAL first, so this cache is never
    #     the sole copy of any version.  Evicting a clean entry only costs a
    #     future re-read from disk.
    #   * In-memory mode (@file nil) has no file to re-read pages from, so
    #     nothing is ever inserted: committed pages stay in @wal.committed
    #     (see checkpoint) and the cache remains empty rather than becoming a
    #     second, evictable copy of the whole database.
    #   * checkpoint refreshes only entries already present; inserting every
    #     just-checkpointed page would flush a large transaction's working set
    #     through the cache and churn out hot pages for no benefit, since the
    #     next read of an uncached page re-reads it from the file checkpoint
    #     just wrote.
    private def cache_lookup(page_no : UInt32) : Bytes?
      cached = @cache[page_no]?
      return nil unless cached
      @cache_order.delete(page_no)
      @cache_order[page_no] = nil
      cached
    end

    private def cache_insert(page_no : UInt32, data : Bytes) : Nil
      return if @file.nil?
      return if @wal.dirty.has_key?(page_no) || @wal.committed.has_key?(page_no)
      # The cache always owns its bytes: copy on every path, including
      # refresh of an existing entry, so no caller buffer (notably a WAL
      # page at checkpoint) ever aliases a cache entry.
      copy = Bytes.new(PAGE_SIZE)
      data.copy_to(copy)
      if @cache.has_key?(page_no)
        @cache[page_no] = copy
        @cache_order.delete(page_no)
        @cache_order[page_no] = nil
        return
      end
      evict_for_insert
      @cache[page_no] = copy
      @cache_order[page_no] = nil
    end

    private def cache_delete(page_no : UInt32) : Nil
      @cache.delete(page_no)
      @cache_order.delete(page_no)
    end

    # Evict least-recently-used clean entries until one new entry fits under
    # PAGE_CACHE_MAX_PAGES.  Entries for pages the WAL still holds are
    # unrepresentable (cache_insert refuses them and write_page deletes on
    # write), but skip defensively: dropping the cache's copy of such a page
    # would be harmless anyway (the WAL would serve it), yet if that ever
    # stopped being true this skip is the difference between a wrong answer
    # and a cache miss.
    private def evict_for_insert : Nil
      while @cache.size >= PAGE_CACHE_MAX_PAGES
        victim = @cache_order.each_key.find do |no|
          !@wal.dirty.has_key?(no) && !@wal.committed.has_key?(no)
        end
        break unless victim
        cache_delete(victim)
      end
    end

    private def page_offset(page_no : UInt32) : Int64
      DB_HEADER_SIZE.to_i64 + (page_no - 1).to_i64 * PAGE_SIZE.to_i64
    end

    # Read one page from the main file into a fresh PAGE_SIZE buffer.
    #
    # Returns nil when the page starts at or beyond EOF.  That is a legitimate
    # state, not corruption: allocate_page bumps @page_count before anything is
    # written, and a brand-new file holds only the 64-byte header, so the tail
    # of the file is routinely missing for pages that were allocated but never
    # written.  Callers zero-fill those and do not cache them, so the page is
    # re-read from disk once a real write (or checkpoint file extension) lands.
    #
    # A page that starts inside the file but cannot be read in full means the
    # file was truncated or damaged.  Zero-filling that would fabricate an empty
    # page and cache it, hiding the corruption for the rest of the process, so
    # raise instead and leave @cache untouched — the next read retries and fails
    # the same way.
    private def read_page_from_file(f : File, page_no : UInt32) : Bytes?
      offset = page_offset(page_no)
      buf = Bytes.new(PAGE_SIZE)
      f.seek(offset)
      return buf if f.read_fully?(buf)

      if f.size > offset
        raise DB::Error.new(
          "corrupt or truncated database file: page #{page_no} short read " \
          "(offset #{offset}, file size #{f.size}, page size #{PAGE_SIZE})")
      end
      nil
    end

    # Validate the main file header before opening/replaying its WAL: a newer
    # or unsupported main format must be refused without WAL replay being able
    # to truncate a WAL this build cannot interpret.
    private def validate_main_header_for_wal(f : File) : Nil
      if f.size < DB_HEADER_SIZE
        if f.size == 0
          return
        end
        raise DB::Error.new("corrupt database file: file size #{f.size} is shorter than the #{DB_HEADER_SIZE}-byte header (truncated/corrupt header)")
      end
      buf = Bytes.new(DB_HEADER_SIZE)
      f.seek(0)
      f.read_fully?(buf)
      magic = String.new(buf[DB_MAGIC_OFFSET, 8])
      raise "not a TrashPandaDB file (bad magic)" unless magic == DB_MAGIC
      version = IO::ByteFormat::LittleEndian.decode(UInt32, buf[DB_VER_OFFSET, 4])
      if version == DB_VERSION_JSON
        raise "TrashPandaDB file was created with the JSON storage format (v1). " \
              "Delete the file and start fresh, or run: trashpandadb migrate <path>"
      end
      if version > DB_VERSION
        raise DB::Error.new(
          "database file was written by a newer format (#{version} > #{DB_VERSION}); " \
          "upgrade TrashPandaDB to open it")
      end
      unless version == DB_VERSION || version == DB_VERSION_INDEXKEY || version == DB_VERSION_KEY_ORDER || version == DB_VERSION_WAL_CRC ||
             version == DB_VERSION_OVERFLOW || version == DB_VERSION_BTREE
        raise DB::Error.new("unsupported database format version #{version}")
      end
    end

    private def load_header : Nil
      f = @file.not_nil!
      if f.size < DB_HEADER_SIZE
        if f.size == 0
          @persisted_page_count = 0_u32
          return
        end
        raise DB::Error.new("corrupt database file: file size #{f.size} is shorter than the #{DB_HEADER_SIZE}-byte header (truncated/corrupt header)")
      end

      buf = Bytes.new(DB_HEADER_SIZE)
      f.seek(0)
      f.read_fully?(buf)

      magic = String.new(buf[DB_MAGIC_OFFSET, 8])
      raise "not a TrashPandaDB file (bad magic)" unless magic == DB_MAGIC

      version = IO::ByteFormat::LittleEndian.decode(UInt32, buf[DB_VER_OFFSET, 4])
      @stamped_version = version
      if version == DB_VERSION_JSON
        raise "TrashPandaDB file was created with the JSON storage format (v1). " \
              "Delete the file and start fresh, or run: trashpandadb migrate <path>"
      end

      # A newer header describes page layouts this build cannot know about.
      # Opening it read-write would let the next checkpoint rewrite the header
      # and reinterpret its pages in the old format, so refuse loudly instead of
      # silently corrupting a file that is valid for the newer build.
      if version > DB_VERSION
        raise DB::Error.new(
          "database file was written by a newer format (#{version} > #{DB_VERSION}); " \
          "upgrade TrashPandaDB to open it")
      end

      # v3 pages are identical to v4's (v4 only adds a CRC32 to WAL frames,
      # see constants.cr), so a v3-labelled file opens as-is and is relabelled
      # by the next header write, exactly like the stale v2 label below.
      #
      # A stored version of 2 is the legacy DB_VERSION_BTREE label, not a v2
      # payload: write_header kept stamping 2 after the overflow format landed,
      # so every file created before that fix holds v3 pages under a v2 label.
      # Both are readable here; deliberately no migration runs for either —
      # moving "v2" data would rewrite correct pages and corrupt the file.
      # (Genuine inline-only v2 cells are a strict subset of the v3 layout,
      # since the overflow bit is simply never set, so those old files read
      # correctly as-is too.)  The stale label is corrected to DB_VERSION by
      # the next header write: create, checkpoint, or VACUUM's rebuild.  v1
      # JSON is the only older format with a materially different payload, and
      # it is rejected above.
      # Versions 2, 3, 4, and 5 all predate the tagged v6 index-key encoding,
      # so their index btrees hold untagged keys.  The page payloads
      # themselves need no migration (row encoding is unchanged);
      # @stamped_version records the original stamp so Database can rebuild
      # each index in the new encoding on open, after which the next header
      # write restamps 6.
      unless version == DB_VERSION || version == DB_VERSION_INDEXKEY || version == DB_VERSION_KEY_ORDER || version == DB_VERSION_WAL_CRC ||
             version == DB_VERSION_OVERFLOW || version == DB_VERSION_BTREE
        raise DB::Error.new("unsupported database format version #{version}")
      end

      @page_count = IO::ByteFormat::LittleEndian.decode(UInt32, buf[DB_PGCOUNT_OFFSET, 4])
      @page_count = 1_u32 if @page_count < 1  # page 1 is reserved for the catalog
      # D-05: range-check the header page_count.  Any UInt32 was accepted
      # before, so 0xFFFFFFFF made ensure_file_capacity extend the file to
      # ~17.6 TB on the next header-only checkpoint.  Reject counts past
      # WAL_MAX_PAGE_NO outright; counts merely ahead of the file itself
      # are the legitimate allocated-but-unwritten tail (and WAL-overlay
      # pages), so those clamp to what file+WAL can actually back rather
      # than trusting the header — see the file-size clamp after replay.
      if @page_count > WAL_MAX_PAGE_NO
        raise DB::Error.new("corrupt database file: header page_count #{@page_count} exceeds maximum #{WAL_MAX_PAGE_NO}")
      end
      @free_list_head = IO::ByteFormat::LittleEndian.decode(UInt32, buf[DB_FREELIST_OFFSET, 4])
      @user_version = IO::ByteFormat::LittleEndian.decode(Int64, buf[DB_USER_VERSION_OFFSET, 8])
      @application_id = IO::ByteFormat::LittleEndian.decode(Int32, buf[DB_APPLICATION_ID_OFFSET, 4])
      @schema_version = IO::ByteFormat::LittleEndian.decode(Int32, buf[DB_SCHEMA_VERSION_OFFSET, 4])

      # Replay WAL on top of header page count.
      # WAL-committed pages may include pages beyond the header's page_count if we
      # crashed between WAL commit and checkpoint.
      @wal.committed.each_key do |k|
        @page_count = k if k > @page_count
      end

      # Applied BEFORE the page-1 reconciliation below but AFTER the frame
      # scan above: the sentinel state is the page_count/free_list_head its
      # transaction committed, which may exceed every frame page_no when the
      # transaction allocated pages it never wrote (no frame records those).
      # It is authoritative for both values while present -- it is the state
      # at the last commit, atomically durable with the frames it commits.
      # Legacy WALs (no tagged sentinel) skip this and keep the frame/header
      # reconciliation that follows.
      if st = @wal.committed_state
        # Same clamp as the header/frame bumps above (D-05): replay already
        # validates the sentinel to 1..WAL_MAX_PAGE_NO, but hold the
        # invariant locally so a future replay change cannot reopen it.
        bump = st[0] > WAL_MAX_PAGE_NO ? WAL_MAX_PAGE_NO : st[0]
        @page_count = bump if bump > @page_count
        @free_list_head = st[1]
      end
      if hs = @wal.committed_header
        @user_version = hs[0]
        @application_id = hs[1]
        @schema_version = hs[2]
      end
      if ev = @wal.committed_effective_version
        @effective_version = ev
      else
        @effective_version = @stamped_version
      end

      # The committed page 1 (from the WAL replay above, or the file) is the
      # authoritative free-list head for legacy WALs with no sentinel state:
      # it was committed atomically with the frees/allocations it describes,
      # unlike the header copy, which is only rewritten at checkpoint and can
      # lag or lead the WAL by one transaction.  Legacy catalogs (no flag)
      # keep the header value.  When sentinel state was applied above it is
      # already the head of the same commit, so page 1 is not consulted --
      # consulting it could only resurrect a stale head from a checkpointed
      # page 1 when this transaction touched no page 1 frame.
      unless @wal.committed_state
        if @page_count >= 1
          begin
            p1 = read_page(1_u32)
            if p1[FREE_LIST_FLAG_OFFSET] == FREE_LIST_FLAG
              @free_list_head = IO::ByteFormat::LittleEndian.decode(UInt32, p1[FREE_LIST_HEAD_OFFSET, 4])
            end
          rescue DB::Error
            # Truncated/corrupt page 1: keep the header head and defer the
            # error to the first real read, as before this reconciliation.
          end
        end
      end
      @committed_page_count = @page_count
      @committed_free_list_head = @free_list_head
      @committed_user_version = @user_version
      @committed_application_id = @application_id
      @committed_schema_version = @schema_version
      @committed_effective_version = @effective_version
      # D-05 file-size cross-check: the header is only a checkpoint-time
      # cache, and pages past EOF are the legitimate allocated-but-unwritten
      # tail (they read as zeroes), so a header count ahead of the file is
      # clamped — never trusted — to what file+WAL actually back.  The WAL
      # sentinel is authoritative for its transaction's allocations, so its
      # (already range-validated) count is exempt: a sentinel-only commit
      # legitimately claims pages no frame or file byte records yet.
      # A header-only count past WAL_MAX_PAGE_NO was already rejected above;
      # clamping here keeps ensure_file_capacity from being able to extend
      # the file by more than the pages the file/WAL demonstrably hold.
      unless @wal.committed_state
        backed = ((f.size - DB_HEADER_SIZE.to_i64 + PAGE_SIZE.to_i64 - 1) // PAGE_SIZE.to_i64)
        backed = 0_i64 if backed < 0
        wal_high = @wal.committed.keys.max? || 0_u32
        backed = wal_high.to_i64 if wal_high.to_i64 > backed
        clamped = [backed, 1_i64].max.to_u32
        @page_count = clamped if @page_count > clamped
        @committed_page_count = @page_count
      end
      # deferred free-chain validation (see allocate/free)
      # Baseline for header_dirty?: the values just read are already on
      # disk, except page_count/free_list_head may have been raised from
      # WAL replay above.  Those WAL-derived values are not yet in the
      # header, so only stamp the header-file values as persisted here;
      # the replay bump then correctly reads as header-dirty.
      @persisted_page_count = IO::ByteFormat::LittleEndian.decode(UInt32, buf[DB_PGCOUNT_OFFSET, 4])
      @persisted_page_count = 1_u32 if @persisted_page_count < 1
      @persisted_free_list_head = IO::ByteFormat::LittleEndian.decode(UInt32, buf[DB_FREELIST_OFFSET, 4])
      # Header fields are persisted from the main-file copy, not the
      # WAL-replayed in-memory values: a PRAGMA change committed to the WAL
      # must still read as header-dirty so checkpoint writes it to the file.
      @persisted_user_version = IO::ByteFormat::LittleEndian.decode(Int64, buf[DB_USER_VERSION_OFFSET, 8])
      @persisted_application_id = IO::ByteFormat::LittleEndian.decode(Int32, buf[DB_APPLICATION_ID_OFFSET, 4])
      @persisted_schema_version = IO::ByteFormat::LittleEndian.decode(Int32, buf[DB_SCHEMA_VERSION_OFFSET, 4])
      @free_pages = nil
    end

    # Mirror @free_list_head into catalog page 1 through the WAL, so the head
    # commits/rolls back with the very transaction that freed or allocated the
    # page.  Page 1 is otherwise owned by Catalog.save, which preserves the
    # head bytes; before the first catalog save the page is all zeros apart
    # from these fields, which Catalog.load tolerates (type byte is 0, not
    # BTREE_PAGE_CATALOG, so it reads as an empty database).
    private def write_free_list_head_page : Nil
      page = read_page(1_u32)
      IO::ByteFormat::LittleEndian.encode(@free_list_head, page[FREE_LIST_HEAD_OFFSET, 4])
      page[FREE_LIST_FLAG_OFFSET] = FREE_LIST_FLAG
      write_page(1_u32, page)
    end

    private def write_header(f : File? = @file) : Nil
      return unless f
      version = @effective_version >= DB_VERSION ? DB_VERSION : @effective_version
      buf = Bytes.new(DB_HEADER_SIZE)
      DB_MAGIC.to_slice.copy_to(buf[DB_MAGIC_OFFSET, 8])
      IO::ByteFormat::LittleEndian.encode(version, buf[DB_VER_OFFSET, 4])
      IO::ByteFormat::LittleEndian.encode(@page_count,     buf[DB_PGCOUNT_OFFSET, 4])
      IO::ByteFormat::LittleEndian.encode(@free_list_head, buf[DB_FREELIST_OFFSET, 4])
      IO::ByteFormat::LittleEndian.encode(@user_version, buf[DB_USER_VERSION_OFFSET, 8])
      IO::ByteFormat::LittleEndian.encode(@application_id, buf[DB_APPLICATION_ID_OFFSET, 4])
      IO::ByteFormat::LittleEndian.encode(@schema_version, buf[DB_SCHEMA_VERSION_OFFSET, 4])
      f.seek(0)
      f.write(buf)
      f.flush
      @stamped_version = version
      @effective_version = version
      @persisted_page_count = @page_count
      @persisted_free_list_head = @free_list_head
      @persisted_user_version = @user_version
      @persisted_application_id = @application_id
      @persisted_schema_version = @schema_version
    end

    # True when a header field changed since the last write_header, so an
    # empty-WAL checkpoint still owes the main file a header rewrite.
    # page_count/free_list_head are included: allocate_page/free_page can
    # move them without staging a frame in a transaction that is then
    # committed (the WAL sentinel carries them, but nothing merges them
    # into the header until checkpoint).
    private def header_dirty? : Bool
      @page_count != @persisted_page_count ||
        @free_list_head != @persisted_free_list_head ||
        @user_version != @persisted_user_version ||
        @application_id != @persisted_application_id ||
        @schema_version != @persisted_schema_version
    end

    # Extend the file so all allocated pages have space before checkpoint writes them.
    private def ensure_file_capacity(f : File) : Nil
      needed = DB_HEADER_SIZE.to_i64 + @page_count.to_i64 * PAGE_SIZE.to_i64
      if f.size < needed
        f.seek(needed - 1)
        f.write(Bytes.new(1))
      end
    end

    private def should_checkpoint? : Bool
      @file != nil && @wal.bytes_on_disk > WAL_AUTO_CHECKPOINT_BYTES
    end

    def push_savepoint(name : String) : Nil
      @wal.push_savepoint(name)
      @savepoint_states << {name, @page_count, @free_list_head, @user_version, @application_id, @schema_version, @effective_version}
    end

    def pop_savepoint(name : String) : Nil
      idx = @savepoint_states.rindex { |n, _, _| n == name }
      @wal.pop_savepoint(name)
      return unless idx
      _, pc, head, huv, haid, hsv, hev = @savepoint_states[idx]
      @page_count = pc
      @free_list_head = head
      @user_version = huv
      @application_id = haid
      @schema_version = hsv
      @effective_version = hev
      @free_pages = nil
      @savepoint_states = @savepoint_states[0..idx]
    end

    def release_savepoint(name : String) : Nil
      idx = @savepoint_states.rindex { |n, _, _| n == name }
      @wal.release_savepoint(name)
      return unless idx
      @savepoint_states = @savepoint_states[0...idx]
    end
  end
end
