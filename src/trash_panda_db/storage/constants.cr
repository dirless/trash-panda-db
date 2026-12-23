module TrashPandaDB::Storage
  PAGE_SIZE    = 4096_u32
  # Upper bound on Pager's clean-page cache (file-backed mode): 1024 pages x
  # 4 KiB = 4 MiB.  Pages still held by the WAL (dirty or committed) are never
  # evicted, so the bound can be exceeded transiently while a large
  # transaction is in flight; eviction resumes once the WAL releases them.
  PAGE_CACHE_MAX_PAGES = 1024_u32
  DB_MAGIC             = "TPANDADB"
  WAL_MAGIC    = "TPANDAWL"
  DB_VERSION   = 7_u32

  # DB file header layout (64 bytes total):
  #   0..7   magic (8 bytes)
  #   8..11  version (UInt32 LE)
  #   12..15 page_count (UInt32 LE)
  #   16..19 free_list_head (UInt32 LE, Phase 2)
  #   20..27 user_version (Int64 LE, PRAGMA user_version)
  #   28..31 application_id (Int32 LE, PRAGMA application_id)
  #   32..35 schema_version (Int32 LE, PRAGMA schema_version)
  #   36..63 reserved (zero-filled)
  DB_HEADER_SIZE  = 64_u32
  DB_MAGIC_OFFSET = 0
  DB_VER_OFFSET   = 8
  DB_PGCOUNT_OFFSET = 12
  DB_FREELIST_OFFSET = 16
  DB_USER_VERSION_OFFSET = 20
  DB_APPLICATION_ID_OFFSET = 28
  DB_SCHEMA_VERSION_OFFSET = 32

  # Free-list head, mirrored in catalog page 1 (see catalog.cr header layout):
  # bytes 9..12 hold the head page number and byte 13 flags that encoding, so
  # the head travels through the WAL with the transaction that changed it and
  # a rollback discards it along with the freed page itself.  The DB header
  # copy at offset 16 is only a checkpoint-time cache of the same value.
  FREE_LIST_HEAD_OFFSET = 9
  FREE_LIST_FLAG_OFFSET = 13
  FREE_LIST_FLAG        = 1_u8

  # Commit sentinel payload layout (page 0 frame data): bytes 0..3 hold the
  # committing transaction's page_count and bytes 4..7 its free_list_head
  # (both UInt32 LE), followed by an 8-byte magic so a replayed sentinel from
  # an older WAL (all-zero payload) is recognised as carrying no state.  The
  # sentinel is the last frame of its transaction, so the state it records is
  # exactly the allocator state that transaction committed -- including
  # page_count growth from allocations that never wrote a page, which no data
  # frame records.
  WAL_COMMIT_STATE_PAGE_COUNT_OFFSET  = 0
  WAL_COMMIT_STATE_FREELIST_OFFSET    = 4
  WAL_COMMIT_STATE_MAGIC_OFFSET       = 8
  WAL_COMMIT_STATE_MAGIC              = "TPDBST01"
  # v2 sentinel extension (H-14/H-12): bytes 16..23 user_version (Int64 LE),
  # 24..27 application_id (Int32 LE), 28..31 schema_version (Int32 LE),
  # 32..39 magic, 40..43 effective format version (UInt32 LE), 44..47 flags
  # (bit 0 = header state present, bit 1 = effective version present).  Old
  # readers ignore bytes past the v1 magic; new readers fall back to the
  # main-file header when the v2 magic is absent (legacy WALs).
  WAL_COMMIT_STATE2_USER_VERSION_OFFSET   = 16
  WAL_COMMIT_STATE2_APPLICATION_ID_OFFSET = 24
  WAL_COMMIT_STATE2_SCHEMA_VERSION_OFFSET = 28
  WAL_COMMIT_STATE2_MAGIC_OFFSET          = 32
  WAL_COMMIT_STATE2_MAGIC                 = "TPDBHD02"
  WAL_COMMIT_STATE2_EFFECTIVE_VERSION_OFFSET = 40
  WAL_COMMIT_STATE2_FLAGS_OFFSET          = 44
  WAL_COMMIT_STATE2_FLAG_HEADER   = 1_u32
  WAL_COMMIT_STATE2_FLAG_EFFECTIVE = 2_u32
  # Resource bounds for corrupt-size defence (M-12/M-14/M-15).
  # A key must fit three times on an internal page (6-byte cell header +
  # 2-byte pointer each) so a split can promote one separator and still leave
  # a cell on both sides, and an overflow leaf cell (6-byte header + 4-byte
  # pointer) must stay within the same one-third budget PageLayout uses for
  # inline cells, so either half of a leaf split fits a full-size cell.
  MAX_KEY_SIZE          = (PAGE_SIZE - 18_u32) // 3 - 12_u32
  MAX_OVERFLOW_VALUE_SIZE = 256 * 1024 * 1024

  # WAL file header layout (32 bytes total):
  #   0..7   magic (8 bytes)
  #   8..11  version (UInt32 LE)
  #   12..31 reserved (zero-filled)
  WAL_HEADER_SIZE = 32_u32

  # WAL frame layout (v4, 12 + PAGE_SIZE bytes):
  #   0..3   page_no (UInt32 LE, 1-based; 0 = commit sentinel)
  #   4..7   flags   (UInt32 LE; bit 0 = commit, no other bits defined)
  #   8..    page data (PAGE_SIZE bytes)
  #   last 4 CRC32 (IEEE, UInt32 LE) over header + page data
  # Legacy v3 frames (WAL header version <= 3) are 8 + PAGE_SIZE bytes with
  # no checksum, so pre-v4 WALs still replay (see WAL#replay); frames written
  # to a legacy WAL stay legacy until a checkpoint rewrites the header.
  WAL_FRAME_COMMIT        = 1_u32
  WAL_FRAME_HEADER_SIZE   = 8_u32
  WAL_FRAME_CHECKSUM_SIZE = 4_u32
  WAL_FRAME_SIZE          = WAL_FRAME_HEADER_SIZE + PAGE_SIZE + WAL_FRAME_CHECKSUM_SIZE
  WAL_LEGACY_FRAME_SIZE   = WAL_FRAME_HEADER_SIZE + PAGE_SIZE
  # A frame header claiming a page beyond this is torn/corrupt, not real:
  # 2^24 pages is a 64 GiB database, far past any plausible file here, and
  # replay stops at the first such frame instead of trusting it.
  WAL_MAX_PAGE_NO = 0x00FF_FFFF_u32

  # Auto-checkpoint threshold: once the WAL file grows past this many bytes
  # (1 MiB ~= 250 frames), Pager#commit merges it into the main DB file and
  # truncates it. Below it, committed frames stay in the WAL and are replayed
  # on open, so a small commit pays only the WAL fdatasync. Explicit
  # checkpoint callers (flush_and_checkpoint, VACUUM, Pager#close) bypass it.
  WAL_AUTO_CHECKPOINT_BYTES = 1_048_576_i64

  # ── B+ tree page types ──────────────────────────────────────────────────────
  BTREE_PAGE_FREE      = 0x00_u8
  BTREE_PAGE_INTERNAL  = 0x01_u8
  BTREE_PAGE_LEAF      = 0x02_u8
  BTREE_PAGE_OVERFLOW  = 0x03_u8
  BTREE_PAGE_CATALOG   = 0x04_u8
  BTREE_PAGE_CATALOG_CONT = 0x05_u8

  # ── Format versions ──────────────────────────────────────────────────────────
  # A header stamped DB_VERSION_BTREE is *not* a different payload: it is the
  # label every DB carried while the overflow format was already being written,
  # so Pager#load_header reads it as DB_VERSION and relabels it on the next
  # header write.  Never migrate a v2-labelled file's pages.
  DB_VERSION_JSON     = 1_u32   # old JSON blob format
  DB_VERSION_BTREE    = 2_u32   # inline-only B+ tree; also the stale label on
                                # pre-fix v3 files (see Pager#load_header)
  DB_VERSION_OVERFLOW = 3_u32   # B+ tree format with overflow page support
  DB_VERSION_WAL_CRC  = 4_u32   # same pages as v3; WAL frames gain a CRC32
  DB_VERSION_KEY_ORDER = 5_u32  # rowid/index keys flip sign bit (order-preserving)
  DB_VERSION_INDEXKEY  = 6_u32   # tagged index keys (NULL/numeric/text/blob storage classes)
  DB_VERSION_CATALOG_CONT = 7_u32 # catalog continuation pages carry a type byte (issue #44)

  # ── B+ tree page header sizes ────────────────────────────────────────────────
  LEAF_HEADER_SIZE     = 16_u32
  INTERNAL_HEADER_SIZE = 16_u32
  CELL_PTR_SIZE        = 2_u32

  # ── Overflow pages ────────────────────────────────────────────────────────────
  # Bit 31 of the val_size field in a leaf cell signals an overflow cell.
  # When set, bits 30..0 hold the actual value byte count, and the 4 bytes
  # that would normally hold value data instead hold the first overflow page no.
  #
  # Overflow page layout:
  #   [0]      type      : UInt8  = BTREE_PAGE_OVERFLOW
  #   [1-4]    next_page : UInt32 LE  (0 = last page in chain)
  #   [5-7]    reserved  : 3 bytes (zero)
  #   [8 ..]   data      : PAGE_SIZE - 8 bytes of value content
  OVERFLOW_FLAG      = 0x80000000_u32
  OVERFLOW_HDR_SIZE  = 8_u32
  OVERFLOW_DATA_SIZE = PAGE_SIZE - OVERFLOW_HDR_SIZE
end
