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
      dir = File.dirname(path)
      return if dir.empty?
      File.open(dir, "r") { |d| d.fsync }
    end
  end
end
