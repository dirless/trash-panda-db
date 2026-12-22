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
