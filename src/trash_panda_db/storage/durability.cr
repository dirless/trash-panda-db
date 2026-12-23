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
  end
end
