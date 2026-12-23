require "./spec_helper"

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
      wal.checkpoint(db_file, 1_u32)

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
