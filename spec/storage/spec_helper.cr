require "../minitest_helper"
require "minitest/autorun"
require "file_utils"
require "../../src/trash_panda_db/storage/constants"
require "../../src/trash_panda_db/storage/durability"
require "../../src/trash_panda_db/storage/wal"
require "../../src/trash_panda_db/storage/pager"
require "../../src/trash_panda_db/storage/btree"
require "../../src/trash_panda_db/storage/catalog"

STORAGE_TEST_FILE = "/tmp/tpdb_test_#{Process.pid}"

def with_tmp_path(&block : String ->)
  path = "#{STORAGE_TEST_FILE}_#{Random.rand(0xFFFF).to_s(16)}"
  begin
    yield path
  ensure
    File.delete(path) rescue nil
    File.delete("#{path}-wal") rescue nil
  end
end

# A temporary directory under /tmp, for specs that need a real parent directory
# to sync (nested dirs) or a private cwd for bare-filename paths. Named per
# process so a concurrently running suite cannot collide with it.
def with_tmp_dir(&block : String ->)
  dir = "#{STORAGE_TEST_FILE}_dir_#{Random.rand(0xFFFF).to_s(16)}"
  FileUtils.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end
