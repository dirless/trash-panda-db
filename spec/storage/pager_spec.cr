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

  # Must bypass Pager#commit/#close (both may checkpoint) and commit the WAL
  # directly, then reopen without checkpointing or closing pager1: otherwise
  # the main file already holds the data and this passes even if WAL replay
  # were deleted. The refute proves the data is WAL-only before reopen, and
  # checking the main file bytes proves it never reached disk.
  def test_wal_replay_on_crash_reopen_returns_committed_data
    with_tmp_path do |path|
      pager1 = TrashPandaDB::Storage::Pager.new(path)
      buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0xEE_u8)
      pager1.write_page(1_u32, buf)
      pager1.wal.commit(pager1.page_count, pager1.free_list_head)
      refute pager1.wal.committed.empty?, "setup: committed frames must still be WAL-only"
      assert File.size(path) <= TrashPandaDB::Storage::DB_HEADER_SIZE.to_i64,
        "setup: page data must not be in the (header-only) main file before replay"
      # Abandon pager1 without close/checkpoint: a crash after WAL commit.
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

  def test_header_free_list_head_lives_at_db_freelist_offset
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      page = pager.allocate_page
      pager.commit
      pager.free_page(page)
      pager.commit
      pager.checkpoint
      pager.close

      buf = Bytes.new(TrashPandaDB::Storage::DB_HEADER_SIZE)
      File.open(path, "rb") { |f| f.read_fully?(buf) }
      stored = IO::ByteFormat::LittleEndian.decode(UInt32, buf[TrashPandaDB::Storage::DB_FREELIST_OFFSET, 4])
      raw    = IO::ByteFormat::LittleEndian.decode(UInt32, buf[16, 4])
      assert_equal page, stored
      assert_equal raw, stored
      assert_equal 16, TrashPandaDB::Storage::DB_FREELIST_OFFSET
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

      # The next checkpoint relabels it (after effective-version advance,
      # H-11) without disturbing the rows.
      pager2.advance_effective_version!(TrashPandaDB::Storage::DB_VERSION)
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

  # Empty-WAL checkpoint must still restamp a legacy header: migrations
  # (#24/#27/#28) call checkpoint after their rebuild commit, and some
  # paths (a legacy-labelled file with no rows to rebuild) commit nothing
  # at all, leaving @wal.committed empty.  The restamp is the side effect
  # those callers rely on, so it must not be skipped -- but the empty WAL
  # itself must not be truncated/rewritten for it beyond the header.
  def test_empty_checkpoint_restamps_legacy_version_without_touching_wal
    with_tmp_path do |path|
      TrashPandaDB::Storage::Pager.new(path).close
      stamp_version(path, TrashPandaDB::Storage::DB_VERSION_BTREE)

      pager = TrashPandaDB::Storage::Pager.new(path)
      assert pager.wal.committed.empty?, "setup: nothing committed yet"
      wal_size_before = File.size("#{path}-wal")
      wal_bytes_before = File.read("#{path}-wal")
      # H-11: restamp only after effective version advances (pages rewritten).
      pager.advance_effective_version!(TrashPandaDB::Storage::DB_VERSION)
      pager.checkpoint
      assert_equal TrashPandaDB::Storage::DB_VERSION, header_version(path)
      assert_equal TrashPandaDB::Storage::DB_VERSION, pager.stamped_version
      assert_equal wal_size_before, File.size("#{path}-wal")
      assert_equal wal_bytes_before, File.read("#{path}-wal")
      pager.close
    end
  end

  # A redundant checkpoint (flush_and_checkpoint right after commit, or a
  # second explicit checkpoint) with an empty WAL and a current header is
  # a no-op: it must not rewrite the header or truncate/rewrite the WAL.
  # Observable pin: WAL bytes and main-file bytes are byte-identical
  # across the redundant calls.
  def test_redundant_empty_checkpoint_does_not_rewrite_header_or_wal
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.write_page(1_u32, Bytes.new(PAGE_SIZE, 0xAB_u8))
      pager.commit
      pager.checkpoint
      assert pager.wal.committed.empty?, "setup: first checkpoint merged the WAL"

      wal_bytes = File.read("#{path}-wal")
      header_bytes = File.read(path)
      pager.checkpoint
      pager.checkpoint
      assert_equal wal_bytes, File.read("#{path}-wal")
      assert_equal header_bytes, File.read(path)

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 0xAB_u8, pager2.read_page(1_u32)[0]
      pager2.close
      pager.close
    end
  end

  # Header-only fields set with no page writes (PRAGMA user_version etc.
  # goes through persist_header_versions -> commit of unrelated catalog
  # pages, but a bare pager setter + empty checkpoint must also persist):
  # the empty checkpoint owes a header write for the changed fields.
  def test_empty_checkpoint_persists_header_only_field_changes
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.user_version = -42_i64
      pager.application_id = 1234_i32
      pager.schema_version = 77_i32
      assert pager.wal.committed.empty?, "setup: no page writes"
      pager.checkpoint
      pager.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal(-42_i64, pager2.user_version)
      assert_equal 1234_i32, pager2.application_id
      assert_equal 77_i32, pager2.schema_version
      pager2.close
    end
  end

  # Pager#close tail checkpoint (#21): closing with committed-but-
  # uncheckpointed data must merge it into the main file; closing a
  # second time / after an explicit checkpoint must then be a no-op
  # that leaves a self-contained main file (the VACUUM pattern: close,
  # delete WAL, rename/copy main file).
  def test_close_checkpoints_tail_and_empty_close_leaves_self_contained_file
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.write_page(1_u32, Bytes.new(PAGE_SIZE, 0xCD_u8))
      pager.commit
      refute pager.wal.committed.empty?, "setup: committed frames only in WAL"
      pager.close # tail checkpoint merges them
      File.delete("#{path}-wal")

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 0xCD_u8, pager2.read_page(1_u32)[0]
      pager2.close # empty checkpoint via close: no-op, file still valid
      File.delete("#{path}-wal") rescue nil

      pager3 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 0xCD_u8, pager3.read_page(1_u32)[0]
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

# Pager-level savepoints: WAL snapshots dirty pages, but the pager also owns
# allocator state, so pop must restore page_count/head together (issue #32).
class TrashPandaDBStoragePagerSavepointTest < TPDBTest
  PAGE_SIZE = TrashPandaDB::Storage::PAGE_SIZE

  private def filled(page : UInt8) : Bytes
    Bytes.new(PAGE_SIZE, page)
  end

  def test_pop_savepoint_restores_allocated_page_count
    pager = TrashPandaDB::Storage::Pager.new(nil)
    pager.allocate_page
    pager.commit
    pager.push_savepoint("s")
    pager.allocate_page
    pager.allocate_page
    assert_equal 4_u32, pager.page_count
    pager.pop_savepoint("s")
    assert_equal 2_u32, pager.page_count
    assert_equal 3_u32, pager.allocate_page
  end

  def test_pop_savepoint_restores_free_list_head_and_lifo_reuse
    pager = TrashPandaDB::Storage::Pager.new(nil)
    a = pager.allocate_page
    b = pager.allocate_page
    pager.write_page(a, filled(0xA1_u8))
    pager.write_page(b, filled(0xB2_u8))
    pager.commit
    pager.push_savepoint("s")
    pager.free_page(a)
    pager.free_page(b)
    assert_equal 2_i64, pager.freelist_count
    pager.pop_savepoint("s")
    assert_equal 0_u32, pager.free_list_head
    assert_equal 0_i64, pager.freelist_count
    assert_equal 0xA1_u8, pager.read_page(a)[0]
    assert_equal 0xB2_u8, pager.read_page(b)[0]
    # Freed inside the savepoint, popped back: neither page is handed out.
    refute_equal a, pager.allocate_page
    refute_equal b, pager.allocate_page
  end

  def test_release_savepoint_keeps_allocations_and_frees
    pager = TrashPandaDB::Storage::Pager.new(nil)
    live = pager.allocate_page
    pager.write_page(live, filled(0xCD_u8))
    pager.commit
    pager.push_savepoint("s")
    extra = pager.allocate_page
    pager.free_page(live)
    pager.release_savepoint("s")
    # Release keeps the changes: the freed page is first back out of the list.
    assert_equal live, pager.allocate_page
    assert_equal 0_i64, pager.freelist_count
    refute_equal extra, pager.allocate_page
  end

  def test_nested_savepoints_pop_inner_then_outer
    pager = TrashPandaDB::Storage::Pager.new(nil)
    pager.write_page(1_u32, filled(0x11_u8))
    pager.commit
    pager.push_savepoint("outer")
    pager.write_page(1_u32, filled(0x22_u8))
    inner_page = pager.allocate_page
    pager.write_page(inner_page, filled(0x33_u8))
    pager.push_savepoint("inner")
    pager.write_page(1_u32, filled(0x44_u8))
    pager.free_page(inner_page)

    pager.pop_savepoint("inner")
    assert_equal 0x22_u8, pager.read_page(1_u32)[0]
    assert_equal 0x33_u8, pager.read_page(inner_page)[0]
    pager.pop_savepoint("outer")
    assert_equal 0x11_u8, pager.read_page(1_u32)[0]
    assert_equal 1_u32, pager.page_count
    assert_equal 2_u32, pager.allocate_page
  end

  def test_pop_to_savepoint_discards_later_savepoints_but_keeps_target
    pager = TrashPandaDB::Storage::Pager.new(nil)
    pager.push_savepoint("s1")
    pager.push_savepoint("s2")
    pager.write_page(1_u32, filled(0x99_u8))
    pager.pop_savepoint("s1")
    assert pager.read_page(1_u32).all?(&.zero?)
    # s2 was discarded by the pop to s1; re-popping it is a no-op (as in WAL),
    # and s1 itself stays live for a repeated rollback-to.
    pager.write_page(1_u32, filled(0x88_u8))
    pager.pop_savepoint("s2")
    assert_equal 0x88_u8, pager.read_page(1_u32)[0]
    pager.pop_savepoint("s1")
    assert pager.read_page(1_u32).all?(&.zero?)
  end

  def test_release_outer_savepoint_discards_inner_frames
    pager = TrashPandaDB::Storage::Pager.new(nil)
    pager.write_page(1_u32, filled(0x11_u8))
    pager.push_savepoint("outer")
    pager.write_page(1_u32, filled(0x22_u8))
    pager.push_savepoint("inner")
    pager.write_page(1_u32, filled(0x33_u8))
    pager.release_savepoint("outer")
    pager.pop_savepoint("inner")
    pager.pop_savepoint("outer")
    assert_equal 0x33_u8, pager.read_page(1_u32)[0]
  end

  def test_unknown_savepoint_pop_and_release_are_noops
    pager = TrashPandaDB::Storage::Pager.new(nil)
    pager.write_page(1_u32, filled(0xAB_u8))
    pager.pop_savepoint("nope")
    pager.release_savepoint("nope")
    assert_equal 0xAB_u8, pager.read_page(1_u32)[0]
    assert_equal 1_u32, pager.page_count
    # The DB layer raises on a missing savepoint before reaching the pager;
    # at this layer an unknown name must not disturb allocator state.
    assert_equal 2_u32, pager.allocate_page
  end

  def test_commit_clears_pager_savepoints_so_stale_pop_cannot_resurrect_allocations
    pager = TrashPandaDB::Storage::Pager.new(nil)
    pager.allocate_page
    pager.commit
    pager.push_savepoint("s")
    pager.allocate_page
    pager.commit
    assert_equal 3_u32, pager.page_count
    pager.pop_savepoint("s")
    assert_equal 3_u32, pager.page_count
  end

  def test_rollback_clears_pager_savepoints
    pager = TrashPandaDB::Storage::Pager.new(nil)
    pager.write_page(1_u32, filled(0x11_u8))
    pager.commit
    pager.push_savepoint("s")
    pager.write_page(1_u32, filled(0x22_u8))
    pager.rollback
    pager.pop_savepoint("s")
    assert_equal 0x11_u8, pager.read_page(1_u32)[0]
  end

  def test_duplicate_pager_savepoint_names_shadow_older_state
    pager = TrashPandaDB::Storage::Pager.new(nil)
    pager.push_savepoint("sp")
    pager.allocate_page
    pager.push_savepoint("sp")
    pager.allocate_page
    pager.pop_savepoint("sp")
    assert_equal 2_u32, pager.page_count
    pager.release_savepoint("sp")
    pager.pop_savepoint("sp")
    assert_equal 1_u32, pager.page_count
  end

  def test_savepoint_pop_after_allocate_reuse_of_freed_page_restores_both
    pager = TrashPandaDB::Storage::Pager.new(nil)
    live = pager.allocate_page
    pager.write_page(live, filled(0x5A_u8))
    pager.commit
    pager.push_savepoint("s")
    pager.free_page(live)
    reused = pager.allocate_page
    assert_equal live, reused
    pager.write_page(reused, filled(0x6B_u8))
    pager.pop_savepoint("s")
    assert_equal 0x5A_u8, pager.read_page(live)[0]
    assert_equal 0_u32, pager.free_list_head
  end
end

# Free-list bookkeeping: LIFO order, freelist_count, and chain corruption
# (cycles / out-of-bounds next pointers must not loop or miscount).
class TrashPandaDBStoragePagerFreeListTest < TPDBTest
  PAGE_SIZE = TrashPandaDB::Storage::PAGE_SIZE

  private def filled(page : UInt8) : Bytes
    Bytes.new(PAGE_SIZE, page)
  end

  def test_freelist_count_tracks_frees_and_reuse
    pager = TrashPandaDB::Storage::Pager.new(nil)
    assert_equal 0_i64, pager.freelist_count
    a = pager.allocate_page
    b = pager.allocate_page
    c = pager.allocate_page
    pager.free_page(a)
    assert_equal 1_i64, pager.freelist_count
    pager.free_page(b)
    pager.free_page(c)
    assert_equal 3_i64, pager.freelist_count
    pager.allocate_page
    assert_equal 2_i64, pager.freelist_count
  end

  def test_allocate_page_reuses_freed_pages_in_lifo_order
    pager = TrashPandaDB::Storage::Pager.new(nil)
    a = pager.allocate_page
    b = pager.allocate_page
    c = pager.allocate_page
    pager.free_page(a)
    pager.free_page(b)
    pager.free_page(c)
    pager.commit
    assert_equal c, pager.allocate_page
    assert_equal b, pager.allocate_page
    assert_equal a, pager.allocate_page
    # List drained: next allocation extends the file again.
    before = pager.page_count
    assert_equal before + 1, pager.allocate_page
    assert_equal 0_i64, pager.freelist_count
  end

  def test_free_page_marks_page_with_free_type_and_next_pointer
    pager = TrashPandaDB::Storage::Pager.new(nil)
    a = pager.allocate_page
    b = pager.allocate_page
    pager.free_page(a)
    pager.free_page(b)
    head = pager.read_page(b)
    assert_equal TrashPandaDB::Storage::BTREE_PAGE_FREE, head[0]
    assert_equal a, IO::ByteFormat::LittleEndian.decode(UInt32, head[1, 4])
    tail = pager.read_page(a)
    assert_equal TrashPandaDB::Storage::BTREE_PAGE_FREE, tail[0]
    assert_equal 0_u32, IO::ByteFormat::LittleEndian.decode(UInt32, tail[1, 4])
  end

  def test_freelist_count_returns_minus_one_on_cycle
    pager = TrashPandaDB::Storage::Pager.new(nil)
    a = pager.allocate_page
    b = pager.allocate_page
    pager.free_page(a)
    pager.free_page(b)
    # Corrupt b's next pointer to point back at itself (a cycle).
    page = pager.read_page(b)
    IO::ByteFormat::LittleEndian.encode(b, page[1, 4])
    pager.write_page(b, page)
    assert_equal(-1_i64, pager.freelist_count)
  end

  def test_freelist_count_stops_at_page_count_bound
    pager = TrashPandaDB::Storage::Pager.new(nil)
    a = pager.allocate_page
    pager.free_page(a)
    # Corrupt the chain to jump past page_count: walk must stop, not follow.
    page = pager.read_page(a)
    IO::ByteFormat::LittleEndian.encode(999_u32, page[1, 4])
    pager.write_page(a, page)
    assert_equal 1_i64, pager.freelist_count
  end

  def test_double_free_is_not_guarded_at_pager_layer
    pager = TrashPandaDB::Storage::Pager.new(nil)
    a = pager.allocate_page
    pager.free_page(a)
    # M-13: double free is rejected instead of creating a self-cycle.
    assert_raises_matching(DB::Error, /double free/) { pager.free_page(a) }
    assert_equal a, pager.free_list_head
    assert_equal 1_i64, pager.freelist_count
  end

  def test_release_savepoint_after_free_keeps_page_on_free_list_through_commit_and_reopen
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      live = pager.allocate_page
      pager.write_page(live, filled(0x3C_u8))
      pager.commit
      pager.push_savepoint("s")
      pager.free_page(live)
      pager.release_savepoint("s")
      pager.commit
      pager.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal live, pager2.free_list_head
      assert_equal 1_i64, pager2.freelist_count
      # The freed page's contents are the free-list marker, not stale data.
      assert_equal TrashPandaDB::Storage::BTREE_PAGE_FREE, pager2.read_page(live)[0]
      pager2.close
    end
  end
end

# D-07: a symlinked DB/WAL path is refused before following it, and a
# non-regular file (directory) named like a DB is refused by the fd check.
# The full TOCTOU window in an attacker-writable directory cannot be
# closed with Crystal's File.open (no O_NOFOLLOW); see
# Durability.verify_regular_file for the trust assumption.
class TrashPandaDBStoragePagerSymlinkTest < TPDBTest
  def test_symlinked_db_path_is_refused
    with_tmp_dir do |dir|
      target = File.join(dir, "real.tpdb")
      TrashPandaDB::Storage::Pager.new(target).close
      link = File.join(dir, "link.tpdb")
      File.symlink(target, link)
      assert_raises_matching(DB::Error, /refusing to follow symlink/) do
        TrashPandaDB::Storage::Pager.new(link)
      end
    end
  end

  def test_symlinked_wal_path_is_refused
    with_tmp_dir do |dir|
      target = File.join(dir, "real-wal")
      File.write(target, "x")
      link = File.join(dir, "link-wal")
      File.symlink(target, link)
      assert_raises_matching(DB::Error, /refusing to follow symlink/) do
        TrashPandaDB::Storage::WAL.new(link)
      end
    end
  end

  def test_directory_named_as_db_is_refused_as_non_regular
    with_tmp_dir do |dir|
      sub = File.join(dir, "dbdir.tpdb")
      FileUtils.mkdir_p(sub)
      # File.open("r+b") on a directory raises IO::Error on POSIX before
      # the S_ISREG check; either way it must not be treated as a DB.
      begin
        TrashPandaDB::Storage::Pager.new(sub)
        raise "expected refusal for directory DB path"
      rescue ex : DB::Error
        assert_match(/non-regular/, ex.message)
      rescue ex : IO::Error
        assert ex.message, "directory open refused: #{ex.message}"
      end
    end
  end
end
