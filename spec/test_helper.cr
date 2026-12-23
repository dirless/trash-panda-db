require "./minitest_helper"
ENV["CRYSTAL_SPEC_CONTEXT"] = "1"
require "../src/trash_panda_db"

include TrashPandaDB

# Per-process temp path (like spec/storage/spec_helper.cr) so concurrently
# running suites never share one fixed ./test.tpdb in the repo root, and a
# killed run leaves only /tmp artifacts for this pid rather than repo files.
DB_FILENAME = File.join(Dir.tempdir, "tpdb_test_#{Process.pid}.tpdb")

def delete_db_files(path : String)
  File.delete(path) rescue nil
  File.delete("#{path}-wal") rescue nil
  File.delete("#{path}-shm") rescue nil
end

def with_db(&block : DB::Database ->)
  delete_db_files(DB_FILENAME)
  DB.open "trashpanda:#{DB_FILENAME}", &block
ensure
  delete_db_files(DB_FILENAME)
end

def with_cnn(&block : DB::Connection ->)
  delete_db_files(DB_FILENAME)
  DB.connect "trashpanda:#{DB_FILENAME}", &block
ensure
  delete_db_files(DB_FILENAME)
end

def with_db(config, &block : DB::Database ->)
  uri = "trashpanda:#{config}"
  delete_db_files(DB_FILENAME)
  DB.open uri, &block
ensure
  delete_db_files(DB_FILENAME)
end

def with_mem_db(&block : DB::Database ->)
  DB.open "trashpanda::memory:", &block
end
