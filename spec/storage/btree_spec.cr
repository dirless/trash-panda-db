require "../spec_helper"

def make_pager
  TrashPandaDB::Storage::Pager.new(nil)  # in-memory
end

# Pager that can be armed to fail page writes / allocations, used to inject
# failures into the middle of BTree#update (issue #20). When armed, the
# Nth write_page / allocate_page after arming raises, simulating e.g. a
# disk-full error while the new overflow chain is being written.
class FailingPager < TrashPandaDB::Storage::Pager
  property fail_on_write : Int32?   # countdown to failing write; nil = disarmed
  property fail_on_allocate : Int32?

  def write_page(page_no : UInt32, data : Bytes) : Nil
    if (n = @fail_on_write) && n <= 1
      raise IO::Error.new("injected write failure")
    end
    @fail_on_write = n - 1 if n
    super
  end

  def allocate_page : UInt32
    if (n = @fail_on_allocate) && n <= 1
      raise IO::Error.new("injected allocate failure")
    end
    @fail_on_allocate = n - 1 if n
    super
  end
end

class TrashPandaDBStorageBTreeTest < TPDBTest
  def test_inserts_and_searches_single_entry
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = Bytes[1, 2, 3]
    val = Bytes[9, 8, 7]
    tree.insert(key, val)
    assert_equal val.to_a, tree.search(key).not_nil!.to_a
  end

  def test_returns_nil_for_missing_key
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    assert_nil tree.search(Bytes[1])
  end

  def test_scans_entries_in_key_order
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    100.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes[i.to_u8]) }
    keys = [] of Int64
    tree.scan { |k, _| keys << codec.decode_key(k) }
    assert_equal (0...100).map(&.to_i64), keys
  end

  def test_deletes_entries
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    tree.insert(codec.encode_key(1_i64), Bytes[1])
    tree.insert(codec.encode_key(2_i64), Bytes[2])
    tree.delete(codec.encode_key(1_i64))
    assert_nil tree.search(codec.encode_key(1_i64))
    refute_nil tree.search(codec.encode_key(2_i64))
  end

  def test_handles_insertions_that_cause_leaf_splits
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    # 500 entries of 100 bytes each should force multiple splits
    500.times do |i|
      val = Bytes.new(100, (i % 256).to_u8)
      tree.insert(codec.encode_key(i.to_i64), val)
    end
    count = 0
    tree.scan { |_, _| count += 1 }
    assert_equal 500, count
    # Verify a sample
    assert_equal (250 % 256).to_u8, tree.search(codec.encode_key(250_i64)).not_nil![0]
  end

  def test_updates_an_entry
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    tree.insert(codec.encode_key(1_i64), Bytes[1])
    tree.update(codec.encode_key(1_i64), Bytes[42])
    assert_equal 42_u8, tree.search(codec.encode_key(1_i64)).not_nil![0]
  end

  def test_raises_duplicatekeyerror_on_duplicate_insert
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    tree.insert(codec.encode_key(1_i64), Bytes[1])
    assert_raises(TrashPandaDB::Storage::DuplicateKeyError) do
      tree.insert(codec.encode_key(1_i64), Bytes[2])
    end
    # Original value must still be intact
    assert_equal 1_u8, tree.search(codec.encode_key(1_i64)).not_nil![0]
  end

  def test_stores_and_retrieves_a_value_larger_than_one_page_single_overflow_page
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "big_key".to_slice
    # PAGE_SIZE - 8 bytes: exactly fills one overflow page
    val = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i - 8, 0xAB_u8)
    tree.insert(key, val)
    result = tree.search(key).not_nil!
    assert_equal val.size, result.size
    assert_equal val, result
  end

  def test_stores_and_retrieves_a_value_spanning_multiple_overflow_pages
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "huge_key".to_slice
    # ~3× page size — forces a 4-page overflow chain
    val = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 3, 0xCD_u8)
    tree.insert(key, val)
    result = tree.search(key).not_nil!
    assert_equal val.size, result.size
    assert_equal val, result
  end

  def test_includes_overflow_values_in_scan
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    small_val = Bytes[1, 2, 3]
    large_val = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0xEF_u8)
    tree.insert(codec.encode_key(1_i64), small_val)
    tree.insert(codec.encode_key(2_i64), large_val)
    seen = {} of Int64 => Bytes
    tree.scan { |k, v| seen[codec.decode_key(k)] = v }
    assert_equal 2, seen.size
    assert_equal small_val, seen[1_i64]
    assert_equal large_val, seen[2_i64]
  end

  def test_deletes_a_key_with_an_overflow_value
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "del_overflow".to_slice
    val = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x11_u8)
    tree.insert(key, val)
    tree.delete(key)
    assert_nil tree.search(key)
  end

  def test_updates_a_key_with_an_overflow_value_old_chain_freed_new_value_readable
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "upd_overflow".to_slice
    val1 = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x22_u8)
    val2 = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x33_u8)
    tree.insert(key, val1)
    tree.update(key, val2)
    result = tree.search(key).not_nil!
    assert_equal val2, result
  end

  # Issue #20: update must be a single leaf-cell replacement. If writing the
  # new overflow chain fails, the old row (and its overflow chain) must be
  # intact -- the historical delete+insert left the row deleted and freed.
  def test_failed_update_preserves_row_when_new_overflow_allocation_fails
    pager = FailingPager.new(nil)
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "upd_fail_alloc".to_slice
    val1 = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x44_u8)
    tree.insert(key, val1)
    pager.commit

    pager.fail_on_allocate = 1
    val2 = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x55_u8)
    assert_raises(IO::Error) { tree.update(key, val2) }
    pager.fail_on_allocate = nil
    pager.rollback

    assert_equal val1, tree.search(key).not_nil!
  end

  def test_failed_update_preserves_row_when_new_overflow_write_fails
    pager = FailingPager.new(nil)
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "upd_fail_write".to_slice
    val1 = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x66_u8)
    tree.insert(key, val1)
    pager.commit

    pager.fail_on_write = 2
    val2 = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x77_u8)
    assert_raises(IO::Error) { tree.update(key, val2) }
    pager.fail_on_write = nil
    pager.rollback

    assert_equal val1, tree.search(key).not_nil!
  end

  def test_failed_inline_update_preserves_row_when_leaf_write_fails
    pager = FailingPager.new(nil)
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    key = codec.encode_key(7_i64)
    tree.insert(key, Bytes[1, 2, 3])
    pager.commit

    pager.fail_on_write = 1
    assert_raises(IO::Error) { tree.update(key, Bytes[9, 9, 9]) }
    pager.fail_on_write = nil
    pager.rollback

    assert_equal Bytes[1, 2, 3], tree.search(key).not_nil!
  end

  def test_update_absent_key_inserts
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "absent".to_slice
    tree.update(key, Bytes[5])
    assert_equal Bytes[5], tree.search(key).not_nil!
  end

  def test_update_shrinks_overflow_value_to_inline_and_grows_inline_to_overflow
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "shrink_grow".to_slice
    big = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x88_u8)
    small = Bytes[1, 2, 3]
    tree.insert(key, big)
    tree.update(key, small)
    assert_equal small, tree.search(key).not_nil!
    tree.update(key, big)
    assert_equal big, tree.search(key).not_nil!
    tree.update(key, small)
    assert_equal small, tree.search(key).not_nil!
  end

  # A failed update must not free the old overflow chain: its pages must not
  # be reused by a later allocation in the same (rolled-back) statement.
  def test_failed_update_does_not_free_old_overflow_chain
    pager = FailingPager.new(nil)
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    key = codec.encode_key(1_i64)
    val1 = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x99_u8)
    tree.insert(key, val1)
    pager.commit
    pc = pager.page_count

    pager.fail_on_write = 3
    val2 = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 3, 0xAA_u8)
    assert_raises(IO::Error) { tree.update(key, val2) }
    pager.fail_on_write = nil
    pager.rollback

    assert_equal val1, tree.search(key).not_nil!
    # Old chain still reachable and file did not grow from the failed update
    # once rolled back.
    assert_equal pc, pager.page_count
  end

  def test_handles_a_leaf_split_where_the_new_cell_is_an_overflow_cell
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    # Fill the leaf with small values first
    n = (TrashPandaDB::Storage::PAGE_SIZE.to_i // 20)
    n.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes.new(10, (i % 256).to_u8)) }
    # Now insert a large value that forces an overflow + split
    large_val = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x55_u8)
    tree.insert(codec.encode_key(9999_i64), large_val)
    assert_equal large_val, tree.search(codec.encode_key(9999_i64)).not_nil!
    # All small values still readable
    n.times { |i| refute_nil tree.search(codec.encode_key(i.to_i64)) }
  end

  def test_page_count_does_not_grow_on_repeated_delete_all_re_insert_cycles
    pager = make_pager
    root  = TrashPandaDB::Storage::BTree.create(pager)
    tree  = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec

    # 60 entries at 80 bytes each spans several leaf pages.
    n = 60
    n.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes.new(80, (i % 256).to_u8)) }
    pager.commit

    # One warmup cycle so freed pages reach the freelist.
    n.times { |i| tree.delete(codec.encode_key(i.to_i64)) }
    n.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes.new(80, (i % 256).to_u8)) }
    pager.commit
    stable = pager.page_count

    # Subsequent cycles must reuse freelist pages, not extend the file.
    3.times do
      n.times { |i| tree.delete(codec.encode_key(i.to_i64)) }
      n.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes.new(80, (i % 256).to_u8)) }
      pager.commit
      assert_equal stable, pager.page_count
    end

    # Data must still be correct after all cycles.
    found = [] of Int64
    tree.scan { |k, _| found << codec.decode_key(k) }
    assert_equal (0...n).map(&.to_i64), found
  end

  def test_leaf_split_with_near_page_max_value_loses_no_cells
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    100.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes[1_u8]) }
    big = Bytes.new(4000, 0xAB_u8)
    tree.insert(codec.encode_key(9999_i64), big)
    assert_equal big, tree.search(codec.encode_key(9999_i64)).not_nil!
    100.times { |i| refute_nil tree.search(codec.encode_key(i.to_i64)) }
    count = 0
    tree.scan { |_, _| count += 1 }
    assert_equal 101, count
  end

  # Issue #30: a corrupt overflow chain must raise DB::Error instead of
  # looping forever (cycle) or reading a foreign page as overflow data.
  def test_corrupt_overflow_cycle_raises_on_search
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "cycle_key".to_slice
    val = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x5A_u8)
    tree.insert(key, val)
    # Point the last overflow page back at itself to form a cycle.
    leaf = pager.read_page(root)
    offset = TrashPandaDB::Storage::PageLayout.cell_ptr(leaf, 0).to_i
    first = TrashPandaDB::Storage::PageLayout.leaf_cell_overflow_page_no(leaf, offset)
    last = first
    loop do
      pg = pager.read_page(last)
      nxt = TrashPandaDB::Storage::PageLayout.overflow_next(pg)
      break if nxt == 0
      last = nxt
    end
    pg = pager.read_page(last)
    TrashPandaDB::Storage::PageLayout.overflow_set_next(pg, last)
    pager.write_page(last, pg)
    assert_raises_matching(DB::Error, /corrupt overflow chain.*cycle/) { tree.search(key) }
  end

  def test_corrupt_overflow_cycle_raises_on_delete_without_freeing
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "cycle_del".to_slice
    val = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x6B_u8)
    tree.insert(key, val)
    leaf = pager.read_page(root)
    offset = TrashPandaDB::Storage::PageLayout.cell_ptr(leaf, 0).to_i
    first = TrashPandaDB::Storage::PageLayout.leaf_cell_overflow_page_no(leaf, offset)
    pg = pager.read_page(first)
    TrashPandaDB::Storage::PageLayout.overflow_set_next(pg, first)
    pager.write_page(first, pg)
    assert_raises_matching(DB::Error, /corrupt overflow chain.*cycle/) { tree.delete(key) }
    assert_equal 0_u32, pager.free_list_head
  end

  def test_corrupt_overflow_wrong_page_type_raises_on_search
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "type_key".to_slice
    val = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x7C_u8)
    tree.insert(key, val)
    leaf = pager.read_page(root)
    offset = TrashPandaDB::Storage::PageLayout.cell_ptr(leaf, 0).to_i
    first = TrashPandaDB::Storage::PageLayout.leaf_cell_overflow_page_no(leaf, offset)
    pg = pager.read_page(first)
    pg[0] = TrashPandaDB::Storage::BTREE_PAGE_LEAF
    pager.write_page(first, pg)
    assert_raises_matching(DB::Error, /corrupt overflow chain.*expected overflow/) { tree.search(key) }
  end

  def test_corrupt_overflow_out_of_bounds_raises_on_search
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "oob_key".to_slice
    val = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x8D_u8)
    tree.insert(key, val)
    leaf = pager.read_page(root)
    offset = TrashPandaDB::Storage::PageLayout.cell_ptr(leaf, 0).to_i
    first = TrashPandaDB::Storage::PageLayout.leaf_cell_overflow_page_no(leaf, offset)
    pg = pager.read_page(first)
    TrashPandaDB::Storage::PageLayout.overflow_set_next(pg, pager.page_count + 100)
    pager.write_page(first, pg)
    assert_raises_matching(DB::Error, /corrupt overflow chain.*page_count/) { tree.search(key) }
  end

  # D-06: a chain shorter than the claimed actual_size must be rejected by
  # the counting pass (before any actual_size allocation) as truncated,
  # and a chain longer than pages_needed is corrupt.
  def test_corrupt_overflow_truncated_chain_raises_on_search
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "trunc_key".to_slice
    val = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x5B_u8)
    tree.insert(key, val)
    leaf = pager.read_page(root)
    offset = TrashPandaDB::Storage::PageLayout.cell_ptr(leaf, 0).to_i
    first = TrashPandaDB::Storage::PageLayout.leaf_cell_overflow_page_no(leaf, offset)
    pg = pager.read_page(first)
    TrashPandaDB::Storage::PageLayout.overflow_set_next(pg, 0_u32)
    pager.write_page(first, pg)
    assert_raises_matching(DB::Error, /corrupt overflow chain.*truncated/) { tree.search(key) }
  end

  def test_corrupt_overflow_overlong_chain_raises_on_search
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    key = "long_key".to_slice
    val = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x5C_u8)
    tree.insert(key, val)
    # Append a fresh overflow page to the tail: one page too many.
    leaf = pager.read_page(root)
    offset = TrashPandaDB::Storage::PageLayout.cell_ptr(leaf, 0).to_i
    first = TrashPandaDB::Storage::PageLayout.leaf_cell_overflow_page_no(leaf, offset)
    last = first
    loop do
      pg = pager.read_page(last)
      nxt = TrashPandaDB::Storage::PageLayout.overflow_next(pg)
      break if nxt == 0
      last = nxt
    end
    extra = pager.allocate_page
    extra_page = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i, 0_u8)
    TrashPandaDB::Storage::PageLayout.init_overflow(extra_page, 0_u32)
    pager.write_page(extra, extra_page)
    tail = pager.read_page(last)
    TrashPandaDB::Storage::PageLayout.overflow_set_next(tail, extra)
    pager.write_page(last, tail)
    assert_raises_matching(DB::Error, /corrupt overflow chain.*pages for size/) { tree.search(key) }
  end

  def test_long_key_with_large_value_round_trips_through_overflow
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    # Key + value footprint is over the usable/3 cap only when the key is
    # counted: the 1250-byte value alone stayed inline under a short key.
    key = Bytes.new(200, 0x6B_u8)
    val = Bytes.new(1250, 0xAB_u8)
    tree.insert(key, val)
    assert_equal val, tree.search(key).not_nil!
  end

  def test_many_long_keys_with_moderate_values_survive_splits
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    # Near-max-size keys (MAX_KEY_SIZE is 1347) with 500-byte values: each
    # cell overflows by key+value footprint, so leaves hold only a few cells
    # and every insert exercises split + internal promotion of a long key.
    make_key = ->(i : Int32) do
      k = Bytes.new(1200, 0x61_u8)
      k[1198] = (i >> 8).to_u8
      k[1199] = (i & 0xFF).to_u8
      k
    end
    20.times { |i| tree.insert(make_key.call(i), Bytes.new(500, 0x62_u8)) }
    20.times do |i|
      got = tree.search(make_key.call(i))
      assert_equal 500, got.not_nil!.size
    end
    count = 0
    tree.scan { |_, _| count += 1 }
    assert_equal 20, count
  end

  def test_mixes_inline_and_overflow_values_on_the_same_leaf
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    small = Bytes[9, 9, 9]
    large = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x77_u8)
    tree.insert(codec.encode_key(1_i64), small)
    tree.insert(codec.encode_key(2_i64), large)
    tree.insert(codec.encode_key(3_i64), small)
    assert_equal small, tree.search(codec.encode_key(1_i64)).not_nil!
    assert_equal large, tree.search(codec.encode_key(2_i64)).not_nil!
    assert_equal small, tree.search(codec.encode_key(3_i64)).not_nil!
  end

  def test_scan_from_yields_exact_start_key_inclusive
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    5.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes[i.to_u8]) }
    keys = [] of Int64
    tree.scan_from(codec.encode_key(2_i64)) { |k, _| keys << codec.decode_key(k) }
    assert_equal [2_i64, 3, 4], keys
  end

  def test_scan_from_between_keys_starts_at_next_key
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    [0_i64, 10_i64, 20_i64].each { |i| tree.insert(codec.encode_key(i), Bytes[1]) }
    keys = [] of Int64
    tree.scan_from(codec.encode_key(3_i64)) { |k, _| keys << codec.decode_key(k) }
    assert_equal [10_i64, 20], keys
  end

  def test_scan_from_before_first_and_after_last
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    3.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes[i.to_u8]) }
    keys = [] of Int64
    tree.scan_from(codec.encode_key(-100_i64)) { |k, _| keys << codec.decode_key(k) }
    assert_equal [0_i64, 1, 2], keys
    keys.clear
    tree.scan_from(codec.encode_key(100_i64)) { |k, _| keys << codec.decode_key(k) }
    assert keys.empty?
  end

  def test_scan_from_empty_tree_yields_nothing
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    count = 0
    tree.scan_from(codec.encode_key(0_i64)) { |_, _| count += 1 }
    assert_equal 0, count
  end

  def test_scan_from_across_splits_and_overflow_values
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    big = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i * 2, 0x5C_u8)
    200.times do |i|
      val = i == 150 ? big : Bytes.new(100, (i % 256).to_u8)
      tree.insert(codec.encode_key(i.to_i64), val)
    end
    keys = [] of Int64
    vals = Hash(Int64, Bytes).new
    tree.scan_from(codec.encode_key(120_i64)) do |k, v|
      id = codec.decode_key(k)
      keys << id
      vals[id] = v
    end
    assert_equal (120...200).map(&.to_i64), keys
    assert_equal big, vals[150]
  end

  def test_scan_from_prefix_range_excludes_other_prefixes
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    # Index-style keys: prefix("a") + rowid, prefix("b") + rowid.
    {"a", "b"}.each do |p|
      3.times do |i|
        key = codec.encode_index_key(p.as(TrashPandaDB::SQL::Value), i.to_i64)
        tree.insert(key, Bytes[i.to_u8])
      end
    end
    rows = [] of Int64
    prefix_a = codec.encode_index_prefix("a".as(TrashPandaDB::SQL::Value))
    tree.scan_from(prefix_a) do |k, _|
      break unless k[0, prefix_a.size].to_a == prefix_a.to_a
      rows << codec.decode_index_rowid(k)
    end
    assert_equal [0_i64, 1, 2], rows
  end

  # Issue #37: find_child (exercised via search/update/delete/scan_from)
  # must pick the correct child across deep trees, including keys equal
  # to internal separators, keys before the first separator, and keys
  # past the last separator (rightmost-child fallback).
  def test_find_child_binary_search_across_splits
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    # 2000 entries forces several internal levels with many separators.
    n = 2000
    n.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes.new(10, (i % 251).to_u8)) }
    refute_equal TrashPandaDB::Storage::BTREE_PAGE_LEAF, pager.read_page(tree.root_page)[0]
    # Every present key must be found (routes through find_child whichever
    # separator range it falls in, including keys equal to separators).
    n.times { |i| assert_equal (i % 251).to_u8, tree.search(codec.encode_key(i.to_i64)).not_nil![0] }
    # Absent keys below, between, and above all separators route correctly
    # and report missing (not a wrong leaf's value).
    assert_nil tree.search(codec.encode_key(-1_i64))
    assert_nil tree.search(codec.encode_key(n.to_i64))
    # First key greater than a separator may be a missing key whose
    # encoded form sorts just after a present key; scan_from must still
    # resume at the right leaf.
    keys = [] of Int64
    tree.scan_from(codec.encode_key(1999_i64)) { |k, _| keys << codec.decode_key(k) }
    assert_equal [1999_i64], keys
    # update/delete also descend via find_child.
    tree.update(codec.encode_key(1234_i64), Bytes[99_u8])
    assert_equal 99_u8, tree.search(codec.encode_key(1234_i64)).not_nil![0]
    tree.delete(codec.encode_key(1234_i64))
    assert_nil tree.search(codec.encode_key(1234_i64))
  end

  def test_find_child_with_even_spaced_and_boundary_keys
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    # Insert in reverse order so new keys land at the left of separators.
    500.downto(0) { |i| tree.insert(codec.encode_key(i.to_i64), Bytes[(i % 256).to_u8]) }
    501.times { |i| assert_equal (i % 256).to_u8, tree.search(codec.encode_key(i.to_i64)).not_nil![0] }
    assert_nil tree.search(codec.encode_key(501_i64))
    assert_nil tree.search(codec.encode_key(-5_i64))
  end

  # Issue #42: deleting every key must leave an empty, still-searchable
  # and still-scannable tree (never pointing at a freed page), and the
  # tree must accept inserts again afterwards.
  def test_delete_all_leaves_tree_empty_and_searchable
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    # Enough entries to force internal levels, so delete-all collapses
    # internal roots on the way down.
    n = 500
    n.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes.new(30, (i % 256).to_u8)) }
    refute_equal TrashPandaDB::Storage::BTREE_PAGE_LEAF, pager.read_page(tree.root_page)[0]

    n.times { |i| tree.delete(codec.encode_key(i.to_i64)) }

    n.times { |i| assert_nil tree.search(codec.encode_key(i.to_i64)) }
    count = 0
    tree.scan { |_, _| count += 1 }
    assert_equal 0, count
    keys = [] of Int64
    tree.scan_from(codec.encode_key(0_i64)) { |k, _| keys << codec.decode_key(k) }
    assert keys.empty?
    root_page = pager.read_page(tree.root_page)
    assert_equal TrashPandaDB::Storage::BTREE_PAGE_LEAF, root_page[0]
    assert_equal 0_u16, TrashPandaDB::Storage::PageLayout.leaf_cell_count(root_page)

    tree.insert(codec.encode_key(42_i64), Bytes[7])
    assert_equal Bytes[7], tree.search(codec.encode_key(42_i64)).not_nil!
  end

  # Issue #42: delete-all of a single-leaf tree (root-leaf case) keeps
  # the root page and stays searchable.
  def test_delete_all_from_single_leaf_keeps_root_page
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    3.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes[i.to_u8]) }
    assert_equal TrashPandaDB::Storage::BTREE_PAGE_LEAF, pager.read_page(tree.root_page)[0]
    3.times { |i| tree.delete(codec.encode_key(i.to_i64)) }
    assert_equal root, tree.root_page
    assert_equal TrashPandaDB::Storage::BTREE_PAGE_LEAF, pager.read_page(tree.root_page)[0]
    3.times { |i| assert_nil tree.search(codec.encode_key(i.to_i64)) }
    tree.insert(codec.encode_key(9_i64), Bytes[9])
    assert_equal Bytes[9], tree.search(codec.encode_key(9_i64)).not_nil!
  end

  # Issue #42: deleting the keys of whole leaves returns their pages
  # (and any collapsed internal pages) to the pager free list, and
  # re-inserting reuses them instead of growing the file.
  def test_deletes_free_pages_and_reinsert_reuses_them
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    n = 500
    n.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes.new(30, (i % 256).to_u8)) }
    pager.commit
    full_page_count = pager.page_count
    assert_equal 0_u32, pager.free_list_head

    n.times { |i| tree.delete(codec.encode_key(i.to_i64)) }
    pager.commit
    refute_equal 0_u32, pager.free_list_head
    # Every page except the fresh empty root leaf is back on the free
    # list (page 1 is the catalog page).
    free_count = 0
    no = pager.free_list_head
    while no != 0
      free_count += 1
      no = IO::ByteFormat::LittleEndian.decode(UInt32, pager.read_page(no)[1, 4])
    end
    assert_equal full_page_count - 2, free_count.to_u32

    n.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes.new(30, (i % 256).to_u8)) }
    pager.commit
    assert_equal full_page_count, pager.page_count
  end

  # Issue #42: emptying a middle leaf splices it out of the sibling
  # chain in both directions, and scan/search/update keep working
  # across the seam and at the freed leaf's old key range.
  def test_empty_leaf_is_unlinked_from_sibling_chain
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    n = 300
    n.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes.new(50, (i % 256).to_u8)) }
    # Find the leaf holding the middle key and delete its whole range.
    mid_leaf = nil.as(UInt32?)
    no = tree.root_page
    # Walk the sibling chain from the leftmost leaf to collect leaves.
    leaves = [] of UInt32
    tree.scan { |_, _| break }
    # leftmost_leaf is private; restart the walk from the root's leftmost
    # descendant by scanning keys per leaf through the public API is
    # overkill, so instead record the leaf page numbers via the chain
    # starting at the first leaf found by descending manually.
    page = pager.read_page(tree.root_page)
    while page[0] == TrashPandaDB::Storage::BTREE_PAGE_INTERNAL
      cc = TrashPandaDB::Storage::PageLayout.internal_cell_count(page).to_i
      no = if cc == 0
             TrashPandaDB::Storage::PageLayout.internal_rightmost(page)
           else
             l, _ = TrashPandaDB::Storage::PageLayout.read_internal_cell(page, TrashPandaDB::Storage::PageLayout.cell_ptr(page, 0).to_i)
             l
           end
      page = pager.read_page(no)
    end
    while no != 0
      leaves << no
      no = TrashPandaDB::Storage::PageLayout.leaf_next(page)
      page = pager.read_page(no) if no != 0
    end
    refute leaves.empty?
    mid_idx = leaves.size // 2
    mid_leaf = leaves[mid_idx]
    mid_prev = TrashPandaDB::Storage::PageLayout.leaf_prev(pager.read_page(mid_leaf))
    mid_next = TrashPandaDB::Storage::PageLayout.leaf_next(pager.read_page(mid_leaf))
    refute_equal 0_u32, mid_prev
    refute_equal 0_u32, mid_next
    # Delete every key in the middle leaf.
    keys_to_delete = [] of Int64
    leaf_page = pager.read_page(mid_leaf)
    TrashPandaDB::Storage::PageLayout.leaf_cell_count(leaf_page).to_i.times do |i|
      off = TrashPandaDB::Storage::PageLayout.cell_ptr(leaf_page, i).to_i
      k, _ = TrashPandaDB::Storage::PageLayout.read_leaf_cell(leaf_page, off)
      keys_to_delete << codec.decode_key(k)
    end
    refute keys_to_delete.empty?
    keys_to_delete.each { |k| tree.delete(codec.encode_key(k)) }

    # The middle leaf is freed and unlinked: neighbours point at each
    # other, and the freed page is on the free list.
    assert_equal TrashPandaDB::Storage::BTREE_PAGE_FREE, pager.read_page(mid_leaf)[0]
    assert_equal mid_next, TrashPandaDB::Storage::PageLayout.leaf_next(pager.read_page(mid_prev))
    assert_equal mid_prev, TrashPandaDB::Storage::PageLayout.leaf_prev(pager.read_page(mid_next))
    # Remaining keys are exactly the non-deleted ones, in order.
    remaining = [] of Int64
    tree.scan { |k, _| remaining << codec.decode_key(k) }
    assert_equal ((0...n).map(&.to_i64) - keys_to_delete), remaining
    keys_to_delete.each { |k| assert_nil tree.search(codec.encode_key(k)) }
    tree.update(codec.encode_key(remaining.first), Bytes[0xEE_u8])
    assert_equal Bytes[0xEE_u8], tree.search(codec.encode_key(remaining.first)).not_nil!
  end

  # Issue #42: a deterministic pseudo-random insert/delete/update
  # workload must match a Hash model exactly, including scan ordering
  # and searches for keys that were deleted (routing through the
  # separators left behind by freed/collapsed children).
  def test_random_delete_insert_matches_model
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    rng = Random.new(42)
    model = {} of Int64 => Bytes
    key_space = 600
    val_sizes = [1, 10, 100, 800]
    3000.times do |step|
      key = rng.rand(key_space).to_i64
      case rng.rand(4)
      when 0 # insert (or failure on duplicate)
        val = Bytes.new(val_sizes[rng.rand(val_sizes.size)], (rng.rand(256)).to_u8)
        if model.has_key?(key)
          assert_raises(TrashPandaDB::Storage::DuplicateKeyError) { tree.insert(codec.encode_key(key), val) }
        else
          tree.insert(codec.encode_key(key), val)
          model[key] = val
        end
      when 1 # delete
        tree.delete(codec.encode_key(key))
        model.delete(key)
      when 2 # update (upsert semantics); small values only in this branch:
             # update_in_leaf cannot split, so growing an existing cell to a
             # large inline value on a full leaf is a pre-existing limit,
             # unrelated to delete rebalancing (insert covers large values).
        val = Bytes.new(val_sizes[rng.rand(2)], (rng.rand(256)).to_u8)
        tree.update(codec.encode_key(key), val)
        model[key] = val
      else # search
        got = tree.search(codec.encode_key(key))
        expected = model[key]?
        if expected.nil?
          assert_nil got, "step #{step}: key #{key} should be missing"
        else
          assert_equal expected, got.not_nil!, "step #{step}: key #{key}"
        end
      end
      if step % 500 == 499
        scanned = [] of Int64
        tree.scan { |k, _| scanned << codec.decode_key(k) }
        assert_equal model.keys.sort, scanned, "step #{step}"
      end
    end
    scanned = [] of Int64
    tree.scan { |k, _| scanned << codec.decode_key(k) }
    assert_equal model.keys.sort, scanned
    model.each do |key, val|
      assert_equal val, tree.search(codec.encode_key(key)).not_nil!, "key #{key}"
    end
    (0...key_space).each do |i|
      assert_nil tree.search(codec.encode_key(i.to_i64)) unless model.has_key?(i.to_i64)
    end
  end
  def test_rejects_key_over_max_key_size_and_accepts_max
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    max = TrashPandaDB::Storage::MAX_KEY_SIZE
    assert_raises_matching DB::Error, /key too large/ do
      tree.insert(Bytes.new(max + 1, 0x41_u8), Bytes[1_u8])
    end
    key = Bytes.new(max, 0x42_u8)
    tree.insert(key, Bytes[1_u8])
    assert_equal Bytes[1_u8], tree.search(key).not_nil!
  end

  def test_update_growing_cell_on_full_leaf_falls_back_without_corruption
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    # 240 cells of 8-byte key + 1-byte value fill a leaf exactly.
    n = 240
    n.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes[1_u8]) }
    tree.update(codec.encode_key(0_i64), Bytes[1, 2, 3, 4, 5])
    assert_equal Bytes[1, 2, 3, 4, 5], tree.search(codec.encode_key(0_i64)).not_nil!
    count = 0
    tree.scan do |k, v|
      count += 1
      id = codec.decode_key(k)
      expected = id == 0 ? Bytes[1, 2, 3, 4, 5] : Bytes[1_u8]
      assert_equal expected, v, "key #{id}"
    end
    assert_equal n, count
  end

  def test_update_inline_to_overflow_on_full_leaf_does_not_leak_overflow_pages
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    n = 240
    n.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes[1_u8]) }
    big = Bytes.new(2000, 0xAB_u8)
    tree.update(codec.encode_key(0_i64), big)
    assert_equal big, tree.search(codec.encode_key(0_i64)).not_nil!
    overflow_pages = 0
    (1_u32..pager.page_count).each do |pg|
      overflow_pages += 1 if pager.read_page(pg)[0] == TrashPandaDB::Storage::BTREE_PAGE_OVERFLOW
    end
    # 2000 bytes fit one overflow page; the failed in-place update must not
    # have allocated a second (leaked) chain before the delete+insert retry.
    assert_equal 1, overflow_pages
  end

  def test_split_internal_balances_mixed_key_sizes_by_bytes
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    make_key = ->(i : Int32, size : Int32) do
      k = Bytes.new(size, 0x61_u8)
      k[0] = ((i >> 24) & 0xFF).to_u8
      k[1] = ((i >> 16) & 0xFF).to_u8
      k[2] = ((i >> 8) & 0xFF).to_u8
      k[3] = (i & 0xFF).to_u8
      k
    end
    entries = [] of Tuple(Bytes, UInt8)
    400.times do |i|
      size = i % 20 == 0 ? 1340 : 12
      k = make_key.call(i, size)
      v = (i % 251).to_u8
      tree.insert(k, Bytes[v])
      entries << {k, v}
    end
    entries.each do |k, v|
      assert_equal Bytes[v], tree.search(k).not_nil!
    end
    count = 0
    tree.scan { |_, _| count += 1 }
    assert_equal entries.size, count
  end

  def test_delete_all_with_large_keys_keeps_free_list_consistent
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    make_key = ->(i : Int32) do
      k = Bytes.new(1340, 0x62_u8)
      k[0] = (i & 0xFF).to_u8
      k
    end
    40.times { |i| tree.insert(make_key.call(i), Bytes[1_u8]) }
    pager.commit
    full_pages = pager.page_count
    40.times { |i| tree.delete(make_key.call(i)) }
    pager.commit
    assert_equal full_pages - 2, pager.freelist_count.to_u32
    refute_equal 0_u32, pager.free_list_head
  end

  def test_search_raises_on_internal_null_child
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    500.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes[1_u8]) }
    root_page = pager.read_page(tree.root_page)
    assert_equal TrashPandaDB::Storage::BTREE_PAGE_INTERNAL, root_page[0]
    TrashPandaDB::Storage::PageLayout.internal_set_rightmost(root_page, 0_u32)
    pager.write_page(tree.root_page, root_page)
    assert_raises_matching(DB::Error, /null child/) do
      tree.search(codec.encode_key(9999_i64))
    end
  end

  def test_free_tree_raises_on_subtree_cycle
    pager = make_pager
    root = TrashPandaDB::Storage::BTree.create(pager)
    tree = TrashPandaDB::Storage::BTree.new(pager, root)
    codec = TrashPandaDB::Storage::RowCodec
    500.times { |i| tree.insert(codec.encode_key(i.to_i64), Bytes[1_u8]) }
    root_page = pager.read_page(tree.root_page)
    assert_equal TrashPandaDB::Storage::BTREE_PAGE_INTERNAL, root_page[0]
    TrashPandaDB::Storage::PageLayout.internal_set_rightmost(root_page, tree.root_page)
    pager.write_page(tree.root_page, root_page)
    assert_raises_matching(DB::Error, /cycle in subtree/) do
      tree.free_tree
    end
  end

end

