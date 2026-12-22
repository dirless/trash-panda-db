# TrashPandaDB full repo review

Date: 2026-12-21. Scope: the entire repo (storage, SQL engine, replication/server, build/packaging/tests/docs). Method: four parallel reviewers, each deep-reading one area; findings verified where marked "(reproduced)" or "(verified)" using scratch programs against the real code, with no source files modified. After drafting, every critical and executive-summary finding was re-verified by hand, and every remaining medium/low finding was fact-checked by four independent reviewers; see the Verification pass.

**133 findings total**: storage 33, SQL 38, replication/server 34, build/tests/docs 28.

## Verification pass

Every critical finding and every finding cited in the executive summary was independently re-read against the code by the lead reviewer. The 102 remaining medium/low findings were fact-checked by four independent reviewers who read the cited code and returned a per-finding verdict. Result: **no finding was invalidated**; 19 qualifications and corrections were applied in place (mostly line references, one wrongly stated SQLite behavior, and a few overstated impact descriptions).

- Storage: 24/26 agree, 2 partial. Savepoints are covered end-to-end in `spec/transaction_spec.cr` (not at the storage layer); the pager cache aliasing is harmless because page buffers are never mutated in place. Thresholds in finding 18 were corrected to key >4068 (never fits) and >4072 (empty-value `IndexError`).
- SQL: 21/26 agree, 1 overstated (dangling `@col_indexes` names only lose an index fast path), 4 partial (DEFAULT re-parsing scope, negative-LIMIT exception type, unreachable GROUP BY key collisions, and a correction: SQLite also returns NULL on division by zero, so only the flooring differs).
- Replication/server: 22/25 agree, 1 overstated (the commit-index rescan breaks at the first non-majority index, so it is amortized), 2 partial (JSON-escaping line refs; base64 expansion is ~1.8x, not 2.4x).
- Build/packaging/tests/docs: 19/25 agree, 6 partial (line refs, the LimitNOFILE rationale, which client handlers are covered, the podman port-duplication risk, and the missing-env-file failure mode, which is a silent ephemeral-port bind rather than a startup error).

Remaining judgment calls: storage finding 5 is real but latent today (nothing branches on the header version); build finding 2 matters on any host without podman but is masked on this one because podman is installed; replication finding 5 is only exploitable in combination with the log-recovery bugs above.

## Executive summary

The codebase is well above average for structure, documentation, and on-disk layout discipline, but this review found several **reproducible data-loss and data-corruption bugs**, plus systemic gaps in CI gating and durability enforcement. The most urgent:

1. **B+ tree page overflow on split loses cells** (`storage/btree.cr:328`): `split_leaf` splits by cell count, so one near-page-max inline value mixed with small rows overflows half a page and raises mid-mutation, silently dropping already-written cells. Reproduced.
2. **Free list is not transactional** (`storage/pager.cr:120-150`): `free_page`/`allocate_page` mutate state outside the WAL; after `rollback` the free list points at live pages and gets handed out. Reproduced tree corruption.
3. **SQL parser silently truncates and drops statements** (`sql/parser.cr`): `SELECT v + 1 FROM t` misparses at the first identifier, and trailing tokens after a statement are ignored, so `SELECT 1; DROP TABLE s` skips the DROP. Verified.
4. **GROUP BY MAX/MIN return wrong rows; stray ROLLBACK breaks transactions** (`sql/database.cr:1721/1728`): `max_by`/`min_by` comparator bug returns the wrong extreme (MAX over [5,7,9] gives 7), and one bare `ROLLBACK` drives `@tx_depth` negative so later ROLLBACKs never restore data. Verified data loss.
5. **Raft snapshot write is non-atomic** (`replication/raft_node.cr:994-1006, 1147-1155`): a crash mid-snapshot rewinds `last_applied` and re-applies entries the snapshot already contains, duplicating rows. RaftLog crash recovery (corrupt-line skipping, meta-before-file rewrite) compounds this by scrambling index alignment.
6. **WAL accepts corrupt headers** (`storage/wal.cr:130-141`): truncated/bad-magic WALs are appended to and replayed from offset 32, misparsing committed frames. Reproduced silent data loss. Related: `read_fully?` ignored (`pager.cr:65,97`) and `write_header` stamps format version 2 instead of 3.
7. **CI never runs the test suite** (`.github/workflows/rpm.yml`): no `crystal spec` job and no `pull_request` trigger, so nothing gates builds or releases on tests. Also `spec/replication/podman_spec.cr:81` self-skip guard is broken (5 real examples still run and fail without podman).
8. **Security gaps**: the JSON-over-TCP client API is unauthenticated (anyone can `join` members or run SQL, `trashpandadb.cr:206`); `cipher.cr` has no replay/nonce protection; corrupt `raft_state.json` silently resets `voted_for`, allowing double-voting.

## Suggested fix order

1. Storage correctness: `split_leaf` byte-based splitting + forced overflow for oversized cells; make free-list state WAL-transactional; validate/rebuild WAL headers; honor `read_fully?`; fix `write_header` version.
2. SQL correctness: SELECT-list expression parsing, trailing-token rejection, GROUP BY MAX/MIN, `@tx_depth` clamp, three-valued NULL logic, stable multi-key ORDER BY.
3. Raft durability: atomic snapshot + meta write (temp file, fsync, rename, dir fsync per the repo's own durability rule), strict RaftLog recovery, `match_index` from the actual replicated prefix.
4. CI: add a `pull_request` + push test job running `crystal spec`; fix the podman_spec guard; align RPM `License:` with Apache-2.0 and ship `%license LICENSE`.
5. Efficiency pass: indexed joins / hash join, subquery hoisting, WAL batched checkpointing (docs already promise ">= 64 dirty pages"), bounded page cache.

## Sections

- [Storage layer](#storage-layer) (33 findings)
- [SQL engine](#sql-engine) (38 findings)
- [Replication and server](#replication-and-server) (34 findings)
- [Build, packaging, tests, docs](#build-packaging-tests-docs) (28 findings)

---
## Storage layer

Findings are ordered by severity. All claims marked "(reproduced)" were verified with a scratch Crystal program against the real code (no source files were modified).

### Critical

1. **critical** — `src/trash_panda_db/storage/btree.cr:328` (also `page_layout.cr:321-323`, `btree.cr:366`) — `split_leaf` splits by cell *count* midpoint, so a half containing one near-page-max inline cell plus small neighbors exceeds PAGE_SIZE and raises `"Page overflow in leaf"` mid-mutation (reproduced: `fe=-982, cell_size=4078` when inserting one 4064-byte value into a leaf of ~100 tiny cells); since `split_leaf` writes the left page (line 336) before building the right page (line 343), the raise leaves cells silently dropped from the tree. Fix: split by cumulative byte size (walk cells until half the bytes, guaranteeing each half plus headers fits), and/or force `needs_overflow?` whenever a cell exceeds ~(PAGE_SIZE − header)/2 so it can never share a page; write both halves only after both are fully built.

2. **critical** — `src/trash_panda_db/storage/pager.cr:120-139` with `pager.cr:148-150` — `allocate_page`/`free_page` mutate `@free_list_head` (and `allocate_page` mutates `@page_count`) immediately, outside the WAL transactional state; `rollback` restores only WAL dirty pages, so after a rolled-back `free_page(5)` the next `allocate_page` returns page 5, which still holds live tree/overflow data → corruption (reproduced). Fix: store the free-list head in a WAL-protected page (e.g. a dedicated header page written through `write_page`) or snapshot/restore `@free_list_head` and `@page_count` on `rollback` (and in `WAL#push_savepoint`/`pop_savepoint`).

### High

3. **high** — `src/trash_panda_db/storage/wal.cr:130-141` — a WAL file with a truncated header (< 32 bytes) or bad magic is silently used as-is; `write_frame` (wal.cr:185) appends after the garbage while `replay` (wal.cr:145) starts parsing at offset 32, so committed frames are misparsed or never replayed — silent data loss (reproduced for both short-header and bad-magic cases). Fix: on open, validate magic/size and either truncate the file back to `WAL_HEADER_SIZE` and rewrite the header, or raise; never append to an unvalidated WAL.

4. **high** — `src/trash_panda_db/storage/pager.cr:65` and `pager.cr:97` — `f.read_fully?(buf)` return value is ignored: a short read on a truncated/corrupt DB file silently zero-fills the page *and caches it*, masking corruption forever. Fix: `raise "corrupt/truncated database file" unless f.read_fully?(buf)` (and evict nothing on failure).

5. **high** — `src/trash_panda_db/storage/pager.cr:228` — `write_header` stamps `DB_VERSION_BTREE` (2) into every DB header and checkpoint even though the code implements the v3 overflow format (reproduced: header version written = 2 while `DB_VERSION = 3`); `wal.cr:176` meanwhile stamps `DB_VERSION` (3) in the WAL header — the two files disagree. Impact today is latent (nothing branches on the header version), but every DB file created since the overflow format landed is mislabeled v2, and any future code gating on `version >= 3` will misread them. Fix: write `DB_VERSION` (3) in `write_header`, and have `load_header` reject `version > DB_VERSION` explicitly.

6. **high** — `src/trash_panda_db/storage/pager.cr:32-37`, `wal.cr:123-128`, `pager.cr:28-29` — new DB/WAL files are created without fsyncing the parent directory, and the stale `.vacuum-tmp` deletes are not followed by a dir fsync; a crash can lose the directory entry so a durably committed WAL/DB silently vanishes. Fix: after creating (or deleting) these files, open the parent dir and `fsync` it (e.g. `File.open(File.dirname(path)) { |d| d.fsync }`).

7. **high** — `src/trash_panda_db/storage/btree.cr:77-80` — `update` is implemented as `delete` + `insert` with the old overflow chain freed eagerly (`btree.cr:229-231`); if the `insert` half raises (e.g. the split bug above, or a size limit), the row is left deleted and the old value's overflow pages are freed — and since statement errors are not followed by `rollback` in autocommit (no rescue in `sql/database.cr#execute`), the next commit persists the loss. Fix: make `update` a single leaf-cell replacement (in-place when it fits, else write the new overflow chain before removing the old one), and have the SQL layer roll back dirty pages on any statement exception.

### Medium

8. **medium** — `src/trash_panda_db/storage/pager.cr:245-247` (with `pager.cr:142-145`) — `should_checkpoint?` returns true after every commit, so every commit performs WAL fdatasync + DB write/fsync + WAL truncate/fsync (3 syncs and a full page rewrite per commit), defeating the WAL's purpose; the comment "checkpoint when WAL grows large" describes code that does not exist. Fix: checkpoint only when `@wal.committed.size` exceeds a threshold (or bytes-in-WAL), and make `close`/`checkpoint` handle the tail; update the comment.

9. **medium** — `src/trash_panda_db/storage/pager.cr:21,66,98` — the page cache has no size bound or eviction: every page read is cached forever, so a full scan makes the whole DB resident; each read also allocates and copies 4KB twice (cache buffer + returned copy). Fix: add an LRU/clock cache with a byte budget, and return read-only buffers (copy-on-write at `write_page` time) instead of copying on every read.

10. **medium** — `src/trash_panda_db/storage/wal.cr:79-83` — `push_savepoint` deep-copies every dirty page (`v.dup`, 4KB each) per savepoint; nested savepoints in a large transaction allocate O(pages × savepoints × 4KB). Fix: record an undo log (only the values overwritten after the savepoint) or share buffers copy-on-write.

11. **medium** — `src/trash_panda_db/storage/wal.cr:181-188` / `constants.cr:28-33` — WAL frames carry no checksum or length validation; a torn frame whose 4104 bytes all persisted with corrupt content is replayed as valid, and `replay` (wal.cr:152-163) trusts `page_no`/`flags` blindly (a `page_no == 0` non-commit frame poisons `@committed[0]`). Fix: add a per-frame checksum (e.g. CRC32 of header+data) and a monotonic commit counter; drop frames that fail validation and validate `page_no <= page_count`.

12. **medium** — `src/trash_panda_db/storage/pager.cr:212-221` — WAL replay merges `page_count` from committed frames but not `free_list_head` (read only from the header at line 214); a crash between WAL commit and checkpoint therefore permanently leaks every page freed in the last transaction. Fix: derive the free-list head from the WAL state too (e.g. treat the header page as just another WAL page, or recompute the head from replayed FREE pages).

13. **medium** — `src/trash_panda_db/storage/row_codec.cr:101-102` — `decode` maps an unknown/corrupt tag byte to `nil` silently, and unchecked `UInt32` lengths (row_codec.cr:90-97) can allocate up to 4GB before `read_fully` fails; corrupt rows become NULLs instead of errors. Fix: raise a "corrupt row" error on unknown tags, and bound-check each length against `io.bytesize - io.pos` before allocating.

14. **medium** — `src/trash_panda_db/storage/row_codec.cr:159-168` — index-key encoding cannot represent NULL, Float64, or Bool values (raises `unsupported index column type`), and the string encoding (`bytes + 0x00` terminator) breaks ordering and uniqueness checks for strings containing NUL bytes (e.g. `"a\0b"` collides with the prefix `"a"` in `database.cr`'s unique-prefixed scan). Fix: define an order-preserving encoding for all scalar types (tagged, length-prefixed, with escaping or 0x00-termination that escapes 0x00 inside strings), and an explicit NULL marker.

15. **medium** — `src/trash_panda_db/storage/row_codec.cr:111-122` — `encode_key` writes the raw two's-complement Int64 big-endian, so negative rowids sort *after* positive ones in byte order (reproduced: `encode_key(-1) <=> encode_key(0) == 1`), breaking range scans/`BTree#scan_from` ordering if negative rowids are ever stored (the codec spec round-trips negatives, implying they are legal). Fix: encode `rowid ^ Int64::MIN` (flip the sign bit) big-endian and flip back in `decode_key`.

16. **medium** — `src/trash_panda_db/storage/pager.cr:207-210` — the v1-format error message tells users to run `trashpandadb migrate <path>`, a command that does not exist anywhere in the codebase; also `load_header` silently accepts *any* version other than 1 (a hypothetical v99 file is opened and misparsed). Fix: implement the migration or change the message to something actionable, and reject `version > DB_VERSION` (and `version < 2` with the existing message).

17. **medium** — `src/trash_panda_db/storage/btree.cr:526-533` and `btree.cr:508-523` — `free_overflow_chain` follows `next` pointers with no cycle guard or page-type check, so a corrupt chain with a cycle loops forever; `read_overflow_chain` silently zero-pads when the chain is shorter than `actual_size` and reads non-overflow pages as data. Fix: validate `page[0] == BTREE_PAGE_OVERFLOW` at each step, bound iterations by `ceil(actual_size / OVERFLOW_DATA_SIZE)`, and raise "corrupt overflow chain" otherwise.

18. **medium** — `src/trash_panda_db/storage/btree.cr:266-267` with `page_layout.cr:321-323` — `needs_overflow?` only bounds the value side: usable leaf space is 4096 − 16 − 2 = 4078 bytes and an overflow cell occupies key+10, so a key >4068 can never fit any page (every insert raises the raw `RuntimeError "Page overflow in leaf"`); with an empty value and a key >4072, `needs_overflow?` is still true, so 0 bytes go to `write_overflow_chain` and `pages_needed == 0` makes `page_nos[0]` (btree.cr:503) raise `IndexError`. Fix: raise a clean "key too large" (or "row too large") error at insert time for cells that cannot fit alone on a page, and handle `value.size == 0` in `write_overflow_chain`.

19. **medium** — test coverage (`spec/storage/`) — savepoints are covered only end-to-end in `spec/transaction_spec.cr`, not at the storage layer (`push/pop/release_savepoint` edge cases); nothing exercises: `Pager#free_page`/`allocate_page` free-list reuse and rollback of free-list state (finding 2), header version stamping (finding 5), corrupt/truncated WAL or DB files (findings 3-4), near-page-max cell splits (finding 1), `BTree#scan_from`, `RowCodec.encode_index_key/prefix/decode_index_rowid`, or the multi-page catalog continuation chain / index entries (`catalog_spec.cr` covers one single-page table only). Additionally `spec/storage/pager_spec.cr:139-153` ("WAL replay on crash-reopen") is misleading: `Pager#commit` auto-checkpoints, so the data reaches the main file regardless and the test passes even if `WAL#replay` were deleted. Fix: add the tests above and make the replay test bypass `Pager#commit` (commit the WAL directly, skip checkpoint, reopen).

### Low

20. **low** — `src/trash_panda_db/storage/wal.cr:171-174` — `write_wal_header` writes `DB_MAGIC`, then seeks back and overwrites with `WAL_MAGIC`; the first write and its "reuse constant for magic template" comment are dead/confused. Fix: write `WAL_MAGIC` once.

21. **low** — `src/trash_panda_db/storage/wal.cr:99` — `WAL#checkpoint`'s `page_count` parameter is never used (dead API surface; `Pager#checkpoint` computes `@page_count` for nothing). Fix: drop the parameter.

22. **low** — `src/trash_panda_db/storage/constants.cr:1-3` — the `LibC.fdatasync` binding lives in `constants.cr` (wrong home, breaks non-POSIX builds), and `wal.cr` mixes `LibC.fdatasync` (line 64) with `File#fsync` (lines 106, 114) for the same job. Fix: move the binding to a dedicated `system.cr`/use `File#fsync` consistently (or `#fsync` guarded per platform).

23. **low** — `src/trash_panda_db/storage/page_layout.cr:129-132` — `PageLayout.free_space` is dead code (no callers); `leaf_remove_at` (page_layout.cr:243) returns the removed key which `btree.cr:232` ignores. Fix: delete both or use them.

24. **low** — `src/trash_panda_db/storage/btree.cr:152-159` — `find_child` does a linear scan over internal-page cells although `leaf_find_slot`/`leaf_sorted_insert` use binary search; likewise `delete_from_leaf` (btree.cr:224-236) linearly scans instead of calling `leaf_find_slot`, and `scan_from` (btree.cr:88-91) linearly filters from cell 0 instead of binary-seeking the first `>= start_key` slot. Fix: use binary search consistently (O(log n) descent and delete).

25. **low** — `src/trash_panda_db/storage/pager.cr:46-106` — `read_page` and `read_page_committed` are near-identical ~30-line bodies (duplication); extract the shared cache/disk fallback and vary only the WAL lookup. Similarly `btree.cr:147-149` (`search_leaf`) copies the value a second time even though `read_page` already returned a private copy.

26. **low** — `src/trash_panda_db/storage/btree.cr:336` and `btree.cr:354` — `split_leaf` writes the left page twice (`write_page(page_no, new_left)` before and after setting `next`); the first write is wasted work/copies. Fix: set `next` before the single `write_page`.

27. **low** — `src/trash_panda_db/storage/pager.cr:176-177` — the in-memory `checkpoint` branch inserts the WAL's `Bytes` into `@cache` by reference while the file branch (lines 165-169) copies; buffers are never mutated in place, so the aliasing is currently harmless, but the ownership difference is undocumented. Fix: behave identically in both branches (copy or transfer ownership explicitly).

28. **low** — `src/trash_panda_db/storage/pager.cr:153-179` — `checkpoint` does not early-return when `@wal.committed` is empty, so redundant calls (e.g. `sql/database.cr#flush_and_checkpoint`, which runs right after `commit`) still rewrite the header, truncate and fsync the WAL. Fix: `return if @wal.committed.empty?`.

29. **low** — `src/trash_panda_db/storage/btree.cr:220-241` — deletes never merge or rebalance underfilled/empty leaves, so heavy delete workloads leave a sparse leaf chain that slows every scan and never returns pages to the free list. Fix: at minimum free empty non-root leaves and unlink them from the sibling chain; ideally add merge-on-underflow.

30. **low** — `src/trash_panda_db/storage/row_codec.cr:167` — `RowCodec` raises `DB::Error` but only requires `../sql/value`; it compiles standalone only if some other file happens to define `DB::Error` (a scratch build of `row_codec.cr` alone fails). Fix: `require "../sql/error"` (or wherever `DB::Error` lives).

31. **low** — `src/trash_panda_db/storage/catalog.cr:44-51` and `catalog.cr:137-141` — the catalog continuation-chain walk has no cycle guard or page-type check, so a corrupt `next_catalog_page` loops forever; `decode_entry` (catalog.cr:187-200) uses `read_byte.not_nil!`/`read_fully` so a corrupt catalog surfaces as `NilAssertionError`/`IO::EOFError` with no context. Fix: bound the walk (e.g. by `pager.page_count`) and wrap decode failures in a "corrupt catalog" error.

32. **low** — `src/trash_panda_db/storage/catalog.cr:159,170-172` — table/column names longer than 255 bytes hit `to_u8` and raise a raw `OverflowError` at save time instead of a validation error at DDL time. Fix: validate name lengths when the schema is created.

33. **low** — `src/trash_panda_db/storage/pager.cr:214,230` — the free-list-head offset `16` is a magic literal although `constants.cr:15` documents it; add `DB_FREELIST_OFFSET` next to `DB_PGCOUNT_OFFSET`. Also `WAL#commit` (wal.cr:61-62) writes a full 4KB zero page as the commit sentinel — consider a header-only sentinel frame format when the WAL frame format is next revised.

### Strengths

- Clear, well-commented on-disk layout documentation in `constants.cr` and `page_layout.cr` (header layouts, cell formats, overflow flag semantics) makes the format easy to reason about.
- WAL commit ordering is fundamentally sound: frames + commit sentinel are fdatasynced before returning, uncommitted trailing frames are correctly discarded on replay, and checkpoint fsyncs the DB *before* truncating the WAL.
- The dirty > committed > cache > disk read-priority and `read_page_committed` isolation model is a neat, simple foundation for concurrent readers during a transaction.
- Leaf pages use binary search for key lookup and sorted cell-pointer insertion, with a proper compaction pass (`compact_leaf`) so `free_end` stays accurate after deletes.
- Overflow pages are handled end-to-end (insert, scan, delete, update, free) with actual-size tracking; note the cited "page count does not grow" regression test (`btree_spec.cr:172-201`) actually passes via empty-leaf reuse and never calls `free_page`, so the free list (finding 2) has no direct test.
- Savepoint support is implemented all the way down to the WAL dirty set with correct snapshot-restore semantics for `ROLLBACK TO`.
- Sensible startup hygiene: stale `.vacuum-tmp` files are cleaned up and v1-format files are refused with a clear explanation rather than being misparsed.
## SQL engine

Scope reviewed: `src/trash_panda_db/sql/{lexer,parser,ast,database,value}.cr` (~4,500 lines) plus root specs (`sql_completeness_spec.cr`, `window_functions_spec.cr`, `arithmetic_spec.cr`, `group_by_spec.cr`, `join_spec.cr`, `transaction_spec.cr`, `query_plan_spec.cr`, `scalar_subquery_spec.cr`, `subquery_spec.cr`, `distinct_spec.cr`, `string_functions_spec.cr`, `result_set_spec.cr`, `typed_read_spec.cr`, `alter_table*_spec.cr`, `orderby_migration_spec.cr`, etc.). Findings marked **[verified]** were reproduced against the real engine with throwaway scripts (since removed); others are from code reading.

### Critical

1. **[verified]** `src/trash_panda_db/sql/parser.cr:442-491` (`parse_sel_expr`) — Any SELECT-list expression whose first token is an identifier or function call is truncated at the first primary; the rest of the expression is silently dropped and treated as trailing garbage. `SELECT v + 1 FROM t WHERE id=1` raises the misleading "column reference requires a FROM clause" (the query is silently re-interpreted as `SELECT v` with no FROM), `SELECT v - 1 FROM t` fails the same way, `SELECT t IS NULL FROM ts` fails, `SELECT 5-1` silently returns `5`. Fix: after parsing the head expression, continue through the normal precedence chain (e.g. return to `parse_additive`/comparison/concat continuation levels), or make `parse_expr` handle `*`/`t.*`/fn-args-`*` so the select list can just call `parse_expr`.
2. **[verified]** `src/trash_panda_db/sql/parser.cr:8-12` + `database.cr:153` — `Parser#parse` consumes one statement and **silently ignores all remaining tokens**, and `execute` never checks for leftovers. `SELECT 1; DROP TABLE s` runs the SELECT and silently skips the DROP; a migration script `stmt1; stmt2;` executes only stmt1. Fix: after parsing, require `Eof` (allowing trailing `;` and whitespace) and raise on unconsumed tokens; alternatively loop over statements in `execute`.
3. **[verified]** `src/trash_panda_db/sql/database.cr:1718-1731` (`compute_aggregate` MAX/MIN) — `vals.max_by? { |v| compare_values(v, vals[0]) }` returns the first element whose comparison *against the first element* is maximal, not the true max: `SELECT MAX(v) ... GROUP BY g` over `[5,7,9]` returns **7**. MIN has the mirror bug. Fix: accumulate with `compare_values` against a running best (as `compute_aggregate_scan` already does at 1654-1666), or use `max_of`/`min_of` with a proper comparator.
4. **[verified]** `src/trash_panda_db/sql/database.cr:267-315` — `ROLLBACK`/`RELEASE`/`ROLLBACK TO` outside a matching transaction decrement `@tx_depth` unconditionally (line 279/298/311), driving it negative and permanently corrupting transaction bookkeeping. After one stray `ROLLBACK`, a later `BEGIN; DELETE; ROLLBACK` **does not restore the deleted rows** (verified: row stays deleted) because the `@tx_depth == 0` pager-rollback branch never runs again. Fix: validate that a tx/savepoint exists before mutating `@tx_depth`/`@tx_stack` (raise "no transaction" like SQLite), and make `@tx_depth` derive from `@tx_stack.size` so they cannot drift.

### High

5. **[verified]** `src/trash_panda_db/sql/database.cr:1198-1206, 1036-1044, 917-925, 1818-1828, 1891-1898` — Multi-column ORDER BY is implemented as one sort per key, but Crystal's `Array#sort` is **unstable**, so later keys destroy earlier keys' tie order. Verified: `ORDER BY a ASC, b DESC` on `[(1,2),(1,1),(1,3),(2,2),(2,1)]` returns `[(1,3),(1,2),(2,2),(1,1),(2,1)]` instead of `[(1,3),(1,2),(1,1),(2,2),(2,1)]`. Fix: build one composite comparator and sort once (like `compute_window_values` already does at 1976-1986).
6. **[verified]** `src/trash_panda_db/sql/lexer.cr:124-129, 219-234` — Negative numbers are lexed as signed literals (`-` + digits ⇒ `IntLit("-5")`), so `a-1` tokenizes as `a`, `-1` with no Minus operator: `SELECT 5-1` silently returns `5`, `SELECT v-1 FROM t` misparses (compounds finding 1). Fix: never include the sign in numeric literals; add a unary-minus node (or fold at parse time as `parse_unary` already does) and keep `-` as an operator token.
7. **[verified]** `src/trash_panda_db/sql/database.cr:2387-2399, 2653-2677, 2231-2240` + `parser.cr:845-854` — SQL three-valued logic is missing: comparisons with NULL return `true`/`false` instead of NULL. Verified: `NULL = NULL` → `true`, `5 NOT IN (1, NULL)` → `true` (should be NULL), `NULL IN (1,2)` → `false` (should be NULL), `NULL BETWEEN 1 AND 2` → `false`, `NULL NOT BETWEEN` → `true`. Also `compare_values(nil, x)` sorts NULLs first but makes `= NULL` match nothing while `IS DISTINCT`-style semantics are lost. Fix: make `cmp_result`/InExpr/BETWEEN return `nil` when any operand is NULL (except IS NULL), and teach `truthy?` that nil is "unknown" where needed.
8. **[verified]** `src/trash_panda_db/sql/database.cr:1766-1770, 2429-2439` — `is_aggregate_select?` only accepts exactly one select column, and `eval_fn_call` returns `nil` for COUNT/MAX/MIN/SUM/AVG in every other context. `SELECT COUNT(*), v FROM t` returns one row per table row with `COUNT(*) = nil`, and `SELECT COUNT(*), SUM(v) FROM t` returns two rows of nils — silent wrong results. Fix: detect aggregates anywhere in the select list and evaluate all columns through `eval_with_group` over the single implicit group; at minimum raise a clear "aggregate queries with multiple select columns not supported" error.
9. **[verified]** `src/trash_panda_db/sql/database.cr:2046-2111, 2038-2044` — Window frames are almost entirely ignored: any explicit frame except the exact `UNBOUNDED PRECEDING .. CURRENT ROW` shape is computed as a whole-partition aggregate. Verified: `SUM(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW)` returns the partition total for every row instead of 10/30/50/70. `LAST_VALUE` (2042-2044) ignores the frame entirely and always returns the partition's last row. Also `ROWS 1 PRECEDING` (single-bound shorthand) fails to parse (`parser.cr:1083-1091` consumes `ROWS` then errors). Fix: implement per-row frame start/end evaluation for ROWS/RANGE offsets that the parser already captures in `WindowFrameBound.offset`.
10. **[verified]** `src/trash_panda_db/sql/database.cr:2074, 2103` — Window `SUM` accumulates in Float64 then casts `acc_sum.to_i64`, truncating fractional results (verified: 1.5+2.25 ⇒ **3**). Non-numeric values are added as `0.0` yet still counted in `acc_count`, skewing AVG. Fix: track Int64/Float64 accumulator like `compute_aggregate_scan` (1667-1683) and don't count non-numeric values.
11. **[verified]** `src/trash_panda_db/sql/database.cr:2754-2767` (`expr_to_sql`) — DEFAULT expressions are persisted as SQL text, but the BinOp case has no Add/Sub/Mul/Div mapping (falls to `"?"`): `CREATE TABLE d (x INTEGER DEFAULT 1+2)` stores `(1?2)`, and every later INSERT that applies the default dies with "expected RParen got Question ('?')" (verified). Other unhandled exprs (IsNull, InExpr, Subquery…) silently degrade to `"NULL"` (2768-2770), and `CAST` loses its `cast_type`. Fix: complete the operator table (or better: persist the default as the already-parsed AST / cached AST instead of round-tripping through SQL text).
12. **[verified]** `src/trash_panda_db/sql/database.cr:764-773` — INSERT value-count mismatches are mishandled: extra values are silently discarded (`INSERT INTO t2 (id,x) VALUES (1,9,99)` succeeds, dropping 99), too few silently become NULL/defaults, and with an explicit column list `val_exprs[i]` raises a raw Crystal `IndexError` instead of a DB error. Fix: raise `DB::Error` "N values for M columns" on mismatch in both branches.
13. `src/trash_panda_db/sql/database.cr:985-1010, 1252-1286, 1373-1399` — All JOINs are nested loops that re-`scan` and re-`decode` the entire inner table for every outer row (O(N·M) with per-pair `cur_row + j_row` allocations); no hash join, no use of PK/index for equi-join `ON` conditions. UPDATE…FROM and DELETE…USING additionally call `build_joined_schema` **per target row per join** (1257, 1375), allocating full schemas in the inner loop. Fix: detect equi-join keys, build a hash table from the smaller side once, hoist schema construction out of the loops.
14. `src/trash_panda_db/sql/database.cr:2233-2238, 2247-2253` — Subqueries in `IN (SELECT …)` and scalar `(SELECT …)` are re-executed for **every outer row** (N+1 pattern); since correlated references aren't supported anyway, results are constant per statement. Fix: memoize the subquery result per `execute` call (or at least per statement execution).

### Medium

15. **[verified]** `src/trash_panda_db/sql/parser.cr:750-758` + `820-889` — Operator precedence of `||` is inverted relative to comparison: `parse_concat` calls `parse_comparison` for its operands, so `'a' || 'b' = 'ab'` evaluates as `'a' || ('b'='ab')` → `"afalse"` (verified both orders produce garbage). Fix: put concat *above* comparison in the chain (operands at additive level).
16. **[verified]** `src/trash_panda_db/sql/database.cr:2653-2677` (`compare_values`) — Incoherent cross-type comparisons: `String` vs `Int64` compares as strings (`'9' > 10` → true), `9 = '9'` → true but `9.0 = '9'` → false, `Bool` vs non-Bool is "equal" (`then … : 0`), and `Bytes` always compare equal (`X'00' = X'FF'` → true, verified). Fix: implement SQL comparison classes (numeric/text/blob) with consistent coercion; Bytes should compare lexicographically.
17. **[verified]** `src/trash_panda_db/sql/database.cr:1667-1683, 1732-1746` — `SUM` over an empty set or all-NULL set returns `0` instead of NULL (verified). Fix: return nil when no non-NULL value was seen.
18. **[verified]** `src/trash_panda_db/sql/database.cr:2250` — Scalar subquery uses `rows.first?.try(&.first?) || nil`, turning a legitimate `false` result into NULL (`SELECT (SELECT 1 = 0)` → nil, verified). Fix: use `.try(&.first?)` without `|| nil`, or `nil.as(Value)` only when no rows exist.
19. `src/trash_panda_db/sql/parser.cr:380-395` — `ORDER BY` accepts only bare column refs: no expressions (`ORDER BY a + 1` silently becomes `ORDER BY a` — trailing tokens ignored, verified) and no ordinals (`ORDER BY 1` is a parse error, verified). Related: `database.cr:1818-1828` sorts grouped output by the *source-schema* index when the key isn't in the select list (wrong column or silently unsorted), and `order_projected` (1891-1898) falls back to column 0 instead of erroring. Fix: parse general expressions in ORDER BY and resolve against output aliases first, source second.
20. **[verified]** `src/trash_panda_db/sql/database.cr:43-47` (`TableSchema.col_index`) — Ambiguous unqualified columns in JOINs silently resolve to the first match (`SELECT c FROM j1 JOIN j2 …` returns j1.c). Fix: raise "ambiguous column name" when two tables provide the name.
21. `src/trash_panda_db/sql/database.cr:1287-1322, 1401-1418` — UPDATE/DELETE only optimize `pk = const`; unlike exec_select they never use secondary indexes (`col = const`, ranges, BETWEEN), always full-scanning. Fix: reuse `extract_index_lookup`/`extract_index_range`/`extract_index_between` in the update/delete row-collection phase.
22. `src/trash_panda_db/sql/database.cr:813-825` — `INSERT … ON CONFLICT` detects conflicts with a full `bt.scan` per inserted row (O(N) per row ⇒ O(N·M) for multi-row inserts) and treats `NULL = NULL` as a conflict via `compare_values(...) == 0`. Fix: probe with `bt.search(encode_key(rowid))` or the unique index; make NULL comparisons non-matching.
23. `src/trash_panda_db/sql/database.cr:552-560` — ALTER DROP COLUMN deletes covering indexes but only removes `@col_indexes["tbl.dropped_col"]`; composite indexes keyed under another first column leave dangling index names in `@col_indexes`; every consumer nil-checks `@indexes`/`@index_btrees`, so the effect is a lost index fast path, not a wrong result. Fix: filter all `@col_indexes` values for deleted index names.
24. `src/trash_panda_db/sql/database.cr:287-315` — Savepoint names are never validated or matched (`Snapshot` carries no name); `ROLLBACK TO x` / `RELEASE x` always pop the innermost snapshot regardless of name, so out-of-order names desynchronize `@tx_stack` from the WAL savepoint stack (`@pager.wal.pop_savepoint(name)` does use the name). Fix: store the name in `Snapshot`, pop up to the matching frame for ROLLBACK TO, and raise on unknown names.
25. **[verified]** `src/trash_panda_db/sql/lexer.cr:29-80` + `parser.cr:987-1018` — `TRUE`/`FALSE` are not keywords or literals; `SELECT TRUE` is parsed as a column reference and fails ("column reference requires a FROM clause"). Fix: add `KwTrue`/`KwFalse` (or map Ident TRUE/FALSE in `parse_primary`) producing `Lit(true/false)`.
26. `src/trash_panda_db/sql/database.cr:2408-2423` — `like_match` compiles a fresh `Regex` for every row evaluation, and a blanket `rescue false` swallows real errors as "no match". Fix: cache compiled patterns (e.g. a small Hash memo in the evaluator) and let genuine errors propagate.
27. `src/trash_panda_db/sql/lexer.cr:174-217` — Unterminated string literals, quoted identifiers and `X'…'` blobs run to EOF and are accepted silently (no error), producing confusing downstream failures. Fix: raise when the closing quote is never found.
28. `src/trash_panda_db/sql/database.cr:531, 797-802, 2156-2158, 2263-2272` — Column DEFAULT SQL is re-lexed and re-parsed on every INSERT that applies it, and by `row_val_or_default` for rows that lack trailing columns (in-range reads return early), with a fresh `ParamBinder.new([] of Value)` per call. Fix: parse `default_sql` once into a cached AST on `ColSchema`.
29. `src/trash_panda_db/sql/database.cr:393-394` — `EXPLAIN` performs a full table scan just to estimate row count. Fix: track approximate row counts (or read from catalog stats).

### Low

30. `src/trash_panda_db/sql/database.cr:2343-2385` — Integer division floors (`-7 / 2` → -4; SQLite truncates toward zero → -3); division by zero returns NULL, which matches SQLite (an earlier draft wrongly said SQLite raises); string/bool operands are silently coerced or turned into NULL (`'abc' + 1` → NULL, `true + 1` → NULL).
31. **[verified]** `src/trash_panda_db/sql/database.cr:1215, 1904, 929` — Negative `LIMIT` raises a raw `ArgumentError` ("Negative count: -1") instead of a `DB::Error`; SQLite treats `LIMIT -1` as "no limit". Also non-numeric LIMIT text raises `ArgumentError` via `to_i64` → `String#to_i64` (2679-2686).
32. `src/trash_panda_db/sql/database.cr:2289-2301` — Unknown quoted identifiers silently evaluate to their literal text instead of raising "no such column" (`SELECT "nosuch" FROM t` returns the string per row).
33. Dead code: `parser.cr:76-80` `parse_create_table` and `parser.cr:626-630` `parse_drop_table` are never called (the `*_body` variants are used); `database.cr:1174-1176` `scan_count` is incremented and never read; `database.cr:878` `bt = @btrees[stmt.tbl]?` re-get is unused; `database.cr:619-621` deletes and re-inserts the same `@index_btrees` entry (no-op).
34. Duplication: function-call parsing incl. CAST handling is copy-pasted 3× (`parser.cr:452-476`, `940-957`, `991-1011`); JOIN-clause parsing 3× (`parser.cr:299-328`, `519-535`, `561-577`); the select post-processing block (sort/limit/project/distinct) is duplicated across the FROM-subquery, JOIN, and main paths of `exec_select` (`database.cr:905-933`, `1020-1059`, `1185-1220`); `eval_with_group` (1841-1889) re-implements `eval_binop`/`eval_fn_call` cases (COALESCE/NULLIF/IsNull/Like/BinOp); SUM is implemented 3× with divergent semantics (`compute_aggregate`, `compute_aggregate_scan`, window accumulator).
35. `src/trash_panda_db/sql/database.cr:2642-2651` — `truthy?` treats any non-empty string as true (`'0'` is true; SQLite numeric-casts it to false), and `Bytes` always true — divergent WHERE semantics on text columns.
36. `src/trash_panda_db/sql/parser.cr:36-40` + `database.cr:330` — PRAGMA statements are token-swallowed and return success even for nonsense pragmas. `parser.cr:120-130` — `parse_col_def` silently ignores CHECK/REFERENCES/AUTOINCREMENT constraints (accepted then dropped).
37. `src/trash_panda_db/sql/database.cr:1789-1793, 1966-1972` — GROUP BY / window PARTITION keys are built from `.inspect` strings: `1` (Int64) and `1.0` (Float64) land in different groups/partitions; keys are joined with `\x00` but `.inspect` escapes delimiters, so collisions are not reachable; the numeric type split is the real bug. Fix: build typed composite keys (e.g. array of normalized values, or encode with the same scheme as `dedup_rows`).
38. Missing SQL features (with no specs): UNION/INTERSECT/EXCEPT, CTEs (WITH), CASE WHEN, RIGHT/FULL OUTER JOIN, GLOB / LIKE … ESCAPE, ORDER BY expressions & ordinals (finding 19), boolean literals (finding 25), `%` modulo and bitwise operators (lexer raises on `!`-less `%`), `LIMIT x, y` MySQL syntax, multiple statements per `execute` (finding 2), aggregates with multiple select columns (finding 8).

### Missing test coverage (spec/)

- No spec exercises arithmetic/expressions in the SELECT list starting with a column (`SELECT v + 1 FROM t`) — `arithmetic_spec.cr` only tests literal-headed `SELECT 2 + 3` and WHERE-clause arithmetic, which is why finding 1 went unnoticed.
- No tests for multi-column ORDER BY with ties on the later key (the one `ORDER BY dept, rn` in `window_functions_spec.cr:33` has a globally unique-enough secondary key and masks finding 5).
- No tests for aggregate + non-aggregate select columns (finding 8), three-valued NULL logic (finding 7), `DEFAULT` with expressions (finding 11), value-count mismatch on INSERT (finding 12), multiple statements per call (finding 2), ROLLBACK/RELEASE outside transactions and savepoint name mismatches (findings 4, 24), window frames other than running/whole-partition (finding 9), TRUE/FALSE literals, ORDER BY expressions/ordinals, ambiguous join columns, or cross-type comparison semantics.

## Strengths

- Clean, compact AST (`ast.cr`) and a small readable lexer/parser with sensible handling of keywords-as-identifiers, quoted identifiers, `X'..'` blobs and comments.
- `database.cr` keeps secondary indexes consistent across INSERT/UPDATE/DELETE/ALTER (unique enforcement included), and the query planner has real PK / index-equality / index-range / BETWEEN fast paths with an EXPLAIN surface.
- Transactions, nested savepoints, WAL-backed rollback, and committed-only snapshot reads for concurrent readers show careful attention to isolation despite the noted bookkeeping bugs.
- Broad feature surface for an embedded DB: ON CONFLICT upsert with `excluded.`, RETURNING, subqueries (IN/EXISTS/scalar/FROM), window functions (ROW_NUMBER/RANK/DENSE_RANK/LAG/LEAD/NTILE/FIRST_VALUE), GROUP BY/HAVING, string/numeric/time functions, ALTER TABLE with SQLite-compatible pre-migration row padding (`row_val_or_default`).
- Crash-safe file-backed VACUUM via rebuild-and-rename with checkpointing; per-fiber raw-transaction ownership tracking; slow-query logging and lock-free metrics counters.
- Thoughtful spec suite (window functions, query plans, RETURNING, savepoints, reopen persistence) that would catch regressions in the areas it covers.
## Replication and server

All paths are relative to `/home/labros/git_work/dirless/trash-panda-db` unless shown absolute.
Files reviewed: `src/trash_panda_db/replication/raft_node.cr`, `src/trash_panda_db/replication/cipher.cr`,
`src/trash_panda_db/replication/raft_log.cr`, `src/trash_panda_db/replication/messages.cr`,
`src/trash_panda_db/replication/log_entry.cr`, `src/trashpandadb.cr`, `src/hammer.cr`,
`src/check_snapshot.cr`, `spec/replication/*`.

### Critical

1. **critical — `src/trash_panda_db/replication/raft_node.cr:994-1006` (and `:1147-1155`) — snapshot file and snapshot metadata are written non-atomically; a crash in between silently corrupts the state machine with duplicate rows.**
   `take_snapshot` renames the new snapshot into `raft_snapshot.db` (line 1001) and only then writes `raft_snapshot.json` (line 1006). A crash between the two leaves a *new* snapshot file with a *stale* meta (e.g. index 256). On restart `apply_snapshot_if_present` (line 969) rewinds `@last_applied` to the stale meta index and `replay_committed` re-applies log entries the snapshot file already contains — and the constructor comment (lines 151-156) states the btree does not enforce key uniqueness, so re-applied INSERTs create duplicate rows. The same window exists in `handle_install_snapshot` Phase 3 (`File.copy(tmp_path, snap_path)` at 1150, meta write at 1154). The chaos harness (`hammer --chaos`) kills nodes constantly, so this window will be hit in practice.
   *Fix:* make file+meta one atomic unit — e.g. write `raft_snapshot-<idx>.db` and `raft_snapshot-<idx>.json`, fsync both, then atomically rename a small pointer file; or embed the metadata as the first bytes of the snapshot file and, on load, verify `meta.last_included_index` matches the file's own stamp before rewinding `@last_applied`.

### High

2. **high — `src/trash_panda_db/replication/raft_log.cr:134-146` — `replay` silently skips corrupt log lines, shifting every later entry down one index.**
   `@entries` is indexed positionally (`entry_at`/`term_at`, lines 41-53), but a torn/corrupt line in the middle of the JSONL is dropped and all subsequent entries silently move to lower indices. The node then reports wrong terms at wrong indices and can diverge from the leader invisibly; `entry.index` is never validated against the expected slot. *Fix:* stop replay at the first unparseable line (truncate the tail), loudly abort if a corrupt line is followed by valid ones, and assert `entry.index == base_index + slot` for every replayed entry.

3. **high — `src/trash_panda_db/replication/raft_log.cr:120-127` — `install_snapshot` writes log metadata *before* rewriting the log file, so a crash in between scrambles the log.**
   `write_log_meta` (125) sets `base_index = snapshot_index` while `raft_log.jsonl` still contains the old entries; after restart `replay` slots old entries after the new sentinel, producing a log where `entry_at` returns entries at completely wrong indices. `read_log_meta` (lines 203-209) compounds this with a silent `rescue` on corrupt meta. *Fix:* rewrite the file first with an embedded/self-describing base marker, or write both under one atomic rename; make a corrupt meta fatal instead of defaulting to 0.

4. **high — `src/trash_panda_db/replication/raft_node.cr:1009-1010` — `take_snapshot` mutates `RaftLog` from the apply fiber without holding `@mu`, racing connection fibers that mutate it under `@mu`.**
   `@log.entries_after` / `@log.install_snapshot` (which reassign `@entries` and close/reopen `@file` via `rewrite_file`) run unlocked, while `handle_append_entries` calls `@log.append_entries` under `@mu` (line 567) and `handle_install_snapshot` Phase 4 calls `@log.install_snapshot` under `@mu` (line 1163). Interleaving a `rewrite_file` with a concurrent append can lose entries or write to a closed handle. `@last_applied` is also read at line 987 and written at 1020 without the lock. *Fix:* wrap snapshot steps 4-5 (and the `@last_applied` capture) in `@mu.synchronize`, or give `RaftLog` its own internal mutex and take all log mutations through it.

5. **high — `src/trash_panda_db/replication/raft_node.cr:588` + `:654-658` — the success reply carries the follower's raw `last_index`, letting `match_index` exceed the extent of verified agreement and enabling false commits.**
   When `append_entries` appends nothing (all slots already match) but the follower has a longer suffix, the follower replies `success, match_index = its raw last_index`, and the leader stores it unconditionally. Combined with the back-sweep (line 667: `next_index -= MAX_ENTRIES_PER_RPC`), a sweep that lands exactly on the 200-entry boundary can leave a divergent suffix untouched while the reply inflates `match_index`; `advance_commit_index_locked` then counts that follower toward a majority for current-term entries it does not store. Normally the log-matching property forbids this, but the crash-recovery bugs above (#2-#4) break exactly that property, and this bug turns a locally corrupt log into cluster-wide loss of "committed" data. *Fix:* have the follower report `match_index = prev_log_index + entries.size` (the point this RPC verified), and clamp on the leader: `new_match = min(reply.match_index, next_idx - 1 + entries.size)`.

6. **high — `src/trash_panda_db/replication/raft_log.cr:77` + `src/trash_panda_db/replication/raft_node.cr:625-632, 659-668` — a follower whose log is compacted (`base_index > 0`) can never be caught up by a leader that has no snapshot.**
   `append_entries` rejects `prev_index < @base_index` forever; the leader's `needs_snapshot` check requires `@snapshot_last_index > 0` on the *leader*, and the rejection sweep floors `next_index` at 1 (line 667), so the leader loops on `prev=0` rejections indefinitely. This can permanently stall a replica (and lose quorum) whenever a follower had a snapshot installed by an old leader and the new leader never snapshotted (or restarted with `snapshot_last_index == 0`, e.g. corrupt/missing snapshot meta). *Fix:* add a "log compacted / send snapshot" hint to `AppendEntriesReply` and have the leader switch to `send_install_snapshot` when it is set.

7. **high — `src/trash_panda_db/replication/raft_node.cr:249-259, 865-871, 927-941` — a single-server membership change that fails or is truncated wedges the node forever and leaves a phantom member.**
   `propose_add_node` adds the peer to `@peers` before the entry commits (253) and sets `@pending_config_change = true` (249). The flag is only cleared inside `apply_add_node` (940), which runs only if an "add" entry actually applies; if the entry is truncated and overwritten by "sql" entries, the `@pending_config` waiter (resolved only at 867-871 on the "add" path) blocks forever and `@pending_config_change` stays true, so that node can never propose another membership change again even after re-winning leadership. The pre-added peer is also never removed on truncation/step-down, skewing the quorum denominator vs. the rest of the cluster. *Fix:* on step-down and on truncation of the pending config index, remove the uncommitted peer from `@peers`, fail the `@pending_config` waiter, and clear `@pending_config_change`.

8. **high — `src/trashpandadb.cr:206-222` — the client API is unauthenticated; anyone who can reach the client port can inject members via `join` (and arbitrary SQL via `propose`).**
   `handle_client` trusts `node_id`/`raft_addr`/`client_addr` from any TCP client and calls `propose_add_node`, letting an attacker add attacker-controlled members (and, with write forwarding, participate in quorum math), or simply run DDL/DML. The Raft RPC layer has optional ChaCha20 encryption, but the client plane (where the real authority lives) has none. *Fix:* require an auth token/mutual TLS for `join` and `propose`, and at minimum validate that the joining `raft_addr` is not a wildcard (`0.0.0.0`) and matches the observed peer address.

9. **high — `src/trash_panda_db/replication/raft_node.cr:1186-1195` — `load_persistent_state` silently swallows parse errors, resetting `current_term`/`voted_for` to 0.**
   A corrupt `raft_state.json` (torn write, partial disk) makes the node forget it already voted in term T; it can then vote again for a different candidate in term T, violating election safety. *Fix:* treat an unparseable state file as fatal (refuse to start) or recover from a `.bak` copy; at minimum log loudly instead of a bare `rescue`.

### Medium

10. **medium — `src/trash_panda_db/replication/raft_node.cr:325-333` — the Raft accept loop `rescue break`s on any transient error, silently killing the RPC server.**
    A single `EMFILE`/`ECONNABORTED` from `accept?` breaks the loop permanently; the node keeps running but stops receiving votes/heartbeats. The client accept loop (`src/trashpandadb.cr:414-419`) has no rescue at all, so the same error silently kills the client API. *Fix:* log the error and continue (with a short backoff), only break when the server socket is closed.

11. **medium — `src/trash_panda_db/replication/raft_node.cr:339` and `src/trashpandadb.cr:151` — `sock.gets` with no length cap allows memory exhaustion.**
    A hostile client can send an endless line with no newline; the reader buffers it all. *Fix:* read with a hard cap (e.g. reject/close after N MB) or switch to length-prefixed frames with a maximum size.

12. **medium — `src/trashpandadb.cr:214-221, 241-248, 119-130` — write forwarding can loop forever and mis-handle errors.**
    On the leader, any `DB::Error` (including plain SQL failures) enters the "forward to leader" branch; if `--client-peer` lists the node's own ID (only `--peer` is validated — `validate_explicit_peers!` at lines 45-52 ignores `--client-peer`), the leader forwards to itself endlessly, amplifying connections. Two mis-configured followers can ping-pong the same way (no hop limit / no `forwarded` flag). `forward_to` also uses `addr.split(":", 2)` (broken for IPv6) and leaks the socket on exceptions (`fwd.close` not in `ensure`). *Fix:* never forward when `leader == node.node_id`, add a `"forwarded": true` marker refused on receipt, validate `--client-peer` for self-entries, use `ensure` for socket close.

13. **medium — `src/trashpandadb.cr:129` (also `spec/replication/podman_spec.cr:45`; line 125 is a static literal) — raw `#{ex.message}` interpolated into hand-built JSON produces invalid JSON.**
    Any error message containing `"` or a newline breaks the response (and the forwarding protocol). `src/hammer.cr:57` does it correctly with `.to_json`. *Fix:* use `ex.message.to_json` or `JSON.build` everywhere.

14. **medium — `src/trash_panda_db/replication/raft_node.cr:232, 473-480` — `propose` can block forever and `@pending` grows without bound.**
    `reply_ch.receive` has no timeout and `step_down_locked` never fails outstanding proposals; a proposal whose index is truncated and never rewritten at that index hangs the client indefinitely while its `@pending` entry accumulates. *Fix:* fail all `@pending`/`@pending_config` entries when stepping down or truncating, and add a bounded wait to `propose`.

15. **medium — `src/trashpandadb.cr:423-457` — the `--join` protocol sends wildcard listen addresses and mishandles "already a member".**
    The join payload transmits `raft_addr` verbatim, so the defaults `0.0.0.0:9001` / `0.0.0.0:9002` are stored as the peer's reachable address and the leader then "replicates" to `0.0.0.0` (itself). If a retry arrives after the entry committed, the leader answers "already a cluster member", which the joiner classifies as a hard failure and never calls `finish_joining`, leaving the node permanently non-electing. *Fix:* require routable addresses (or substitute the observed remote IP on the leader), and treat "already a cluster member" as success so `finish_joining` is called.

16. **medium — `src/trash_panda_db/replication/raft_node.cr:1265-1289` — `inline_args` substitutes `?` placeholders blindly, including inside string literals.**
    `propose("INSERT INTO t VALUES ('a?b', ?)", [x])` corrupts the literal `'a?b'`; extra args are silently dropped. *Fix:* track quote state while scanning (skip `?` inside `'...'`/`X'...'`), or replicate parameters as structured data instead of splicing them into SQL text.

17. **medium — `src/trash_panda_db/replication/raft_node.cr:1199-1220, 1044-1057` — per-RPC TCP connections and layered encodings are the dominant replication overhead.**
    Every RPC (including every 50 ms heartbeat per peer) opens a fresh TCP connection, JSON-encodes the payload, base64-encodes the ciphertext (`encrypt_wire`), and for snapshots base64-encodes each 256 KB chunk *inside* the JSON before the whole message is encrypted and base64'd again — roughly 1.8× the raw bytes (1.33²) plus a connect/close per message and per chunk. *Fix:* keep persistent per-peer connections with length-prefixed binary frames (raw ciphertext, raw chunk bytes), and batch/piggyback heartbeats.

18. **medium — `src/trash_panda_db/replication/cipher.cr:31-60` — ChaCha20-Poly1305 with random 96-bit nonces has no replay protection and no AAD binding.**
    Random nonces give a ~2^32-message birthday safety limit per key with no reuse detection; more importantly, messages carry no sequence number or associated data, so a network attacker can replay captured ciphertexts (stale `AppendEntries`, `InstallSnapshot`, `RequestVote`) indefinitely. The key itself is read from `TPDB_REPLICATION_KEY` (env visible in `ps`), kept in memory un-zeroed, printed partially by `hammer.cr:123`, and passed on the `podman run` command line by `hammer.cr:145`. *Fix:* derive the nonce from a per-direction counter (or use a random 96-bit nonce but rotate keys well below 2^32 msgs), bind direction+sequence as AAD and reject replays, and pass the key via env-file/secret mount.

19. **medium — `src/trash_panda_db/replication/raft_node.cr:518-553` — vote/pre-vote handlers do not check candidate membership; any host that can reach the Raft port can force endless leader changes.**
    A rogue client sends `RequestVote` with an ever-higher term; `step_down_locked` (520) forces the leader down and ratchets `current_term` up each time — a trivial cluster-wide disruption DoS (the Raft port is plaintext unless `TPDB_REPLICATION_KEY` is set). `spec/replication/raft_node_spec.cr:236-261` currently codifies this behavior as expected. *Fix:* reject votes/pre-votes from IDs that are not current members, and treat unauthenticated Raft ports as a deployment error (require the cipher).

20. **medium — `src/trash_panda_db/replication/raft_node.cr:491-513` — `request_pre_votes` can hang the election fiber and has no timeout.**
    It spawns one sender per `@peers.each` snapshot but then waits `@peers.size.times { done.receive }` on a re-read count; if a concurrent `apply_add_node` grows `@peers` in between, one extra `receive` blocks forever and that node never runs another election. The wait also has no deadline (each `send_rpc` may take ~12 s of connect/read timeouts). *Fix:* capture the peer list once (iterate the captured array for both spawn and count) and bound the wait with a select/timeout.

21. **medium — `src/trash_panda_db/replication/raft_node.cr:1104-1134` — snapshot transfer: concurrent chunk writes can interleave and the transfer file is unbounded.**
    Phase 1 validates offsets under `@mu`, but Phase 2 writes outside it; two in-flight chunk handlers (e.g. a stale leader overlapping a new one, or a retransmit) can interleave the `offset == 0` `"wb"` truncate with `"r+b"` writes and corrupt the assembled snapshot that is then installed. `@xfer_offset`/the `.transfer` file also grow without limit from a hostile "leader" (disk exhaustion). *Fix:* serialize chunk writes per transfer (a transfer mutex or write under `@mu`), reject chunks whose `last_included_index`/term supersede an in-progress write atomically, and cap total transfer size.

22. **medium — `src/trash_panda_db/replication/raft_node.cr:659-668` — the rejected-append back-sweep needs O(n/200) round trips and re-serializes 200 entries per probe.**
    `next_index -= MAX_ENTRIES_PER_RPC` per rejection means a follower that is 100k entries behind takes ~500 RPCs (each building/encrypting a 200-entry batch) before parity; the reply's follower `last_index` hint is not used to jump. *Fix:* on rejection set `next_index` directly to the follower's reported `match_index + 1` (clamped), and/or include a conflict term in the reply for a classic "jump to first index of conflicting term" step.

23. **medium — `src/trashpandadb.cr:251-261` — API asymmetry and timeout mismatch in the client protocol.**
    `propose`/`join` transparently forward to the leader but `query` does not, so followers answer `{"ok":false,"error":"not the leader"}` for reads — inconsistent for clients. Meanwhile `forward_to` waits up to 30 s while the client-facing socket is on a 5 s read timeout and `hammer` gives up at 10 s, so forwarded writes routinely outlive their client connections (result written to a closed socket, silently dropped). *Fix:* forward `query` too (or document and return a structured "redirect" with the leader's client address), and align the timeout chain (client ≥ forward ≥ internal).

### Low

24. **low — `src/trash_panda_db/replication/raft_node.cr:744-751` — `wait_applied` busy-spins with `Fiber.yield`.**
    Under concurrent linearizable reads this burns CPU and the fixed 500 ms deadline causes spurious "read-index wait timed out" on a busy apply loop. *Fix:* wait on a condition/channel signalled by the apply loop.

25. **low — `src/trash_panda_db/replication/raft_node.cr:674-689` — `advance_commit_index_locked` rescans from `commit_index + 1` on every ack; it breaks at the first index without a majority, so the cost is amortized O(entries × peers) across advancing acks, not O(uncommitted tail × peers) per reply.**
    *Fix:* optional: compute the median of `match_index` values and set `commit_index` directly (guarded by the current-term rule).

26. **low — `src/trash_panda_db/replication/raft_node.cr:1251-1253` — `snapshot_meta_path` uses `snap_path.sub(".db", ".json")` (first occurrence anywhere in the path).**
    A data dir whose path contains `.db` earlier (e.g. `/var/lib/my.db.backup/`) maps to the wrong meta file. *Fix:* derive the meta path from the exact suffix (e.g. `snap_path[0..-4] + ".json"` or a separate constructor parameter).

27. **low — `src/trash_panda_db/replication/raft_node.cr:352` — bare `rescue` in `handle_connection` swallows every error without logging.**
    Malformed JSON, cipher mismatches (key set on one node only), and disk errors during handling are all invisible. *Fix:* log at debug/warn with peer address at least.

28. **low — `src/trash_panda_db/replication/raft_node.cr:351` — reply writes have no `write_timeout`; a client that never reads pins the handler fiber forever.**
    *Fix:* set `sock.write_timeout` alongside `read_timeout`.

29. **low — `src/trash_panda_db/replication/raft_node.cr:713-739` — `send_read_heartbeat` fibers leak when the 300 ms timeout fires before all senders complete.**
    `done` has capacity 1; late senders block on `done.send` forever (the `rescue` never triggers — a blocked send doesn't raise). *Fix:* make `done` buffered for the full peer count or use an `Atomic` counter with a deadline.

30. **low — `src/trash_panda_db/replication/raft_node.cr:1235-1242` — `parse_peers` raises a cryptic `IndexError` on a malformed `--peer` spec without `=`.**
    *Fix:* validate and raise `ArgumentError` with the offending spec.

31. **low — `src/hammer.cr:61, 123, 145` — harness hygiene: key material on the command line and in stdout, and IPv6-hostile `addr.split(":")`.**
    `podman run -e TPDB_REPLICATION_KEY=...` exposes the key in `ps`; line 123 prints 8 key bytes. *Fix:* use `--env-file`, print only "encryption enabled".

32. **low — `src/check_snapshot.cr:39-40` — the snapshot inspector opens `raft_snapshot.db` read-write via `Pager.new`.**
    Running it against a live node's data dir can mutate the snapshot it is meant to inspect. *Fix:* open read-only (or copy first).

33. **low — `src/trash_panda_db/replication/raft_log.cr:82-97` — `append_entries` stores entries positionally and never validates `entry.index`.**
    A buggy/hostile leader can smuggle entries whose `index` fields disagree with their slot; nothing cross-checks. *Fix:* assert `entry.index == expected_slot_index` and reject the batch otherwise.

34. **low — constants interplay in `src/trash_panda_db/replication/raft_node.cr:10-14` — `send_rpc`'s 10 s read timeout far exceeds the 2-4 s election timeout.**
    A stalled peer pins a replicate fiber (and, via `@replicating`, all further replication to that peer) for 10 s while elections churn; with `HEARTBEAT_INTERVAL = 50` ms and per-connection RPCs the baseline is ~20 connections/sec/peer. *Fix:* bring RPC timeouts under the election timeout (or add leader-lease logic) and consider a less aggressive heartbeat once persistent connections exist.

### Strengths

- Pre-vote phase (`request_pre_votes`, raft_node.cr:484) with a non-mutating handler (539) genuinely prevents term inflation and disruption from stale/restarted nodes, and the 1 s startup grace (line 134) avoids restart-induced leader flapping.
- Read-index protocol for linearizable reads (raft_node.cr:274-300, 696-740) with quorum heartbeat confirmation and an applied-state wait is implemented correctly (quorum math checks out for 2..N nodes).
- Commit rule correctly only advances on current-term entries with a majority (`advance_commit_index_locked`, 674), and `become_leader_locked` appends the per-term no-op entry — the two classic Raft footguns are handled.
- The apply-loop concurrency design is careful: non-blocking `notify_apply` with an explicit deadlock note (753-763), the mid-batch truncation guard (828-835), the `@replicating` single-flight set, and pending-proposal term checks that fail overwritten writes instead of acking them (852-863).
- `take_snapshot` captures the snapshot index once and does the file swap via atomic rename; `send_install_snapshot` copies the file under `@mu` to close the TOCTOU window (1033-1042).
- Crash-recovery thinking is pervasive and documented (recreate-pager rationale at 151-162, `@apply_reset` phantom-row reconciliation at 571-580 and 801-820).
- `SQL::Database` is internally serialized with a reentrant mutex, so the query/local_query/apply-loop overlap on the shared DB is safe at that layer.
- The spec suite covers election, replication, restart recovery, membership add, encrypted transport, and includes targeted regression tests (e.g. truncated-suffix handling in `raft_log_spec.cr`); `hammer.cr`'s convergence checker is thoughtful about chaos-induced "committed but unacked" writes.
## Build, packaging, tests, docs

Ordered by severity. All paths absolute. Verified measurements: full suite excluding `spec/replication/podman_spec.cr` passes on this host (Crystal 1.22.3): **739 examples, 0 failures, 5 pending, 50.5 s**.

### High

1. **/home/labros/git_work/dirless/trash-panda-db/.github/workflows/rpm.yml:3-8** — CI never runs the test suite: the workflow has only `binary`, `rpm`, and `release` jobs, and `on:` has no `pull_request` trigger, so neither pushes nor PRs ever execute `crystal spec`. Fix: add a `test` job (matrix over `ubuntu-latest` + `ubuntu-24.04-arm`) running `shards install && crystal spec --no-color`, make `binary`/`rpm` `needs: test`, and add `pull_request:` to the trigger list.

2. **/home/labros/git_work/dirless/trash-panda-db/spec/replication/podman_spec.cr:81** — The "skip" guard is broken: `pending "podman not available" unless podman_available?` registers only one *pending example*; the five real `it` blocks (lines 97-188) still execute without podman and fail on `system("podman ...").should be_true`. I verified Crystal's semantics empirically (`pending` + failing `it` → "2 examples, 1 failures, 1 pending"), so `crystal spec` / `just test` fail on any machine without podman, contradicting the claims at README.md:475 and AGENTS.md:24. Fix: guard each example (`it "..." do ... end if podman_available?`) or abort the describe early (e.g. wrap examples in `if podman_available? ... end`) and update the doc claims.

3. **/home/labros/git_work/dirless/trash-panda-db/package/trash-panda-db.spec:7** — `License: MIT` is wrong: LICENSE, shard.yml, and the README badge all say Apache-2.0. Every shipped RPM carries incorrect license metadata. Fix: change to `License: Apache-2.0` (SPDX identifier accepted by Fedora) and add the missing `%license LICENSE` to `%files` (see next item).

### Medium

4. **/home/labros/git_work/dirless/trash-panda-db/package/trash-panda-db.spec:49-53** — `%files` has no `%license LICENSE` (and no `%doc README.md`); I extracted the built 0.8.12 RPM payload and it contains only `usr/bin/trashpandadb`, the unit, the env file, and the state dir — the license text is not packaged, violating RPM packaging guidelines. Fix: `COPY` the repo root's LICENSE into the buildroot (or `%license` from `/tmp`) and add `%license LICENSE` + `%doc README.md` to `%files`.

5. **/home/labros/git_work/dirless/trash-panda-db/package/trashpandadb.service:4-17** — The unit has zero hardening and runs a shell: no `ProtectSystem=strict`, `ProtectHome=true`, `PrivateTmp=true`, `NoNewPrivileges=true`, `ReadWritePaths=/var/lib/trashpandadb`, `RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX`, `LimitNOFILE=65536` (one FD per client connection; the pager holds only the data file and WAL), and `After=network.target` (line 4) is wrong for DNS peer discovery — nodes can start before DNS is usable. Fix: add the hardening block + `LimitNOFILE`, change to `Wants=network-online.target` + `After=network-online.target`, and consider replacing the `/bin/sh -c` wrapper (lines 11-16) with `EnvironmentFile`-provided full arguments or a small wrapper script to drop the shell quoting hazard.

6. **/home/labros/git_work/dirless/trash-panda-db/README.md:95** — Doc contradicts code: "Auto-checkpointed to the main file when ≥ 64 dirty pages accumulate" but `should_checkpoint?` at /home/labros/git_work/dirless/trash-panda-db/src/trash_panda_db/storage/pager.cr:245-247 checkpoints on **every commit** whenever any committed pages exist (the 0.8.0 changelog entry itself says "threshold lowered from 64 pages to 1 page"). Same stale claim in AGENTS.md:46. Fix: update both to "checkpointed on every commit (WAL kept empty)"; the README's separate durability section (APPLY_FLUSH_INTERVAL=200, SNAPSHOT_INTERVAL=256) is accurate and can stay.

7. **/home/labros/git_work/dirless/trash-panda-db/package/trash-panda-db.spec:55-56** — `%changelog` top entry is `0.8.5-1` while shard.yml is `0.8.12`; versions 0.8.6–0.8.12 have no changelog entries, and justfile `release` (line 69) tells release readers "See changelog in package/trash-panda-db.spec", so users land on a stale file. Fix: add changelog entries for each release (or drop the pointer and use `gh release` notes generated from git log).

8. **/home/labros/git_work/dirless/trash-panda-db/README.md:491** — Doc contradicts Testing.md: README's "Quick summary: 3-node cluster, 20 writers, 30 seconds — 25,330 writes, 0 failures, 844 writes/s" vs Testing.md's measured 3-node run with identical parameters (128,880 writes, 4,289 writes/s). Fix: make the README quote the Testing.md numbers (or state the run differed, e.g. chaos mode).

9. **/home/labros/git_work/dirless/trash-panda-db/web/index.html:189,288** — Landing page says "MIT" (badge) and "MIT License" (footer) but the project is Apache-2.0. Fix: change both to "Apache-2.0".

10. **/home/labros/git_work/dirless/trash-panda-db/.github/workflows/rpm.yml:21,49,77,83** — All actions are floating tags: `actions/checkout@v4`, `actions/upload-artifact@v4` (x2), `actions/download-artifact@v4`, and third-party `softprops/action-gh-release@v2`. Fix: pin every action to a full commit SHA (with a `# vX` comment), especially the third-party release action that holds `contents: write`.

11. **/home/labros/git_work/dirless/trash-panda-db/Containerfile:6, Containerfile.binary:6, Containerfile.rpm:10** — `crystallang/crystal:latest-alpine` is a moving target: release binaries/RPMs are not reproducible and a new compiler can silently break builds; `docker.io/fedora:41` (Containerfile.rpm:20,31) is tag-pinned at best. Fix: pin the Crystal image to a version tag matching the minimum supported (e.g. `1.20-alpine`) plus digest, and digest-pin Fedora.

12. **/home/labros/git_work/dirless/trash-panda-db/spec/replication/raft_node_spec.cr:225,256,278,292,314,339,402,430** — Flaky patterns: fixed `sleep`s (`sleep 600.milliseconds # wait for heartbeats to replicate all entries` at line 292, `sleep 150.milliseconds` before asserting query results at line 430, etc.) are used where the file already has proper polling helpers (`wait_for_leader`, `wait_role`). On loaded CI these will race. Fix: replace each fixed sleep with a bounded poll loop (e.g. `wait_until { follower rows == 5 }`) as done elsewhere in the file.

13. **/home/labros/git_work/dirless/trash-panda-db/spec/replication/podman_spec.cr:23-29,89** — `find_free_port` is a TOCTOU race (the probe socket is closed before the container binds). The duplicate-port risk is low on Linux (ephemeral ports are allocated sequentially and a bare listener leaves no TIME_WAIT), but the close-before-bind window is real. Fix: keep the probe sockets open until the containers start, or retry container start on bind failure.

14. **/home/labros/git_work/dirless/trash-panda-db/spec/replication/raft_node_spec.cr:198-226 (and similar examples)** — Cleanup is not failure-safe: `setups.each { |s| s.node.stop }` runs only after assertions; if `leader_setup.should_not be_nil` or a row-count check fails, running Raft nodes (fibers, sockets, ports) leak into subsequent examples and can cascade failures. Fix: wrap example bodies in `begin/ensure ... node.stop rescue nil` or move `stop` into an `after_each`.

15. **/home/labros/git_work/dirless/trash-panda-db/justfile:64-69** — `release` races with CI: pushing the tag triggers the workflow's `release` job (softprops) *and* `gh release create` runs locally — one will fail or double-publish, and the local path ships only the x86_64 RPM while CI attaches both RPMs and both binaries. It also runs no tests before tagging and `git push origin main --tags` pushes every local tag. Fix: make `release` only tag+push and let CI publish (delete the `gh release create`), or gate on `gh release view` and run `just test` first; push just the new tag (`git push origin v{{version}}`).

16. **Test-coverage gaps** — The `join` and `query` client-API handlers (`trashpandadb.cr:206`) have no spec (`propose`/`local_query` are exercised in `spec/replication/podman_spec.cr`, and the joining flow in `raft_node_spec.cr`), and the shipped recovery tool `src/check_snapshot.cr` has no spec at all. Fix: add an in-process spec that boots `RaftNodeServer` on a free port and drives the five client actions over TCP (the `raft_node_spec.cr` helpers make this cheap), plus a spec for `check_snapshot` on a crafted snapshot dir.

### Low

17. **/home/labros/git_work/dirless/trash-panda-db/AGENTS.md (untracked), /home/labros/git_work/dirless/trash-panda-db/.gitignore:26** — Inconsistent agent-doc handling: `CLAUDE.md` is gitignored but no longer exists, while its successor `AGENTS.md` (containing the versioning policy and contributor commands) is untracked and unignored (`git status` shows `?? AGENTS.md`) — easy to lose. Fix: commit `AGENTS.md` and remove the stale `CLAUDE.md` ignore line (or add `AGENTS.md` to `.gitignore` if intentionally local-only).

18. **/home/labros/git_work/dirless/trash-panda-db/README.md:470** — `crystal spec spec/sql_spec.cr` references a file that does not exist. Fix: point at `spec/sql_completeness_spec.cr` / `spec/db_spec.cr`.

19. **/home/labros/git_work/dirless/trash-panda-db/README.md:121** — "Build the container image (binary must exist first)" is stale: `Containerfile` compiles `src/trashpandadb.cr` inside the builder stage and needs no host binary. Fix: drop the parenthetical.

20. **/home/labros/git_work/dirless/trash-panda-db/README.md:41,423-426** — Stale placeholders: the shard.yml snippet still says `github: your-org/trash-panda-db` (web/index.html correctly says `dirless`), and the RPM examples use `trash-panda-db-0.4.0-1.*.rpm` while the current version is 0.8.12. Fix: `dirless/trash-panda-db` and version-agnostic `sudo rpm -i trash-panda-db-<version>-1.x86_64.rpm`.

21. **/home/labros/git_work/dirless/trash-panda-db/Containerfile.rpm:24-28** — The `VERSION` build-arg is used unchecked (`rpmbuild --define "version ${VERSION}"`); `dist/` in the workdir contains `trash-panda-db-0.0.0-1.x86_64.rpm`, evidence a build ran without a sane version. Fix: `RUN test -n "$VERSION"` (or validate `X.Y.Z` regex) before `rpmbuild`.

22. **/home/labros/git_work/dirless/trash-panda-db/spec/spec_helper.cr:8-22** — All top-level specs share one fixed `./test.tpdb` in the repo root (two concurrent `crystal spec` runs collide), the `ensure` blocks delete `test.tpdb` and `test.tpdb-wal` but never `test.tpdb-shm` (unused by the code today; `.gitignore:15` anticipates it), and a killed run leaves artifacts behind (a stray `test.tpdb-wal` was present in the workdir at review start). Fix: use a per-process temp path (like `spec/storage/spec_helper.cr` does) and delete the `-shm` sibling too.

23. **/home/labros/git_work/dirless/trash-panda-db/spec/debug_serialization.cr:1** — Dead debug script (hex-dumps the DB file with `puts`) committed under `spec/`; it is never executed since it doesn't match `*_spec.cr`. Fix: delete it or move it to a `scripts/` dir.

24. **/home/labros/git_work/dirless/trash-panda-db/justfile:18-22** — `build-dev` runs `strip --strip-all` on the "debug" build, making backtraces and gdb/valgrind useless precisely where symbols matter. Fix: strip only in `build`/`build-hammer`, keep symbols in `build-dev`.

25. **/home/labros/git_work/dirless/trash-panda-db/package/trashpandadb.service:10** — `EnvironmentFile=-/etc/trashpandadb/env` is optional but `${RAFT_PORT}`/`${CLIENT_PORT}` have no defaults, so a missing env file makes the ports default to 0 and the node silently binds random ephemeral ports instead of failing clearly. Fix: default the vars in the unit (`Environment=RAFT_PORT=9001` etc. before the EnvironmentFile line) or drop the `-` so the file is required.

26. **/home/labros/git_work/dirless/trash-panda-db/package/trash-panda-db.spec:33,49-53** — The `%{_sysconfdir}/trashpandadb` directory created in `%install` is not owned in `%files` (I confirmed the built 0.8.12 payload lists `./etc/trashpandadb/env` but no `./etc/trashpandadb` dir entry) — it survives uninstall as an orphan. Fix: add `%dir %attr(0750, root, trashpandadb) %{_sysconfdir}/trashpandadb` to `%files`.

27. **/home/labros/git_work/dirless/trash-panda-db/package/trash-panda-db.spec:17** — `%description` still claims "No system library dependencies beyond libpcre2" while the changelog (0.6.1) says the binary is fully static and `Requires: pcre2` was removed — the description contradicts the package it ships in. Fix: reword to "fully static binary, no runtime dependencies".

28. **/home/labros/git_work/dirless/trash-panda-db/.github/workflows/rpm.yml:8-13** — No CI coverage of macOS (the embedded crystal-db driver is pure Crystal and usable there) and no job that builds against the *minimum* supported Crystal (shard.yml `crystal: ">= 1.20.0"`) — only whatever `latest-alpine` currently ships. Fix: add a test matrix dimension `crystal: [1.20.0, latest]` and optionally a `macos-latest` test job for the embedded path.

### Strengths

- Version single-sourcing is well designed: `shard.yml` is authoritative, both justfile (`justfile:8`) and CI (`rpm.yml:53`) extract it with the same `grep|sed`, and the RPM spec injects it via `%{version}` so the filename can't drift — the constant-bump bug this replaced (documented in the 0.8.5 changelog) can't recur.
- Repo hygiene is solid: no build artifacts tracked (binaries, `dist/`, `lib/`, `*.tpdb*` all ignored; commit 103824b removed the previously tracked binary), `shard.lock` tracked, and only intended sources in `git ls-files`.
- CI builds real artifacts for both release architectures on native runners (`ubuntu-latest` + `ubuntu-24.04-arm`) rather than under QEMU, and publishes binaries *and* RPMs per arch on tags.
- The RPM builds a fully static musl binary in a builder stage and packages from a minimal Fedora stage — the shipped RPM has genuinely zero runtime dependencies, and `%config(noreplace)`, `%systemd_*` scriptlets, a dedicated system user, and a `%dir`-owned state directory are all done correctly.
- Test suite quality is genuinely good where it exists: 739 examples pass in ~50 s, `spec/db_spec.cr` runs upstream `DB::DriverSpecs`, storage specs use isolated per-process temp paths, and the Raft specs use bounded polling helpers (`wait_for_leader`/`wait_role`) in most places.
- Documentation is unusually thorough for the project's size: the durability section (SNAPSHOT_INTERVAL=256 / APPLY_FLUSH_INTERVAL=200 verified against `raft_node.cr:28,794`), the backup/restore runbook, and Testing.md's hammer flag reference all match the code.
