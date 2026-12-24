require "./spec_helper"
require "../../src/trash_panda_db/storage/row_codec"

# D-01 (issue #214): a hostile database file can contain a chain of
# internal pages far deeper than any real B+ tree.  Every recursive
# traversal in BTree used to follow that chain until the process aborted
# with a stack overflow.  The traversals now thread a depth counter and
# raise DB::Error past BTree::MAX_DEPTH instead.
#
# The chain is fabricated exactly the way a crafted file would look:
# each internal page has no cells and its rightmost-child pointer aims
# at the next internal page, ending in an ordinary leaf.  find_child
# routes a zero-cell internal page to its rightmost child, so every
# traversal descends the whole chain.

def make_depth_pager
  TrashPandaDB::Storage::Pager.new(nil) # in-memory
end

# Build `internal_count` single-child internal pages stacked on an empty
# leaf and return the top page number (the hostile "root").
def build_deep_chain(pager : TrashPandaDB::Storage::Pager, internal_count : Int32) : UInt32
  leaf_no = TrashPandaDB::Storage::BTree.create(pager)
  child = leaf_no
  internal_count.times do
    page_no = pager.allocate_page
    page = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i)
    TrashPandaDB::Storage::PageLayout.init_internal(page, child)
    pager.write_page(page_no, page)
    child = page_no
  end
  child
end

class TrashPandaDBStorageBTreeDepthTest < TPDBTest
  # Chain comfortably past the depth bound, ending in a leaf.
  DEPTH_CHAIN = TrashPandaDB::Storage::BTree::MAX_DEPTH + 10

  def test_search_on_deep_internal_chain_raises_db_error
    pager = make_depth_pager
    tree = TrashPandaDB::Storage::BTree.new(pager, build_deep_chain(pager, DEPTH_CHAIN))
    assert_raises_matching(DB::Error, /maximum depth/) do
      tree.search(Bytes[0_u8])
    end
  end

  def test_insert_on_deep_internal_chain_raises_db_error
    pager = make_depth_pager
    tree = TrashPandaDB::Storage::BTree.new(pager, build_deep_chain(pager, DEPTH_CHAIN))
    assert_raises_matching(DB::Error, /maximum depth/) do
      tree.insert(Bytes[0_u8], Bytes[1_u8])
    end
  end

  def test_delete_on_deep_internal_chain_raises_db_error
    pager = make_depth_pager
    tree = TrashPandaDB::Storage::BTree.new(pager, build_deep_chain(pager, DEPTH_CHAIN))
    assert_raises_matching(DB::Error, /maximum depth/) do
      tree.delete(Bytes[0_u8])
    end
  end

  def test_update_on_deep_internal_chain_raises_db_error
    pager = make_depth_pager
    tree = TrashPandaDB::Storage::BTree.new(pager, build_deep_chain(pager, DEPTH_CHAIN))
    assert_raises_matching(DB::Error, /maximum depth/) do
      tree.update(Bytes[0_u8], Bytes[1_u8])
    end
  end

  def test_free_tree_on_deep_internal_chain_raises_db_error
    pager = make_depth_pager
    tree = TrashPandaDB::Storage::BTree.new(pager, build_deep_chain(pager, DEPTH_CHAIN))
    assert_raises_matching(DB::Error, /maximum depth/) do
      tree.free_tree
    end
  end

  def test_scan_on_deep_internal_chain_raises_db_error
    pager = make_depth_pager
    tree = TrashPandaDB::Storage::BTree.new(pager, build_deep_chain(pager, DEPTH_CHAIN))
    assert_raises_matching(DB::Error, /maximum depth/) do
      tree.scan { |_k, _v| }
    end
  end

  def test_scan_from_on_deep_internal_chain_raises_db_error
    pager = make_depth_pager
    tree = TrashPandaDB::Storage::BTree.new(pager, build_deep_chain(pager, DEPTH_CHAIN))
    assert_raises_matching(DB::Error, /maximum depth/) do
      tree.scan_from(Bytes[0_u8]) { |_k, _v| }
    end
  end

  # update_recursive_geo historically had no seen-set either, so a
  # self-pointing internal page looped forever; the depth bound turns
  # that into a DB::Error too.
  def test_update_on_cyclic_internal_chain_raises_db_error
    pager = make_depth_pager
    page_no = pager.allocate_page
    page = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i)
    TrashPandaDB::Storage::PageLayout.init_internal(page, page_no)
    pager.write_page(page_no, page)
    tree = TrashPandaDB::Storage::BTree.new(pager, page_no)
    assert_raises_matching(DB::Error, /maximum depth/) do
      tree.update(Bytes[0_u8], Bytes[1_u8])
    end
  end

  # The bound must not reject legitimate trees: a chain just under the
  # limit still resolves, and ordinary insert/search/update/delete/scan
  # on a normal tree are unaffected.
  def test_normal_operations_unaffected
    pager = make_depth_pager
    leaf = TrashPandaDB::Storage::BTree.create(pager)
    leaf_tree = TrashPandaDB::Storage::BTree.new(pager, leaf)
    key = Bytes[7_u8, 7_u8]
    val = Bytes[9_u8]
    leaf_tree.insert(key, val)

    # Stack MAX_DEPTH - 5 internal pages on the leaf: deep, but legal.
    root = leaf
    (TrashPandaDB::Storage::BTree::MAX_DEPTH - 5).times do
      page_no = pager.allocate_page
      page = Bytes.new(TrashPandaDB::Storage::PAGE_SIZE.to_i)
      TrashPandaDB::Storage::PageLayout.init_internal(page, root)
      pager.write_page(page_no, page)
      root = page_no
    end
    deep_tree = TrashPandaDB::Storage::BTree.new(pager, root)
    assert_equal val, deep_tree.search(key)

    normal = TrashPandaDB::Storage::BTree.new(pager, TrashPandaDB::Storage::BTree.create(pager))
    codec = TrashPandaDB::Storage::RowCodec
    100.times { |i| normal.insert(codec.encode_key(i.to_i64), Bytes[i.to_u8]) }
    assert_equal 42_u8, normal.search(codec.encode_key(42_i64)).not_nil![0]
    normal.update(codec.encode_key(42_i64), Bytes[43_u8])
    assert_equal 43_u8, normal.search(codec.encode_key(42_i64)).not_nil![0]
    normal.delete(codec.encode_key(42_i64))
    assert_nil normal.search(codec.encode_key(42_i64))
    count = 0
    normal.scan { |_k, _v| count += 1 }
    assert_equal 99, count
    normal.free_tree
  end
end
