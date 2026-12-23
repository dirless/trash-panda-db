require "../spec_helper"

def make_pager
  TrashPandaDB::Storage::Pager.new(nil)  # in-memory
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
end

