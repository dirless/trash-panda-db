require "../spec_helper"

include TrashPandaDB::Storage

private def fresh_leaf : Bytes
  page = Bytes.new(PAGE_SIZE.to_i)
  PageLayout.init_leaf(page)
  page
end

class TrashPandaDBStoragePageLayoutNeedsOverflowTest < TPDBTest
  # Usable leaf space for one cell on an empty page: 4096 - 16 (header) - 2
  # (cell pointer) = 4078. Inline cells are capped at a third of that, and
  # the cap applies to the whole footprint: 2 (pointer) + 6 (cell header) +
  # key + value. So overflow trips exactly when key + value exceeds
  # 4078/3 - 8 = 1359 - 8 = 1351 bytes.
  def test_boundary_is_key_plus_value_against_usable_third
    usable_third = (PAGE_SIZE.to_i - LEAF_HEADER_SIZE.to_i - CELL_PTR_SIZE.to_i) // 3
    assert_equal 1359, usable_third
    refute PageLayout.needs_overflow?(Bytes.new(8), Bytes.new(1343))
    assert PageLayout.needs_overflow?(Bytes.new(8), Bytes.new(1344))
  end

  def test_long_key_counts_toward_the_cap_not_just_the_value
    # A 1351-byte key with an empty value is the largest inline cell; one
    # more key byte (or any value byte on top) must overflow even though
    # the value alone is far below the old value-only bound.
    refute PageLayout.needs_overflow?(Bytes.new(1351), Bytes.new(0))
    assert PageLayout.needs_overflow?(Bytes.new(1352), Bytes.new(0))
    assert PageLayout.needs_overflow?(Bytes.new(1351), Bytes.new(1))
    assert PageLayout.needs_overflow?(Bytes.new(2000), Bytes.new(100))
  end

  def test_near_max_value_with_a_long_key_overflows
    # Regression for the old value-size-only check: 1250-byte value under a
    # short key was inline, but the same value under a 200-byte key exceeds
    # the usable/3 footprint cap once key and overhead are counted.
    refute PageLayout.needs_overflow?(Bytes.new(8), Bytes.new(1250))
    assert PageLayout.needs_overflow?(Bytes.new(200), Bytes.new(1250))
    assert PageLayout.needs_overflow?(Bytes.new(3000), Bytes.new(1000))
  end
end

class TrashPandaDBStoragePageLayoutLeafRemoveAtTest < TPDBTest
  def test_resets_free_end_to_page_size_when_the_last_cell_is_removed
    page = fresh_leaf
    key  = "hello".to_slice
    val  = Bytes.new(50)
    cs   = PageLayout.leaf_cell_byte_size(key, val)
    fe   = PAGE_SIZE.to_i - cs
    PageLayout.write_leaf_cell(page, fe, key, val)
    PageLayout.set_cell_ptr(page, 0, fe.to_u16)
    PageLayout.leaf_set_cell_count(page, 1_u16)
    PageLayout.leaf_set_free_end(page, fe.to_u16)

    PageLayout.leaf_remove_at(page, 0)

    assert_equal 0_u16, PageLayout.leaf_cell_count(page)
    assert_equal PAGE_SIZE.to_u16, PageLayout.leaf_free_end(page)
    assert PageLayout.leaf_has_room?(page, cs)
  end

  def test_repacks_remaining_cell_to_the_end_and_reports_correct_free_end
    page  = fresh_leaf
    key_a = "aaa".to_slice
    key_b = "bbb".to_slice
    val   = Bytes.new(50, 0xAB_u8)
    cs_a  = PageLayout.leaf_cell_byte_size(key_a, val)
    cs_b  = PageLayout.leaf_cell_byte_size(key_b, val)

    # Pack two cells from the end: a at top, b below it.
    fe_a = PAGE_SIZE.to_i - cs_a
    PageLayout.write_leaf_cell(page, fe_a, key_a, val)
    fe_b = fe_a - cs_b
    PageLayout.write_leaf_cell(page, fe_b, key_b, val)
    PageLayout.set_cell_ptr(page, 0, fe_a.to_u16)
    PageLayout.set_cell_ptr(page, 1, fe_b.to_u16)
    PageLayout.leaf_set_cell_count(page, 2_u16)
    PageLayout.leaf_set_free_end(page, fe_b.to_u16)

    # Remove cell a (index 0). b must survive, repacked flush to the end.
    PageLayout.leaf_remove_at(page, 0)

    assert_equal 1_u16, PageLayout.leaf_cell_count(page)
    assert_equal (PAGE_SIZE.to_i - cs_b).to_u16, PageLayout.leaf_free_end(page)
    k, v = PageLayout.read_leaf_cell(page, PageLayout.cell_ptr(page, 0).to_i)
    assert_equal key_b.to_a, k.to_a
    assert_equal val.to_a, v.to_a
  end

  def test_allows_immediate_re_insert_after_removing_all_cells_from_a_full_page
    page  = fresh_leaf
    key   = "k".to_slice
    val   = Bytes.new(80)
    cs    = PageLayout.leaf_cell_byte_size(key, val)
    count = 0
    fe    = PAGE_SIZE.to_i

    # Fill the page to capacity.
    while PageLayout.leaf_has_room?(page, cs)
      fe -= cs
      PageLayout.write_leaf_cell(page, fe, key, val)
      PageLayout.set_cell_ptr(page, count, fe.to_u16)
      PageLayout.leaf_set_cell_count(page, (count + 1).to_u16)
      PageLayout.leaf_set_free_end(page, fe.to_u16)
      count += 1
    end
    refute PageLayout.leaf_has_room?(page, cs)

    # Remove every cell.
    count.times { PageLayout.leaf_remove_at(page, 0) }

    assert_equal 0_u16, PageLayout.leaf_cell_count(page)
    # Must report room again — regression for the page-bloat bug.
    assert PageLayout.leaf_has_room?(page, cs)
  end
end


class TrashPandaDBStoragePageLayoutBoundsTest < TPDBTest
  def test_corrupt_cell_reads_raise_db_error_not_index_error
    page = Bytes.new(PAGE_SIZE.to_i)
    assert_raises_matching(DB::Error, /corrupt btree page/) do
      PageLayout.read_leaf_cell(page, PAGE_SIZE.to_i - 2)
    end
    assert_raises_matching(DB::Error, /corrupt btree page/) do
      PageLayout.read_internal_cell(page, PAGE_SIZE.to_i - 1)
    end
    assert_raises_matching(DB::Error, /corrupt btree page/) do
      PageLayout.cell_ptr(page, 5000)
    end
    # A cell header claiming a huge key that runs off the page is corrupt.
    off = 100
    IO::ByteFormat::LittleEndian.encode(UInt16::MAX, page[off, 2])
    IO::ByteFormat::LittleEndian.encode(4_u32, page[off + 2, 4])
    assert_raises_matching(DB::Error, /corrupt btree page/) do
      PageLayout.read_leaf_cell(page, off)
    end
  end
end
