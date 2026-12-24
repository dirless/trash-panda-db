{% unless flag?(:win32) %}
  lib LibC
    fun fdatasync(fd : Int32) : Int32
  end
{% end %}

module TrashPandaDB::Storage
  # Shared helper for the durability rule in AGENTS.md: fsync + atomic rename
  # + parent-dir fsync.
  #
  # fsyncing a file makes its *contents* durable, but creating, renaming, or
  # unlinking it only changes the parent directory's metadata.  Without a
  # directory fsync a crash can lose a freshly created DB/WAL name (the bytes
  # are on disk but unreachable) or resurrect a deleted one, so every
  # create/rename/unlink of a file we depend on must end with this call.
  #
  # `path` may be a bare filename: File.dirname then yields ".", which *is* the
  # directory holding the file, so it is synced like any other — that keeps the
  # single-file specs and shell invocations (`trashpandadb data.tpdb`) covered.
  # Only an empty dirname, which is not a real path, has nothing to sync.
  #
  # Failures are deliberately not rescued: if the filesystem refuses to open or
  # sync the directory, the durability rule was not satisfied and the caller
  # must hear about it rather than believe a write was made crash-safe.
  module Durability
    def self.fsync_dir(path : String) : Nil
      {% if flag?(:win32) %}
        # Windows cannot open a directory as a file for fsync; its filesystem
        # metadata ordering makes the rename/unlink itself durable.
        return
      {% else %}
        dir = File.dirname(path)
        return if dir.empty?
        File.open(dir, "r") { |d| d.fsync }
      {% end %}
    end

    # Sync a file's data (and, when the file has grown, the metadata needed
    # to read it back) without the metadata sync a full fsync pays for size,
    # mtime, and permission changes the WAL does not care about. The WAL
    # commits through this on POSIX; on win32, where fdatasync does not
    # exist, fall back to the full flush File#fsync already gives us, so
    # callers need no platform branch of their own and nothing that loads
    # constants.cr declares a libc symbol the platform may not provide.
    def self.fdatasync(file : File) : Nil
      {% if flag?(:win32) %}
        file.fsync
      {% else %}
        rc = LibC.fdatasync(file.fd)
        raise IO::Error.from_errno("fdatasync failed") if rc != 0
      {% end %}
    end

    # D-07: verify an already-open file really is a regular file (the
    # fd-based equivalent of `fstat` + `S_ISREG`), raising DB::Error
    # otherwise. Call this immediately after File.open at pager/wal open
    # sites so a directory/device/FIFO named like a DB/WAL is refused
    # instead of being read/written as pages.
    #
    # TRUST ASSUMPTION: the database directory itself must NOT be
    # attacker-writable. Crystal's File.open offers no O_NOFOLLOW flag
    # (its modes are fixed strings; LibC.open + IO::FileDescriptor cannot
    # be widened to the File API the pager/wal use -- File#truncate,
    # #flock_exclusive, #path, ... -- so an O_NOFOLLOW fd cannot be used
    # here without a much larger refactor), and File#info follows symlinks.
    # The check below therefore closes the "wrong file type" hole but NOT
    # a symlink swap in an attacker-writable directory: an attacker who
    # can rename/replace entries in the DB dir can still redirect the
    # open to another regular file. Documented here because README is
    # out of scope for this change; operators must keep the DB dir
    # trusted (same assumption SQLite makes).
    #
    # On win32, File#info is still available and regular files report
    # file? == true, so the same check applies.
    def self.verify_regular_file(file : File, path : String) : Nil
      info = file.info
      unless info.file?
        raise DB::Error.new("refusing to open non-regular file as database: #{path} (type #{info.type})")
      end
    end

    # D-07: refuse a symlink at `path` before opening it. This is a
    # pathname check (lstat via follow_symlinks: false / symlink?), so it
    # narrows -- but cannot eliminate -- the TOCTOU window between check
    # and open in an attacker-writable directory (see the trust
    # assumption on verify_regular_file). It does stop the common case:
    # a DB/WAL path that simply *is* a symlink (planted or left over).
    # Existence is the caller's concern; a missing path is not a symlink.
    def self.reject_symlink(path : String) : Nil
      if File.symlink?(path)
        raise DB::Error.new("refusing to follow symlink as database file: #{path} (database directory must not be attacker-writable)")
      end
    end
  end
end
