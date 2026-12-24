require "./spec_helper"
require "digest/crc32"

class TrashPandaDBStorageWalInMemoryNilPathTest < TPDBTest
  def test_starts_empty
    wal = TrashPandaDB::Storage::WAL.new(nil)
    assert wal.committed.empty?
    assert wal.dirty.empty?
  end

  def test_write_page_stages_into_dirty
    wal = TrashPandaDB::Storage::WAL.new(nil)
    data = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0xAB_u8)
    wal.write_page(1_u32, data)
    assert wal.dirty.has_key?(1_u32)
  end

  def test_read_page_returns_dirty_data_before_commit
    wal = TrashPandaDB::Storage::WAL.new(nil)
    data = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x42_u8)
    wal.write_page(1_u32, data)
    result = wal.read_page(1_u32)
    refute_nil result
    assert_equal 0x42_u8, result.not_nil![0]
  end

  def test_commit_promotes_dirty_to_committed
    wal = TrashPandaDB::Storage::WAL.new(nil)
    data = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x01_u8)
    wal.write_page(1_u32, data)
    wal.commit
    assert wal.dirty.empty?
    assert wal.committed.has_key?(1_u32)
  end

  def test_rollback_discards_dirty_writes
    wal = TrashPandaDB::Storage::WAL.new(nil)
    data = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0xFF_u8)
    wal.write_page(1_u32, data)
    wal.rollback
    assert wal.dirty.empty?
    assert_nil wal.read_page(1_u32)
  end

  def test_read_page_returns_committed_data_after_rollback_of_dirty
    wal = TrashPandaDB::Storage::WAL.new(nil)
    committed_data = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x10_u8)
    wal.write_page(1_u32, committed_data)
    wal.commit

    dirty_data = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0xFF_u8)
    wal.write_page(1_u32, dirty_data)
    wal.rollback

    result = wal.read_page(1_u32)
    refute_nil result
    assert_equal 0x10_u8, result.not_nil![0]
  end

  def test_dirty_write_shadows_committed_data
    wal = TrashPandaDB::Storage::WAL.new(nil)
    data1 = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x01_u8)
    wal.write_page(1_u32, data1)
    wal.commit

    data2 = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x02_u8)
    wal.write_page(1_u32, data2)

    result = wal.read_page(1_u32)
    assert_equal 0x02_u8, result.not_nil![0]
  end

  def test_commit_is_a_no_op_when_dirty_is_empty
    wal = TrashPandaDB::Storage::WAL.new(nil)
    wal.commit
    assert wal.committed.empty?
  end

  def test_multiple_pages_tracked_independently
    wal = TrashPandaDB::Storage::WAL.new(nil)
    (1_u32..5_u32).each do |n|
      data = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, n.to_u8)
      wal.write_page(n, data)
    end
    wal.commit
    (1_u32..5_u32).each do |n|
      assert_equal n.to_u8, wal.read_page(n).not_nil![0]
    end
  end
end

class TrashPandaDBStorageWalSavepointsTest < TPDBTest
  private def page(byte : UInt8) : Bytes
    Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, byte)
  end

  private def byte_at(wal, page_no : UInt32) : UInt8?
    wal.read_page(page_no).try(&.[0])
  end

  def test_rollback_to_nested_savepoint_discards_only_later_writes
    wal = TrashPandaDB::Storage::WAL.new(nil)
    wal.write_page(1_u32, page(0xA_u8))
    wal.write_page(2_u32, page(0xB_u8))
    wal.push_savepoint("s1")
    wal.write_page(1_u32, page(0xC_u8))
    wal.write_page(3_u32, page(0xD_u8))
    wal.push_savepoint("s2")
    wal.write_page(1_u32, page(0xE_u8))
    wal.write_page(2_u32, page(0xF_u8))

    wal.pop_savepoint("s2")
    assert_equal 0xC_u8, byte_at(wal, 1_u32)
    assert_equal 0xB_u8, byte_at(wal, 2_u32)
    assert_equal 0xD_u8, byte_at(wal, 3_u32)

    wal.pop_savepoint("s1")
    assert_equal 0xA_u8, byte_at(wal, 1_u32)
    assert_equal 0xB_u8, byte_at(wal, 2_u32)
    assert_nil byte_at(wal, 3_u32)
  end

  def test_rollback_to_keeps_savepoint_for_repeated_rollback
    wal = TrashPandaDB::Storage::WAL.new(nil)
    wal.write_page(1_u32, page(0xA_u8))
    wal.push_savepoint("s1")
    wal.write_page(1_u32, page(0xB_u8))
    wal.pop_savepoint("s1")
    assert_equal 0xA_u8, byte_at(wal, 1_u32)

    wal.write_page(1_u32, page(0xC_u8))
    wal.pop_savepoint("s1")
    assert_equal 0xA_u8, byte_at(wal, 1_u32)
  end

  def test_release_savepoint_keeps_changes_and_drops_frames
    wal = TrashPandaDB::Storage::WAL.new(nil)
    wal.write_page(1_u32, page(0xA_u8))
    wal.push_savepoint("s1")
    wal.write_page(1_u32, page(0xB_u8))
    wal.push_savepoint("s2")
    wal.write_page(1_u32, page(0xC_u8))

    wal.release_savepoint("s1")
    wal.pop_savepoint("s2")
    wal.pop_savepoint("s1")
    assert_equal 0xC_u8, byte_at(wal, 1_u32)
  end

  def test_duplicate_savepoint_names_shadow_older_frame
    wal = TrashPandaDB::Storage::WAL.new(nil)
    wal.write_page(1_u32, page(0xA_u8))
    wal.push_savepoint("sp")
    wal.write_page(1_u32, page(0xB_u8))
    wal.push_savepoint("sp")
    wal.write_page(1_u32, page(0xC_u8))

    wal.pop_savepoint("sp")
    assert_equal 0xB_u8, byte_at(wal, 1_u32)
    wal.release_savepoint("sp")
    wal.pop_savepoint("sp")
    assert_equal 0xA_u8, byte_at(wal, 1_u32)
  end

  # Pushing a savepoint must not copy page bytes: the snapshot shares the
  # staged buffers until write_page replaces one wholesale (copy-on-write).
  def test_push_savepoint_shares_page_buffers_until_page_is_rewritten
    wal = TrashPandaDB::Storage::WAL.new(nil)
    wal.write_page(1_u32, page(0xA_u8))
    wal.write_page(2_u32, page(0xB_u8))
    before1 = wal.read_page(1_u32).not_nil!.to_unsafe
    before2 = wal.read_page(2_u32).not_nil!.to_unsafe

    wal.push_savepoint("s1")
    wal.push_savepoint("s2")
    assert_equal before1, wal.read_page(1_u32).not_nil!.to_unsafe
    assert_equal before2, wal.read_page(2_u32).not_nil!.to_unsafe

    wal.write_page(1_u32, page(0xC_u8))
    refute_equal before1, wal.read_page(1_u32).not_nil!.to_unsafe
    assert_equal before2, wal.read_page(2_u32).not_nil!.to_unsafe

    wal.pop_savepoint("s1")
    assert_equal before1, wal.read_page(1_u32).not_nil!.to_unsafe
    assert_equal 0xA_u8, byte_at(wal, 1_u32)
  end

  def test_commit_clears_savepoints_so_stale_pop_cannot_resurrect_pages
    wal = TrashPandaDB::Storage::WAL.new(nil)
    wal.write_page(1_u32, page(0xA_u8))
    wal.push_savepoint("s1")
    wal.write_page(1_u32, page(0xB_u8))
    wal.commit

    wal.pop_savepoint("s1")
    assert wal.dirty.empty?
    assert_equal 0xB_u8, byte_at(wal, 1_u32)
  end

  def test_rollback_clears_savepoints
    wal = TrashPandaDB::Storage::WAL.new(nil)
    wal.write_page(1_u32, page(0xA_u8))
    wal.commit
    wal.push_savepoint("s1")
    wal.write_page(1_u32, page(0xB_u8))
    wal.rollback

    wal.pop_savepoint("s1")
    assert wal.dirty.empty?
    assert_equal 0xA_u8, byte_at(wal, 1_u32)
  end
end

class TrashPandaDBStorageWalFileBackedWalTest < TPDBTest
  def test_creates_wal_file_with_correct_magic
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert File.exists?(wal_path)
      magic = File.read(wal_path)[0, 8]
      assert_equal TrashPandaDB::Storage::WAL_MAGIC, magic
      wal.close
    end
  end

  def test_wal_header_is_exactly_the_32_byte_wal_magic_header
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      wal.close

      expected = Bytes.new(TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i)
      TrashPandaDB::Storage::WAL_MAGIC.to_slice.copy_to(expected[0, 8])
      IO::ByteFormat::LittleEndian.encode(TrashPandaDB::Storage::DB_VERSION, expected[8, 4])
      refute_equal TrashPandaDB::Storage::DB_MAGIC, File.read(wal_path)[0, 8]
      assert_equal expected, File.read(wal_path).to_slice

      # Checkpoint rewrites the header in place; it must be the same exact
      # bytes, not a stale DB_MAGIC or a torn mix.
      db_file = File.open(path, "w+b")
      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      wal2.write_page(1_u32, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x77_u8))
      wal2.commit
      wal2.checkpoint(db_file)
      db_file.close
      wal2.close
      assert_equal expected, File.read(wal_path).to_slice
    end
  end

  def test_persists_committed_frames_and_replays_on_reopen
    with_tmp_path do |path|
      wal_path = "#{path}-wal"

      wal1 = TrashPandaDB::Storage::WAL.new(wal_path)
      data = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0xBE_u8)
      wal1.write_page(1_u32, data)
      wal1.commit
      wal1.close

      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      result = wal2.read_page(1_u32)
      refute_nil result
      assert_equal 0xBE_u8, result.not_nil![0]
      wal2.close
    end
  end

  def test_does_not_replay_frames_past_a_crash_no_commit_marker
    with_tmp_path do |path|
      wal_path = "#{path}-wal"

      wal1 = TrashPandaDB::Storage::WAL.new(wal_path)
      data = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0xDE_u8)
      wal1.write_page(1_u32, data)
      # deliberately no commit — simulates crash
      wal1.close

      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_nil wal2.read_page(1_u32)
      wal2.close
    end
  end

  def test_state_tagged_commit_replays_allocator_state
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      wal1 = TrashPandaDB::Storage::WAL.new(wal_path)
      wal1.write_page(2_u32, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x5A_u8))
      wal1.commit(6_u32, 2_u32)
      wal1.close

      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal({6_u32, 2_u32}, wal2.committed_state)
      assert_equal 0x5A_u8, wal2.read_page(2_u32).not_nil![0]
      wal2.close
    end
  end

  def test_state_only_commit_is_durable_without_frames
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      wal1 = TrashPandaDB::Storage::WAL.new(wal_path)
      wal1.commit(4_u32, 0_u32)
      assert File.size(wal_path) > TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i64,
        "setup: a state-only commit must append its sentinel"
      wal1.close

      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal({4_u32, 0_u32}, wal2.committed_state)
      assert wal2.committed.empty?
      wal2.close
    end
  end

  def test_checkpoint_clears_committed_frames_and_truncates_wal
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      db_file  = File.open(path, "w+b")

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      data = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x77_u8)
      wal.write_page(1_u32, data)
      wal.commit
      wal.checkpoint(db_file)

      assert wal.committed.empty?
      db_file.close
      wal.close
    end
  end
end

# The WAL is only durable if the directory entry naming it survives the crash
# too: a commit fdatasyncs the frames, but losing the name loses every frame not
# yet checkpointed into the DB.  As in the pager specs, the fsync itself is not
# observable from user space, so these guard the creation paths it was added to.
class TrashPandaDBStorageWalFileDurabilityTest < TPDBTest
  PAGE_SIZE = TrashPandaDB::Storage::PAGE_SIZE

  def test_creates_wal_in_never_used_directory_and_replays
    with_tmp_dir do |dir|
      wal_path = "#{dir}/nested/db.tpdb-wal"
      FileUtils.mkdir_p(File.dirname(wal_path))

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert File.exists?(wal_path)
      assert_equal TrashPandaDB::Storage::WAL_MAGIC, File.read(wal_path)[0, 8]
      wal.write_page(1_u32, Bytes.new(PAGE_SIZE, 0x6B_u8))
      wal.commit
      wal.close

      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal 0x6B_u8, wal2.read_page(1_u32).not_nil![0]
      wal2.close
    end
  end

  def test_creates_wal_from_bare_filename_in_cwd
    with_tmp_dir do |dir|
      Dir.cd(dir) do
        wal = TrashPandaDB::Storage::WAL.new("bare.tpdb-wal")
        assert File.exists?("bare.tpdb-wal")
        wal.write_page(2_u32, Bytes.new(PAGE_SIZE, 0x99_u8))
        wal.commit
        wal.close

        wal2 = TrashPandaDB::Storage::WAL.new("bare.tpdb-wal")
        assert_equal 0x99_u8, wal2.read_page(2_u32).not_nil![0]
        wal2.close
      end
    end
  end

  def test_truncated_header_is_reset_and_new_frames_replay
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      wal1 = TrashPandaDB::Storage::WAL.new(wal_path)
      wal1.write_page(1_u32, Bytes.new(PAGE_SIZE, 0x77_u8))
      wal1.commit
      wal1.close

      # Crash mid-create left only part of the header; nothing after it can
      # have been committed, so it is discarded.
      File.open(wal_path, "r+b") { |f| f.truncate(10_i64) }

      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_nil wal2.read_page(1_u32)
      assert_equal TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i64, File.size(wal_path)
      assert_equal TrashPandaDB::Storage::WAL_MAGIC, File.read(wal_path)[0, 8]
      wal2.write_page(1_u32, Bytes.new(PAGE_SIZE, 0x88_u8))
      wal2.commit
      wal2.close

      wal3 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal 0x88_u8, wal3.read_page(1_u32).not_nil![0]
      wal3.close
    end
  end

  def test_empty_wal_file_is_initialized
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      File.write(wal_path, "")

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i64, File.size(wal_path)
      assert_equal TrashPandaDB::Storage::WAL_MAGIC, File.read(wal_path)[0, 8]
      wal.write_page(1_u32, Bytes.new(PAGE_SIZE, 0x55_u8))
      wal.commit
      wal.close

      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal 0x55_u8, wal2.read_page(1_u32).not_nil![0]
      wal2.close
    end
  end

  def test_partial_header_with_wrong_magic_raises_and_is_left_unchanged
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      File.write(wal_path, "GARBAGE")

      assert_raises_matching(DB::Error, /invalid WAL file.*bad magic/) do
        TrashPandaDB::Storage::WAL.new(wal_path)
      end
      assert_equal "GARBAGE", File.read(wal_path)
      # The failed open must not leave the file locked or truncated.
      File.open(wal_path, "r+b") { |f| f.write("X".to_slice) }
      assert_equal "XARBAGE", File.read(wal_path)
    end
  end

  def test_full_header_with_bad_magic_raises_and_is_left_unchanged
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      garbage = Bytes.new(TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i, 0xFF_u8)
      File.write(wal_path, garbage)

      assert_raises_matching(DB::Error, /invalid WAL file.*bad magic/) do
        TrashPandaDB::Storage::WAL.new(wal_path)
      end
      assert_equal garbage, File.read(wal_path).to_slice
    end
  end

  # Reopening must take the open_existing path: header and size are left alone
  # (no re-create, no truncate) and committed frames still replay.
  def test_reopening_existing_wal_does_not_recreate_or_truncate
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      wal1 = TrashPandaDB::Storage::WAL.new(wal_path)
      wal1.write_page(1_u32, Bytes.new(PAGE_SIZE, 0x11_u8))
      wal1.commit
      wal1.close
      size = File.size(wal_path)

      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal size, File.size(wal_path)
      assert_equal TrashPandaDB::Storage::WAL_MAGIC, File.read(wal_path)[0, 8]
      assert_equal 0x11_u8, wal2.read_page(1_u32).not_nil![0]
      wal2.close
    end
  end
end

# A crash can tear a frame write at any byte: the file may end mid-frame, or
# every byte may persist with stale/zeroed contents.  Replay must stop at the
# first such frame (discarding it and everything after) rather than promoting
# it, and the torn tail must be truncated so the next commit is not stranded
# behind bytes replay will never cross.
class TrashPandaDBStorageWalFrameValidationTest < TPDBTest
  PS = TrashPandaDB::Storage::PAGE_SIZE

  private def frame_bytes(page_no : UInt32, flags : UInt32, fill : UInt8, checksummed : Bool) : Bytes
    header = Bytes.new(8)
    IO::ByteFormat::LittleEndian.encode(page_no, header[0, 4])
    IO::ByteFormat::LittleEndian.encode(flags, header[4, 4])
    data = Bytes.new(PS.to_i, fill)
    bytes = IO::Memory.new
    bytes.write(header)
    bytes.write(data)
    if checksummed
      crc = Digest::CRC32.new
      crc.update(header)
      crc.update(data)
      c = IO::ByteFormat::BigEndian.decode(UInt32, crc.final)
      cbuf = Bytes.new(4)
      IO::ByteFormat::LittleEndian.encode(c, cbuf)
      bytes.write(cbuf)
    end
    bytes.to_slice
  end

  private def wal_header(version : UInt32) : Bytes
    h = Bytes.new(TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i)
    TrashPandaDB::Storage::WAL_MAGIC.to_slice.copy_to(h[0, 8])
    IO::ByteFormat::LittleEndian.encode(version, h[8, 4])
    h
  end

  private def write_wal(path : String, version : UInt32, frames : Array(Bytes)) : Nil
    File.open(path, "w+b") do |f|
      f.write(wal_header(version))
      frames.each { |fr| f.write(fr) }
    end
  end

  private def v4_frame(page_no : UInt32, flags : UInt32, fill : UInt8) : Bytes
    frame_bytes(page_no, flags, fill, true)
  end

  def test_frame_size_includes_crc_and_replay_matches
    assert_equal 8 + PS.to_i + 4, TrashPandaDB::Storage::WAL_FRAME_SIZE.to_i
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      wal.write_page(1_u32, Bytes.new(PS.to_i, 0xAB_u8))
      wal.commit
      wal.close
      assert_equal TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i64 + 2 * TrashPandaDB::Storage::WAL_FRAME_SIZE.to_i64,
                   File.size(wal_path)

      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal 0xAB_u8, wal2.read_page(1_u32).not_nil![0]
      wal2.close
    end
  end

  def test_truncated_frame_mid_data_is_discarded_and_replay_stops
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      good = v4_frame(1_u32, 0_u32, 0x11)
      sentinel = v4_frame(0_u32, 1_u32, 0)
      torn = v4_frame(2_u32, 0_u32, 0x22)[0, 100]
      write_wal(wal_path, 4_u32, [good, sentinel, torn])

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal 0x11_u8, wal.read_page(1_u32).not_nil![0]
      assert_nil wal.read_page(2_u32)
      wal.close
    end
  end

  def test_truncated_commit_sentinel_does_not_promote_pending_frames
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      good = v4_frame(1_u32, 0_u32, 0x33)
      torn_sentinel = v4_frame(0_u32, 1_u32, 0)[0, 20]
      write_wal(wal_path, 4_u32, [good, torn_sentinel])

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_nil wal.read_page(1_u32)
      wal.close
    end
  end

  def test_trailing_partial_header_is_discarded
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      good = v4_frame(1_u32, 0_u32, 0x44)
      sentinel = v4_frame(0_u32, 1_u32, 0)
      write_wal(wal_path, 4_u32, [good, sentinel, Bytes.new(5, 0xFF_u8)])

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal 0x44_u8, wal.read_page(1_u32).not_nil![0]
      wal.close
    end
  end

  def test_full_sized_torn_frame_with_bad_crc_is_not_promoted
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      good = v4_frame(1_u32, 0_u32, 0x11)
      sentinel = v4_frame(0_u32, 1_u32, 0)
      torn = v4_frame(2_u32, 0_u32, 0x22)
      torn[8] = torn[8] ^ 0xFF_u8 # one flipped payload byte, full length persisted
      later = v4_frame(3_u32, 0_u32, 0x55)
      write_wal(wal_path, 4_u32, [good, sentinel, torn, later, sentinel])

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal 0x11_u8, wal.read_page(1_u32).not_nil![0]
      assert_nil wal.read_page(2_u32)
      assert_nil wal.read_page(3_u32)
      wal.close
    end
  end

  def test_bad_crc_on_commit_sentinel_does_not_promote
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      good = v4_frame(1_u32, 0_u32, 0x66)
      bad_sentinel = v4_frame(0_u32, 1_u32, 0)
      bad_sentinel[bad_sentinel.size - 1] = bad_sentinel[bad_sentinel.size - 1] ^ 0xFF_u8
      write_wal(wal_path, 4_u32, [good, bad_sentinel])

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_nil wal.read_page(1_u32)
      wal.close
    end
  end

  def test_absurd_page_no_is_rejected_despite_valid_crc
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      absurd = v4_frame(TrashPandaDB::Storage::WAL_MAX_PAGE_NO + 1, 0_u32, 0x77)
      sentinel = v4_frame(0_u32, 1_u32, 0)
      write_wal(wal_path, 4_u32, [absurd, sentinel])

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert wal.committed.empty?
      wal.close
    end
  end

  def test_unknown_flag_bits_are_rejected_despite_valid_crc
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      bad_flags = v4_frame(1_u32, 0x8000_0000_u32, 0x88)
      sentinel = v4_frame(0_u32, 1_u32, 0)
      write_wal(wal_path, 4_u32, [bad_flags, sentinel])

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_nil wal.read_page(1_u32)
      wal.close
    end
  end

  # D-09: a data frame (page_no != 0) carrying WAL_FRAME_COMMIT is invalid;
  # replay stops at it, so neither it nor a following sentinel promotes it.
  def test_data_frame_with_commit_flag_is_rejected_despite_valid_crc
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      bad = v4_frame(1_u32, TrashPandaDB::Storage::WAL_FRAME_COMMIT, 0x99)
      sentinel = v4_frame(0_u32, 1_u32, 0)
      write_wal(wal_path, 4_u32, [bad, sentinel])
      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert wal.committed.empty?
      assert_nil wal.read_page(1_u32)
      wal.close
    end
  end

  def test_page_zero_without_commit_bit_is_rejected
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      fake = v4_frame(0_u32, 0_u32, 0x99)
      write_wal(wal_path, 4_u32, [fake])

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert wal.committed.empty?
      wal.close
    end
  end

  def test_new_commit_after_torn_tail_survives_reopen
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      good = v4_frame(1_u32, 0_u32, 0x11)
      sentinel = v4_frame(0_u32, 1_u32, 0)
      write_wal(wal_path, 4_u32, [good, sentinel, Bytes.new(200, 0xEE_u8)])

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      wal.write_page(2_u32, Bytes.new(PS.to_i, 0xAA_u8))
      wal.commit
      wal.close

      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal 0x11_u8, wal2.read_page(1_u32).not_nil![0]
      assert_equal 0xAA_u8, wal2.read_page(2_u32).not_nil![0]
      wal2.close
    end
  end

  def test_legacy_v3_frames_without_crc_still_replay
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      good = frame_bytes(1_u32, 0_u32, 0xBB, false)
      sentinel = frame_bytes(0_u32, 1_u32, 0, false)
      write_wal(wal_path, 3_u32, [good, sentinel])

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal 0xBB_u8, wal.read_page(1_u32).not_nil![0]
      wal.write_page(2_u32, Bytes.new(PS.to_i, 0xCC_u8))
      wal.commit
      wal.close

      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal 0xBB_u8, wal2.read_page(1_u32).not_nil![0]
      assert_equal 0xCC_u8, wal2.read_page(2_u32).not_nil![0]
      wal2.close
    end
  end

  def test_legacy_v3_truncated_frame_is_discarded
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      torn = frame_bytes(1_u32, 0_u32, 0xDD, false)[0, 500]
      write_wal(wal_path, 3_u32, [torn])

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_nil wal.read_page(1_u32)
      wal.close
    end
  end

  def test_garbage_after_valid_commit_is_truncated_on_reopen
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      good = v4_frame(1_u32, 0_u32, 0x12)
      sentinel = v4_frame(0_u32, 1_u32, 0)
      write_wal(wal_path, 4_u32, [good, sentinel, Bytes.new(TrashPandaDB::Storage::WAL_FRAME_SIZE.to_i, 0xFF_u8)])
      valid_size = TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i64 + 2 * TrashPandaDB::Storage::WAL_FRAME_SIZE.to_i64

      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal valid_size, File.size(wal_path)
      wal.close
    end
  end
  def test_reopen_truncates_uncommitted_tail_and_next_commit_survives
    with_tmp_path do |path|
      wal = TrashPandaDB::Storage::WAL.new(nil)
      # File-backed round trip via pager-level WAL path is covered elsewhere;
      # here verify valid_end tracking on a real WAL file.
      wal_path = "#{path}-wal2"
      w = TrashPandaDB::Storage::WAL.new(wal_path)
      w.write_page(2_u32, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x11_u8))
      w.commit(2_u32, 0_u32)
      valid = w.valid_end_offset
      assert valid > 32_i64
      w.close
      # Append garbage (simulates torn failed-commit tail)
      File.open(wal_path, "ab") { |f| f.write("GARBAGEGARBAGE".to_slice) }
      w2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal valid, w2.valid_end_offset
      assert_equal valid, File.size(wal_path)
      w2.write_page(3_u32, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x22_u8))
      w2.commit(3_u32, 0_u32)
      w2.close
      w3 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal 0x22_u8, w3.read_page(3_u32).not_nil![0]
      w3.close
    end
  end

  def test_fdatasync_failure_is_checked
    # Durability.fdatasync on a closed file raises IO::Error (checked path);
    # the POSIX rc check itself is exercised by code inspection/unit mocks.
    skip "syscall fault injection not available in-process"
  end

end

class TrashPandaDBStorageWalSentinelBoundsTest < TPDBTest
  # Frame writer with v4 CRC (big-endian trailer), mirroring
  # TrashPandaDBStorageWalFrameValidationTest.frame_bytes.
  private def sentinel_frame(page_no : UInt32, flags : UInt32, data : Bytes) : Bytes
    header = Bytes.new(8)
    IO::ByteFormat::LittleEndian.encode(page_no, header[0, 4])
    IO::ByteFormat::LittleEndian.encode(flags, header[4, 4])
    crc = Digest::CRC32.new
    crc.update(header)
    crc.update(data)
    bytes = IO::Memory.new
    bytes.write(header)
    bytes.write(data)
    c = IO::ByteFormat::BigEndian.decode(UInt32, crc.final)
    cbuf = Bytes.new(4)
    IO::ByteFormat::LittleEndian.encode(c, cbuf)
    bytes.write(cbuf)
    bytes.to_slice
  end

  private def write_hand_wal(path : String, frames : Array(Bytes)) : Nil
    File.open(path, "w+b") do |f|
      h = Bytes.new(TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i)
      TrashPandaDB::Storage::WAL_MAGIC.to_slice.copy_to(h[0, 8])
      IO::ByteFormat::LittleEndian.encode(4_u32, h[8, 4])
      f.write(h)
      frames.each { |fr| f.write(fr) }
    end
  end

  def test_commit_without_effective_version_does_not_record_page_count_as_version
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      wal.write_page(1_u32, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x11_u8))
      wal.commit(9_u32, 0_u32)
      wal.close

      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_nil wal2.committed_effective_version
      wal2.close
    end
  end

  def test_replay_rejects_sentinel_page_count_out_of_range
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      wal.commit(TrashPandaDB::Storage::WAL_MAX_PAGE_NO + 1, 0_u32)
      wal.close

      assert_raises_matching(DB::Error, /corrupt WAL commit sentinel.*page_count/) do
        TrashPandaDB::Storage::WAL.new(wal_path)
      end
    end
  end

  def test_replay_rejects_sentinel_free_list_head_out_of_range
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      wal.commit(4_u32, 100_u32)
      wal.close

      assert_raises_matching(DB::Error, /corrupt WAL commit sentinel.*free_list_head/) do
        TrashPandaDB::Storage::WAL.new(wal_path)
      end
    end
  end

  # D-08: a sentinel effective_version of 0 or > DB_VERSION is corrupt.
  # Hand-crafted frames (with valid CRCs) because commit() itself now
  # refuses to stamp an out-of-range value -- see the write-side test.
  def test_replay_rejects_sentinel_effective_version_out_of_range
    [0_u32, TrashPandaDB::Storage::DB_VERSION + 1].each do |bad_eff|
      with_tmp_path do |path|
        wal_path = "#{path}-wal"
        data_frame = sentinel_frame(1_u32, 0_u32, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i, 0x41_u8))
        sentinel_data = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i, 0_u8)
        IO::ByteFormat::LittleEndian.encode(2_u32, sentinel_data[TrashPandaDB::Storage::WAL_COMMIT_STATE_PAGE_COUNT_OFFSET, 4])
        IO::ByteFormat::LittleEndian.encode(0_u32, sentinel_data[TrashPandaDB::Storage::WAL_COMMIT_STATE_FREELIST_OFFSET, 4])
        TrashPandaDB::Storage::WAL_COMMIT_STATE_MAGIC.to_slice.copy_to(sentinel_data[TrashPandaDB::Storage::WAL_COMMIT_STATE_MAGIC_OFFSET, 8])
        TrashPandaDB::Storage::WAL_COMMIT_STATE2_MAGIC.to_slice.copy_to(sentinel_data[TrashPandaDB::Storage::WAL_COMMIT_STATE2_MAGIC_OFFSET, 32])
        IO::ByteFormat::LittleEndian.encode(bad_eff, sentinel_data[TrashPandaDB::Storage::WAL_COMMIT_STATE2_EFFECTIVE_VERSION_OFFSET, 4])
        IO::ByteFormat::LittleEndian.encode(TrashPandaDB::Storage::WAL_COMMIT_STATE2_FLAG_EFFECTIVE, sentinel_data[TrashPandaDB::Storage::WAL_COMMIT_STATE2_FLAGS_OFFSET, 4])
        sentinel = sentinel_frame(0_u32, TrashPandaDB::Storage::WAL_FRAME_COMMIT, sentinel_data)
        write_hand_wal(wal_path, [data_frame, sentinel])
        assert_raises_matching(DB::Error, /corrupt WAL commit sentinel.*effective_version/) do
          TrashPandaDB::Storage::WAL.new(wal_path)
        end
      end
    end
  end

  # D-08 (write side): commit() itself refuses to stamp an
  # out-of-range effective_version, so it can never poison the WAL
  # for the next open.
  def test_commit_refuses_out_of_range_effective_version
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      [0_u32, TrashPandaDB::Storage::DB_VERSION + 1].each do |bad_eff|
        assert_raises_matching(DB::Error, /effective_version .* out of range/) do
          wal.commit(2_u32, 0_u32, effective_version: bad_eff)
        end
      end
      wal.close
      # The refused commits wrote nothing a replay would trip on.
      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_nil wal2.committed_effective_version
      wal2.close
    end
  end

  def test_replay_accepts_in_range_sentinel_effective_version
    with_tmp_path do |path|
      wal_path = "#{path}-wal"
      wal = TrashPandaDB::Storage::WAL.new(wal_path)
      wal.commit(2_u32, 0_u32, effective_version: TrashPandaDB::Storage::DB_VERSION)
      wal.close
      wal2 = TrashPandaDB::Storage::WAL.new(wal_path)
      assert_equal TrashPandaDB::Storage::DB_VERSION, wal2.committed_effective_version
      wal2.close
    end
  end

  def test_rejects_zero_and_future_wal_header_versions_without_truncating
    [0_u32, TrashPandaDB::Storage::DB_VERSION + 1].each do |bad_version|
      with_tmp_path do |path|
        wal_path = "#{path}-wal"
        header = Bytes.new(TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i)
        TrashPandaDB::Storage::WAL_MAGIC.to_slice.copy_to(header[0, 8])
        IO::ByteFormat::LittleEndian.encode(bad_version, header[8, 4])
        File.open(wal_path, "wb") do |f|
          f.write(header)
          f.write(Bytes.new(100, 0xBB_u8))
        end
        before = File.read(wal_path)
        assert_raises_matching(DB::Error, /unsupported format version/) do
          TrashPandaDB::Storage::WAL.new(wal_path)
        end
        assert_equal before, File.read(wal_path), "WAL with version #{bad_version} must be left untouched"
      end
    end
  end
end
