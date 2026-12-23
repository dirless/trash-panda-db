require "./spec_helper"

class TrashPandaDBStoragePagerInMemoryModeNilPathTest < TPDBTest
  def test_starts_with_page_count_1_page_1_reserved_for_catalog
    pager = TrashPandaDB::Storage::Pager.new(nil)
    assert_equal 1_u32, pager.page_count
  end

  def test_allocate_page_increments_page_count_starts_from_2_page_1_is_catalog
    pager = TrashPandaDB::Storage::Pager.new(nil)
    assert_equal 2_u32, pager.allocate_page
    assert_equal 3_u32, pager.allocate_page
    assert_equal 3_u32, pager.page_count
  end

  def test_read_page_returns_zeroed_buffer_for_new_page
    pager = TrashPandaDB::Storage::Pager.new(nil)
    pager.allocate_page
    data = pager.read_page(1_u32)
    assert_equal TrashPandaDB::Storage::PAGE_SIZE, data.size
    assert data.all?(&.zero?)
  end

  def test_write_and_read_page_round_trips
    pager = TrashPandaDB::Storage::Pager.new(nil)
    pager.allocate_page
    buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0xCA_u8)
    pager.write_page(1_u32, buf)
    result = pager.read_page(1_u32)
    assert_equal 0xCA_u8, result[0]
  end

  def test_write_page_extends_page_count_when_page_no_page_count
    pager = TrashPandaDB::Storage::Pager.new(nil)
    buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x01_u8)
    pager.write_page(3_u32, buf)
    assert_equal 3_u32, pager.page_count
  end

  def test_commit_promotes_dirty_to_committed
    pager = TrashPandaDB::Storage::Pager.new(nil)
    buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x55_u8)
    pager.write_page(1_u32, buf)
    pager.commit
    result = pager.read_page(1_u32)
    assert_equal 0x55_u8, result[0]
  end

  def test_rollback_discards_dirty_writes
    pager = TrashPandaDB::Storage::Pager.new(nil)
    buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0xAA_u8)
    pager.write_page(1_u32, buf)
    pager.rollback
    result = pager.read_page(1_u32)
    assert result.all?(&.zero?)
  end

  def test_rollback_preserves_previously_committed_data
    pager = TrashPandaDB::Storage::Pager.new(nil)
    buf1 = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x11_u8)
    pager.write_page(1_u32, buf1)
    pager.commit

    buf2 = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x22_u8)
    pager.write_page(1_u32, buf2)
    pager.rollback

    result = pager.read_page(1_u32)
    assert_equal 0x11_u8, result[0]
  end

  def test_rollback_after_free_page_does_not_hand_out_live_page
    pager = TrashPandaDB::Storage::Pager.new(nil)
    live = pager.allocate_page
    pager.write_page(live, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0xAB_u8))
    pager.commit

    pager.free_page(live)
    pager.rollback

    assert_equal 0xAB_u8, pager.read_page(live)[0]
    refute_equal live, pager.allocate_page
  end

  def test_committed_free_page_is_reused_by_allocate_page
    pager = TrashPandaDB::Storage::Pager.new(nil)
    live = pager.allocate_page
    pager.write_page(live, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0xAB_u8))
    pager.commit

    pager.free_page(live)
    pager.commit

    assert_equal live, pager.allocate_page
  end

  def test_pop_savepoint_after_free_page_does_not_hand_out_live_page
    pager = TrashPandaDB::Storage::Pager.new(nil)
    live = pager.allocate_page
    pager.write_page(live, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0xCD_u8))
    pager.commit

    pager.push_savepoint("s")
    pager.free_page(live)
    pager.pop_savepoint("s")

    assert_equal 0xCD_u8, pager.read_page(live)[0]
    refute_equal live, pager.allocate_page
  end

  def test_rollback_forgets_pages_allocated_inside_transaction
    pager = TrashPandaDB::Storage::Pager.new(nil)
    pager.allocate_page
    pager.commit
    count = pager.page_count

    pager.allocate_page
    pager.rollback

    assert_equal count, pager.page_count
    assert_equal count + 1, pager.allocate_page
  end

  def test_committed_free_list_survives_wal_replay_without_checkpoint
    with_tmp_path do |path|
      pager1 = TrashPandaDB::Storage::Pager.new(path)
      live = pager1.allocate_page
      pager1.write_page(live, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x77_u8))
      pager1.commit
      pager1.free_page(live)
      pager1.commit
      # No checkpoint: the head must come back from the WAL-committed page 1,
      # not from the stale DB-header copy.
      pager1.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal live, pager2.free_list_head
      assert_equal live, pager2.allocate_page
      pager2.close
    end
  end

  def test_allocate_only_commit_survives_crash_replay_page_count
    with_tmp_path do |path|
      pager1 = TrashPandaDB::Storage::Pager.new(path)
      3.times { pager1.allocate_page }
      pager1.commit
      assert_equal({4_u32, 0_u32}, pager1.wal.committed_state)
      # Abandon pager1 without close/checkpoint: a crash after commit.
      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 4_u32, pager2.page_count
      assert_equal 5_u32, pager2.allocate_page
      pager2.close
    end
  end

  def test_committed_page_count_beyond_highest_written_page_survives_crash_replay
    with_tmp_path do |path|
      pager1 = TrashPandaDB::Storage::Pager.new(path)
      5.times { pager1.allocate_page }
      pager1.write_page(2_u32, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x22_u8))
      pager1.commit
      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 6_u32, pager2.page_count
      assert_equal 0x22_u8, pager2.read_page(2_u32)[0]
      pager2.close
    end
  end

  def test_free_list_head_and_page_count_survive_crash_replay_without_checkpoint
    with_tmp_path do |path|
      pager1 = TrashPandaDB::Storage::Pager.new(path)
      a = pager1.allocate_page
      b = pager1.allocate_page
      pager1.write_page(a, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x11_u8))
      pager1.write_page(b, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x22_u8))
      pager1.commit
      pager1.checkpoint
      pager1.free_page(a)
      pager1.free_page(b)
      pager1.commit
      refute pager1.wal.committed.empty?, "setup: frees should be WAL-only, not checkpointed"
      # Abandon pager1 without close/checkpoint: a crash after commit.
      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 3_u32, pager2.page_count
      assert_equal b, pager2.free_list_head
      assert_equal b, pager2.allocate_page
      pager2.write_page(b, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x33_u8))
      pager2.commit
      pager3 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal a, pager3.free_list_head
      assert_equal 0x33_u8, pager3.read_page(b)[0]
      pager3.close
    end
  end

  def test_rolled_back_free_page_is_not_in_free_list_after_reopen
    with_tmp_path do |path|
      pager1 = TrashPandaDB::Storage::Pager.new(path)
      live = pager1.allocate_page
      pager1.write_page(live, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0x99_u8))
      pager1.commit
      pager1.free_page(live)
      pager1.rollback
      pager1.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 0x99_u8, pager2.read_page(live)[0]
      refute_equal live, pager2.allocate_page
      pager2.close
    end
  end

  def test_multiple_pages_are_isolated
    pager = TrashPandaDB::Storage::Pager.new(nil)
    (1_u32..4_u32).each do |n|
      buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, n.to_u8)
      pager.write_page(n, buf)
    end
    pager.commit
    (1_u32..4_u32).each do |n|
      assert_equal n.to_u8, pager.read_page(n)[0]
    end
  end

  def test_raises_on_page_no_0
    pager = TrashPandaDB::Storage::Pager.new(nil)
    assert_raises(ArgumentError) { pager.read_page(0_u32) }
    assert_raises(ArgumentError) { pager.write_page(0_u32, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE)) }
  end
end

class TrashPandaDBStoragePagerFileBackedModeTest < TPDBTest
  def test_creates_db_file_with_correct_magic
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.close
      assert File.exists?(path)
      magic = File.read(path)[0, 8]
      assert_equal TrashPandaDB::Storage::DB_MAGIC, magic
    end
  end

  def test_write_commit_reopen_preserves_data
    with_tmp_path do |path|
      pager1 = TrashPandaDB::Storage::Pager.new(path)
      buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE)
      buf[0] = 0xBB_u8
      buf[1] = 0xCC_u8
      pager1.write_page(1_u32, buf)
      pager1.commit
      pager1.checkpoint
      pager1.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      result = pager2.read_page(1_u32)
      assert_equal 0xBB_u8, result[0]
      assert_equal 0xCC_u8, result[1]
      pager2.close
    end
  end

  def test_page_count_is_persisted_across_reopen
    with_tmp_path do |path|
      pager1 = TrashPandaDB::Storage::Pager.new(path)
      3.times { pager1.allocate_page }
      (1_u32..3_u32).each do |n|
        pager1.write_page(n, Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, n.to_u8))
      end
      pager1.commit
      pager1.checkpoint
      pager1.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 4_u32, pager2.page_count  # 1 (catalog) + 3 allocations
      pager2.close
    end
  end

  def test_wal_replay_on_crash_reopen_returns_committed_data
    with_tmp_path do |path|
      pager1 = TrashPandaDB::Storage::Pager.new(path)
      buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0xEE_u8)
      pager1.write_page(1_u32, buf)
      pager1.commit
      # do NOT checkpoint — simulates crash after WAL commit but before checkpoint
      pager1.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      result = pager2.read_page(1_u32)
      assert_equal 0xEE_u8, result[0]
      pager2.close
    end
  end

  def test_rollback_does_not_persist_data_across_reopen
    with_tmp_path do |path|
      pager1 = TrashPandaDB::Storage::Pager.new(path)
      buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0xFF_u8)
      pager1.write_page(1_u32, buf)
      pager1.rollback
      pager1.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      result = pager2.read_page(1_u32)
      assert result.all?(&.zero?)
      pager2.close
    end
  end
end

# The header's version byte has to name the format the code actually writes.
# Files created before the write_header fix say "2" while holding v3 overflow
# pages; that label is only corrected by the next header write, never migrated.
class TrashPandaDBStoragePagerHeaderVersionTest < TPDBTest
  PAGE_SIZE = TrashPandaDB::Storage::PAGE_SIZE

  private def header_version(path : String) : UInt32
    buf = Bytes.new(TrashPandaDB::Storage::DB_HEADER_SIZE)
    File.open(path, "rb") { |f| f.read_fully?(buf) }
    IO::ByteFormat::LittleEndian.decode(UInt32, buf[TrashPandaDB::Storage::DB_VER_OFFSET, 4])
  end

  # Rewrite the version field without touching anything else, the way a file
  # written by an older build looks on disk.
  private def stamp_version(path : String, version : UInt32) : Nil
    buf = Bytes.new(4)
    IO::ByteFormat::LittleEndian.encode(version, buf)
    File.open(path, "r+b") do |f|
      f.seek(TrashPandaDB::Storage::DB_VER_OFFSET.to_i64)
      f.write(buf)
    end
  end

  def test_new_database_is_stamped_with_current_version
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.close

      assert_equal TrashPandaDB::Storage::DB_VERSION, header_version(path)
    end
  end

  def test_checkpoint_keeps_current_version
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.write_page(1_u32, Bytes.new(PAGE_SIZE, 0x11_u8))
      pager.commit  # explicit checkpoint below rewrites the header
      pager.checkpoint
      assert_equal TrashPandaDB::Storage::DB_VERSION, header_version(path)

      pager.write_page(1_u32, Bytes.new(PAGE_SIZE, 0x22_u8))
      pager.commit
      pager.checkpoint
      assert_equal TrashPandaDB::Storage::DB_VERSION, header_version(path)
      pager.close

      assert_equal TrashPandaDB::Storage::DB_VERSION, header_version(path)
    end
  end

  # The case every existing file falls into: a "2" label over v3 pages,
  # including an overflow value that only the v3 layout can encode.
  def test_file_labelled_v2_with_overflow_data_opens_reads_and_relabels
    with_tmp_path do |path|
      big_key = "row-1".to_slice
      big     = Bytes.new(PAGE_SIZE.to_i * 2, 0x5E_u8)

      pager = TrashPandaDB::Storage::Pager.new(path)
      root  = TrashPandaDB::Storage::BTree.create(pager)
      tree  = TrashPandaDB::Storage::BTree.new(pager, root)
      tree.insert(big_key, big)  # forces an overflow chain
      tree.insert("row-2".to_slice, "inline".to_slice)
      pager.commit
      pager.checkpoint
      pager.close

      stamp_version(path, TrashPandaDB::Storage::DB_VERSION_BTREE)
      assert_equal TrashPandaDB::Storage::DB_VERSION_BTREE, header_version(path)

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      # Opening reads the pages as-is; nothing is migrated.
      assert_equal TrashPandaDB::Storage::DB_VERSION_BTREE, header_version(path)
      tree2 = TrashPandaDB::Storage::BTree.new(pager2, root)
      assert_equal big, tree2.search(big_key).not_nil!
      assert_equal "inline".to_slice, tree2.search("row-2".to_slice).not_nil!

      # The next checkpoint relabels it without disturbing the rows.
      pager2.checkpoint
      assert_equal TrashPandaDB::Storage::DB_VERSION, header_version(path)
      pager2.close

      pager3 = TrashPandaDB::Storage::Pager.new(path)
      tree3 = TrashPandaDB::Storage::BTree.new(pager3, root)
      assert_equal big, tree3.search(big_key).not_nil!
      assert_equal "inline".to_slice, tree3.search("row-2".to_slice).not_nil!
      pager3.close
    end
  end
end

# Durability of the directory entries that name the DB and its WAL.  Nothing in
# user space can observe an fsync, so these pin the call paths and their
# observable consequences instead: a create still works in a directory that
# never held the file, the bare-filename (dirname ".") shape works, stale
# VACUUM temp files are gone after an open, and a directory that refuses to be
# opened surfaces the error rather than being silently skipped.
class TrashPandaDBStoragePagerDurabilityTest < TPDBTest
  PAGE_SIZE = TrashPandaDB::Storage::PAGE_SIZE

  def test_creates_and_reopens_db_file_in_never_used_directory
    with_tmp_dir do |dir|
      path = "#{dir}/nested/db.tpdb"
      FileUtils.mkdir_p(File.dirname(path))

      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.write_page(1_u32, Bytes.new(PAGE_SIZE, 0x5A_u8))
      pager.commit
      pager.checkpoint
      pager.close

      assert File.exists?(path)
      assert_equal TrashPandaDB::Storage::DB_MAGIC, File.read(path)[0, 8]

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 0x5A_u8, pager2.read_page(1_u32)[0]
      pager2.close
    end
  end

  # A bare filename gives File.dirname == "." — the cwd, which really does hold
  # the file — so it must be synced, not skipped.
  def test_creates_and_reopens_db_file_from_bare_filename
    with_tmp_dir do |dir|
      Dir.cd(dir) do
        pager = TrashPandaDB::Storage::Pager.new("bare.tpdb")
        pager.write_page(1_u32, Bytes.new(PAGE_SIZE, 0x7C_u8))
        pager.commit
        pager.checkpoint
        pager.close

        assert File.exists?("bare.tpdb")

        pager2 = TrashPandaDB::Storage::Pager.new("bare.tpdb")
        assert_equal 0x7C_u8, pager2.read_page(1_u32)[0]
        pager2.close
      end
    end
  end

  # A crash mid-VACUUM leaves the temp DB/WAL behind; opening must remove them
  # (and fsync that unlink) and still open the real file with its data intact.
  def test_open_discards_stale_vacuum_tmp_files_and_db_still_opens
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.write_page(1_u32, Bytes.new(PAGE_SIZE, 0x33_u8))
      pager.commit
      pager.checkpoint
      pager.close

      tmp     = "#{path}.vacuum-tmp"
      tmp_wal = "#{path}.vacuum-tmp-wal"
      File.write(tmp, "half-written compacted database")
      File.write(tmp_wal, "half-written compacted wal")

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      refute File.exists?(tmp)
      refute File.exists?(tmp_wal)
      assert_equal 0x33_u8, pager2.read_page(1_u32)[0]
      pager2.close

      # Only one of the two temp files present is the common case (VACUUM
      # checkpoints and deletes the temp WAL before the swap).
      File.write(tmp, "leftover")
      pager3 = TrashPandaDB::Storage::Pager.new(path)
      refute File.exists?(tmp)
      assert_equal 0x33_u8, pager3.read_page(1_u32)[0]
      pager3.close
    end
  end

  def test_fsync_dir_helper_handles_dot_and_nested_paths
    with_tmp_dir do |dir|
      Dir.cd(dir) do
        TrashPandaDB::Storage::Durability.fsync_dir("bare.tpdb")
        TrashPandaDB::Storage::Durability.fsync_dir("./bare.tpdb")
      end
      nested = "#{dir}/a/b"
      FileUtils.mkdir_p(nested)
      TrashPandaDB::Storage::Durability.fsync_dir("#{nested}/db.tpdb")
    end
  end

  def test_fsync_dir_helper_surfaces_failure_for_missing_directory
    assert_raises(File::NotFoundError) do
      TrashPandaDB::Storage::Durability.fsync_dir("#{STORAGE_TEST_FILE}_no_such_dir/db.tpdb")
    end
  end

  def test_fdatasync_helper_syncs_open_file_without_error
    with_tmp_path do |path|
      File.open(path, "w+") do |f|
        f.write("durable-bytes".to_slice)
        f.flush
        TrashPandaDB::Storage::Durability.fdatasync(f)
      end
      assert_equal "durable-bytes", File.read(path)
    end
  end
end

# Auto-checkpoint threshold: small commits must not merge into the main file
# (the WAL fdatasync alone makes them durable), a WAL grown past
# WAL_AUTO_CHECKPOINT_BYTES must auto-checkpoint, and committed-but-unmerged
# data must survive reopen via WAL replay alone (no checkpoint, no close).
class TrashPandaDBStoragePagerCheckpointThresholdTest < TPDBTest
  PAGE_SIZE = TrashPandaDB::Storage::PAGE_SIZE

  def test_small_commits_do_not_checkpoint
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.write_page(1_u32, Bytes.new(PAGE_SIZE, 0x42_u8))
      pager.commit
      refute pager.wal.committed.empty?, "committed frames should stay in the WAL below the threshold"
      wal_size = File.size("#{path}-wal")
      assert wal_size > TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i64, "WAL should hold the committed frame"
      assert wal_size <= TrashPandaDB::Storage::WAL_AUTO_CHECKPOINT_BYTES
      # The main file must not hold the data yet: it was never checkpointed
      # (below the threshold the file is still just the 64-byte header).
      assert File.size(path) <= TrashPandaDB::Storage::DB_HEADER_SIZE.to_i64,
        "main file should not grow before a checkpoint"
      pager.close
    end
  end

  def test_repeated_small_commits_to_same_page_do_not_checkpoint_until_bytes_exceed_threshold
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      # Each commit appends 2 frames (page + sentinel) for the same page, so
      # committed.size stays 1 while the WAL file keeps growing. Poll until
      # the byte threshold trips the auto-checkpoint.
      checkpointed = false
      2_000.times do |i|
        pager.write_page(1_u32, Bytes.new(PAGE_SIZE, (0x10 + (i % 0xE0)).to_u8))
        pager.commit
        if pager.wal.committed.empty?
          checkpointed = true
          break
        end
      end
      assert checkpointed, "WAL bytes past the threshold must auto-checkpoint even for a single hot page"
      assert File.size("#{path}-wal") <= TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i64 + TrashPandaDB::Storage::WAL_FRAME_SIZE.to_i64
      pager.close
    end
  end

  def test_large_wal_checkpoints_on_commit
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      threshold_pages = (TrashPandaDB::Storage::WAL_AUTO_CHECKPOINT_BYTES // TrashPandaDB::Storage::WAL_FRAME_SIZE.to_i64).to_i + 37
      threshold_pages.times do |i|
        page_no = (i + 2).to_u32
        pager.write_page(page_no, Bytes.new(PAGE_SIZE, 0xAB_u8))
      end
      pager.commit
      assert pager.wal.committed.empty?, "a WAL past the threshold must checkpoint and clear committed frames"
      assert File.size("#{path}-wal") <= TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i64 + TrashPandaDB::Storage::WAL_FRAME_SIZE.to_i64
      pager.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 0xAB_u8, pager2.read_page((threshold_pages).to_u32)[0]
      pager2.close
    end
  end

  def test_committed_data_below_threshold_survives_reopen_without_checkpoint
    with_tmp_path do |path|
      pager1 = TrashPandaDB::Storage::Pager.new(path)
      page = pager1.allocate_page
      pager1.write_page(page, Bytes.new(PAGE_SIZE, 0xEE_u8))
      pager1.commit
      refute pager1.wal.committed.empty?, "setup: data should be WAL-only, not checkpointed"
      # Simulate a crash: reopen without close/checkpoint. Pager#close now
      # checkpoints, so abandoning the pager (as a crash would) is the only
      # way to prove the WAL alone recovers the commit.
      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 0xEE_u8, pager2.read_page(page)[0]
      pager2.close
    end
  end

  def test_close_checkpoints_tail_so_main_file_is_self_contained
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.write_page(1_u32, Bytes.new(PAGE_SIZE, 0xC7_u8))
      pager.commit
      refute pager.wal.committed.empty?
      pager.close
      # After close the WAL holds no frames and the main file has the data,
      # so copy-retire-delete callers (VACUUM, snapshot install) lose nothing.
      assert File.size("#{path}-wal") <= TrashPandaDB::Storage::WAL_HEADER_SIZE.to_i64
      data = File.read(path).to_slice
      assert_equal 0xC7_u8, data[TrashPandaDB::Storage::DB_HEADER_SIZE.to_i]

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 0xC7_u8, pager2.read_page(1_u32)[0]
      pager2.close
    end
  end
end
