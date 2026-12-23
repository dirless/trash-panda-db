require "./spec_helper"

# Pager#cache_size exposes the clean-page cache occupancy so these specs can
# pin the PAGE_CACHE_MAX_PAGES bound without touching pager internals.
class TrashPandaDBStoragePagerCacheBoundTest < TPDBTest
  MAX = TrashPandaDB::Storage::PAGE_CACHE_MAX_PAGES

  private def byte_for(n : Int32) : UInt8
    ((n - 1) % 255 + 1).to_u8
  end

  # Write `count` pages with a per-page marker byte, commit, and checkpoint so
  # their durable home is the main file (the only place clean cache entries
  # may come from).  Returns the pager with an empty cache.
  private def pager_with_pages(path : String, count : Int32) : TrashPandaDB::Storage::Pager
    pager = TrashPandaDB::Storage::Pager.new(path)
    (1..count).each do |n|
      buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0_u8)
      buf[0] = byte_for(n)
      pager.write_page(n.to_u32, buf)
    end
    pager.commit
    pager.checkpoint
    pager
  end

  def test_full_scan_keeps_cache_bounded_and_pages_correct_after_eviction
    with_tmp_path do |path|
      pager = pager_with_pages(path, (MAX + 64).to_i)
      assert pager.cache_size <= MAX

      # Scan every page in order: entries evicted early in the scan must be
      # re-read from disk with their original contents.
      (1..(MAX + 64)).each do |n|
        assert_equal byte_for(n), pager.read_page(n.to_u32)[0], "page #{n}"
        assert pager.cache_size <= MAX
      end
      pager.close
    end
  end

  def test_repeated_scan_reuses_cache_without_growth
    with_tmp_path do |path|
      count = (MAX / 2).to_i
      pager = pager_with_pages(path, count)
      3.times do
        (1..count).each { |n| assert_equal byte_for(n), pager.read_page(n.to_u32)[0] }
      end
      assert_equal count.to_u32, pager.cache_size
      pager.close
    end
  end

  def test_uncommitted_dirty_writes_survive_cache_churn_and_rollback
    with_tmp_path do |path|
      pager = pager_with_pages(path, (MAX + 16).to_i)

      # Uncommitted writes to pages already evicted from the cache...
      dirty_marker = 0xEE_u8
      buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0_u8)
      buf[0] = dirty_marker
      pager.write_page(1_u32, buf)

      # ...must survive eviction pressure from unrelated reads...
      (2..(MAX + 16)).each do |n|
        pager.read_page(n.to_u32)
        assert pager.cache_size <= MAX
      end
      assert_equal dirty_marker, pager.read_page(1_u32)[0]

      # ...while committed readers never see them...
      assert_equal 1_u8, pager.read_page_committed(1_u32)[0]

      # ...and rollback restores the committed contents.
      pager.rollback
      assert_equal 1_u8, pager.read_page(1_u32)[0]
      pager.close
    end
  end

  def test_committed_pages_survive_until_checkpoint_then_read_from_file
    with_tmp_path do |path|
      pager = pager_with_pages(path, (MAX + 16).to_i)

      # Commit without checkpoint is impossible through Pager#commit (it
      # checkpoints file-backed WALs), so go through the WAL directly to hold
      # an uncheckpointed committed version and churn the cache.
      buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0_u8)
      buf[0] = 0x77_u8
      pager.wal.write_page(2_u32, buf)
      pager.wal.commit

      (3..(MAX + 16)).each { |n| pager.read_page(n.to_u32) }
      assert_equal 0x77_u8, pager.read_page(2_u32)[0]
      assert_equal 0x77_u8, pager.read_page_committed(2_u32)[0]

      pager.checkpoint
      assert_equal 0x77_u8, pager.read_page(2_u32)[0]
      assert_equal 0x77_u8, pager.read_page_committed(2_u32)[0]
      pager.close

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 0x77_u8, pager2.read_page(2_u32)[0]
      pager2.close
    end
  end

  def test_checkpoint_promotion_does_not_overflow_cache
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      # Prime the cache with clean pages 1..MAX, checkpointed.
      (1..MAX).each do |n|
        buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0_u8)
        buf[0] = byte_for(n)
        pager.write_page(n.to_u32, buf)
      end
      pager.commit
      pager.checkpoint
      (1..MAX).each { |n| pager.read_page(n.to_u32) }
      assert_equal MAX, pager.cache_size

      # A second, disjoint batch of committed pages checkpointed while the
      # cache is full: promotion must not push past the bound, and both
      # batches must still read back correctly (from cache or file).
      ((MAX + 1)..(MAX + 32)).each do |n|
        buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0_u8)
        buf[0] = 0x42_u8
        pager.write_page(n.to_u32, buf)
      end
      pager.commit
      pager.checkpoint
      assert pager.cache_size <= MAX
      assert_equal 0x42_u8, pager.read_page(MAX + 1_u32)[0]
      assert_equal 1_u8, pager.read_page(1_u32)[0]
      pager.close
    end
  end

  def test_checkpoint_refreshes_cached_page_without_aliasing_wal_bytes
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0_u8)
      buf[0] = 1_u8
      pager.write_page(1_u32, buf)
      pager.commit
      pager.checkpoint
      assert_equal 1_u8, pager.read_page(1_u32)[0]
      assert_equal 1_u32, pager.cache_size

      buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0_u8)
      buf[0] = 2_u8
      pager.wal.write_page(1_u32, buf)
      pager.wal.commit
      wal_bytes = pager.wal.committed[1_u32]
      pager.checkpoint
      assert_equal 2_u8, pager.read_page(1_u32)[0]

      wal_bytes[0] = 3_u8
      assert_equal 2_u8, pager.read_page(1_u32)[0]
      pager.close
    end
  end

  def test_in_memory_mode_never_populates_evictable_cache_and_data_survives
    pager = TrashPandaDB::Storage::Pager.new(nil)
    count = (MAX + 16).to_i
    (1..count).each do |n|
      buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0_u8)
      buf[0] = byte_for(n)
      pager.write_page(n.to_u32, buf)
    end
    pager.commit
    # In-memory checkpoint must not move committed pages into the bounded
    # cache (where eviction would lose them) nor drop them.
    pager.checkpoint
    assert_equal 0_u32, pager.cache_size

    (1..count).each do |n|
      assert_equal byte_for(n), pager.read_page(n.to_u32)[0], "page #{n}"
      assert_equal 0_u32, pager.cache_size
    end

    # Uncommitted in-memory writes likewise survive and roll back cleanly.
    buf = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE, 0_u8)
    buf[0] = 0x99_u8
    pager.write_page(1_u32, buf)
    (2..count).each { |n| pager.read_page(n.to_u32) }
    assert_equal 0x99_u8, pager.read_page(1_u32)[0]
    pager.rollback
    assert_equal 1_u8, pager.read_page(1_u32)[0]
    pager.close
  end
end
