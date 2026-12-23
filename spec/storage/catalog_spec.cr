require "./spec_helper"

class TrashPandaDBStorageCatalogTest < TPDBTest
  LE = IO::ByteFormat::LittleEndian

  private def make_table(pager : TrashPandaDB::Storage::Pager, name : String, ncols : Int32 = 2,
                          rowid : Int64 = 1_i64, est : Int64? = 0_i64, root : UInt32? = nil)
    cols = Array(TrashPandaDB::SQL::ColSchema).new
    ncols.times do |i|
      cols << TrashPandaDB::SQL::ColSchema.new("c#{i}", i == 0 ? "INTEGER" : "TEXT", i == 1)
    end
    schema = TrashPandaDB::SQL::TableSchema.new(name, cols, ncols > 0 ? ["c0"] : [] of String)
    table = TrashPandaDB::SQL::Table.new(schema, rowid, est)
    root_page = root || TrashPandaDB::Storage::BTree.create(pager)
    {table, root_page}
  end

  private def many_tables(pager : TrashPandaDB::Storage::Pager, count : Int32, ncols : Int32 = 6)
    tables = {} of String => TrashPandaDB::SQL::Table
    btrees = {} of String => TrashPandaDB::Storage::BTree
    roots = {} of String => UInt32
    count.times do |i|
      name = "t#{i}"
      table, root_page = make_table(pager, name, ncols, (i + 1).to_i64, i.to_i64)
      tables[name] = table
      btrees[name] = TrashPandaDB::Storage::BTree.new(pager, root_page)
      roots[name] = root_page
    end
    {tables, btrees, roots}
  end

  private def with_pager(&block : TrashPandaDB::Storage::Pager ->)
    pager = TrashPandaDB::Storage::Pager.new(nil)
    begin
      yield pager
    ensure
      pager.close
    end
  end

  def test_round_trips_a_table_schema
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)

      cols = [
        TrashPandaDB::SQL::ColSchema.new("id", "INTEGER", false),
        TrashPandaDB::SQL::ColSchema.new("name", "TEXT", false),
      ]
      schema = TrashPandaDB::SQL::TableSchema.new("users", cols, ["id"])
      table = TrashPandaDB::SQL::Table.new(schema)
      table.next_rowid = 5_i64

      root = TrashPandaDB::Storage::BTree.create(pager)
      btrees = {"users" => TrashPandaDB::Storage::BTree.new(pager, root)}

      TrashPandaDB::Storage::Catalog.save(pager, {"users" => table}, btrees)
      pager.commit

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      result = TrashPandaDB::Storage::Catalog.load(pager2)
      entries = result[:tables]

      assert_equal 1, entries.size
      assert entries.has_key?("users")
      info = entries["users"]
      assert_equal "users", info[:schema].name
      assert_equal 2, info[:schema].cols.size
      assert_equal "id", info[:schema].cols[0].name
      assert_equal "name", info[:schema].cols[1].name
      assert_equal 5_i64, info[:next_rowid]
      assert_equal root, info[:root_page]

      pager.close
      pager2.close
    end
  end

  def test_load_of_fresh_pager_returns_empty_catalog
    with_pager do |pager|
      result = TrashPandaDB::Storage::Catalog.load(pager)
      assert_equal 0, result[:tables].size
      assert_equal 0, result[:indexes].size
      assert_equal 1_u32, pager.page_count
    end
  end

  def test_save_empty_catalog_then_load_returns_empty_and_stays_on_page_one
    with_pager do |pager|
      TrashPandaDB::Storage::Catalog.save(pager, {} of String => TrashPandaDB::SQL::Table,
        {} of String => TrashPandaDB::Storage::BTree)
      pager.commit
      result = TrashPandaDB::Storage::Catalog.load(pager)
      assert_equal 0, result[:tables].size
      assert_equal 0, result[:indexes].size
      assert_equal 1_u32, pager.page_count
      assert_equal TrashPandaDB::Storage::BTREE_PAGE_CATALOG, pager.read_page(1_u32)[0]
    end
  end

  def test_persists_column_details_and_pk
    with_pager do |pager|
      cols = [
        TrashPandaDB::SQL::ColSchema.new("id", "integer", false),
        TrashPandaDB::SQL::ColSchema.new("email", "TEXT", true, "'none'", "length(email) > 0",
          "users", "id", false),
        TrashPandaDB::SQL::ColSchema.new("org_id", "INTEGER", true, nil, nil, "orgs", "id", true),
      ]
      schema = TrashPandaDB::SQL::TableSchema.new("accounts", cols, ["id"])
      table = TrashPandaDB::SQL::Table.new(schema, 42_i64, 7_i64)
      root = TrashPandaDB::Storage::BTree.create(pager)

      TrashPandaDB::Storage::Catalog.save(pager, {"accounts" => table},
        {"accounts" => TrashPandaDB::Storage::BTree.new(pager, root)})
      pager.commit

      info = TrashPandaDB::Storage::Catalog.load(pager)[:tables]["accounts"]
      got = info[:schema]
      assert_equal 42_i64, info[:next_rowid]
      assert_equal 7_i64, info[:est_rows]
      assert_equal root, info[:root_page]
      assert_equal "INTEGER", got.cols[0].type_str
      assert_equal 0, got.pk_idx
      assert got.auto_pk
      refute got.cols[0].autoincrement

      email = got.cols[1]
      assert email.not_null
      assert_equal "'none'", email.default_sql
      assert_equal "length(email) > 0", email.check_sql
      assert_equal "users", email.ref_table
      assert_equal "id", email.ref_column
      refute email.autoincrement

      org = got.cols[2]
      assert_nil org.default_sql
      assert_nil org.check_sql
      assert org.autoincrement
    end
  end

  def test_est_rows_nil_round_trips_as_nil
    with_pager do |pager|
      table, root = make_table(pager, "t", 2, 9_i64, nil)
      TrashPandaDB::Storage::Catalog.save(pager, {"t" => table},
        {"t" => TrashPandaDB::Storage::BTree.new(pager, root)})
      pager.commit

      info = TrashPandaDB::Storage::Catalog.load(pager)[:tables]["t"]
      assert_nil info[:est_rows]
      assert_equal 9_i64, info[:next_rowid]
    end
  end

  def test_table_without_pk_or_columns_round_trips
    with_pager do |pager|
      table, root = make_table(pager, "bare", 0)
      TrashPandaDB::Storage::Catalog.save(pager, {"bare" => table},
        {"bare" => TrashPandaDB::Storage::BTree.new(pager, root)})
      pager.commit

      info = TrashPandaDB::Storage::Catalog.load(pager)[:tables]["bare"]
      assert_equal 0, info[:schema].cols.size
      assert_nil info[:schema].pk_idx
      refute info[:schema].auto_pk
    end
  end

  def test_missing_btree_persists_root_page_zero
    with_pager do |pager|
      cols = [TrashPandaDB::SQL::ColSchema.new("id", "INTEGER", false)]
      schema = TrashPandaDB::SQL::TableSchema.new("solo", cols, ["id"])
      table = TrashPandaDB::SQL::Table.new(schema, 3_i64)
      TrashPandaDB::Storage::Catalog.save(pager, {"solo" => table}, {} of String => TrashPandaDB::Storage::BTree)
      pager.commit

      info = TrashPandaDB::Storage::Catalog.load(pager)[:tables]["solo"]
      assert_equal 0_u32, info[:root_page]
      assert_equal 3_i64, info[:next_rowid]
    end
  end

  def test_multi_page_catalog_round_trips_all_entries
    with_pager do |pager|
      tables, btrees, roots = many_tables(pager, 120)
      TrashPandaDB::Storage::Catalog.save(pager, tables, btrees)
      pager.commit
      assert pager.page_count > 100_u32

      result = TrashPandaDB::Storage::Catalog.load(pager)
      assert_equal 120, result[:tables].size
      120.times do |i|
        info = result[:tables]["t#{i}"]
        assert_equal i.to_i64, info[:est_rows]
        assert_equal (i + 1).to_i64, info[:next_rowid]
        assert_equal roots["t#{i}"], info[:root_page]
        assert_equal 6, info[:schema].cols.size
        assert_equal "c0", info[:schema].cols[info[:schema].pk_idx.not_nil!].name
      end
    end
  end

  def test_multi_page_catalog_survives_reopen_from_disk
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      tables, btrees, roots = many_tables(pager, 60)
      TrashPandaDB::Storage::Catalog.save(pager, tables, btrees)
      pager.commit
      pager.checkpoint
      pager.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      result = TrashPandaDB::Storage::Catalog.load(pager2)
      assert_equal 60, result[:tables].size
      assert_equal roots["t59"], result[:tables]["t59"][:root_page]
      assert_equal roots["t0"], result[:tables]["t0"][:root_page]
      pager2.close
    end
  end

  def test_grow_then_shrink_reuses_overflow_pages_and_drops_tables
    with_pager do |pager|
      tables, btrees, _roots = many_tables(pager, 120)
      TrashPandaDB::Storage::Catalog.save(pager, tables, btrees)
      pager.commit
      big_count = pager.page_count
      assert big_count > 100_u32

      table, root = make_table(pager, "only", 2)
      TrashPandaDB::Storage::Catalog.save(pager, {"only" => table},
        {"only" => TrashPandaDB::Storage::BTree.new(pager, root)})
      pager.commit

      result = TrashPandaDB::Storage::Catalog.load(pager)
      assert_equal ["only"], result[:tables].keys
      refute result[:tables].has_key?("t42")
      assert pager.free_list_head > 1_u32

      count_after_shrink = pager.page_count
      reused = pager.allocate_page
      assert_equal count_after_shrink, pager.page_count
      assert reused > 1_u32
    end
  end

  def test_grow_after_shrink_reuses_freed_pages_before_extending
    with_pager do |pager|
      tables, btrees, _roots = many_tables(pager, 120)
      TrashPandaDB::Storage::Catalog.save(pager, tables, btrees)
      pager.commit
      grown_count = pager.page_count

      table, root = make_table(pager, "only", 2)
      TrashPandaDB::Storage::Catalog.save(pager, {"only" => table},
        {"only" => TrashPandaDB::Storage::BTree.new(pager, root)})
      pager.commit

      tables2, btrees2, roots2 = many_tables(pager, 120)
      TrashPandaDB::Storage::Catalog.save(pager, tables2, btrees2)
      pager.commit

      result = TrashPandaDB::Storage::Catalog.load(pager)
      assert_equal 120, result[:tables].size
      assert_equal roots2["t119"], result[:tables]["t119"][:root_page]
      assert pager.page_count <= grown_count + 250_u32
    end
  end

  def test_drop_all_tables_then_save_empty
    with_pager do |pager|
      tables, btrees, _roots = many_tables(pager, 10, 2)
      TrashPandaDB::Storage::Catalog.save(pager, tables, btrees)
      pager.commit
      assert_equal 10, TrashPandaDB::Storage::Catalog.load(pager)[:tables].size

      TrashPandaDB::Storage::Catalog.save(pager, {} of String => TrashPandaDB::SQL::Table,
        {} of String => TrashPandaDB::Storage::BTree)
      pager.commit
      result = TrashPandaDB::Storage::Catalog.load(pager)
      assert_equal 0, result[:tables].size
      assert_equal 0, result[:indexes].size
    end
  end

  def test_index_metadata_round_trips_including_multi_column_and_unique
    with_pager do |pager|
      table, root = make_table(pager, "t", 2)
      indexes = {} of String => TrashPandaDB::Storage::IndexMeta
      indexes["ix_email"] = TrashPandaDB::Storage::IndexMeta.new("ix_email", "t", ["c1"], root, true)
      indexes["ix_pair"] = TrashPandaDB::Storage::IndexMeta.new("ix_pair", "t", ["c1", "c0"], root + 9_u32, false)
      indexes["ix_none"] = TrashPandaDB::Storage::IndexMeta.new("ix_none", "t", [] of String, 0_u32)

      TrashPandaDB::Storage::Catalog.save(pager, {"t" => table},
        {"t" => TrashPandaDB::Storage::BTree.new(pager, root)}, indexes)
      pager.commit

      loaded = TrashPandaDB::Storage::Catalog.load(pager)[:indexes]
      assert_equal 3, loaded.size
      email = loaded["ix_email"]
      assert_equal "t", email.table
      assert_equal ["c1"], email.cols
      assert_equal "c1", email.col
      assert_equal root, email.root_page
      assert email.unique

      pair = loaded["ix_pair"]
      assert_equal ["c1", "c0"], pair.cols
      assert_equal "c1", pair.col
      assert_equal root + 9_u32, pair.root_page
      refute pair.unique

      assert_equal [] of String, loaded["ix_none"].cols
      assert_equal 0_u32, loaded["ix_none"].root_page
    end
  end

  def test_many_indexes_survive_multi_page_catalog
    with_pager do |pager|
      table, root = make_table(pager, "t", 2)
      indexes = {} of String => TrashPandaDB::Storage::IndexMeta
      200.times do |i|
        indexes["ix#{i}"] = TrashPandaDB::Storage::IndexMeta.new("ix#{i}", "t", ["c1", "c0"],
          (10 + i).to_u32, i % 2 == 0)
      end

      TrashPandaDB::Storage::Catalog.save(pager, {"t" => table},
        {"t" => TrashPandaDB::Storage::BTree.new(pager, root)}, indexes)
      pager.commit

      loaded = TrashPandaDB::Storage::Catalog.load(pager)
      assert_equal 1, loaded[:tables].size
      assert_equal 200, loaded[:indexes].size
      last = loaded[:indexes]["ix199"]
      assert_equal ["c1", "c0"], last.cols
      assert_equal 209_u32, last.root_page
      refute last.unique
      assert loaded[:indexes]["ix0"].unique
    end
  end

  def test_legacy_catalog_without_extensions_or_counts_still_loads
    with_pager do |pager|
      page = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i)
      page[0] = TrashPandaDB::Storage::BTREE_PAGE_CATALOG
      LE.encode(1_u16, page[1, 2])
      LE.encode(0_u32, page[3, 4])
      LE.encode(1_u16, page[7, 2])
      # Bytes 14/15 stay zero: legacy layout, no est_rows, no extensions.

      io = IO::Memory.new
      io.write_byte(5_u8)
      io.write("items".to_slice)
      LE.encode(77_u32, io)
      LE.encode(2_u16, io)
      LE.encode(0_i16, io)
      io.write_byte(1_u8)
      LE.encode(11_i64, io)
      io.write_byte(2_u8); io.write("id".to_slice)
      io.write_byte(7_u8); io.write("INTEGER".to_slice)
      io.write_byte(0_u8)
      io.write_byte(0_u8)
      io.write_byte(4_u8); io.write("name".to_slice)
      io.write_byte(4_u8); io.write("TEXT".to_slice)
      io.write_byte(1_u8)
      io.write_byte(1_u8)
      LE.encode(6_u16, io); io.write("'anon'".to_slice)

      io.write_byte(5_u8); io.write("ix_nm".to_slice)
      io.write_byte(5_u8); io.write("items".to_slice)
      io.write_byte(1_u8)
      io.write_byte(4_u8); io.write("name".to_slice)
      LE.encode(88_u32, io)
      io.write_byte(1_u8)

      content = io.to_slice
      content.copy_to(page[16, content.size])
      pager.write_page(1_u32, page)
      pager.commit

      result = TrashPandaDB::Storage::Catalog.load(pager)
      info = result[:tables]["items"]
      assert_equal 77_u32, info[:root_page]
      assert_equal 11_i64, info[:next_rowid]
      assert_nil info[:est_rows]
      assert_equal ["id", "name"], info[:schema].cols.map(&.name)
      assert_equal 0, info[:schema].pk_idx
      assert info[:schema].auto_pk
      assert info[:schema].cols[1].not_null
      assert_equal "'anon'", info[:schema].cols[1].default_sql
      assert_nil info[:schema].cols[1].check_sql
      refute info[:schema].cols[0].autoincrement

      idx = result[:indexes]["ix_nm"]
      assert_equal "items", idx.table
      assert_equal ["name"], idx.cols
      assert_equal 88_u32, idx.root_page
      assert idx.unique
    end
  end

  def test_save_rejects_names_over_255_bytes_with_db_error_not_overflow
    with_pager do |pager|
      long_table = "a" * 256
      table, root = make_table(pager, long_table, 1)
      assert_raises_matching DB::Error, /table name too long \(256 bytes/ do
        TrashPandaDB::Storage::Catalog.save(pager, {long_table => table},
          {long_table => TrashPandaDB::Storage::BTree.new(pager, root)})
      end

      cols = [TrashPandaDB::SQL::ColSchema.new("b" * 256, "INTEGER", false)]
      schema = TrashPandaDB::SQL::TableSchema.new("t", cols, [] of String)
      table2 = TrashPandaDB::SQL::Table.new(schema)
      root2 = TrashPandaDB::Storage::BTree.create(pager)
      assert_raises_matching DB::Error, /column name too long \(256 bytes/ do
        TrashPandaDB::Storage::Catalog.save(pager, {"t" => table2},
          {"t" => TrashPandaDB::Storage::BTree.new(pager, root2)})
      end

      ok_table, ok_root = make_table(pager, "t", 1)
      long_idx = "c" * 256
      indexes = {"x" => TrashPandaDB::Storage::IndexMeta.new(long_idx, "t", ["c0"], 0_u32)}
      assert_raises_matching DB::Error, /index name too long \(256 bytes/ do
        TrashPandaDB::Storage::Catalog.save(pager, {"t" => ok_table},
          {"t" => TrashPandaDB::Storage::BTree.new(pager, ok_root)}, indexes)
      end
    end
  end

  def test_load_returns_empty_for_non_catalog_first_page
    with_pager do |pager|
      page = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i)
      page[0] = 0xEE_u8
      pager.write_page(1_u32, page)
      pager.commit

      # H-18: unexpected catalog type is corruption, not an empty catalog.
      assert_raises_matching(DB::Error, /corrupt catalog/) do
        TrashPandaDB::Storage::Catalog.load(pager)
      end
    end
  end

  def test_load_raises_on_truncated_catalog_file
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      table, root = make_table(pager, "t", 2)
      TrashPandaDB::Storage::Catalog.save(pager, {"t" => table},
        {"t" => TrashPandaDB::Storage::BTree.new(pager, root)})
      pager.commit
      pager.checkpoint
      pager.close

      File.open(path, "r+b") { |f| f.truncate(TrashPandaDB::Storage::DB_HEADER_SIZE + 100) }

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_raises_matching(DB::Error, /page 1 short read/) do
        TrashPandaDB::Storage::Catalog.load(pager2)
      end
      pager2.close
    end
  end

  def test_load_raises_on_continuation_cycle
    with_pager do |pager|
      tables, btrees, _roots = many_tables(pager, 120)
      TrashPandaDB::Storage::Catalog.save(pager, tables, btrees)
      pager.commit

      first_cont = LE.decode(UInt32, pager.read_page(1_u32)[3, 4])
      assert first_cont > 1_u32
      cont = pager.read_page(first_cont)
      assert_equal TrashPandaDB::Storage::BTREE_PAGE_CATALOG_CONT, cont[0]
      LE.encode(first_cont, cont[1, 4])
      pager.write_page(first_cont, cont)
      pager.commit

      assert_raises_matching(DB::Error, /corrupt catalog: continuation page cycle/) do
        TrashPandaDB::Storage::Catalog.load(pager)
      end
    end
  end

  def test_save_raises_on_continuation_cycle_instead_of_looping
    with_pager do |pager|
      tables, btrees, _roots = many_tables(pager, 120)
      TrashPandaDB::Storage::Catalog.save(pager, tables, btrees)
      pager.commit

      first_cont = LE.decode(UInt32, pager.read_page(1_u32)[3, 4])
      cont = pager.read_page(first_cont)
      LE.encode(first_cont, cont[1, 4])
      pager.write_page(first_cont, cont)
      pager.commit

      table, root = make_table(pager, "only", 2)
      assert_raises_matching(DB::Error, /corrupt catalog: continuation page cycle/) do
        TrashPandaDB::Storage::Catalog.save(pager, {"only" => table},
          {"only" => TrashPandaDB::Storage::BTree.new(pager, root)})
      end
    end
  end

  def test_load_raises_when_continuation_page_has_wrong_type
    with_pager do |pager|
      tables, btrees, _roots = many_tables(pager, 120)
      TrashPandaDB::Storage::Catalog.save(pager, tables, btrees)
      pager.commit

      first_cont = LE.decode(UInt32, pager.read_page(1_u32)[3, 4])
      cont = pager.read_page(first_cont)
      cont[0] = TrashPandaDB::Storage::BTREE_PAGE_LEAF
      pager.write_page(first_cont, cont)
      pager.commit

      assert_raises_matching(DB::Error, /corrupt catalog/) do
        TrashPandaDB::Storage::Catalog.load(pager)
      end
    end
  end

  def test_save_raises_when_continuation_page_has_wrong_type
    with_pager do |pager|
      tables, btrees, _roots = many_tables(pager, 120)
      TrashPandaDB::Storage::Catalog.save(pager, tables, btrees)
      pager.commit

      first_cont = LE.decode(UInt32, pager.read_page(1_u32)[3, 4])
      cont = pager.read_page(first_cont)
      cont[0] = TrashPandaDB::Storage::BTREE_PAGE_FREE
      pager.write_page(first_cont, cont)
      pager.commit

      table, root = make_table(pager, "only", 2)
      assert_raises_matching(DB::Error, /corrupt catalog/) do
        TrashPandaDB::Storage::Catalog.save(pager, {"only" => table},
          {"only" => TrashPandaDB::Storage::BTree.new(pager, root)})
      end
    end
  end

  def test_load_raises_when_continuation_next_page_is_beyond_eof
    with_pager do |pager|
      tables, btrees, _roots = many_tables(pager, 120)
      TrashPandaDB::Storage::Catalog.save(pager, tables, btrees)
      pager.commit

      first_cont = LE.decode(UInt32, pager.read_page(1_u32)[3, 4])
      cont = pager.read_page(first_cont)
      LE.encode(999_999_u32, cont[1, 4])
      pager.write_page(first_cont, cont)
      pager.commit

      assert_raises_matching(DB::Error, /corrupt catalog: continuation page #{first_cont} points to page 999999 beyond end of file/) do
        TrashPandaDB::Storage::Catalog.load(pager)
      end
    end
  end

  def test_load_accepts_legacy_untyped_continuation_pages
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      tables, btrees, _roots = many_tables(pager, 120)
      TrashPandaDB::Storage::Catalog.save(pager, tables, btrees)
      pager.commit

      # Rewrite every continuation page in the untyped legacy layout:
      # [0..3] next_page, content from [4..].  The typed layout carries one
      # byte less content per page, so a real legacy file (which split the
      # same content with 4-byte headers) needs re-splitting, not a byte-for-
      # byte copy: concatenating the legacy pages must reproduce the
      # original content byte order.  Rebuild that content, then re-split it
      # across the same pages with the legacy 4-byte header.
      chain = [] of UInt32
      page_no = LE.decode(UInt32, pager.read_page(1_u32)[3, 4])
      while page_no != 0
        chain << page_no
        page_no = LE.decode(UInt32, pager.read_page(page_no)[1, 4])
      end
      content = IO::Memory.new
      chain.each do |pg|
        cont = pager.read_page(pg)
        content.write(cont[5, cont.size - 5])
      end
      content_bytes = content.to_slice
      cont_cap = TrashPandaDB::Storage::PAGE_SIZE.to_i - 4
      chain.each_with_index do |pg, i|
        legacy = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i)
        chunk = content_bytes[i * cont_cap, Math.min(cont_cap, content_bytes.size - i * cont_cap)]
        chunk.copy_to(legacy[4, chunk.size])
        next_page = i + 1 < chain.size ? chain[i + 1] : 0_u32
        LE.encode(next_page, legacy[0, 4])
        pager.write_page(pg, legacy)
      end
      pager.commit
      pager.checkpoint
      pager.close

      # Simulate a pre-#44 file: stamp the header with the old version, so
      # load reads the untyped [0..3] next_page layout.
      buf = Bytes.new(4)
      LE.encode(TrashPandaDB::Storage::DB_VERSION_INDEXKEY, buf)
      File.open(path, "r+b") do |f|
        f.seek(TrashPandaDB::Storage::DB_VER_OFFSET.to_i64)
        f.write(buf)
      end

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      result = TrashPandaDB::Storage::Catalog.load(pager2)
      assert_equal 120, result[:tables].size
      pager2.close
    end
  end

  def test_load_raises_corrupt_catalog_on_truncated_entry
    with_pager do |pager|
      page = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i)
      page[0] = TrashPandaDB::Storage::BTREE_PAGE_CATALOG
      LE.encode(1_u16, page[1, 2])
      LE.encode(0_u32, page[3, 4])
      LE.encode(0_u16, page[7, 2])
      page[16] = 200_u8 # table name length claims 200 bytes, rest is inside page but cols run off
      pager.write_page(1_u32, page)
      pager.commit

      assert_raises_matching(DB::Error, /corrupt catalog/) do
        TrashPandaDB::Storage::Catalog.load(pager)
      end
    end
  end

  def test_load_raises_when_table_count_exceeds_content
    with_pager do |pager|
      page = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i)
      page[0] = TrashPandaDB::Storage::BTREE_PAGE_CATALOG
      LE.encode(3_u16, page[1, 2])
      LE.encode(0_u32, page[3, 4])
      LE.encode(0_u16, page[7, 2])
      pager.write_page(1_u32, page)
      pager.commit

      # Zero-filled content decodes a first entry with empty name/cols, then
      # runs off the end (EOF or pk_idx past the decoded cols); decode
      # failures surface as a contextual corrupt-catalog DB::Error.
      assert_raises_matching(DB::Error, /corrupt catalog/) do
        TrashPandaDB::Storage::Catalog.load(pager)
      end
    end
  end

  def test_encode_rejects_table_name_over_255_bytes
    with_pager do |pager|
      long_name = "x" * 300
      cols = [TrashPandaDB::SQL::ColSchema.new("id", "INTEGER", false)]
      schema = TrashPandaDB::SQL::TableSchema.new(long_name, cols, ["id"])
      table = TrashPandaDB::SQL::Table.new(schema)
      root = TrashPandaDB::Storage::BTree.create(pager)

      assert_raises_matching DB::Error, /table name too long \(300 bytes/ do
        TrashPandaDB::Storage::Catalog.save(pager, {long_name => table},
          {long_name => TrashPandaDB::Storage::BTree.new(pager, root)})
      end
    end
  end

  def test_table_name_at_255_byte_boundary_round_trips
    with_pager do |pager|
      name = "x" * 255
      cols = [TrashPandaDB::SQL::ColSchema.new("id", "INTEGER", false)]
      schema = TrashPandaDB::SQL::TableSchema.new(name, cols, ["id"])
      table = TrashPandaDB::SQL::Table.new(schema, 4_i64)
      root = TrashPandaDB::Storage::BTree.create(pager)

      TrashPandaDB::Storage::Catalog.save(pager, {name => table},
        {name => TrashPandaDB::Storage::BTree.new(pager, root)})
      pager.commit

      info = TrashPandaDB::Storage::Catalog.load(pager)[:tables][name]
      assert_equal name, info[:schema].name
      assert_equal 255, info[:schema].name.size
      assert_equal 4_i64, info[:next_rowid]
    end
  end

  def test_uncommitted_save_is_not_visible_to_committed_read
    with_pager do |pager|
      table, root = make_table(pager, "t", 2)
      TrashPandaDB::Storage::Catalog.save(pager, {"t" => table},
        {"t" => TrashPandaDB::Storage::BTree.new(pager, root)})
      pager.commit

      table2, root2 = make_table(pager, "t2", 2)
      combined = {"t" => table, "t2" => table2}
      combined_btrees = {
        "t"  => TrashPandaDB::Storage::BTree.new(pager, root),
        "t2" => TrashPandaDB::Storage::BTree.new(pager, root2),
      }
      TrashPandaDB::Storage::Catalog.save(pager, combined, combined_btrees)

      # Catalog.load reads through the WAL, so an uncommitted save is
      # visible to the same pager; rollback restores the committed state.
      assert_equal 2, TrashPandaDB::Storage::Catalog.load(pager)[:tables].size
      pager.rollback
      assert_equal 1, TrashPandaDB::Storage::Catalog.load(pager)[:tables].size

      TrashPandaDB::Storage::Catalog.save(pager, combined, combined_btrees)
      pager.commit
      assert_equal 2, TrashPandaDB::Storage::Catalog.load(pager)[:tables].size
    end
  end

  def test_resave_with_new_root_page_relocates_table
    with_pager do |pager|
      table, root = make_table(pager, "t", 2)
      TrashPandaDB::Storage::Catalog.save(pager, {"t" => table},
        {"t" => TrashPandaDB::Storage::BTree.new(pager, root)})
      pager.commit
      assert_equal root, TrashPandaDB::Storage::Catalog.load(pager)[:tables]["t"][:root_page]

      new_root = TrashPandaDB::Storage::BTree.create(pager)
      table.next_rowid = 99_i64
      TrashPandaDB::Storage::Catalog.save(pager, {"t" => table},
        {"t" => TrashPandaDB::Storage::BTree.new(pager, new_root)})
      pager.commit

      info = TrashPandaDB::Storage::Catalog.load(pager)[:tables]["t"]
      assert_equal new_root, info[:root_page]
      assert_equal 99_i64, info[:next_rowid]
      refute_equal root, info[:root_page]
    end
  end
  def test_load_treats_page_one_with_only_free_list_mirror_as_empty
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      freed = pager.allocate_page
      pager.free_page(freed)
      pager.commit
      pager.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      result = TrashPandaDB::Storage::Catalog.load(pager2)
      assert_equal 0, result[:tables].size
      assert_equal 0, result[:indexes].size
      assert_equal freed, pager2.free_list_head
      pager2.close
    end
  end

  def test_load_raises_when_page_one_continuation_pointer_is_beyond_eof
    with_pager do |pager|
      page = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i)
      page[0] = TrashPandaDB::Storage::BTREE_PAGE_CATALOG
      LE.encode(0_u16, page[1, 2])
      LE.encode(9999_u32, page[3, 4])
      LE.encode(0_u16, page[7, 2])
      pager.write_page(1_u32, page)
      pager.commit

      assert_raises_matching(DB::Error, /continuation page 1 points to page 9999 beyond end of file/) do
        TrashPandaDB::Storage::Catalog.load(pager)
      end
    end
  end

  def test_load_legacy_continuation_pointing_at_page_five_opens
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      tables = {} of String => TrashPandaDB::SQL::Table
      btrees = {} of String => TrashPandaDB::Storage::BTree
      2.times do |t|
        name = "wide#{t}"
        table, root = make_table(pager, name, 300)
        tables[name] = table
        btrees[name] = TrashPandaDB::Storage::BTree.new(pager, root)
      end
      TrashPandaDB::Storage::Catalog.save(pager, tables, btrees)
      pager.commit

      chain = [] of UInt32
      page_no = LE.decode(UInt32, pager.read_page(1_u32)[3, 4])
      while page_no != 0
        chain << page_no
        page_no = LE.decode(UInt32, pager.read_page(page_no)[1, 4])
      end
      assert chain.size >= 2, "expected at least two continuation pages, got #{chain.size}"
      assert_equal 5_u32, chain[1]

      # Rebuild the chain in the pre-v7 untyped layout: [0..3] next_page,
      # content from [4..]. The second page (page 5) makes the first page's
      # next_page low byte 0x05, which must not be mistaken for a typed page.
      content = IO::Memory.new
      chain.each do |pg|
        cont = pager.read_page(pg)
        content.write(cont[5, cont.size - 5])
      end
      content_bytes = content.to_slice
      cont_cap = TrashPandaDB::Storage::PAGE_SIZE.to_i - 4
      chain.each_with_index do |pg, i|
        legacy = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i)
        chunk = content_bytes[i * cont_cap, Math.min(cont_cap, content_bytes.size - i * cont_cap)]
        chunk.copy_to(legacy[4, chunk.size])
        next_page = i + 1 < chain.size ? chain[i + 1] : 0_u32
        LE.encode(next_page, legacy[0, 4])
        pager.write_page(pg, legacy)
      end
      pager.commit
      pager.checkpoint
      pager.close

      buf = Bytes.new(4)
      LE.encode(TrashPandaDB::Storage::DB_VERSION_INDEXKEY, buf)
      File.open(path, "r+b") do |f|
        f.seek(TrashPandaDB::Storage::DB_VER_OFFSET.to_i64)
        f.write(buf)
      end

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      result = TrashPandaDB::Storage::Catalog.load(pager2)
      assert_equal 2, result[:tables].size
      assert_equal 300, result[:tables]["wide0"][:schema].cols.size
      assert_equal 300, result[:tables]["wide1"][:schema].cols.size
      pager2.close
    end
  end

  def test_save_rejects_more_than_65535_tables_with_db_error
    with_pager do |pager|
      table, root = make_table(pager, "t", 1)
      tables = Hash(String, TrashPandaDB::SQL::Table).new
      65_536.times { |i| tables["t#{i}"] = table }
      assert_raises_matching DB::Error, /too many tables/ do
        TrashPandaDB::Storage::Catalog.save(pager, tables,
          {"t" => TrashPandaDB::Storage::BTree.new(pager, root)})
      end
    end
  end

end
