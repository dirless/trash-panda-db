ENV["CRYSTAL_SPEC_CONTEXT"] = "1"
require "./spec_helper"
require "../../src/trash_panda_db"

# D-02..D-05 (MIMO_SECURITY_REVIEW.md): every storage load path that used to
# trust an on-disk size claim (catalog chain length, WAL frame count, v1
# file length, header page_count) now has a hard bound checked before the
# corresponding allocation.
class TrashPandaDBStorageBoundsTest < TPDBTest
  PS  = TrashPandaDB::Storage::PAGE_SIZE
  HDR = TrashPandaDB::Storage::DB_HEADER_SIZE

  private def stamp_page_count(path : String, count : UInt32) : Nil
    buf = Bytes.new(4)
    IO::ByteFormat::LittleEndian.encode(count, buf)
    File.open(path, "r+b") do |f|
      f.seek(TrashPandaDB::Storage::DB_PGCOUNT_OFFSET.to_i64)
      f.write(buf)
    end
  end

  # ── D-05: header page_count range check ──────────────────────────────

  def test_header_page_count_above_wal_max_is_rejected
    with_tmp_path do |path|
      TrashPandaDB::Storage::Pager.new(path).close
      stamp_page_count(path, 0xFFFF_FFFF_u32)
      assert_raises_matching(DB::Error, /corrupt database file: header page_count 4294967295 exceeds maximum #{TrashPandaDB::Storage::WAL_MAX_PAGE_NO}/) do
        TrashPandaDB::Storage::Pager.new(path)
      end
    end
  end

  def test_header_page_count_one_past_wal_max_is_rejected
    with_tmp_path do |path|
      TrashPandaDB::Storage::Pager.new(path).close
      stamp_page_count(path, TrashPandaDB::Storage::WAL_MAX_PAGE_NO + 1)
      assert_raises_matching(DB::Error, /header page_count .* exceeds maximum/) do
        TrashPandaDB::Storage::Pager.new(path)
      end
    end
  end

  def test_header_page_count_ahead_of_file_is_clamped_to_backed_pages
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      # 4 real pages are checkpointed (header count 4, file holds 4 pages).
      (1_u32..4_u32).each { |n| pager.write_page(n, Bytes.new(PS, (n + 0x10).to_u8)) }
      pager.commit
      pager.checkpoint
      pager.close
      assert_equal HDR + 4 * PS.to_i64, File.size(path)

      # Corrupt header claims 1000 pages; only 4 are backed by the file.
      stamp_page_count(path, 1000_u32)
      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 4_u32, pager2.page_count
      assert_equal 0x11_u8, pager2.read_page(1_u32)[0]
      # A checkpoint must not extend the file to the corrupt claim.
      pager2.checkpoint
      pager2.close
      assert_equal HDR + 4 * PS.to_i64, File.size(path)
    end
  end

  # ── D-02: catalog assembly cap ───────────────────────────────────────

  def test_catalog_load_rejects_chain_assembling_past_max_catalog_bytes
    pager = TrashPandaDB::Storage::Pager.new(nil)
    begin
      # Minimal valid catalog on page 1 pointing at a continuation chain.
      page1 = Bytes.new(PS.to_i)
      page1[0] = TrashPandaDB::Storage::BTREE_PAGE_CATALOG
      IO::ByteFormat::LittleEndian.encode(0_u16, page1[1, 2]) # table_count
      cont_cap = PS.to_i - 5
      pages_needed = (TrashPandaDB::Storage::MAX_CATALOG_BYTES.to_i // cont_cap) + 2
      # Chain pages 2..pages_needed, each typed continuation.  Page 1 must
      # point at the chain head or load never walks it.
      IO::ByteFormat::LittleEndian.encode(2_u32, page1[3, 4])
      (2_u32..pages_needed.to_u32).each do |n|
        cont = Bytes.new(PS.to_i)
        cont[0] = TrashPandaDB::Storage::BTREE_PAGE_CATALOG_CONT
        nxt = n == pages_needed.to_u32 ? 0_u32 : n + 1
        IO::ByteFormat::LittleEndian.encode(nxt, cont[1, 4])
        pager.write_page(n, cont)
      end
      pager.write_page(1_u32, page1)
      pager.commit

      assert_raises_matching(DB::Error, /corrupt catalog: assembled catalog exceeds maximum size of #{TrashPandaDB::Storage::MAX_CATALOG_BYTES} bytes/) do
        TrashPandaDB::Storage::Catalog.load(pager)
      end
    ensure
      pager.close
    end
  end

  # ── D-03: WAL replay bound ───────────────────────────────────────────

  private def legacy_frame(page_no : UInt32, flags : UInt32, fill : UInt8) : Bytes
    header = Bytes.new(8)
    IO::ByteFormat::LittleEndian.encode(page_no, header[0, 4])
    IO::ByteFormat::LittleEndian.encode(flags, header[4, 4])
    data = Bytes.new(PS.to_i, fill)
    bytes = IO::Memory.new
    bytes.write(header)
    bytes.write(data)
    bytes.to_slice
  end

  def test_wal_replay_past_max_replay_bytes_raises
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      # Sparse WAL: valid header + one real committed frame, then a sparse
      # hole sized so replay crosses WAL_MAX_REPLAY_BYTES before hitting a
      # zeroed (invalid) frame.  Frames are legacy v3 (no checksum), the
      # trivially-forgeable case from D-03.
      File.open(wal_path, "w+b") do |f|
        hdr = Bytes.new(TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i)
        TrashPandaDB::Storage::WAL_MAGIC.to_slice.copy_to(hdr[0, 8])
        IO::ByteFormat::LittleEndian.encode(3_u32, hdr[8, 4])
        f.write(hdr)
        f.write(legacy_frame(1_u32, 0_u32, 0x42))
        f.write(legacy_frame(0_u32, TrashPandaDB::Storage::WAL_FRAME_COMMIT, 0))
        # Valid frame headers (page 1, no flags) at every legacy frame
        # offset past the committed prefix, data left as sparse zeroes.
        # Replay walks valid frames until its position crosses the bound,
        # where it must raise instead of staging further.
        frame_size = TrashPandaDB::Storage::WAL_LEGACY_FRAME_SIZE.to_i64
        header = Bytes.new(8)
        IO::ByteFormat::LittleEndian.encode(1_u32, header[0, 4])
        frames = (TrashPandaDB::Storage::WAL_MAX_REPLAY_BYTES // frame_size) + 4
        frames.times do |i|
          f.seek(TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i64 + (i + 2) * frame_size)
          f.write(header)
        end
      end

      assert_raises_matching(DB::Error, /replay exceeds maximum of #{TrashPandaDB::Storage::WAL_MAX_REPLAY_BYTES} bytes/) do
        TrashPandaDB::Storage::WAL.new(wal_path)
      end
    end
  end

  def test_wal_replay_within_bound_still_replays
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      File.open(wal_path, "w+b") do |f|
        hdr = Bytes.new(TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i)
        TrashPandaDB::Storage::WAL_MAGIC.to_slice.copy_to(hdr[0, 8])
        IO::ByteFormat::LittleEndian.encode(3_u32, hdr[8, 4])
        f.write(hdr)
        f.write(legacy_frame(7_u32, 0_u32, 0x77))
        f.write(legacy_frame(0_u32, TrashPandaDB::Storage::WAL_FRAME_COMMIT, 0))
      end

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal 0x77_u8, wal.read_page(7_u32).not_nil![0]
      wal.close
    end
  end

  # ── D-04: v1 migration pre-read size check ───────────────────────────

  private def write_v1_header(path : String, page_count : UInt32) : Nil
    header = Bytes.new(HDR.to_i)
    TrashPandaDB::Storage::DB_MAGIC.to_slice.copy_to(header[0, 8])
    IO::ByteFormat::LittleEndian.encode(TrashPandaDB::Storage::DB_VERSION_JSON, header[8, 4])
    IO::ByteFormat::LittleEndian.encode(page_count, header[12, 4])
    File.open(path, "wb") do |f|
      f.write(header)
      f.write(Bytes.new(PS.to_i))
    end
  end

  def test_migration_rejects_oversized_v1_file_before_reading_it
    with_tmp_path do |path|
      write_v1_header(path, 1_u32)
      # Sparse-extend past the ceiling: stat sees the huge size, but almost
      # no bytes are ever read.
      limit = TrashPandaDB::Storage::V1_MAX_FILE_SIZE
      File.open(path, "r+b") do |f|
        f.seek(limit)
        f.write(Bytes.new(1, 0x7B_u8)) # '{'
      end
      assert File.size(path) > limit

      ex = assert_raises(DB::Error) { TrashPandaDB::Storage::Migration.migrate_v1_file(path) }
      assert_includes ex.message.not_nil!, "exceeds maximum of #{limit} bytes"
      assert File.size(path) > limit, "rejected migration must leave the file untouched"
      refute File.exists?("#{path}.migrate-tmp")
    end
  end

  def test_migration_still_refuses_non_v1_files_with_specific_messages
    with_tmp_path do |path|
      File.write(path, "hello" * 100)
      ex = assert_raises(DB::Error) { TrashPandaDB::Storage::Migration.migrate_v1_file(path) }
      assert_includes ex.message.not_nil!, "not a TrashPandaDB file"
    end
  end
end
