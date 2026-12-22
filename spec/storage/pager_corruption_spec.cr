require "./spec_helper"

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
  def test_page_starting_exactly_at_eof_reads_as_zeros
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)
      fill_pages(pager, 4_u32)
      pager.close

      File.open(path, "r+b") { |f| f.truncate(HDR + 2 * PAGE_SIZE) }

      pager2 = TrashPandaDB::Storage::Pager.new(path)
      assert_equal 4_u32, pager2.page_count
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
end
