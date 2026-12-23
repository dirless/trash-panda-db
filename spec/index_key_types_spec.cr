require "./spec_helper"

class IndexKeyTypesTest < TPDBTest
  def test_index_on_real_column_lookup_range_and_unique
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v REAL)"
      db.exec "CREATE INDEX idx_v ON t(v)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 1.5), (2, 2.5), (3, 3.5)"
      assert_equal 2_i64, db.scalar("SELECT id FROM t WHERE v = 2.5")
      assert_equal [2_i64, 3_i64], db.query_all("SELECT id FROM t WHERE v > 2.0 ORDER BY id", as: Int64)
      assert_equal [1_i64, 2_i64], db.query_all("SELECT id FROM t WHERE v <= 2.5 ORDER BY id", as: Int64)

      db.exec "CREATE UNIQUE INDEX idx_u ON t(v)"
      assert_raises_matching(DB::Error, /UNIQUE constraint failed/) do
        db.exec "INSERT INTO t (id, v) VALUES (4, 2.5)"
      end
    end
  end

  def test_index_on_mixed_int_and_real_values_interleaves_by_value
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v ANY)"
      db.exec "CREATE INDEX idx_v ON t(v)"
      # Typeless column: 3 and 2 stay Int64, 2.5 stays Float64.
      db.exec "INSERT INTO t (id, v) VALUES (1, 3), (2, 2.5), (3, 2)"
      assert_equal [2_i64], db.query_all("SELECT id FROM t WHERE v = 2.5", as: Int64)
      assert_equal [2_i64, 3_i64], db.query_all("SELECT id FROM t WHERE v < 3 ORDER BY id", as: Int64)
      assert_equal [1_i64, 2_i64], db.query_all("SELECT id FROM t WHERE v >= 2.5 ORDER BY id", as: Int64)
    end
  end

  def test_index_on_bool_and_blob_columns
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, b BOOLEAN, data BLOB)"
      db.exec "CREATE INDEX idx_b ON t(b)"
      db.exec "CREATE INDEX idx_data ON t(data)"
      db.exec "INSERT INTO t (id, b, data) VALUES (1, true, X'0102'), (2, false, X'0304')"
      assert_equal [1_i64], db.query_all("SELECT id FROM t WHERE b = true", as: Int64)
      assert_equal [2_i64], db.query_all("SELECT id FROM t WHERE b = false", as: Int64)
      assert_equal [1_i64], db.query_all("SELECT id FROM t WHERE data = X'0102'", as: Int64)
    end
  end

  def test_null_values_stay_out_of_secondary_indexes
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v REAL)"
      db.exec "CREATE INDEX idx_v ON t(v)"
      db.exec "INSERT INTO t (id, v) VALUES (1, NULL), (2, 1.5)"
      # NULL rows are not indexed (unchanged semantics), so the index
      # probe yields nothing and the full-scan recheck decides.  (This
      # engine's compare_values treats NULL = NULL as true, a pre-existing
      # deviation from SQLite; not changed here.)
      assert_equal [2_i64], db.query_all("SELECT id FROM t WHERE v = 1.5", as: Int64)
      assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_legacy_untagged_index_keys_are_rebuilt_on_open
    path = File.join(Dir.tempdir, "tpdb_idxkey_legacy_#{Process.pid}.tpdb")
    delete_db_files(path)
    begin
      DB.open "trashpanda:#{path}" do |db|
        db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER, s TEXT)"
        db.exec "CREATE INDEX idx_v ON t(v)"
        db.exec "CREATE INDEX idx_s ON t(s)"
        db.exec "INSERT INTO t (id, v, s) VALUES (1, 42, 'alpha'), (2, 7, 'beta')"
      end

      # Rewrite both index btrees in place with pre-v4 untagged keys:
      # raw big-endian Int64 for idx_v, raw text bytes + 0x00 for idx_s.
      pager = TrashPandaDB::Storage::Pager.new(path)
      catalog = TrashPandaDB::Storage::Catalog.load(pager)
      rewrite = ->(root : UInt32, keys : Array(Bytes)) {
        bt = TrashPandaDB::Storage::BTree.new(pager, root)
        old = [] of Bytes
        bt.scan { |k, _| old << k.dup }
        old.each { |k| bt.delete(k) }
        keys.each { |k| bt.insert(k, Bytes.new(0)) }
      }
      legacy_int = ->(v : Int64, rowid : Int64) {
        io = IO::Memory.new
        io.write_bytes(v, IO::ByteFormat::BigEndian)
        io.write_bytes(rowid, IO::ByteFormat::BigEndian)
        io.to_slice
      }
      legacy_text = ->(v : String, rowid : Int64) {
        io = IO::Memory.new
        io.write(v.to_slice)
        io.write_byte(0_u8)
        io.write_bytes(rowid, IO::ByteFormat::BigEndian)
        io.to_slice
      }
      rewrite.call(catalog[:indexes]["idx_v"].root_page, [legacy_int.call(42_i64, 1_i64), legacy_int.call(7_i64, 2_i64)])
      rewrite.call(catalog[:indexes]["idx_s"].root_page, [legacy_text.call("alpha", 1_i64), legacy_text.call("beta", 2_i64)])
      pager.commit
      pager.checkpoint
      pager.close

      # Stamp the header v5, as a file written by the previous build reads.
      buf = Bytes.new(4)
      IO::ByteFormat::LittleEndian.encode(TrashPandaDB::Storage::DB_VERSION_KEY_ORDER, buf)
      File.open(path, "r+b") do |f|
        f.seek(TrashPandaDB::Storage::DB_VER_OFFSET.to_i64)
        f.write(buf)
      end

      DB.open "trashpanda:#{path}" do |db|
        # Open rebuilds both indexes in the tagged encoding, so the normal
        # index probes find the rows again.
        assert_equal [1_i64], db.query_all("SELECT id FROM t WHERE v = 42", as: Int64)
        assert_equal [2_i64], db.query_all("SELECT id FROM t WHERE v = 7", as: Int64)
        assert_equal [1_i64], db.query_all("SELECT id FROM t WHERE s = 'alpha'", as: Int64)
        assert_equal ["alpha", "beta"], db.query_all("SELECT s FROM t ORDER BY id", as: String)
      end

      header = Bytes.new(TrashPandaDB::Storage::DB_HEADER_SIZE)
      File.open(path, "rb") { |f| f.read_fully?(header) }
      stamped = IO::ByteFormat::LittleEndian.decode(UInt32, header[TrashPandaDB::Storage::DB_VER_OFFSET, 4])
      assert_equal TrashPandaDB::Storage::DB_VERSION, stamped
    ensure
      delete_db_files(path)
    end
  end
end
