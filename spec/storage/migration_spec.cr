ENV["CRYSTAL_SPEC_CONTEXT"] = "1"
require "./spec_helper"
require "../../src/trash_panda_db"

# Writes a genuine v1 (JSON storage, pre-0.5.0) database file: 64-byte
# header stamped version 1, then the JSON {"version":1,"tables":[...]}
# document chunked verbatim across 4 KiB pages, exactly as the retired
# Serialization.serialize wrote it. Optionally appends a v1-format WAL
# (TPANDAWL header + legacy 8-byte-header frames) holding the newer pages.
module V1Fixture
  def write_v1_file(path : String, json : String, wal_json : String? = nil, wal_commit : Bool = true) : Nil
    write_v1_payload(path, json)
    if wal = wal_json
      write_v1_wal("#{path}-wal", wal, wal_commit)
    end
  end

  private def write_v1_payload(path : String, json : String) : UInt32
    header = Bytes.new(TrashPandaDB::Storage::DB_HEADER_SIZE.to_i)
    TrashPandaDB::Storage::DB_MAGIC.to_slice.copy_to(header[0, 8])
    IO::ByteFormat::LittleEndian.encode(1_u32, header[8, 4])
    page_count = ((json.bytesize + TrashPandaDB::Storage::PAGE_SIZE.to_i - 1) // TrashPandaDB::Storage::PAGE_SIZE.to_i).to_u32
    IO::ByteFormat::LittleEndian.encode(page_count, header[12, 4])
    File.open(path, "wb") do |f|
      f.write(header)
      offset = 0
      while offset < json.bytesize
        page = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i)
        chunk = Math.min(TrashPandaDB::Storage::PAGE_SIZE.to_i, json.bytesize - offset)
        json.to_slice[offset, chunk].copy_to(page[0, chunk])
        f.write(page)
        offset += chunk
      end
      # A v1 file holding an empty document has zero pages.
      if json.empty?
        f.write(Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i))
      end
    end
    page_count
  end

  private def write_v1_wal(path : String, json : String, commit : Bool) : Nil
    File.open(path, "wb") do |f|
      wal_header = Bytes.new(32)
      TrashPandaDB::Storage::WAL_MAGIC.to_slice.copy_to(wal_header[0, 8])
      IO::ByteFormat::LittleEndian.encode(1_u32, wal_header[8, 4])
      f.write(wal_header)
      offset = 0
      page_no = 1_u32
      while offset < json.bytesize
        page = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i)
        chunk = Math.min(TrashPandaDB::Storage::PAGE_SIZE.to_i, json.bytesize - offset)
        json.to_slice[offset, chunk].copy_to(page[0, chunk])
        fh = Bytes.new(8)
        IO::ByteFormat::LittleEndian.encode(page_no, fh[0, 4])
        IO::ByteFormat::LittleEndian.encode(commit && offset + chunk >= json.bytesize ? 1_u32 : 0_u32, fh[4, 4])
        f.write(fh)
        f.write(page)
        page_no += 1
        offset += chunk
      end
    end
  end
end

class V1MigrationTest < TPDBTest
  include V1Fixture

  SAMPLE_JSON = <<-JSON
    {
      "version": 1,
      "tables": [{
        "name": "users",
        "col_names": ["id", "name", "score", "avatar", "active", "note"],
        "col_types": ["INTEGER", "TEXT", "REAL", "BLOB", "BOOLEAN", "TEXT"],
        "col_not_nulls": [true, true, false, false, false, false],
        "pk_idx": 0,
        "auto_pk": true,
        "rows": [
          [1, "Ada", 9.5, [104, 105], true, null],
          [7, "Grace", 3, [], false, "hi"]
        ]
      }, {
        "name": "log",
        "col_names": ["msg"],
        "col_types": ["TEXT"],
        "col_not_nulls": [false],
        "pk_idx": -1,
        "auto_pk": false,
        "rows": [["first"], ["second"]]
      }]
    }
    JSON

  def test_migrates_tables_rows_and_every_value_type
    with_tmp_path do |path|
      write_v1_file(path, SAMPLE_JSON)
      result = TrashPandaDB::Storage::Migration.migrate_v1_file(path)
      assert_equal 2, result.tables
      assert_equal 4_i64, result.rows
      assert_header_is_current(path)

      pager = TrashPandaDB::Storage::Pager.new(path)
      begin
        loaded = TrashPandaDB::Storage::Catalog.load(pager)
        assert_equal %w[log users], loaded[:tables].keys.sort
        users = loaded[:tables]["users"]
        assert_equal 8_i64, users[:next_rowid] # past the largest integer PK (7)
        assert_equal 6, users[:schema].cols.size
        assert_equal 0, users[:schema].pk_idx.not_nil!
        assert users[:schema].auto_pk
        assert users[:schema].cols[0].not_null
        refute users[:schema].cols[2].not_null

        rows = scan_rows(pager, users[:root_page])
        assert_equal 2, rows.size
        assert_equal 1_i64, rows[0][0]
        assert_equal "Ada", rows[0][1]
        assert_equal 9.5_f64, rows[0][2]
        assert_equal Bytes[104_u8, 105_u8], rows[0][3]
        assert_equal true, rows[0][4]
        assert_nil rows[0][5]
        assert_equal 7_i64, rows[1][0]
        assert_equal Bytes.new(0), rows[1][3]
        assert_equal false, rows[1][4]
        assert_equal "hi", rows[1][5]

        log_rows = scan_rows(pager, loaded[:tables]["log"][:root_page])
        assert_equal [["first"], ["second"]], log_rows.map { |r| [r[0]] }
      ensure
        pager.close
      end
    end
  end

  def test_migrated_file_opens_through_sql_database
    with_tmp_path do |path|
      write_v1_file(path, SAMPLE_JSON)
      TrashPandaDB::Storage::Migration.migrate_v1_file(path)

      db, pager = open_sqlite(path)
      begin
        assert_equal [[1_i64, "Ada"], [7_i64, "Grace"]], query_rows(db, "SELECT id, name FROM users ORDER BY id")
        # Auto-increment continues past the migrated maximum PK.
        db.execute("INSERT INTO users (name) VALUES ('Lin')", no_args)
        assert_equal [[8_i64]], query_rows(db, "SELECT id FROM users WHERE name = 'Lin'")
        db.execute("INSERT INTO log (msg) VALUES ('third')", no_args)
        assert_equal [["first"], ["second"], ["third"]], query_rows(db, "SELECT msg FROM log")
      ensure
        pager.close rescue nil
      end
    end
  end

  def test_empty_v1_payload_migrates_to_empty_database
    with_tmp_path do |path|
      write_v1_file(path, "")
      result = TrashPandaDB::Storage::Migration.migrate_v1_file(path)
      assert_equal 0, result.tables
      assert_equal 0_i64, result.rows
      assert_header_is_current(path)
    end
  end

  def test_v1_wal_committed_frames_overlay_main_file
    with_tmp_path do |path|
      empty_json = %({"version":1,"tables":[]})
      wal_json = %({"version":1,"tables":[{"name":"t","col_names":["a"],"col_types":["INTEGER"],"col_not_nulls":[true],"pk_idx":-1,"auto_pk":false,"rows":[[42]]}]})
      write_v1_file(path, empty_json, wal_json)
      result = TrashPandaDB::Storage::Migration.migrate_v1_file(path)
      assert_equal 1, result.tables
      assert_equal 1_i64, result.rows
      assert_header_is_current(path)
      refute File.exists?("#{path}-wal"), "migrated file must not keep the v1 WAL beside it"

      db, pager = open_sqlite(path)
      begin
        assert_equal [[42_i64]], query_rows(db, "SELECT a FROM t")
      ensure
        pager.close rescue nil
      end
    end
  end

  def test_uncommitted_v1_wal_frames_do_not_overlay
    with_tmp_path do |path|
      empty_json = %({"version":1,"tables":[]})
      wal_json = %({"version":1,"tables":[{"name":"t","col_names":["a"],"col_types":["INTEGER"],"col_not_nulls":[true],"pk_idx":-1,"auto_pk":false,"rows":[[42]]}]})
      write_v1_file(path, empty_json, wal_json, wal_commit: false)
      result = TrashPandaDB::Storage::Migration.migrate_v1_file(path)
      assert_equal 0, result.tables
      assert_equal 0_i64, result.rows
    end
  end

  def test_corrupt_payloads_raise_and_leave_the_file_untouched
    bad_payloads = {
      "not json at all"                          => "not a JSON document",
      %({"version":2,"tables":[]})              => "wrong version",
      %({"version":1})                           => "no tables array",
      %({"version":1,"tables":[{"name":"t"}]})  => "missing column metadata",
      %([1,2,3])                                 => "not an object",
    }
    bad_payloads.each do |payload, why|
      with_tmp_path do |path|
        write_v1_file(path, payload)
        before = File.read(path)
        ex = assert_raises(DB::Error) { TrashPandaDB::Storage::Migration.migrate_v1_file(path) }
        assert_includes ex.message.not_nil!, "corrupt v1 file", "case #{why}"
        assert_equal before, File.read(path), "corrupt payload (#{why}) must not modify the file"
        refute File.exists?("#{path}.migrate-tmp"), "failed migration must clean its temp file (#{why})"
      end
    end
  end

  def test_current_format_file_is_refused
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.checkpoint
      pager.close
      before = File.read(path)
      ex = assert_raises(DB::Error) { TrashPandaDB::Storage::Migration.migrate_v1_file(path) }
      assert_includes ex.message.not_nil!, "only v1 files can be migrated"
      assert_equal before, File.read(path)
    end
  end

  def test_non_database_file_is_refused
    with_tmp_path do |path|
      File.write(path, "hello" * 100)
      ex = assert_raises(DB::Error) { TrashPandaDB::Storage::Migration.migrate_v1_file(path) }
      assert_includes ex.message.not_nil!, "not a TrashPandaDB file"
    end
  end

  def test_opening_v1_file_still_points_at_the_now_real_migrate_command
    with_tmp_path do |path|
      write_v1_file(path, SAMPLE_JSON)
      ex = assert_raises(Exception) { TrashPandaDB::Storage::Pager.new(path) }
      assert_includes ex.message.not_nil!, "trashpandadb migrate <path>"
    end
  end


  def test_crash_retry_restores_migrate_old_wal_and_cleans_tmp_wal
    with_tmp_path do |path|
      empty_json = %({"version":1,"tables":[]})
      wal_json = %({"version":1,"tables":[{"name":"t","col_names":["a"],"col_types":["INTEGER"],"col_not_nulls":[true],"pk_idx":-1,"auto_pk":false,"rows":[[42]]}]})
      write_v1_file(path, empty_json, wal_json)
      # Simulate a crash after the old WAL was renamed aside but before the
      # new main file was installed.
      File.rename("#{path}-wal", "#{path}.migrate-old-wal")
      refute File.exists?("#{path}-wal")

      result = TrashPandaDB::Storage::Migration.migrate_v1_file(path)
      assert_equal 1, result.tables
      assert_equal 1_i64, result.rows
      refute File.exists?("#{path}.migrate-old-wal")
      refute File.exists?("#{path}.migrate-tmp")
      refute File.exists?("#{path}.migrate-tmp-wal"), "successful migration must not orphan its temp WAL"
      refute File.exists?("#{path}-wal")

      pager = TrashPandaDB::Storage::Pager.new(path)
      begin
        info = TrashPandaDB::Storage::Catalog.load(pager)[:tables]["t"]
        rows = scan_rows(pager, info[:root_page])
        assert_equal [[42_i64]], rows.map { |r| [r[0]] }
      ensure
        pager.close
      end
    end
  end

  def test_v1_wal_torn_frame_beyond_resource_limit_is_ignored
    with_tmp_path do |path|
      empty_json = %({"version":1,"tables":[]})
      wal_json = %({"version":1,"tables":[{"name":"t","col_names":["a"],"col_types":["INTEGER"],"col_not_nulls":[true],"pk_idx":-1,"auto_pk":false,"rows":[[42]]}]})
      write_v1_file(path, empty_json, wal_json)
      File.open("#{path}-wal", "ab") do |f|
        fh = Bytes.new(8)
        IO::ByteFormat::LittleEndian.encode(2_000_000_u32, fh[0, 4])
        IO::ByteFormat::LittleEndian.encode(0_u32, fh[4, 4])
        f.write(fh)
        f.write(Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i, 0x11_u8))
      end
      result = TrashPandaDB::Storage::Migration.migrate_v1_file(path)
      assert_equal 1, result.tables
      assert_equal 1_i64, result.rows
    end
  end

  def test_v1_wal_page_zero_commit_frame_commits_pending_frames
    with_tmp_path do |path|
      empty_json = %({"version":1,"tables":[]})
      table_json = %({"version":1,"tables":[{"name":"t","col_names":["a"],"col_types":["INTEGER"],"col_not_nulls":[true],"pk_idx":-1,"auto_pk":false,"rows":[[7]]}]})
      write_v1_file(path, empty_json)
      File.open("#{path}-wal", "wb") do |f|
        wh = Bytes.new(32)
        TrashPandaDB::Storage::WAL_MAGIC.to_slice.copy_to(wh[0, 8])
        IO::ByteFormat::LittleEndian.encode(1_u32, wh[8, 4])
        f.write(wh)
        page = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i)
        table_json.to_slice.copy_to(page[0, table_json.bytesize])
        fh = Bytes.new(8)
        IO::ByteFormat::LittleEndian.encode(1_u32, fh[0, 4])
        IO::ByteFormat::LittleEndian.encode(0_u32, fh[4, 4])
        f.write(fh)
        f.write(page)
        fh2 = Bytes.new(8)
        IO::ByteFormat::LittleEndian.encode(0_u32, fh2[0, 4])
        IO::ByteFormat::LittleEndian.encode(1_u32, fh2[4, 4])
        f.write(fh2)
        f.write(Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i))
      end
      result = TrashPandaDB::Storage::Migration.migrate_v1_file(path)
      assert_equal 1, result.tables
      assert_equal 1_i64, result.rows
    end
  end

  def test_int64_max_primary_key_migrates_without_overflow
    with_tmp_path do |path|
      json = %({"version":1,"tables":[{"name":"mx","col_names":["id"],"col_types":["INTEGER"],"col_not_nulls":[true],"pk_idx":0,"auto_pk":false,"rows":[[9223372036854775807]]}]})
      write_v1_file(path, json)
      result = TrashPandaDB::Storage::Migration.migrate_v1_file(path)
      assert_equal 1, result.tables
      assert_equal 1_i64, result.rows
      pager = TrashPandaDB::Storage::Pager.new(path)
      begin
        info = TrashPandaDB::Storage::Catalog.load(pager)[:tables]["mx"]
        assert_equal Int64::MAX, info[:next_rowid]
        rows = scan_rows(pager, info[:root_page])
        assert_equal [[Int64::MAX]], rows.map { |r| [r[0]] }
      ensure
        pager.close
      end
    end
  end

  private def scan_rows(pager : TrashPandaDB::Storage::Pager, root_page : UInt32) : Array(Array(TrashPandaDB::SQL::Value))
    rows = [] of Array(TrashPandaDB::SQL::Value)
    TrashPandaDB::Storage::BTree.new(pager, root_page).scan do |_k, v|
      rows << TrashPandaDB::Storage::RowCodec.decode(v)
    end
    rows
  end

  private def assert_header_is_current(path : String) : Nil
    raw = File.read(path)
    assert raw.bytesize >= 64, "migrated file shorter than the 64-byte header: #{raw.bytesize}"
    version = IO::ByteFormat::LittleEndian.decode(UInt32, raw.to_slice[8, 4])
    assert_equal TrashPandaDB::Storage::DB_VERSION, version
  end

  private def no_args : Array(TrashPandaDB::SQL::Value)
    [] of TrashPandaDB::SQL::Value
  end

  private def query_rows(db : TrashPandaDB::SQL::Database, sql : String) : Array(Array(TrashPandaDB::SQL::Value))
    result = db.execute(sql, no_args)
    raise "expected a query result for: #{sql}" unless result.is_a?(TrashPandaDB::SQL::QueryResult)
    result.rows
  end

  # D-07: migration refuses a symlinked source (main or WAL) before
  # any read/rename/delete can be redirected through the link.
  def test_symlinked_v1_source_is_refused
    with_tmp_path do |path|
      write_v1_file(path, SAMPLE_JSON)
      link = "#{path}-link"
      File.symlink(path, link)
      assert_raises_matching(DB::Error, /refusing to follow symlink/) do
        TrashPandaDB::Storage::Migration.migrate_v1_file(link)
      end
      # Target untouched: still a v1 file, still migratable directly.
      result = TrashPandaDB::Storage::Migration.migrate_v1_file(path)
      assert_equal 2, result.tables
    end
  end

  def test_symlinked_v1_wal_is_refused
    with_tmp_path do |path|
      write_v1_file(path, SAMPLE_JSON)
      target = "#{path}-waltarget"
      File.write(target, "x")
      File.symlink(target, "#{path}-wal")
      assert_raises_matching(DB::Error, /refusing to follow symlink/) do
        TrashPandaDB::Storage::Migration.migrate_v1_file(path)
      end
    end
  end

  private def open_sqlite(path : String) : Tuple(TrashPandaDB::SQL::Database, TrashPandaDB::Storage::Pager)
    pager = TrashPandaDB::Storage::Pager.new(path)
    {TrashPandaDB::SQL::Database.new(pager), pager}
  end
end
