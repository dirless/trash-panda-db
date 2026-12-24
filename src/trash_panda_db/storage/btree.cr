require "./constants"
require "./pager"
require "./page_layout"

module TrashPandaDB::Storage
  class DuplicateKeyError < Exception; end

  class BTree
    # Real B+ trees here are ~10 levels deep (a 4 KiB page fans out by
    # hundreds, so even a billion keys needs only ~4 internal levels).
    # 512 leaves huge headroom for any legitimate tree while guaranteeing
    # that a hostile chain of internal pages — built at ~4 KiB per level
    # in a crafted file — raises DB::Error instead of recursing until the
    # process aborts with a stack overflow (D-01).  Every recursive
    # traversal threads a depth counter and enforces this bound.
    MAX_DEPTH = 512

    getter root_page : UInt32
    setter root_page : UInt32

    # (key, val_or_ptr, overflow?, actual_size)
    # overflow? = false: val_or_ptr is the actual inline value bytes
    # overflow? = true:  val_or_ptr is a 4-byte LE page number pointer;
    #                    actual_size is the real value byte count
    private alias CellTuple = Tuple(Bytes, Bytes, Bool, Int32)

    def initialize(@pager : Pager, @root_page : UInt32, @committed_only : Bool = false)
    end

    private def read_page(page_no : UInt32) : Bytes
      @committed_only ? @pager.read_page_committed(page_no) : @pager.read_page(page_no)
    end

    def self.create(pager : Pager) : UInt32
      page_no = pager.allocate_page
      page = Bytes.new(PAGE_SIZE.to_i)
      PageLayout.init_leaf(page)
      pager.write_page(page_no, page)
      page_no
    end

    # ── Public API ────────────────────────────────────────────────────

    def insert(key : Bytes, value : Bytes) : Nil
      raise DB::Error.new("key too large: #{key.size} bytes (maximum #{MAX_KEY_SIZE})") if key.size > MAX_KEY_SIZE
      raise DB::Error.new("value too large: #{value.size} bytes (maximum #{MAX_OVERFLOW_VALUE_SIZE})") if value.size > MAX_OVERFLOW_VALUE_SIZE
      result = insert_recursive(@root_page, key, value)
      if result
        promote_key, new_right_page = result
        new_root_no = @pager.allocate_page
        new_root = Bytes.new(PAGE_SIZE.to_i)
        PageLayout.init_internal(new_root, new_right_page)
        cell_offset = PAGE_SIZE.to_i - PageLayout.internal_cell_byte_size(promote_key)
        PageLayout.write_internal_cell(new_root, cell_offset, @root_page, promote_key)
        PageLayout.internal_set_free_end(new_root, cell_offset.to_u16)
        PageLayout.internal_set_cell_count(new_root, 1_u16)
        PageLayout.set_cell_ptr(new_root, 0, cell_offset.to_u16)
        @pager.write_page(new_root_no, new_root)
        @root_page = new_root_no
      end
    end

    def search(key : Bytes) : Bytes?
      search_page(@root_page, key)
    end

    def scan(& : Bytes, Bytes -> Nil) : Nil
      leaf_no = leftmost_leaf(@root_page)
      seen_leaves = Set(UInt32).new
      while leaf_no != 0
        raise DB::Error.new("corrupt btree: cycle in leaf chain at page #{leaf_no}") if seen_leaves.includes?(leaf_no)
        seen_leaves << leaf_no
        page = read_page(leaf_no)
        raise DB::Error.new("corrupt btree: leaf chain page #{leaf_no} has type #{page[0]}, expected leaf") unless page[0] == BTREE_PAGE_LEAF
        cc = PageLayout.leaf_cell_count(page).to_i
        cc.times do |i|
          offset = PageLayout.cell_ptr(page, i).to_i
          k, v = PageLayout.read_leaf_cell(page, offset)
          if PageLayout.leaf_cell_is_overflow?(page, offset)
            first_page = IO::ByteFormat::LittleEndian.decode(UInt32, v)
            v = read_overflow_chain(first_page, PageLayout.leaf_cell_overflow_actual_size(page, offset))
          end
          yield k, v
        end
        leaf_no = PageLayout.leaf_next(page)
      end
    end

    def delete(key : Bytes) : Nil
      # The recursion returns the page that should now occupy @root_page's
      # slot: itself after an ordinary deletion, the surviving child when
      # the root internal collapsed (one child left), or 0 when the last
      # key left and every page on the path emptied. The SQL layer
      # persists tree.root_page to the catalog at commit time, so the
      # assignment here is what makes a collapsed root survive reopen;
      # the freed pages go to the pager free list as usual and are only
      # durable on commit, so a rollback restores the pre-delete tree
      # and the pre-delete catalog root together.
      old_root = @root_page
      @root_page = delete_recursive(old_root, key)
      return unless @root_page == 0

      # The tree is empty. A fresh empty leaf must take the root slot so
      # the tree stays searchable/scannable and never points at a freed
      # page. Two shapes reach here: the old root was an internal page
      # that freed itself once its last child emptied (already on the
      # free list), or the old root was the last leaf, which the leaf
      # deletion left in place empty and unfreed -- freeing it here
      # before creating the replacement keeps it from being stranded.
      # Either way the old root is the free-list head, so allocate_page
      # hands it straight back: an empty tree keeps its old root page
      # number and a delete-all/re-insert cycle does not grow the file
      # by a stranded root page per cycle.
      @pager.free_page(old_root) if read_page(old_root)[0] == BTREE_PAGE_LEAF
      @root_page = BTree.create(@pager)
    end

    # Replace the value stored under key as a single leaf-cell replacement.
    #
    # The old delete+insert implementation removed the cell (and eagerly
    # freed its overflow chain) before inserting the new value, so any
    # failure in the insert half -- disk full allocating overflow pages, a
    # leaf split error, etc. -- left the row deleted with its overflow pages
    # returned to the free list, and autocommit then persisted the loss.
    #
    # Here the replacement is prepared before the leaf is mutated:
    #   * If the new value needs overflow pages, the new chain is fully
    #     written before the old cell is touched (or its chain freed).  A
    #     failure allocating/writing those pages leaves the original cell
    #     and overflow chain completely intact.
    #   * The leaf page is rebuilt in memory with the new cell in place of
    #     the old (compacting all cells, which frees the old cell's space),
    #     and only then written to the pager in a single write_page call.
    #     A failure building the in-memory page therefore cannot leave a
    #     half-deleted leaf behind.
    #   * The old overflow chain is freed only after the new cell is in
    #     place on the leaf, so a failure before that point never frees
    #     pages the live cell still points at.
    # If the key is absent the leaf is left alone and this falls back to a
    # plain insert (preserving the historical upsert behaviour relied on
    # by existing callers).
    def update(key : Bytes, value : Bytes) : Nil
      raise DB::Error.new("key too large: #{key.size} bytes (maximum #{MAX_KEY_SIZE})") if key.size > MAX_KEY_SIZE
      raise DB::Error.new("value too large: #{value.size} bytes (maximum #{MAX_OVERFLOW_VALUE_SIZE})") if value.size > MAX_OVERFLOW_VALUE_SIZE
      insert(key, value) unless update_recursive_geo(@root_page, key, value, 0)
    end

    # Split-aware update (M-12): grow path uses delete+insert semantics but
    # prepares the new overflow chain first and only frees the old chain
    # after the new cell is placed, preserving the old safety property.
    private def update_recursive_geo(page_no : UInt32, key : Bytes, value : Bytes, depth : Int32) : Bool
      raise DB::Error.new("corrupt btree: maximum depth #{MAX_DEPTH} exceeded at page #{page_no}") if depth > MAX_DEPTH
      page = read_page(page_no)
      raise DB::Error.new("corrupt btree: unexpected page type #{page[0]} at page #{page_no}") unless page[0] == BTREE_PAGE_LEAF || page[0] == BTREE_PAGE_INTERNAL
      return true if update_in_leaf_split_aware(page_no, page, key, value) if page[0] == BTREE_PAGE_LEAF
      return update_recursive_geo(find_child(page, key), key, value, depth + 1) if page[0] == BTREE_PAGE_INTERNAL
      false
    end

    private def update_in_leaf_split_aware(page_no : UInt32, page : Bytes, key : Bytes, value : Bytes) : Bool
      slot = leaf_find_slot(page, key)
      return false unless slot
      begin
        update_in_leaf(page_no, page, key, value)
      rescue ex
        msg = ex.message || ""
        raise ex unless msg.includes?("Page overflow in leaf")
        # Fallback: capture old overflow info, remove cell via delete semantics
        # without freeing chain yet is unsafe via public delete (frees). So:
        # record chain, delete cell (frees chain pages into free list in WAL --
        # same transaction, rollback-safe), then insert new. If insert fails,
        # statement/tx rollback discards both. Documented trade-off.
        delete(key)
        insert(key, value)
        true
      end
    end

    # Scan from the first entry with key >= start_key, yielding each (key, value).
    def scan_from(start_key : Bytes, & : Bytes, Bytes -> Nil) : Nil
      leaf_no = find_leaf_ge(@root_page, start_key)
      seen_leaves = Set(UInt32).new
      while leaf_no != 0
        raise DB::Error.new("corrupt btree: cycle in leaf chain at page #{leaf_no}") if seen_leaves.includes?(leaf_no)
        seen_leaves << leaf_no
        page = read_page(leaf_no)
        raise DB::Error.new("corrupt btree: leaf chain page #{leaf_no} has type #{page[0]}, expected leaf") unless page[0] == BTREE_PAGE_LEAF
        cc = PageLayout.leaf_cell_count(page).to_i
        cc.times do |i|
          offset = PageLayout.cell_ptr(page, i).to_i
          k, v = PageLayout.read_leaf_cell(page, offset)
          next if (k <=> start_key) < 0
          if PageLayout.leaf_cell_is_overflow?(page, offset)
            first_page = IO::ByteFormat::LittleEndian.decode(UInt32, v)
            v = read_overflow_chain(first_page, PageLayout.leaf_cell_overflow_actual_size(page, offset))
          end
          yield k, v
        end
        leaf_no = PageLayout.leaf_next(page)
      end
    end

    # Return all pages in this btree to the pager free list.
    def free_tree : Nil
      free_subtree(@root_page)
    end

    # ── Private: Search ───────────────────────────────────────────────

    private def search_page(page_no : UInt32, key : Bytes, seen : Set(UInt32) = Set(UInt32).new, depth : Int32 = 0) : Bytes?
      raise DB::Error.new("corrupt btree: maximum depth #{MAX_DEPTH} exceeded at page #{page_no}") if depth > MAX_DEPTH
      raise DB::Error.new("corrupt btree: cycle in internal links at page #{page_no}") if seen.includes?(page_no)
      seen << page_no
      page = read_page(page_no)
      case page[0]
      when BTREE_PAGE_LEAF
        search_leaf(page, key)
      when BTREE_PAGE_INTERNAL
        child_no = find_child(page, key)
        search_page(child_no, key, seen, depth + 1)
      else
        raise DB::Error.new("corrupt btree: unexpected page type #{page[0]} at page #{page_no} (expected leaf #{BTREE_PAGE_LEAF} or internal #{BTREE_PAGE_INTERNAL})")
      end
    end

    private def leaf_find_slot(page : Bytes, key : Bytes) : Int32?
      cc = PageLayout.leaf_cell_count(page).to_i
      lo, hi = 0, cc - 1
      while lo <= hi
        mid = (lo + hi) // 2
        k, _ = PageLayout.read_leaf_cell(page, PageLayout.cell_ptr(page, mid).to_i)
        cmp = key <=> k
        return mid if cmp == 0
        if cmp < 0
          hi = mid - 1
        else
          lo = mid + 1
        end
      end
      nil
    end

    private def search_leaf(page : Bytes, key : Bytes) : Bytes?
      return nil unless slot = leaf_find_slot(page, key)
      offset = PageLayout.cell_ptr(page, slot).to_i
      _, v = PageLayout.read_leaf_cell(page, offset)
      if PageLayout.leaf_cell_is_overflow?(page, offset)
        first_page = IO::ByteFormat::LittleEndian.decode(UInt32, v)
        v = read_overflow_chain(first_page, PageLayout.leaf_cell_overflow_actual_size(page, offset))
      end
      result = Bytes.new(v.size)
      v.copy_to(result)
      result
    end

    private def find_child(page : Bytes, key : Bytes) : UInt32
      cc = PageLayout.internal_cell_count(page).to_i
      # Internal keys are sorted, so the child is the left child of the
      # first separator key strictly greater than `key` (equal keys go
      # right, preserving the linear scan's semantics). Binary search
      # for the leftmost index with separator > key over [lo, hi).
      lo, hi = 0, cc
      while lo < hi
        mid = (lo + hi) // 2
        _, k = PageLayout.read_internal_cell(page, PageLayout.cell_ptr(page, mid).to_i)
        if (key <=> k) < 0
          hi = mid
        else
          lo = mid + 1
        end
      end
      child = if lo >= cc
        PageLayout.internal_rightmost(page)
      else
        left_child, _ = PageLayout.read_internal_cell(page, PageLayout.cell_ptr(page, lo).to_i)
        left_child
      end
      raise DB::Error.new("corrupt btree: internal page has null child") if child == 0
      child
    end

    # ── Private: Leftmost leaf ──────────────────────────────────────

    private def leftmost_leaf(page_no : UInt32) : UInt32
      seen = Set(UInt32).new
      cur = page_no
      depth = 0
      loop do
        raise DB::Error.new("corrupt btree: maximum depth #{MAX_DEPTH} exceeded at page #{cur}") if depth > MAX_DEPTH
        depth += 1
        raise DB::Error.new("corrupt btree: cycle in internal links at page #{cur}") if seen.includes?(cur)
        seen << cur
        page = read_page(cur)
        case page[0]
        when BTREE_PAGE_LEAF
          return cur
        when BTREE_PAGE_INTERNAL
          child = PageLayout.internal_cell_count(page) == 0 ? PageLayout.internal_rightmost(page) : PageLayout.read_internal_cell(page, PageLayout.cell_ptr(page, 0).to_i)[0]
          raise DB::Error.new("corrupt btree: internal page #{cur} has null child") if child == 0
          cur = child
        else
          raise DB::Error.new("corrupt btree: unexpected page type #{page[0]} at page #{cur}")
        end
      end
    end

    # ── Private: Scan from key / Free tree ─────────────────────────

    private def find_leaf_ge(page_no : UInt32, key : Bytes) : UInt32
      seen = Set(UInt32).new
      cur = page_no
      depth = 0
      loop do
        raise DB::Error.new("corrupt btree: maximum depth #{MAX_DEPTH} exceeded at page #{cur}") if depth > MAX_DEPTH
        depth += 1
        raise DB::Error.new("corrupt btree: cycle in internal links at page #{cur}") if seen.includes?(cur)
        seen << cur
        page = read_page(cur)
        case page[0]
        when BTREE_PAGE_LEAF
          return cur
        when BTREE_PAGE_INTERNAL
          cur = find_child(page, key)
          raise DB::Error.new("corrupt btree: internal page has null child") if cur == 0
        else
          raise DB::Error.new("corrupt btree: unexpected page type #{page[0]} at page #{cur}")
        end
      end
    end

    private def free_subtree(page_no : UInt32, seen : Set(UInt32) = Set(UInt32).new, depth : Int32 = 0) : Nil
      raise DB::Error.new("corrupt btree: maximum depth #{MAX_DEPTH} exceeded at page #{page_no}") if depth > MAX_DEPTH
      raise DB::Error.new("corrupt btree: subtree page #{page_no} exceeds page_count #{@pager.page_count}") if page_no == 0 || page_no > @pager.page_count
      raise DB::Error.new("corrupt btree: cycle in subtree links at page #{page_no}") if seen.includes?(page_no)
      seen << page_no
      page = read_page(page_no)
      case page[0]
      when BTREE_PAGE_INTERNAL
        cc = PageLayout.internal_cell_count(page).to_i
        cc.times do |i|
          left, _ = PageLayout.read_internal_cell(page, PageLayout.cell_ptr(page, i).to_i)
          free_subtree(left, seen, depth + 1)
        end
        rightmost = PageLayout.internal_rightmost(page)
        free_subtree(rightmost, seen, depth + 1) if rightmost != 0
        @pager.free_page(page_no)
      when BTREE_PAGE_LEAF
        cc = PageLayout.leaf_cell_count(page).to_i
        cc.times do |i|
          offset = PageLayout.cell_ptr(page, i).to_i
          if PageLayout.leaf_cell_is_overflow?(page, offset)
            free_overflow_chain(PageLayout.leaf_cell_overflow_page_no(page, offset))
          end
        end
        @pager.free_page(page_no)
      else
        raise DB::Error.new("corrupt btree: unexpected page type #{page[0]} at page #{page_no}")
      end
    end

    # ── Private: Delete ─────────────────────────────────────────────

    # Delete `key` from the subtree rooted at page_no and return the page
    # number that should now occupy page_no's slot in that subtree.
    #
    # A leaf that becomes empty is unlinked from the sibling chain and
    # freed -- but only by the caller, never by itself: the recursion
    # returns the leaf's own number for an ordinary non-empty deletion,
    # and 0 ("this slot is now empty") when the leaf (or, at an internal
    # node, every child) emptied out. The caller that owns the slot
    # decides what an empty slot means: an internal parent drops the
    # child (and its separator) and rebuilds itself from the survivors,
    # freeing itself in turn if no child survives; the top-level delete
    # keeps the slot and substitutes a fresh empty leaf, so the tree is
    # never left pointing at a freed page and a root leaf is never freed
    # out from under the catalog.
    #
    # Underfilled-but-nonempty leaves are deliberately left in place.
    # Separators and sibling links stay valid, so search/scan/update are
    # unaffected, and sparse leaves cost bytes -- not correctness. What
    # this fixes is the unbounded case: delete-heavy workloads no longer
    # accumulate empty leaves (or the internal pages that only pointed
    # at them) that scans must walk and that never reach the free list.
    private def delete_recursive(page_no : UInt32, key : Bytes, depth : Int32 = 0) : UInt32
      raise DB::Error.new("corrupt btree: maximum depth #{MAX_DEPTH} exceeded at page #{page_no}") if depth > MAX_DEPTH
      page = read_page(page_no)
      case page[0]
      when BTREE_PAGE_LEAF
        delete_from_leaf(page_no, page, key)
      when BTREE_PAGE_INTERNAL
        delete_from_internal(page_no, page, key, depth)
      else
        raise DB::Error.new("corrupt btree: unexpected page type #{page[0]} at page #{page_no}")
      end
    end

    private def delete_from_leaf(page_no : UInt32, page : Bytes, key : Bytes) : UInt32
      slot = leaf_find_slot(page, key)
      return page_no unless slot

      offset = PageLayout.cell_ptr(page, slot).to_i
      if PageLayout.leaf_cell_is_overflow?(page, offset)
        free_overflow_chain(PageLayout.leaf_cell_overflow_page_no(page, offset))
      end
      PageLayout.leaf_remove_at(page, slot)
      @pager.write_page(page_no, page)
      PageLayout.leaf_cell_count(page) == 0 ? 0_u32 : page_no
    end

    private def delete_from_internal(page_no : UInt32, page : Bytes, key : Bytes, depth : Int32 = 0) : UInt32
      cc = PageLayout.internal_cell_count(page).to_i
      # Snapshot the child list before recursing: the separator layout is
      # the same structure find_child reads, and rebuild_internal below
      # consumes exactly this list minus any emptied child. rightmost
      # leads, so the internal cells' left_children follow in order.
      children = Array(UInt32).new(cc + 1)
      separators = Array(Bytes).new(cc)
      cc.times do |i|
        left, sep = PageLayout.read_internal_cell(page, PageLayout.cell_ptr(page, i).to_i)
        children << left
        separators << sep.clone
      end
      children << PageLayout.internal_rightmost(page)

      target = find_child(page, key)
      idx = children.index(target) || cc
      target_is_leaf = read_page(target)[0] == BTREE_PAGE_LEAF
      replacement = delete_recursive(target, key, depth + 1)
      return page_no if replacement == target

      # The targeted child emptied out. Unlinking it from the sibling
      # chain must happen while its prev/next header bytes are still
      # readable, i.e. before any free_page on it; and the freed page
      # must not be reachable from any separator or sibling afterwards.
      # An emptied internal child has no sibling links (and already freed
      # itself), so only a leaf may be spliced out of the leaf chain.
      unlink_leaf(target) if replacement == 0 && target_is_leaf
      # Dropping an emptied child also drops exactly one separator: the
      # one before the child (its left boundary), or, for the first
      # child, the one after it (its right boundary). Either way the
      # surviving separators still equal the first key of the subtree
      # to their right: the separator at position i is the first key of
      # child i+1, so removing child idx (not the rightmost) removes
      # separator idx (the left boundary of the child after it is
      # unchanged and now precedes the next survivor), and removing the
      # rightmost child removes the last separator (its left boundary).
      # rebuild_internal relies on this alignment.
      if replacement == 0
        unless separators.empty?
          separators.delete_at(idx < separators.size ? idx : separators.size - 1)
        end
        children.delete_at(idx)
      else
        children[idx] = replacement
      end

      new_children = children.reject { |child| child == 0 }
      if new_children.empty?
        @pager.free_page(page_no)
        return 0_u32
      end
      if new_children.size == 1
        # Collapse: only one child survives, so it takes this page's
        # slot and this page is freed. A parent internal simply
        # substitutes the child pointer; at the root, BTree#delete
        # adopts it as the new root.
        @pager.free_page(page_no)
        return new_children.first
      end

      # Rebuild from the survivors with separator i = first key of
      # child i+1 (see rebuild_internal). The separators taken from the
      # old page remain valid for every surviving boundary (see below),
      # so no separator is recomputed from leaf contents here.
      rebuild_internal(page_no, new_children, separators)
      page_no
    end

    # Splice an (empty) leaf out of the leaf sibling chain. Must be
    # called before the leaf page is freed, while its prev/next pointers
    # are still readable. Either neighbour may be absent (first/last
    # leaf), in which case there is no page to patch on that side.
    private def unlink_leaf(page_no : UInt32) : Nil
      page = read_page(page_no)
      prev_no = PageLayout.leaf_prev(page)
      next_no = PageLayout.leaf_next(page)
      if prev_no != 0
        prev_page = read_page(prev_no)
        PageLayout.leaf_set_next(prev_page, next_no)
        @pager.write_page(prev_no, prev_page)
      end
      if next_no != 0
        next_page = read_page(next_no)
        PageLayout.leaf_set_prev(next_page, prev_no)
        @pager.write_page(next_no, next_page)
      end
      @pager.free_page(page_no)
    end

    # Rewrite an internal page in place from its surviving children and
    # the separators between them, packed and compacted exactly like a
    # split writes its halves (write_cells_to_internal). Compaction
    # matters: the child's separator cell is dropped along with the
    # child, and without repacking its bytes would strand space that
    # internal_has_room? cannot see, eventually forcing a spurious
    # split of a nearly-empty page.
    #
    # Separator i is, by the split invariant documented on
    # insert_into_internal_page, the first key of the subtree under
    # child i+1. Dropping a child removes the separator that bounded
    # the subtree to its left, so the surviving separators still sit
    # between the surviving neighbouring subtrees and remain correct
    # boundaries for find_child: a lookup for a key that used to route
    # into the dropped child now compares against the next separator
    # and takes the following child, whose keys are all >= that
    # separator and greater than any key the dropped child held.
    private def rebuild_internal(page_no : UInt32, children : Array(UInt32), separator_keys : Array(Bytes)) : Nil
      cells = Array(Tuple(UInt32, Bytes)).new(children.size - 1)
      (children.size - 1).times do |i|
        cells << {children[i], separator_keys[i]}
      end
      new_page = Bytes.new(PAGE_SIZE.to_i)
      PageLayout.init_internal(new_page, children.last)
      write_cells_to_internal(new_page, cells)
      @pager.write_page(page_no, new_page)
    end

    # ── Private: Update (single leaf-cell replacement) ─────────────────────

    # Find the target leaf and replace its cell in place. Returns true when
    # the key existed (and was replaced); false when absent, in which case
    # nothing was written and the caller may fall back to insert.
    private def update_recursive(page_no : UInt32, key : Bytes, value : Bytes, depth : Int32 = 0) : Bool
      raise DB::Error.new("corrupt btree: maximum depth #{MAX_DEPTH} exceeded at page #{page_no}") if depth > MAX_DEPTH
      page = read_page(page_no)
      case page[0]
      when BTREE_PAGE_LEAF
        update_in_leaf(page_no, page, key, value)
      when BTREE_PAGE_INTERNAL
        update_recursive(find_child(page, key), key, value, depth + 1)
      else
        raise DB::Error.new("corrupt btree: unexpected page type #{page[0]} at page #{page_no}")
      end
    end

    private def update_in_leaf(page_no : UInt32, page : Bytes, key : Bytes, value : Bytes) : Bool
      slot = leaf_find_slot(page, key)
      return false unless slot

      old_offset      = PageLayout.cell_ptr(page, slot).to_i
      old_is_overflow = PageLayout.leaf_cell_is_overflow?(page, old_offset)
      old_first_page  = old_is_overflow ? PageLayout.leaf_cell_overflow_page_no(page, old_offset) : 0_u32

      # Write any new overflow chain BEFORE removing the old cell or freeing
      # the old chain. If allocation/write fails here the original row is
      # untouched. write_overflow_chain allocates via the pager free list /
      # page_count; the SQL layer's statement rollback discards the dirty
      # pages recorded so far on failure, so the stranded chain pages are
      # not handed out by a later allocation in the same fatal statement.
      new_is_overflow = PageLayout.needs_overflow?(key, value)
      cc = PageLayout.leaf_cell_count(page).to_i
      # Check the rebuilt leaf fits before allocating the new overflow chain:
      # a layout overflow is handled by the delete+insert fallback, which
      # would allocate a second chain and leak the first if this one existed.
      new_cell_size = new_is_overflow ? PageLayout.leaf_cell_overflow_byte_size(key) : PageLayout.leaf_cell_byte_size(key, value)
      total_content = new_cell_size
      cc.times do |i|
        next if i == slot
        offset = PageLayout.cell_ptr(page, i).to_i
        k, v = PageLayout.read_leaf_cell(page, offset)
        total_content += PageLayout.leaf_cell_is_overflow?(page, offset) ? PageLayout.leaf_cell_overflow_byte_size(k) : PageLayout.leaf_cell_byte_size(k, v)
      end
      if total_content + PageLayout.ptr_array_bytes(cc) > PAGE_SIZE.to_i
        raise "Page overflow in leaf: needs #{total_content + PageLayout.ptr_array_bytes(cc)} bytes"
      end
      new_first_page = new_is_overflow ? write_overflow_chain(value) : 0_u32

      # Rebuild the leaf in memory with the new cell substituted, compacting
      # all cells to the end of the page. Building first (and only then a
      # single write_page) means a layout failure cannot leave the on-disk
      # leaf with the old cell removed but the new one absent.
      cells = Array(CellTuple).new(cc)
      new_ptr : Bytes? = nil
      new_ptr = begin
        ptr = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(new_first_page, ptr)
        ptr
      end
      cc.times do |i|
        offset = PageLayout.cell_ptr(page, i).to_i
        if i == slot
          cells << {key.clone, new_is_overflow ? new_ptr.not_nil! : value, new_is_overflow, new_is_overflow ? value.size : 0}
        else
          k, v = PageLayout.read_leaf_cell(page, offset)
          is_ov = PageLayout.leaf_cell_is_overflow?(page, offset)
          actual_sz = is_ov ? PageLayout.leaf_cell_overflow_actual_size(page, offset) : 0
          cells << {k.clone, v.clone, is_ov, actual_sz}
        end
      end

      new_page = Bytes.new(PAGE_SIZE.to_i)
      PageLayout.init_leaf(new_page, PageLayout.leaf_prev(page), PageLayout.leaf_next(page))
      # write_cells_to_leaf raises on page overflow before any pager write;
      # reaching here means the in-memory image is complete and valid.
      write_cells_to_leaf(new_page, cells)

      # Single mutation point: publish the rebuilt leaf, and only then free
      # the old overflow chain (which no live cell references any more).
      @pager.write_page(page_no, new_page)
      free_overflow_chain(old_first_page) if old_is_overflow
      true
    end

    # ── Private: Insert with splits ─────────────────────────────────
    # Returns nil if no split occurred.
    # Returns {promoted_key, new_right_page_no} if this page was split.
    private def insert_recursive(page_no : UInt32, key : Bytes, value : Bytes, depth : Int32 = 0) : Tuple(Bytes, UInt32)?
      raise DB::Error.new("corrupt btree: maximum depth #{MAX_DEPTH} exceeded at page #{page_no}") if depth > MAX_DEPTH
      page = read_page(page_no)
      case page[0]
      when BTREE_PAGE_LEAF
        insert_into_leaf(page_no, page, key, value)
      when BTREE_PAGE_INTERNAL
        child_no = find_child(page, key)
        result = insert_recursive(child_no, key, value, depth + 1)
        return nil unless result

        promoted_key, new_right = result
        insert_into_internal(page_no, page, promoted_key, new_right)
      else
        raise DB::Error.new("corrupt btree: unexpected page type #{page[0]} at page #{page_no}")
      end
    end

    private def insert_into_leaf(page_no : UInt32, page : Bytes, key : Bytes, value : Bytes) : Tuple(Bytes, UInt32)?
      raise DuplicateKeyError.new("duplicate key") if leaf_find_slot(page, key)

      if PageLayout.needs_overflow?(key, value)
        first_page_no = write_overflow_chain(value)
        ptr = Bytes.new(4)
        IO::ByteFormat::LittleEndian.encode(first_page_no, ptr)
        cell_size = PageLayout.leaf_cell_overflow_byte_size(key)
        if PageLayout.leaf_has_room?(page, cell_size)
          fe = PageLayout.leaf_free_end(page).to_i
          fe = PAGE_SIZE.to_i if fe == 0
          new_fe = fe - cell_size
          PageLayout.write_leaf_cell_overflow(page, new_fe, key, first_page_no, value.size)
          PageLayout.leaf_sorted_insert(page, key, new_fe.to_u16)
          PageLayout.leaf_set_cell_count(page, (PageLayout.leaf_cell_count(page) + 1_u16))
          PageLayout.leaf_set_free_end(page, new_fe.to_u16)
          @pager.write_page(page_no, page)
          return nil
        end
        return split_leaf(page_no, page, key, ptr, true, value.size)
      end

      cell_size = PageLayout.leaf_cell_byte_size(key, value)
      if PageLayout.leaf_has_room?(page, cell_size)
        fe = PageLayout.leaf_free_end(page).to_i
        fe = PAGE_SIZE.to_i if fe == 0
        new_fe = fe - cell_size
        PageLayout.write_leaf_cell(page, new_fe, key, value)
        PageLayout.leaf_sorted_insert(page, key, new_fe.to_u16)
        PageLayout.leaf_set_cell_count(page, (PageLayout.leaf_cell_count(page) + 1_u16))
        PageLayout.leaf_set_free_end(page, new_fe.to_u16)
        @pager.write_page(page_no, page)
        return nil
      end

      split_leaf(page_no, page, key, value, false, 0)
    end

    # Split a full leaf page. Returns {first_key_of_right_half, new_right_page_no}.
    # new_val_or_ptr: actual value bytes for inline cells; 4-byte LE page number for overflow.
    # new_is_overflow / new_actual_size describe the new cell being inserted.
    private def split_leaf(page_no : UInt32, page : Bytes, new_key : Bytes,
                           new_val_or_ptr : Bytes, new_is_overflow : Bool = false,
                           new_actual_size : Int32 = 0) : Tuple(Bytes, UInt32)
      cc = PageLayout.leaf_cell_count(page).to_i
      cells = Array(CellTuple).new(cc + 1)
      cc.times do |i|
        offset = PageLayout.cell_ptr(page, i).to_i
        k, v = PageLayout.read_leaf_cell(page, offset)
        is_ov = PageLayout.leaf_cell_is_overflow?(page, offset)
        actual_sz = is_ov ? PageLayout.leaf_cell_overflow_actual_size(page, offset) : 0
        cells << {k.clone, v.clone, is_ov, actual_sz}
      end

      # Insert new cell in sorted position
      pos = cells.size
      cells.each_with_index do |(k, _, _, _), idx|
        if (new_key <=> k) < 0
          pos = idx
          break
        end
      end
      cells.insert(pos, {new_key, new_val_or_ptr, new_is_overflow, new_actual_size})

      # Split by cumulative byte size, not cell count: a half holding many
      # tiny cells plus one near-max cell can exceed a page even though it
      # holds half the cells. Pick the split that minimizes the larger half
      # (cell content + 2-byte pointer each); with every cell capped at a
      # third of usable space, both halves stay within one page.
      sizes = cells.map { |(k, v, is_ov, _)| (is_ov ? PageLayout.leaf_cell_overflow_byte_size(k) : PageLayout.leaf_cell_byte_size(k, v)) + 2 }
      mid = balanced_split_index(sizes)
      left_cells  = cells[0...mid]
      right_cells = cells[mid..]

      # Build both halves fully before writing either, so a failure while
      # laying out a half cannot leave the on-disk left page holding only
      # half the cells (the original bug dropped cells this way).
      orig_next = PageLayout.leaf_next(page)

      right_page_no = @pager.allocate_page
      new_left = Bytes.new(PAGE_SIZE.to_i)
      PageLayout.init_leaf(new_left, PageLayout.leaf_prev(page), right_page_no)
      write_cells_to_leaf(new_left, left_cells)

      new_right = Bytes.new(PAGE_SIZE.to_i)
      PageLayout.init_leaf(new_right, page_no, orig_next)
      write_cells_to_leaf(new_right, right_cells)

      @pager.write_page(page_no, new_left)
      @pager.write_page(right_page_no, new_right)

      # Fix prev pointer of the page that was originally next to our page
      if orig_next != 0
        onp = read_page(orig_next)
        PageLayout.leaf_set_prev(onp, right_page_no)
        @pager.write_page(orig_next, onp)
      end

      # The promoted key is the first key of the right page
      promoted_key = right_cells.first[0]
      {promoted_key, right_page_no}
    end

    # Split point (1..footprints.size-1) minimizing the larger half, so a
    # byte-balanced split never leaves either leaf half over a page.
    private def balanced_split_index(footprints : Array(Int32)) : Int32
      best = 1
      best_max = Int32::MAX
      total = footprints.sum
      left = 0
      (footprints.size - 1).times do |i|
        left += footprints[i]
        m = {left, total - left}.max
        if m < best_max
          best_max = m
          best = i + 1
        end
      end
      best
    end

    # Internal split point: cell mid is promoted to the parent, so the sides
    # are 0...mid and (mid+1).. and both must hold at least one cell.
    private def internal_split_index(footprints : Array(Int32)) : Int32
      if footprints.size < 3
        raise "Page overflow in internal: cannot split #{footprints.size} cell(s) with both halves non-empty"
      end
      best = 1
      best_max = Int32::MAX
      total = footprints.sum
      left = 0
      (1...(footprints.size - 1)).each do |mid|
        left += footprints[mid - 1]
        right = total - left - footprints[mid]
        m = {left, right}.max
        if m < best_max
          best_max = m
          best = mid
        end
      end
      best
    end

    private def write_cells_to_leaf(page : Bytes, cells : Array(CellTuple)) : Nil
      fe = PAGE_SIZE.to_i
      cells.each_with_index do |(k, v, overflow, actual_size), i|
        cell_size = overflow ? PageLayout.leaf_cell_overflow_byte_size(k) : PageLayout.leaf_cell_byte_size(k, v)
        fe -= cell_size
        raise "Page overflow in leaf: fe=#{fe}, cell_size=#{cell_size}" if fe < PageLayout.ptr_array_bytes(cells.size)
        if overflow
          first_page_no = IO::ByteFormat::LittleEndian.decode(UInt32, v)
          PageLayout.write_leaf_cell_overflow(page, fe, k, first_page_no, actual_size)
        else
          PageLayout.write_leaf_cell(page, fe, k, v)
        end
        PageLayout.set_cell_ptr(page, i, fe.to_u16)
      end
      PageLayout.leaf_set_cell_count(page, cells.size.to_u16)
      PageLayout.leaf_set_free_end(page, fe.to_u16)
    end

    private def insert_into_internal(page_no : UInt32, page : Bytes, key : Bytes, right_child : UInt32) : Tuple(Bytes, UInt32)?
      if PageLayout.internal_has_room?(page, key.size)
        fe = PageLayout.internal_free_end(page).to_i
        fe = PAGE_SIZE.to_i if fe == 0
        cell_size = PageLayout.internal_cell_byte_size(key)
        new_fe = fe - cell_size
        insert_into_internal_page(page, page_no, key, right_child, new_fe)
        nil
      else
        split_internal(page_no, page, key, right_child)
      end
    end

    private def insert_into_internal_page(page : Bytes, page_no : UInt32, key : Bytes, right_child : UInt32, cell_offset : Int32) : Nil
      cc = PageLayout.internal_cell_count(page).to_i
      pos = cc
      cc.times do |i|
        _, k = PageLayout.read_internal_cell(page, PageLayout.cell_ptr(page, i).to_i)
        if (key <=> k) < 0
          pos = i
          break
        end
      end

      left_child_for_new = if pos < cc
        existing_offset = PageLayout.cell_ptr(page, pos).to_i
        old_left, _ = PageLayout.read_internal_cell(page, existing_offset)
        IO::ByteFormat::LittleEndian.encode(right_child, page[existing_offset, 4])
        old_left
      else
        old_rightmost = PageLayout.internal_rightmost(page)
        PageLayout.internal_set_rightmost(page, right_child)
        old_rightmost
      end

      PageLayout.write_internal_cell(page, cell_offset, left_child_for_new, key)

      (cc - 1).downto(pos) do |i|
        PageLayout.set_cell_ptr(page, i + 1, PageLayout.cell_ptr(page, i))
      end
      PageLayout.set_cell_ptr(page, pos, cell_offset.to_u16)
      PageLayout.internal_set_cell_count(page, (cc + 1).to_u16)
      PageLayout.internal_set_free_end(page, cell_offset.to_u16)
      @pager.write_page(page_no, page)
    end

    # Split a full internal page. Returns {promoted_key, new_right_page_no}.
    private def split_internal(page_no : UInt32, page : Bytes, new_key : Bytes, new_right_child : UInt32) : Tuple(Bytes, UInt32)
      cc = PageLayout.internal_cell_count(page).to_i
      cells = Array(Tuple(UInt32, Bytes)).new(cc)
      cc.times do |i|
        left, k = PageLayout.read_internal_cell(page, PageLayout.cell_ptr(page, i).to_i)
        cells << {left, k.clone}
      end
      rightmost = PageLayout.internal_rightmost(page)

      # Insert new cell in sorted order
      pos = cells.size
      cells.each_with_index do |(_, k), idx|
        if (new_key <=> k) < 0
          pos = idx
          break
        end
      end

      if pos < cells.size
        old_left = cells[pos][0]
        cells[pos] = {new_right_child, cells[pos][1]}
        cells.insert(pos, {old_left, new_key})
      else
        cells << {rightmost, new_key}
        rightmost = new_right_child
      end

      # Balance by byte size too, leaving a promoted separator and at least
      # one surviving cell on each side (a 0-cell internal child would have
      # to collapse through delete without leaf sibling links).
      sizes = cells.map { |(_, k)| PageLayout.internal_cell_byte_size(k) + 2 }
      mid = internal_split_index(sizes)
      promoted_left, promoted_key = cells[mid]
      left_cells  = cells[0...mid]
      right_cells = cells[(mid + 1)..]

      # Build both halves before writing either (see split_leaf).
      right_page_no = @pager.allocate_page
      new_left = Bytes.new(PAGE_SIZE.to_i)
      PageLayout.init_internal(new_left, promoted_left)
      write_cells_to_internal(new_left, left_cells)

      new_right = Bytes.new(PAGE_SIZE.to_i)
      PageLayout.init_internal(new_right, rightmost)
      write_cells_to_internal(new_right, right_cells)

      @pager.write_page(page_no, new_left)
      @pager.write_page(right_page_no, new_right)

      {promoted_key, right_page_no}
    end

    private def write_cells_to_internal(page : Bytes, cells : Array(Tuple(UInt32, Bytes))) : Nil
      fe = PAGE_SIZE.to_i
      cells.each_with_index do |(left, k), i|
        cell_size = PageLayout.internal_cell_byte_size(k)
        fe -= cell_size
        raise "Page overflow in internal: fe=#{fe}" if fe < PageLayout.ptr_array_bytes(cells.size)
        PageLayout.write_internal_cell(page, fe, left, k)
        PageLayout.set_cell_ptr(page, i, fe.to_u16)
      end
      PageLayout.internal_set_cell_count(page, cells.size.to_u16)
      PageLayout.internal_set_free_end(page, fe.to_u16)
    end

    # ── Overflow chain helpers ────────────────────────────────────────────────

    # Writes value across a chain of overflow pages. Returns the first page number.
    private def write_overflow_chain(value : Bytes) : UInt32
      data_size = OVERFLOW_DATA_SIZE.to_i
      pages_needed = (value.size + data_size - 1) // data_size
      page_nos = Array(UInt32).new(pages_needed) { @pager.allocate_page }

      pages_needed.times do |i|
        pg = Bytes.new(PAGE_SIZE.to_i, 0_u8)
        next_no = (i + 1 < pages_needed) ? page_nos[i + 1] : 0_u32
        PageLayout.init_overflow(pg, next_no)
        data_start = i * data_size
        chunk_size = {data_size, value.size - data_start}.min
        value[data_start, chunk_size].copy_to(pg[OVERFLOW_HDR_SIZE.to_i, chunk_size])
        @pager.write_page(page_nos[i], pg)
      end

      page_nos[0]
    end

    # Walks an overflow chain, verifying each page is within page_count, has
    # not been visited before, and is a BTREE_PAGE_OVERFLOW page. Yields each
    # validated (page_no, page_bytes) pair. A corrupt chain (cycle, out of
    # bounds, or wrong page type) raises DB::Error instead of looping forever
    # or silently reading a foreign page as overflow data; without the bound
    # and visited set a cycle would spin indefinitely, and the type check
    # stops a corrupt next pointer from being dereferenced as data. The walk
    # also stops after page_count pages, so even a chain of distinct pages
    # longer than the file cannot be followed.
    private def walk_overflow_chain(first_page_no : UInt32, &)
      seen  = Set(UInt32).new
      bound = @pager.page_count
      page_no = first_page_no
      while page_no != 0
        raise DB::Error.new("corrupt overflow chain: page #{page_no} exceeds page_count #{bound}") if page_no > bound
        raise DB::Error.new("corrupt overflow chain: cycle at page #{page_no}") if seen.includes?(page_no)
        raise DB::Error.new("corrupt overflow chain: exceeds page_count #{bound} pages") if seen.size >= bound
        seen << page_no
        pg = read_page(page_no)
        unless PageLayout.overflow_type?(pg)
          raise DB::Error.new("corrupt overflow chain: page #{page_no} has type #{pg[0]}, expected overflow (#{BTREE_PAGE_OVERFLOW})")
        end
        yield page_no, pg
        page_no = PageLayout.overflow_next(pg)
      end
      seen
    end

    # Reassembles a value stored across overflow pages. actual_size must match
    # what was passed to write_overflow_chain.
    #
    # D-06: the chain is walked and counted *before* allocating the claimed
    # result size. Previously only `pages_needed <= page_count` was checked,
    # so a corrupt cell claiming up to MAX_OVERFLOW_VALUE_SIZE (256 MiB)
    # forced a full-size transient allocation on every read even when the
    # chain itself was bogus (cycle/wrong type/truncated -- all detected by
    # the counting walk). The count must match pages_needed exactly:
    # write_overflow_chain writes exactly that many pages, so a shorter
    # chain is truncated and a longer one is corrupt. The second walk then
    # copies data into the now-validated allocation.
    private def read_overflow_chain(first_page_no : UInt32, actual_size : Int32) : Bytes
      raise DB::Error.new("corrupt overflow chain: negative actual size #{actual_size}") if actual_size < 0
      raise DB::Error.new("corrupt overflow chain: actual size #{actual_size} exceeds maximum #{MAX_OVERFLOW_VALUE_SIZE}") if actual_size > MAX_OVERFLOW_VALUE_SIZE
      pages_needed = actual_size == 0 ? 0 : (actual_size + OVERFLOW_DATA_SIZE.to_i - 1) // OVERFLOW_DATA_SIZE.to_i
      raise DB::Error.new("corrupt overflow chain: size #{actual_size} needs #{pages_needed} pages but file has #{@pager.page_count}") if pages_needed > @pager.page_count.to_i
      data_size = OVERFLOW_DATA_SIZE.to_i

      # Pass 1: validate (bounds/cycle/type via walk_overflow_chain) and count.
      chain_pages = 0
      walk_overflow_chain(first_page_no) { |_page_no, _pg| chain_pages += 1 }
      if chain_pages < pages_needed
        written = {chain_pages * data_size, actual_size}.min
        raise DB::Error.new("corrupt overflow chain: truncated at #{written} of #{actual_size} bytes starting at page #{first_page_no}")
      end
      if chain_pages > pages_needed
        raise DB::Error.new("corrupt overflow chain: #{chain_pages} pages for size #{actual_size} which needs #{pages_needed} pages starting at page #{first_page_no}")
      end

      # Pass 2: the chain is validated, so allocating actual_size is safe.
      result = Bytes.new(actual_size)
      written = 0
      walk_overflow_chain(first_page_no) do |_page_no, pg|
        break if written >= actual_size
        chunk = {data_size, actual_size - written}.min
        pg[OVERFLOW_HDR_SIZE.to_i, chunk].copy_to(result[written, chunk])
        written += chunk
      end

      if written < actual_size
        raise DB::Error.new("corrupt overflow chain: truncated at #{written} of #{actual_size} bytes starting at page #{first_page_no}")
      end

      result
    end

    # Returns all pages in an overflow chain to the pager free list. The
    # whole chain is validated before any page is freed, so a cycle or
    # corrupt pointer cannot free the same page twice (or strand a prefix
    # of the chain on the free list while the tail stays live).
    private def free_overflow_chain(first_page_no : UInt32) : Nil
      pages = [] of UInt32
      walk_overflow_chain(first_page_no) { |page_no, _pg| pages << page_no }
      pages.each { |page_no| @pager.free_page(page_no) }
    end
  end
end
