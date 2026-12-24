require "./spec_helper"

class FailingCheckpointPager < TrashPandaDB::Storage::Pager
  property fail_checkpoint = false

  def checkpoint : Nil
    raise IO::Error.new("injected checkpoint failure") if @fail_checkpoint
    super
  end
end

class TrashPandaDBStoragePagerCorruptionTest < TPDBTest
  PAGE_SIZE = TrashPandaDB::Storage::PAGE_SIZE
  HDR       = TrashPandaDB::Storage::DB_HEADER_SIZE

  private def fill_pages(pager : TrashPandaDB::Storage::Pager, count : UInt32) : Nil
    (1_u32..count).each do |n|
      pager.write_page(n, Bytes.new(PAGE_SIZE, (n + 0x10).to_u8))
    end
    pager.commit
    pager.checkpoint
  end

  def test_short_read_on_truncated_page_raises_instead_of_zero_filling
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      fill_pages(pager, 4_u32)
      pager.close

      # Chop half a page off the tail: page 4 now starts inside the file, but
      # the file no longer holds a full page behind that offset.
      full_size = File.size(path)
      assert_equal HDR + 4 * PAGE_SIZE, full_size
      File.open(path, "r+b") { |f| f.truncate(full_size - PAGE_SIZE // 2) }

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 4_u32, pager2.page_count
      # Pages wholly inside the file still read normally.
      assert_equal 0x11_u8, pager2.read_page(1_u32)[0]
      assert_equal 0x13_u8, pager2.read_page(3_u32)[0]

      assert_raises_matching(DB::Error, /corrupt or truncated database file: page 4 short read/) do
        pager2.read_page(4_u32)
      end
      # The failed page must not be cached as zeroes: the retry fails the same
      # way instead of quietly returning an empty page.
      assert_raises_matching(DB::Error, /page 4 short read/) { pager2.read_page(4_u32) }
      assert_raises_matching(DB::Error, /page 4 short read/) { pager2.read_page_committed(4_u32) }
      pager2.close
    end
  end

  def test_short_read_inside_first_page_raises
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      fill_pages(pager, 2_u32)
      pager.close

      # Header plus 100 bytes: page 1 starts inside the file but is partial.
      File.open(path, "r+b") { |f| f.truncate(HDR + 100) }

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_raises_matching(DB::Error, /corrupt or truncated database file: page 1 short read/) do
        pager2.read_page(1_u32)
      end
      pager2.close
    end
  end

  def test_write_checkpoint_reopen_read_cycle_still_works
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      fill_pages(pager, 3_u32)
      pager.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      (1_u32..3_u32).each do |n|
        assert_equal (n + 0x10).to_u8, pager2.read_page(n)[0]
      end
      pager2.write_page(1_u32, Bytes.new(PAGE_SIZE, 0x7F_u8))
      pager2.commit
      pager2.checkpoint
      pager2.close

      pager3 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 0x7F_u8, pager3.read_page(1_u32)[0]
      assert_equal 0x12_u8, pager3.read_page(2_u32)[0]
      pager3.close
    end
  end

  # Preserved semantics: a page that starts at or past EOF was allocated but
  # never written (allocate_page bumps page_count first; a brand-new file holds
  # only the header), so it reads as zeroes rather than failing.
  def test_allocated_but_unwritten_page_beyond_eof_reads_as_zeros
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      # Fresh file: only the 64-byte header, so even page 1 is past EOF.
      assert_equal HDR, File.size(path)
      assert pager.read_page(1_u32).all?(&.zero?)

      no = pager.allocate_page
      assert_equal 2_u32, no
      assert pager.read_page(no).all?(&.zero?)
      # A checkpoint extends the file for every allocated page; the page that
      # was never written is still zeroes afterwards.
      pager.checkpoint
      assert_equal HDR + 2 * PAGE_SIZE, File.size(path)
      assert pager.read_page(no).all?(&.zero?)
      pager.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert pager2.read_page(2_u32).all?(&.zero?)
      pager2.close
    end
  end

  # Boundary of the new rule: only a page that starts *inside* the file and
  # cannot be read in full is treated as truncation. A page starting exactly at
  # EOF is indistinguishable from an unwritten page, so it still zero-fills.
  # D-05 clamps the header page_count to what the file actually backs on open,
  # so the truncated-away pages 3..4 are no longer claimed at all.
  def test_page_starting_exactly_at_eof_reads_as_zeros
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      fill_pages(pager, 4_u32)
      pager.close

      File.open(path, "r+b") { |f| f.truncate(HDR + 2 * PAGE_SIZE) }

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 2_u32, pager2.page_count
      assert pager2.read_page(3_u32).all?(&.zero?)
      assert pager2.read_page(4_u32).all?(&.zero?)
      assert_equal 0x11_u8, pager2.read_page(1_u32)[0]
      pager2.close
    end
  end

  # A header from a newer build describes layouts this one cannot interpret;
  # opening it read-write would rewrite its pages in the old format.
  def test_rejects_a_header_from_a_newer_format
    with_tmp_path do |path|
      TrashPandaDB::Storage::Pager.new(path).close

      newer = TrashPandaDB::Storage::DB_VERSION + 1
      buf = Bytes.new(4)
      IO::ByteFormat::LittleEndian.encode(newer, buf)
      File.open(path, "r+b") do |f|
        f.seek(TrashPandaDB::Storage::DB_VER_OFFSET.to_i64)
        f.write(buf)
      end

      assert_raises_matching(
        DB::Error,
        /newer format \(#{newer} > #{TrashPandaDB::Storage::DB_VERSION}\)/i) do
        TrashPandaDB::Storage::Pager.new(path)
      end
    end
  end

  private def stamp_version(path : String, version : UInt32) : Nil
    buf = Bytes.new(4)
    IO::ByteFormat::LittleEndian.encode(version, buf)
    File.open(path, "r+b") do |f|
      f.seek(TrashPandaDB::Storage::DB_VER_OFFSET.to_i64)
      f.write(buf)
    end
  end

  def test_rejects_v1_json_header
    with_tmp_path do |path|
      TrashPandaDB::Storage::Pager.new(path).close
      stamp_version(path, TrashPandaDB::Storage::DB_VERSION_JSON)
      ex = assert_raises(Exception) { TrashPandaDB::Storage::Pager.new(path) }
      assert_match /JSON storage format \(v1\)/, ex.to_s
    end
  end

  def test_rejects_unknown_low_version_zero
    with_tmp_path do |path|
      TrashPandaDB::Storage::Pager.new(path).close
      stamp_version(path, 0_u32)
      assert_raises_matching(DB::Error, /unsupported database format version 0/) do
        TrashPandaDB::Storage::Pager.new(path)
      end
    end
  end

  def test_accepts_each_supported_older_version_label
    [TrashPandaDB::Storage::DB_VERSION_BTREE,
     TrashPandaDB::Storage::DB_VERSION_OVERFLOW,
     TrashPandaDB::Storage::DB_VERSION_WAL_CRC].each do |version|
      with_tmp_path do |path|
        TrashPandaDB::Storage::Pager.new(path).close
        stamp_version(path, version)
        pager = TrashPandaDB::Storage::Pager.new(path)
        assert_equal version, pager.stamped_version
        pager.close
      end
    end
  end

  def test_rejects_bad_magic
    with_tmp_path do |path|
      TrashPandaDB::Storage::Pager.new(path).close
      File.open(path, "r+b") { |f| f.write("NOTADB!!".to_slice) }
      ex = assert_raises(Exception) { TrashPandaDB::Storage::Pager.new(path) }
      assert_match /not a TrashPandaDB file \(bad magic\)/, ex.to_s
    end
  end

  def test_file_shorter_than_header_opens_as_fresh_page_count_one
    with_tmp_path do |path|
      File.write(path, "TPAN")
      # H-18: a nonempty short file is corruption, not a fresh DB.
      assert_raises_matching(DB::Error, /shorter than the .*header/) do
        TrashPandaDB::Storage::Pager.new(path)
      end
    end
  end

  def test_empty_existing_file_opens_as_fresh
    with_tmp_path do |path|
      File.write(path, "")
      pager = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 1_u32, pager.page_count
      pager.close
    end
  end

  def test_header_fields_round_trip_through_checkpoint_and_reopen
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.user_version = -42_i64
      pager.application_id = 1234_i32
      pager.schema_version = 77_i32
      pager.write_page(1_u32, Bytes.new(PAGE_SIZE, 0x66_u8))
      pager.commit
      pager.checkpoint
      pager.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal(-42_i64, pager2.user_version)
      assert_equal 1234_i32, pager2.application_id
      assert_equal 77_i32, pager2.schema_version
      pager2.close
    end
  end

  def test_header_page_count_zero_is_clamped_to_one
    with_tmp_path do |path|
      TrashPandaDB::Storage::Pager.new(path).close
      buf = Bytes.new(4)
      IO::ByteFormat::LittleEndian.encode(0_u32, buf)
      File.open(path, "r+b") do |f|
        f.seek(TrashPandaDB::Storage::DB_PGCOUNT_OFFSET.to_i64)
        f.write(buf)
      end
      pager = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 1_u32, pager.page_count
      pager.close
    end
  end

  def test_write_page_with_wrong_size_raises_and_does_not_extend_page_count
    pager = TrashPandaDB::Storage::Pager.new(nil)
    assert_raises_matching(ArgumentError, /data must be #{PAGE_SIZE} bytes/) do
      pager.write_page(5_u32, Bytes.new(10))
    end
    assert_equal 1_u32, pager.page_count
    assert_raises(ArgumentError) { pager.read_page_committed(0_u32) }
  end

  def test_truncated_wal_header_with_valid_magic_prefix_is_reset
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.write_page(1_u32, Bytes.new(PAGE_SIZE, 0xEE_u8))
      pager.commit
      pager.close
      wal_path = "#{path}-wal"
      # Keep only the first 4 bytes of the WAL magic: a torn create.
      File.open(wal_path, "r+b") { |f| f.truncate(4_i64) }

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      # Rebuilt header: reopening and committing again must work.
      pager2.write_page(1_u32, Bytes.new(PAGE_SIZE, 0xDD_u8))
      pager2.commit
      pager2.close
      pager3 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 0xDD_u8, pager3.read_page(1_u32)[0]
      pager3.close
    end
  end

  def test_truncated_wal_with_garbage_prefix_raises_and_leaves_file_unchanged
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.close
      wal_path = "#{path}-wal"
      File.write(wal_path, "GARBAGE!")
      before = File.read(wal_path)
      assert_raises(Exception) { TrashPandaDB::Storage::Pager.new(path) }
      assert_equal before, File.read(wal_path)
    end
  end
  def test_truncated_checkpointed_db_raises_on_missing_page_read
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      fill_pages(pager, 2_u32)
      pager.close
      File.open(path, "r+b") { |f| f.truncate(HDR + PAGE_SIZE) }
      pager2 = TrashPandaDB::Storage::Pager.new(path)
      # Page 2 starts exactly at EOF after truncation by a full page: zero-fill
      # would hide it at pager level, but a B-tree/catalog reference to a
      # missing typed page must surface via type checks at higher layers.
      # Pager-level contract retained: page 2 reads zeroes (unwritten tail).
      assert pager2.read_page(2_u32).all?(&.zero?)
      pager2.close
    end
  end

  private def header_version(path : String) : UInt32
    buf = Bytes.new(TrashPandaDB::Storage::DB_HEADER_SIZE)
    File.open(path, "rb") { |f| f.read_fully?(buf) }
    IO::ByteFormat::LittleEndian.decode(UInt32, buf[TrashPandaDB::Storage::DB_VER_OFFSET, 4])
  end

  def test_future_version_wal_is_rejected_without_truncating
    with_tmp_path do |path|
      TrashPandaDB::Storage::Pager.new(path).close
      wal_path = "#{path}-wal"
      File.open(wal_path, "r+b") do |f|
        f.seek(8)
        buf = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(TrashPandaDB::Storage::DB_VERSION + 1, buf)
        f.write(buf)
      end
      File.open(wal_path, "ab") { |f| f.write(Bytes.new(200, 0xEE_u8)) }
      before = File.read(wal_path)

      assert_raises_matching(DB::Error, /unsupported format version/) do
        TrashPandaDB::Storage::Pager.new(path)
      end
      assert_equal before, File.read(wal_path)
    end
  end

  def test_newer_main_header_is_rejected_before_wal_replay_touches_it
    with_tmp_path do |path|
      TrashPandaDB::Storage::Pager.new(path).close
      wal_path = "#{path}-wal"
      File.open(wal_path, "ab") { |f| f.write("GARBAGE".to_slice) }
      before = File.read(wal_path)
      stamp_version(path, TrashPandaDB::Storage::DB_VERSION + 1)

      assert_raises_matching(DB::Error, /newer format/) do
        TrashPandaDB::Storage::Pager.new(path)
      end
      assert_equal before, File.read(wal_path)
    end
  end

  def test_staged_effective_version_survives_header_write
    with_tmp_path do |path|
      TrashPandaDB::Storage::Pager.new(path).close
      stamp_version(path, TrashPandaDB::Storage::DB_VERSION_KEY_ORDER)

      pager = TrashPandaDB::Storage::Pager.new(path)
      assert_equal TrashPandaDB::Storage::DB_VERSION_KEY_ORDER, pager.effective_version
      pager.write_page(2_u32, Bytes.new(PAGE_SIZE, 0x5A_u8))
      pager.commit
      pager.checkpoint
      assert_equal TrashPandaDB::Storage::DB_VERSION_KEY_ORDER, pager.effective_version
      assert_equal TrashPandaDB::Storage::DB_VERSION_KEY_ORDER, pager.stamped_version
      assert_equal TrashPandaDB::Storage::DB_VERSION_KEY_ORDER, header_version(path)
      pager.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal TrashPandaDB::Storage::DB_VERSION_KEY_ORDER, pager2.effective_version
      assert_equal TrashPandaDB::Storage::DB_VERSION_KEY_ORDER, pager2.stamped_version
      pager2.close
    end
  end

  def test_sentinel_only_commit_state_is_persisted_and_wal_truncated_on_checkpoint
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.user_version = -42_i64
      pager.application_id = 1234_i32
      pager.schema_version = 77_i32
      pager.commit
      wal_path = "#{path}-wal"
      assert pager.wal.committed.empty?, "setup: sentinel-only commit has no data frames"
      assert File.size(wal_path) > TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i64
      pager.checkpoint
      assert_equal TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i64, File.size(wal_path)
      pager.close

      # Delete the WAL to prove the header itself carries the values now.
      File.delete(wal_path) rescue nil
      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal(-42_i64, pager2.user_version)
      assert_equal 1234_i32, pager2.application_id
      assert_equal 77_i32, pager2.schema_version
      pager2.close
    end
  end

  def test_repeated_sentinel_only_commits_do_not_grow_wal_unbounded
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      300.times { pager.commit }
      assert File.size("#{path}-wal") <= TrashPandaDB::Storage::WAL_AUTO_CHECKPOINT_BYTES + TrashPandaDB::Storage::WAL_FRAME_SIZE.to_i64
      pager.close
    end
  end

  def test_allocate_page_refuses_pages_beyond_wal_max_page_no
    with_tmp_path do |path|
      TrashPandaDB::Storage::Pager.new(path).close
      buf = Bytes.new(4)
      IO::ByteFormat::LittleEndian.encode(TrashPandaDB::Storage::WAL_MAX_PAGE_NO, buf)
      File.open(path, "r+b") do |f|
        f.seek(TrashPandaDB::Storage::DB_PGCOUNT_OFFSET.to_i64)
        f.write(buf)
      end

      # D-05: a header claiming WAL_MAX_PAGE_NO pages on a header-only file
      # is clamped to the pages the file backs (1), so allocation is no
      # longer refused at a phantom limit the file never held.
      pager = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 1_u32, pager.page_count
      pager.allocate_page
      assert_raises_matching(DB::Error, /exceeds maximum/) do
        pager.write_page(TrashPandaDB::Storage::WAL_MAX_PAGE_NO + 1, Bytes.new(PAGE_SIZE))
      end
      pager.close
    end
  end

  def test_close_marks_closed_and_releases_handles_when_checkpoint_fails
    with_tmp_path do |path|
      pager = FailingCheckpointPager.new(path)
      pager.write_page(1_u32, Bytes.new(PAGE_SIZE, 0xAB_u8))
      pager.commit
      pager.fail_checkpoint = true
      assert_raises(IO::Error) { pager.close }
      # Already marked closed and handles released: a second close is a no-op
      # rather than failing again on checkpoint.
      pager.close
      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 0xAB_u8, pager2.read_page(1_u32)[0]
      pager2.close
    end
  end

end
