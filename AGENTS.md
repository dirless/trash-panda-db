# AGENTS.md — TrashPandaDB

A pure Crystal embedded SQL database with Raft replication and crystal-db
compatibility. No C bindings, no system library dependencies. Crystal ≥ 1.20,
single runtime dependency: `crystal-lang/crystal-db`.

## Commands

```bash
shards install                # first-time setup (lib/ is gitignored)
just lint                     # Ameba 1.7 over src/ and spec/ (rules in .ameba.yml)
crystal run spec/minitest_entry.cr --no-color  # full Minitest suite; also: just test
crystal run spec/db_spec.cr --no-color         # crystal-db conformance suite (stdlib Spec)
crystal run spec/storage/wal_spec.cr --no-color  # single file (any spec file works alone)
crystal run spec/replication/raft_node_spec.cr --no-color  # Raft state machine
```

- `just build` / `just build-dev` — release / fast debug build to `bin/trashpandadb` (both strip the binary).
- `just build-hammer` — load-test harness (`src/hammer.cr`).
- `just build-image` — container image via Podman (`Containerfile`).
- `just rpm-x86` / `rpm-aarch64` / `rpm-all` — RPMs into `dist/`.
- `just release` — run tests, tag `v{version}`, push only that tag; CI publishes the GitHub release (RPMs and binaries for both arches).
- `just install` — release build copied to `/usr/local/bin` (needs sudo).
- `just lint` — Ameba 1.7.0 with the rules in `.ameba.yml`; it needs an `ameba`
  1.7.0 binary on `PATH` (CI downloads the prebuilt release binary, since the
  dev shard has to be built against stock Crystal: compiler forks that turn
  `Crystal::Location` into a struct cannot build Ameba 1.7, which reopens it as
  a class).

`spec/replication/podman_spec.cr` self-skips (with a printed reason) when
podman is missing/unusable or `TPDB_SKIP_PODMAN=1` — a full local suite run
does not require container tooling. `TPDB_REQUIRE_PODMAN=1` (CI `podman` job,
`just test-podman`) turns that skip into a failure. See Testing.md.

## Versioning

**`shard.yml` is the single source of truth for the version.** The justfile and
CI extract it with `grep` for the RPM filename and release tag; `package/trash-panda-db.spec`
is kept in sync. Bump it in `shard.yml` and everything else follows.

Note: `TrashPandaDB::VERSION = "0.1.0"` in `src/trash_panda_db.cr` is a dead
constant — do not "fix" it as part of version bumps; it is unused.

## Architecture

Three layers, wired together in `src/trash_panda_db.cr` (explicit require order
matters — storage before sql, sql before driver):

- **`src/trash_panda_db/storage/`** — page-based storage engine.
  - 4 KB pages (`constants.cr` holds every on-disk layout constant; header
    layouts are documented as byte-offset comments there).
  - `pager.cr` — page read/write, WAL checkpointing, free-list, format-version
    migration on open.
  - `wal.cr` — write-ahead log; checkpointed on every commit (WAL kept empty);
    replayed on open.
  - `btree.cr` — one B+ tree per table/index, rooted at a catalog-tracked page.
    Overflow pages for large values (bit 31 of leaf cell val_size).
  - `catalog.cr` — multi-page catalog of table schemas / roots / index metadata.
  - `row_codec.cr` — compact binary row encoding (big-endian Int64 keys for
    sort order).

- **`src/trash_panda_db/sql/`** — SQL engine, independent of the driver layer.
  - `lexer.cr` → `parser.cr` → `ast.cr` → `database.cr` (execution + the
    planner/optimizer). `sql/database.cr` is the largest file (~2800 lines)
    and central execution engine; nearly every SQL feature lands there.
  - `SQL::Database` takes a `Storage::Pager` — it has no file/URI knowledge.

- **`src/trash_panda_db/replication/`** — Raft consensus.
  - `raft_node.cr` — state machine (elections, log replication, snapshots,
    single-server membership changes via `--join`).
  - Key constants at the top of `raft_node.cr`: election timeout 2000–4000 ms,
    heartbeat 50 ms, `SNAPSHOT_INTERVAL = 256`, `MAX_ENTRIES_PER_RPC = 200`.
    Spec timeouts assume this 2000–4000 ms election window.
  - `cipher.cr` — optional ChaCha20-Poly1305 RPC encryption via
    `TPDB_REPLICATION_KEY` (64-hex-char env var).
  - Writes are replicated as verbatim SQL strings in the Raft log.

### Entry points

| File | Purpose |
|---|---|
| `src/trash-panda-db.cr` | shard require root (`require "trash-panda-db"`) |
| `src/trashpandadb.cr` | standalone Raft server binary (CLI flags, JSON-over-TCP client API) |
| `src/hammer.cr` | load/chaos test harness (see Testing.md) |
| `src/check_snapshot.cr` | debug utility: dump a node's snapshot/log state |

### crystal-db drivers (two of them)

- `TrashPandaDB::Driver` (embedded): URI `trashpanda:/path/to/file.tpdb` or
  `trashpanda::memory:`. All pooled connections **share one `SQL::Database`
  and one `Pager`** created by `ConnectionBuilder` — data is visible across
  connections. Consequently `Connection#do_close` deliberately does **not**
  close the pager (closing it would destroy the DB for remaining pool
  connections); the pager is flushed per-statement instead. Do not "fix" this.
- `TrashPandaDB::RaftDriver`: URI `trashpandaraft://host:port`. The Raft
  server is request-per-connection, so each statement opens a fresh TCP
  connection. SELECT/EXPLAIN/PRAGMA route to `query`, everything else to
  `propose`; transactions work because the leader serialises via mutex.

## Testing patterns

- The specs run on Minitest (`lib/minitest`, a development dependency), not
  stdlib Spec. Every suite is a `Minitest::Test` subclass deriving from
  `TPDBTest` in `spec/minitest_helper.cr`, which adds `assert_raises_matching`.
  Use `assert_*`/`refute_*` calls, `def test_...` methods, `setup`/`teardown`,
  and `skip` for a deliberately skipped example.
- `spec/minitest_entry.cr` is the explicit, alphabetically ordered require list
  for the whole Minitest suite. When you add a spec file, add it there;
  `spec_helper.cr` itself does not glob.
- Top-level specs exercise SQL through the crystal-db API using helpers in
  `spec/test_helper.cr` (re-exported by `spec/spec_helper.cr`): `with_db`,
  `with_cnn`, `with_mem_db` — all delete `test.tpdb` and `test.tpdb-wal`
  around the block. Reuse these; don't hand-roll file cleanup.
- `spec/db_spec.cr` runs the upstream `DB::DriverSpecs` conformance suite —
  the compatibility contract with crystal-db. It stays on stdlib Spec and is
  bootstrapped from `spec/db_helper.cr`; it must run in its own binary because
  Minitest defines its own `describe`/`it` macros. `just test` runs both
  binaries. `spec/granite_compat_spec.cr` and
  `spec/dirless_compat_spec.cr` pin compatibility with those libraries.
- `spec/storage/` specs test the pager/btree/catalog directly via
  `with_tmp_path` (their own `spec_helper.cr`), using `/tmp` paths.
- Run one file directly: `crystal run spec/storage/wal_spec.cr --no-color`.
  Minitest accepts `-n PATTERN` to filter by test name and `--seed` to make
  the shuffled order reproducible.
- Compatibility specs and migrations have bitten before: when changing row
  encoding or ALTER TABLE behavior, check `orderby_migration_spec.cr`,
  `typed_read_spec.cr`, `alter_table_spec.cr` — they cover pre-migration rows
  written by older format versions.
- New SQL features usually warrant both a feature spec (e.g.
  `window_functions_spec.cr`) and, if it affects results, a `sql_completeness_spec.cr`
  entry.

## Conventions & gotchas

- **Commits**: one-line imperative summaries, no conventional-commit prefixes.
  Version bumps are separate commits (`Bump to 0.8.10` / `v0.8.6: ...`).
- **No comments unless load-bearing** — but the existing codebase uses long
  block comments to document on-disk binary layouts, safety reasoning, and
  subtle concurrency decisions. Match that: comment *why*, with the reasoning,
  for anything involving durability, quorum safety, or shared state.
- Durability rule: every on-disk metadata write must be `fsync` + atomic
  rename + parent-dir `fsync` (see README "Durability guarantees"). New
  persistence code must follow it.
- The DB file format is versioned (`DB_VERSION` in `constants.cr`, currently
  3). Old files are migrated on open in `pager.cr`. When changing any on-disk
  layout: bump `DB_VERSION`, keep the old-version migration path working, and
  add specs covering pre-migration rows.
- SQL value model is SQLite-like: NULL, INTEGER (Int64), REAL (Float64), TEXT,
  BLOB (`SQL::Value`).
- BLOBs are hex-stringified in the Raft JSON client API (`value_to_json` in
  `trashpandadb.cr`).
- `web/` is a static landing page; `package/` holds the RPM spec, systemd
  unit, and env file; release engineering lives in the `justfile` and
  `.github/workflows/rpm.yml` (binary + RPM per arch on tag `v*`).
- Untracked build/test artifacts at the repo root (`podman_spec`,
  `test.tpdb-wal`, `bin/`, `dist/`) are normal — `bin/` and `dist/` are
  gitignored.
- This file is the canonical agent doc; there is no `CLAUDE.md`.

## Load testing

```bash
just build-hammer
bin/hammer --build --nodes 3 --writers 20 --duration 30   # spins up Podman cluster
bin/hammer --connect host:port --chaos                     # chaos mode on existing cluster
```

See Testing.md for full flags and historical throughput results. Writes are
spread round-robin across all nodes to exercise follower→leader forwarding.
