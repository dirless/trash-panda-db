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
    # 2000-byte keys (index-key-shaped) with 500-byte values: each cell
    # overflows by key+value footprint, so leaves hold one cell each and
    # every insert exercises split + internal promotion of a long key.
    make_key = ->(i : Int32) do
      k = Bytes.new(2000, 0x61_u8)
      k[1998] = (i >> 8).to_u8
      k[1999] = (i & 0xFF).to_u8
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
end

