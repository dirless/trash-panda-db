require "./spec_helper"

class KeyOrderMigrationTest < TPDBTest
  private def stamp_version(path : String, version : UInt32) : Nil
    buf = Bytes.new(4)
    IO::ByteFormat::LittleEndian.encode(version, buf)
    File.open(path, "r+b") do |f|
      f.seek(TrashPandaDB::Storage::DB_VER_OFFSET.to_i64)
      f.write(buf)
    end
  end

  private def header_version(path : String) : UInt32
    buf = Bytes.new(TrashPandaDB::Storage::DB_HEADER_SIZE)
    File.open(path, "rb") { |f| f.read_fully?(buf) }
    IO::ByteFormat::LittleEndian.decode(UInt32, buf[TrashPandaDB::Storage::DB_VER_OFFSET, 4])
  end

  private def tmp_db_path : String
    path = File.join(Dir.tempdir, "tpdb_keymig_#{Process.pid}_#{Random.rand(0xFFFF).to_s(16)}.tpdb")
    File.delete(path) rescue nil
    File.delete("#{path}-wal") rescue nil
    path
  end

  private def exec(db : TrashPandaDB::SQL::Database, sql : String) : Nil
    db.execute(sql, [] of TrashPandaDB::SQL::Value)
  end

  private def query_values(db : TrashPandaDB::SQL::Database, sql : String) : Array(TrashPandaDB::SQL::Value)
    res = db.execute(sql, [] of TrashPandaDB::SQL::Value)
    raise "expected QueryResult for #{sql}" unless res.is_a?(TrashPandaDB::SQL::QueryResult)
    res.rows.map { |r| r[0] }
  end

  def test_pre_v5_negative_rowids_migrate_and_sort_first
    path = tmp_db_path
    begin
      pager = TrashPandaDB::Storage::Pager.new(path)
      db = TrashPandaDB::SQL::Database.new(pager)
      exec(db, "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)")
      exec(db, "INSERT INTO t VALUES (-5, 'neg5'), (-1, 'neg1'), (0, 'zero'), (3, 'three')")
      exec(db, "CREATE INDEX idx_t_name ON t(name)")
      pager.checkpoint

      codec = TrashPandaDB::Storage::RowCodec
      cat = TrashPandaDB::Storage::Catalog.load(pager)
      root = cat[:tables]["t"][:root_page]
      bt = TrashPandaDB::Storage::BTree.new(pager, root)
      rows = [] of {Int64, Bytes}
      bt.scan { |k, v| rows << {codec.decode_key(k), v} }
      bt.free_tree
      legacy_root = TrashPandaDB::Storage::BTree.create(pager)
      legacy_bt = TrashPandaDB::Storage::BTree.new(pager, legacy_root)
      rows.each { |rowid, v| legacy_bt.insert(codec.encode_key_legacy(rowid), v) }

      idx_root = cat[:indexes]["idx_t_name"].root_page
      ibt = TrashPandaDB::Storage::BTree.new(pager, idx_root)
      entries = [] of Bytes
      ibt.scan { |k, _| entries << k }
      ibt.free_tree
      legacy_idx_root = TrashPandaDB::Storage::BTree.create(pager)
      libt = TrashPandaDB::Storage::BTree.new(pager, legacy_idx_root)
      entries.each do |k|
        rowid = codec.decode_key(k[k.size - 8, 8])
        prefix = k[0, k.size - 8]
        libt.insert(prefix + codec.encode_key_legacy(rowid), Bytes.new(0))
      end

      tables = Hash(String, TrashPandaDB::SQL::Table).new
      cat[:tables].each do |name, info|
        tables[name] = TrashPandaDB::SQL::Table.new(info[:schema], info[:next_rowid], info[:est_rows])
      end
      btrees = {"t" => legacy_bt}
      indexes = cat[:indexes].dup
      indexes["idx_t_name"].root_page = legacy_idx_root
      TrashPandaDB::Storage::Catalog.save(pager, tables, btrees, indexes)
      pager.commit
      pager.checkpoint
      stamp_version(path, TrashPandaDB::Storage::DB_VERSION_WAL_CRC)
      assert_equal TrashPandaDB::Storage::DB_VERSION_WAL_CRC, header_version(path)

      db2 = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(path))
      assert_equal [-5_i64, -1_i64, 0_i64, 3_i64], query_values(db2, "SELECT id FROM t ORDER BY id")
      assert_equal TrashPandaDB::Storage::DB_VERSION, header_version(path)
      assert_equal ["neg5"], query_values(db2, "SELECT name FROM t WHERE id = -5")
      assert_equal [-1_i64], query_values(db2, "SELECT id FROM t WHERE name = 'neg1'")
    ensure
      File.delete(path) rescue nil
      File.delete("#{path}-wal") rescue nil
    end
  end

  def test_negative_rowids_scan_in_order_on_fresh_db
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (2, 'b'), (-3, 'a'), (0, 'c')"
      ids = [] of Int64
      db.query_each("SELECT id FROM t ORDER BY id") { |rs| ids << rs.read(Int64) }
      assert_equal [-3_i64, 0_i64, 2_i64], ids
      assert_equal "a", db.query_one("SELECT v FROM t WHERE id = -3", as: String)
    end
  end
end
