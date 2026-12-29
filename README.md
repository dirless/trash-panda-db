# TrashPandaDB

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](https://opensource.org/licenses/Apache-2.0)

A pure Crystal embedded SQL database with Raft replication and [crystal-db](https://github.com/crystal-lang/crystal-db) compatibility.

- No C bindings
- No system library dependencies (beyond libpcre2 for Crystal itself)
- Embedded use via `crystal-db` driver, or standalone replicated cluster via TCP

---

## Table of Contents

- [Embedded Use](#embedded-use)
- [SQL Support](#sql-support)
- [Storage](#storage)
- [Raft Replication](#raft-replication)
  - [Standalone Server](#standalone-server)
  - [Transport Encryption](#transport-encryption)
  - [Client API Authentication](#client-api-authentication)
  - [Peer Discovery](#peer-discovery)
  - [DNS Peer Discovery](#dns-peer-discovery)
  - [Expanding the Cluster](#expanding-the-cluster)
  - [Durability Guarantees](#durability-guarantees)
  - [Manual Snapshot Backup](#manual-snapshot-backup)
  - [Client API](#client-api)
- [Installing](#installing)
- [Building](#building)
- [Testing](#testing)
  - [Load Testing](#load-testing)

---

## Embedded Use

Add to `shard.yml`:

```yaml
dependencies:
  trash-panda-db:
    github: dirless/trash-panda-db
    version: "~> 0.8"
```

```crystal
require "trash-panda-db"

DB.open("trashpanda:/path/to/data.tpdb") do |db|
  db.exec "CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT)"
  db.exec "INSERT INTO kv VALUES (?, ?)", "hello", "world"
  db.query_one "SELECT v FROM kv WHERE k = ?", "hello", as: String  # => "world"
end

# In-memory (no persistence)
DB.open("trashpanda::memory:") { |db| ... }
```

All `crystal-db` patterns work: connection pools, transactions, prepared statements, `query_one`, `query_all`, etc.

---

## SQL Support

| Feature | Supported |
|---|---|
| `CREATE TABLE`, `DROP TABLE` | Yes |
| `INSERT`, `UPDATE`, `DELETE` | Yes |
| `SELECT` with `WHERE`, `ORDER BY`, `LIMIT`, `OFFSET` | Yes |
| `JOIN` (INNER, LEFT, CROSS), table aliases | Yes |
| `GROUP BY`, `HAVING` | Yes |
| Aggregate functions (`COUNT`, `SUM`, `AVG`, `MIN`, `MAX`) | Yes |
| Subqueries (`FROM (SELECT ...)`, scalar, `EXISTS`) | Yes |
| `ON CONFLICT DO UPDATE SET` (upsert), `excluded.*` | Yes |
| `CREATE [UNIQUE] INDEX`, multi-column indexes | Yes |
| `BEGIN` / `COMMIT` / `ROLLBACK` | Yes |
| `SAVEPOINT` / `RELEASE` / `ROLLBACK TO SAVEPOINT` | Yes |
| `PRIMARY KEY`, `NOT NULL`, `UNIQUE`, `DEFAULT` | Yes |
| `ALTER TABLE` (`ADD COLUMN`, `DROP COLUMN`, `RENAME COLUMN`, `RENAME TO`) | Yes |
| `CAST`, `LIKE`, `NOT LIKE`, `IN`, `IS NULL`, `BETWEEN` | Yes |
| Window functions (`ROW_NUMBER`, `RANK`, `DENSE_RANK`, `LAG`, `LEAD`, `FIRST_VALUE`, `LAST_VALUE`, `NTILE`) with `OVER`, `PARTITION BY`, `ORDER BY`, frame clauses | Yes |
| `RETURNING` on `INSERT`, `UPDATE`, `DELETE` | Yes |
| `VACUUM` | Yes |
| `PRAGMA` (`table_info`, `user_version`, `application_id`, `schema_version`, `page_count`, `page_size`, `freelist_count`, `database_list`, `foreign_keys`, `foreign_key_list`, `journal_mode`, `synchronous`, `busy_timeout`, `integrity_check`) | Yes |
| Qualified star (`t.*` in JOINs) | Yes |
| Parameter binding (`?`) | Yes |

Value types: `NULL`, `INTEGER` (Int64), `REAL` (Float64), `TEXT`, `BLOB`.

---

## Storage

- **Page-based**: 4 KB pages. Database header occupies page 0.
- **B+ tree**: each table and index is backed by its own B+ tree rooted at a catalog-tracked page. Rows are encoded with a compact binary format (big-endian Int64 keys for sort order).
- **WAL**: writes go to a `-wal` file first. Checkpointed on every commit (WAL kept empty).
- **Multi-page catalog**: table schemas, B+ tree roots, and index metadata span as many 4 KB catalog pages as needed.
- **Crash recovery**: WAL is replayed on open. A clean checkpoint removes the WAL file.

### Record size

There is no hard per-record size limit. Practical constraints:

- **In replicated mode**, each write's SQL is stored verbatim in the Raft log. A large `INSERT` produces a proportionally large log entry.

TrashPandaDB is designed for structured relational data — not a blob store. For large binary objects, store a path or reference in TrashPandaDB and keep the data elsewhere.

---

## Raft Replication

TrashPandaDB ships a standalone server binary that runs a Raft node, exposes a JSON-over-TCP client API, and transparently forwards writes and linearisable reads from followers to the leader.

### Standalone Server

Build the binary on the host (requires Crystal ≥ 1.20):

```bash
crystal build src/trashpandadb.cr -o bin/trashpandadb
```

Build the container image:

```bash
podman build -t trash-panda-raft -f Containerfile .
# or: docker build -t trash-panda-raft -f Containerfile .
```

### Transport Encryption

Raft RPC traffic between nodes is plaintext by default. To encrypt it, set the same
`TPDB_REPLICATION_KEY` environment variable (a 64-character hex string = 32 bytes) on
every node in the cluster:

```bash
export TPDB_REPLICATION_KEY=$(openssl rand -hex 32)

podman run -e TPDB_REPLICATION_KEY trash-panda-raft \
  --node-id n1 \
  --raft   0.0.0.0:9001 \
  --client 0.0.0.0:9002 \
  --advertise-raft db1.internal:9001 --advertise-client db1.internal:9002 \
  --peer n2=db2.internal:9001  --peer n3=db3.internal:9001 \
  --client-peer n2=db2.internal:9002  --client-peer n3=db3.internal:9002
```

`--advertise-raft` / `--advertise-client` (or `RAFT_ADVERTISE_ADDR` /
`CLIENT_ADVERTISE_ADDR`) tell peers the routable address to store for this node;
flags win over the env vars. A non-wildcard bind address is advertised verbatim,
while a wildcard bind (`0.0.0.0`, `[::]`) is auto-derived from peer/join/DNS
hints or a local interface address, and refuses to start if none can be found.
Explicit advertised addresses cannot be wildcard or malformed.

Each Raft message is sealed with ChaCha20-Poly1305 AEAD; the current wire format is
version 3 (`VERSION(1) || SALT(8) || SEQ(4) || ciphertext || tag[16]`, nonce = salt+seq,
with a per-sender replay window). Frames from older builds (pre-v3: version 2 with a
32-bit salt, and the original random-nonce format with no replay protection) are
**rejected by default** — a captured legacy frame could otherwise be replayed forever.
For a rolling upgrade only, set `TPDB_ALLOW_LEGACY_FRAMES=1` on the receiving node to
accept pre-v3 frames, and remove it as soon as every peer emits v3; the v2/legacy
decrypt paths are scheduled for removal once no supported peer needs them. (With that
opt-in, a legacy frame whose random nonce happens to start with `0x02`/`0x03` is misread
as v2/v3 and dropped — probability 1/128 combined per message; Raft retries the RPC.
With the default gate closed the misparse cannot occur.) (The replay
windows are in memory: after a node restarts, one captured v3 frame per previous sender
incarnation can be replayed once — a documented residual.) If the key is unset, RPC
traffic is sent unencrypted. The standalone server refuses to start with a plaintext
Raft listener on a non-loopback address (the default `0.0.0.0:9001` included) unless
`--insecure-raft` is passed explicitly; loopback binds (e.g. `--raft 127.0.0.1:9001`)
may run plaintext without a key. An empty `TPDB_REPLICATION_KEY` is a startup error,
not a silent plaintext fallback. Running plaintext is fine on a trusted private
network but not over the public internet.

**Key rotation.** To roll to a new key without downtime, set
`TPDB_REPLICATION_KEY_PREVIOUS=<old key, 64 hex chars>` alongside the new
`TPDB_REPLICATION_KEY` on every node: outgoing frames always use the current
key, incoming frames are tried against the current key first and then the
previous key, so peers that have not rotated yet keep working (replay
protection still treats a sender's old- and new-key frames as one sequence
space). Once every node runs the new key, restart without
`TPDB_REPLICATION_KEY_PREVIOUS` — while it is set, anyone holding the old key
can still produce acceptable frames, so remove it promptly. An empty or
malformed previous key (or one identical to the current key) is a startup
error, like the current key. Per-node keys (so one node's compromise does not
expose the cluster) are a separate, larger change (#208).

**Protecting the key at rest.** The replication key is a shared secret: anyone
who learns it can forge Raft RPCs. Supply it via an environment file with mode
`0600` owned by root or the service user (e.g. systemd `EnvironmentFile=`)
rather than exporting it in shell history or world-readable config. Note the
limits of what the process itself can do: the key remains in the process
environment (readable via `/proc/<pid>/environ` by processes running as the
same user) and in any core dump. Internally the node zeroes its own key copies
when it stops (best-effort: Crystal's GC has no deterministic destructor, and
OpenSSL may hold further copies), but scrubbing every other copy — env files,
container config, shell history — is the operator's responsibility.

`hammer.cr` (the load-test harness — see [Testing § Load Testing](#load-testing)) can
generate and wire up a key automatically via its own `--encrypt` / `--key` flags.

### Client API Authentication

The client port is where the real authority lives: `propose` runs arbitrary SQL and
`join` changes cluster membership. An unauthenticated client listener may only bind a
loopback address; exposing the client API on any other address (including the default
`0.0.0.0:9002`) requires `TPDB_CLIENT_TOKEN` (at least 16 characters — the
server refuses shorter tokens at startup; `openssl rand -hex 32` is a good
source):

```bash
export TPDB_CLIENT_TOKEN=$(openssl rand -hex 32)
trashpandadb --node-id n1 --raft 0.0.0.0:9001 --client 0.0.0.0:9002 --data-dir /var/lib/trashpandadb
```

Every client request must then carry the token as an extra `token` field:

```json
{"action":"propose","sql":"INSERT INTO t VALUES (1)","token":"<TPDB_CLIENT_TOKEN>"}
```

A missing or wrong token is answered with `{"ok":false,"error":"unauthorized"}` and the
connection is closed. Nothing is exempt — `status` and `metrics` expose cluster
topology, so they are gated too. Every node in the cluster needs the same value: a
follower forwards the request line verbatim to the leader, which re-checks the token.
A loopback-only client address may run without a token for local development.
Repeated failed attempts from one source address are throttled: after a handful of
failures the source is locked out briefly (`{"ok":false,"error":"rate limited"}`).

For least-privilege read access, set `TPDB_CLIENT_TOKEN_READONLY` to a second token.
A request carrying only that token may use `status`, `metrics`, `query`, and
`local_query` (already restricted to read-only SQL), but `propose` and `join` are
refused as unauthorized. The full `TPDB_CLIENT_TOKEN` still authorizes every action.
If only the read-only token is set, the client port is authenticated (no
unauthenticated non-loopback bind) but every write is refused; a `--join` request
always presents the full token, never the read-only one.

Set the same variable on joining nodes: they include it in their `--join` request, and
a node that presents no token cannot join a token-protected cluster.

The token travels in cleartext on the client connection, so treat the client port as
trusted-network-only (or terminate TLS in front of it); it stops unauthenticated
callers, it does not stop a passive eavesdropper.

For TLS on the client port itself, pass `--client-tls-cert PATH --client-tls-key PATH`
(or set `TPDB_CLIENT_TLS_CERT` / `TPDB_CLIENT_TLS_KEY` to the same paths). The server
then requires a TLS handshake before speaking the JSON protocol; the token is still
required inside the encrypted channel, so TLS is available on non-loopback binds only
together with `TPDB_CLIENT_TOKEN`, never instead of it. The crystal-db driver dials
over TLS when the URI carries `?tls=1` (or `TPDB_CLIENT_TLS=1` is set), verifying the
server certificate against the dialed hostname; add `?tls_ca=PATH` (or
`TPDB_CLIENT_TLS_CA`) to pin a non-system trust anchor — e.g. a self-signed server
cert. There is no unverified mode. Note the scope: this is one-way TLS for the
client plane only. Follower→leader forwarding and the Raft peer plane remain as
before (the leader re-checks the forwarded token on every hop, but that hop is
plaintext on the cluster network — per-node mTLS for peers is separate work).

The crystal-db `trashpandaraft://` driver sends `TPDB_CLIENT_TOKEN` from the
environment; a per-connection `token` query parameter
(`trashpandaraft://host:port?token=...`) still works when no env token is set, but is
**deprecated** — a token in a URI leaks wherever the connection string is logged, so
prefer the env var (it wins when both are present).

Join requests are validated independently of the token: `node_id` must be a plain
identifier (letters, digits, `.`, `_`, `-`, `:`, `@`) and `raft_addr` / `client_addr`
must be a real `HOST:PORT` with a dialable host — wildcard hosts (`0.0.0.0`, `[::]`) and
port `0` are rejected, because Raft stores the announced address verbatim and would
otherwise hold a member it can never reach. Repeating a join for an existing `node_id`
with the same addresses is idempotent; the same `node_id` with different addresses is
rejected. A node started with a wildcard `--raft` / `--client` bind address announces
the local address it uses to reach `--join` instead, so container setups keep working.

### Peer Discovery

**Explicit peers** — specify each peer's Raft and client address manually:

```bash
podman run trash-panda-raft \
  --node-id n1 \
  --raft   0.0.0.0:9001 \
  --client 0.0.0.0:9002 \
  --advertise-raft db1.internal:9001 --advertise-client db1.internal:9002 \
  --peer n2=db2.internal:9001  --peer n3=db3.internal:9001 \
  --client-peer n2=db2.internal:9002  --client-peer n3=db3.internal:9002
```

Wildcard bind addresses are auto-derived to a routable local address (from the
peer/join hints or an interface IP), or can be set explicitly with
`--advertise-raft` / `--advertise-client` (env `RAFT_ADVERTISE_ADDR` /
`CLIENT_ADVERTISE_ADDR`). Without a derivable address startup fails rather than
advertising `0.0.0.0`. Existing v0.9.0 data directories whose
`raft_config.json` or snapshot stored a leader as `0.0.0.0` with an empty
client address recover by restarting every node with explicit advertised (or
peer) addresses: on load, poisoned wildcard/empty entries are replaced by the
configured routable addresses, so no data-dir deletion is needed.

### DNS Peer Discovery

Point `--dns-peers` at a DNS name whose **A record lists every node's IP**. Each container resolves the record at startup, excludes its own IP, and wires up the remaining IPs as peers. The node ID is set automatically to the container's own IP.

```bash
podman run trash-panda-raft \
  --raft   0.0.0.0:9001 \
  --client 0.0.0.0:9002 \
  --dns-peers db-cluster.example.com
```

**Cluster-size guard**: by default the server refuses to start unless the A record resolves to at least **3** IPs. More nodes are fine. Change the minimum with `--dns-minimum-cluster-size N`:

```
ERROR: --dns-minimum-cluster-size is 3 but 'db-cluster.example.com' resolved to only 2 addresses (10.0.0.1, 10.0.0.2).
Update the DNS record or lower --dns-minimum-cluster-size.
```

This means scaling the cluster up is as simple as adding IPs to the DNS record and restarting nodes with an updated `--dns-minimum-cluster-size`.

**DNS options:**

| Flag | Default | Description |
|---|---|---|
| `--dns-peers HOSTNAME` | — | DNS A-record hostname for peer discovery |
| `--dns-raft-port PORT` | `9001` | Raft RPC port for discovered peers |
| `--dns-client-port PORT` | `9002` | Client API port for discovered peers |
| `--dns-minimum-cluster-size N` | `3` | Minimum node count required; startup fails if the A record resolves to fewer IPs |

**Example with Podman (`--add-host` simulates a multi-A DNS record):**

```bash
podman network create --subnet 10.91.0.0/24 raft-demo

HOSTS="--add-host raft-cluster:10.91.0.11 --add-host raft-cluster:10.91.0.12 --add-host raft-cluster:10.91.0.13"

for i in 1 2 3; do
  ip="10.91.0.1${i}"
  podman run -d --name raft-n${i} --network raft-demo --ip $ip \
    $HOSTS -p 1900${i}:9002 trash-panda-raft \
    --raft 0.0.0.0:9001 --client 0.0.0.0:9002 \
    --dns-peers raft-cluster
done
```

### Expanding the Cluster

TrashPandaDB supports **transparent single-server membership changes** — add one node at a time, safely, without downtime.

To add a fourth node to a running 3-node cluster:

```bash
trashpandadb \
  --node-id n4 \
  --raft   0.0.0.0:9001 \
  --client 0.0.0.0:9002 \
  --join   n1.internal:9002 \
  --data-dir /var/lib/trashpandadb
```

`--join` points at the **client port** of any existing cluster node. The new node:

1. Starts with elections suppressed (it has no peers yet)
2. Sends a `join` request — forwarded to the current leader automatically
3. The leader commits an `add` log entry (replicated to a quorum of existing members)
4. Once committed, the new node enables elections and begins participating normally

**Going from 3 → 5 nodes**: start n4 with `--join`, wait for it to join, then start n5 with `--join`. Each change is committed one at a time. Only one membership change may be in flight at once; a second concurrent `--join` retries automatically until the first commits.

**Safety**: quorum overlap is guaranteed because only one node is added at a time, so the old and new majorities always share at least one member. A 3→5 expansion goes 3→4→5 internally, never risking a split-brain.

**Announced addresses**: the cluster dials the `raft_addr` / `client_addr` a joining node announces, so they must be reachable — wildcard hosts (`0.0.0.0`, `[::]`) and port `0` are rejected. A node that binds a wildcard address derives its announced host from the `--join`/peer route or a local interface (printed at startup as `advertise=raft/client`), and uses the same derived address for its own Raft identity; pass `--advertise-raft` / `--advertise-client` (or set `RAFT_ADVERTISE_ADDR` / `CLIENT_ADVERTISE_ADDR`) to override that guess. If the cluster runs with `TPDB_CLIENT_TOKEN`, the joining node needs the same value in its environment.

### Durability guarantees

**What is always durable (survives a single-node crash):**

- Each Raft log entry is `fsync`-ed before the leader counts it toward the commit quorum and before a follower acknowledges it. A committed entry is safe on a majority of nodes.
- Applied SQL is flushed from the WAL to the main DB file every 200 applied entries (`APPLY_FLUSH_INTERVAL`). At most 200 entries' worth of SQL state can be in the WAL-only at any given time.
- Snapshots are taken by the leader every 256 committed entries (`SNAPSHOT_INTERVAL`). Once a snapshot exists, the Raft log up to that index is truncated; the snapshot file alone is sufficient to restore the node.
- All metadata files (`raft_state.json`, `raft_snapshot.json`, `raft_log_meta.json`) are written with `fsync` + atomic rename + parent-directory `fsync`, so a crash during a write never leaves a partial file.
- Snapshot chunks sent via `InstallSnapshot` are assembled into a `.transfer` temp file and `fsync`-ed before the pager is replaced, so an interrupted transfer leaves the existing snapshot intact.

**The vulnerability window:**

The first `SNAPSHOT_INTERVAL` (256) committed entries after a fresh cluster start — indices 1 through 255 — are not yet covered by a snapshot. If **all** nodes in a committing quorum simultaneously lose both their Raft log file **and** their data directory (e.g. disk failure or volume wipe), those entries are permanently unrecoverable. After entry 256 the leader takes its first snapshot, and from that point forward a single surviving node with its data directory intact is sufficient to reconstruct the cluster.

This is the §5.4.2 / Figure 8 scenario from the Raft paper. Normal single-node failures and restarts — the common case — are fully safe: the Raft log on the surviving majority re-applies any missing entries.

**Production hardening (not built-in):**

For environments where simultaneous volume loss is a realistic risk, archive the `--data-dir` to object storage (e.g. S3, GCS) or a separate volume. The `raft_snapshot.db` + `raft_snapshot.json` files together are a self-contained restore point; the `raft_log.jsonl` is needed only for entries since the last snapshot.

### Manual Snapshot Backup

TrashPandaDB automatically takes a snapshot every 256 committed entries
(`SNAPSHOT_INTERVAL`). A snapshot is a self-contained copy of the database at a
specific Raft index. Backing it up gives you an offline restore point independent of
the Raft log.

#### Files in `--data-dir`

| File | Description |
|------|-------------|
| `data.db` | Live page file (the pager's main DB) |
| `data.db-wal` | Write-ahead log (may be empty after a checkpoint) |
| `raft_snapshot.db` | Latest snapshot — a checkpointed copy of `data.db` |
| `raft_snapshot.json` | Snapshot metadata: `last_included_index`, `last_included_term` |
| `raft_log.jsonl` | Log entries appended after the last snapshot |
| `raft_log_meta.json` | Log base index/term (snapshot boundary) |
| `raft_state.json` | Durable Raft state: `current_term`, `voted_for`, `commit_index` |

A complete restore point consists of `raft_snapshot.db` + `raft_snapshot.json`.
`raft_log.jsonl` covers the gap between the snapshot and the current commit index; include it for a more recent restore point.

#### Taking a backup

Snapshots are written with an atomic rename so the file is always complete on disk.
Copy `raft_snapshot.db` and `raft_snapshot.json` at any time while the server is
running — no shutdown required:

```bash
DATA_DIR=/var/lib/trashpandadb
BACKUP_DIR=/mnt/backups/trashpanda-$(date +%Y%m%dT%H%M%S)

mkdir -p "$BACKUP_DIR"

# Core snapshot (self-contained restore point)
cp "$DATA_DIR/raft_snapshot.db"   "$BACKUP_DIR/"
cp "$DATA_DIR/raft_snapshot.json" "$BACKUP_DIR/"

# Optional: include post-snapshot log entries for a more recent restore point
cp "$DATA_DIR/raft_log.jsonl"     "$BACKUP_DIR/"
cp "$DATA_DIR/raft_log_meta.json" "$BACKUP_DIR/"
cp "$DATA_DIR/raft_state.json"    "$BACKUP_DIR/"

echo "Backed up to $BACKUP_DIR"
cat "$BACKUP_DIR/raft_snapshot.json"
# → {"last_included_index":512,"last_included_term":3}
```

You can verify which Raft index the snapshot covers before archiving it:

```bash
jq .last_included_index /var/lib/trashpandadb/raft_snapshot.json
```

If no snapshot has been taken yet (fewer than 256 committed entries), `raft_snapshot.db`
will not exist. In that case back up the live database and the full log:

```bash
# Fallback when no snapshot exists yet
cp "$DATA_DIR/data.db"            "$BACKUP_DIR/"
cp "$DATA_DIR/data.db-wal"        "$BACKUP_DIR/" 2>/dev/null || true
cp "$DATA_DIR/raft_log.jsonl"     "$BACKUP_DIR/"
cp "$DATA_DIR/raft_log_meta.json" "$BACKUP_DIR/"
cp "$DATA_DIR/raft_state.json"    "$BACKUP_DIR/"
```

#### Restoring from a backup

Restoring replaces one node's data directory with the backup. The node will
catch up any entries committed after the snapshot index via normal Raft replication
when it rejoins.

```bash
NODE=n1
DATA_DIR=/var/lib/trashpandadb
BACKUP_DIR=/mnt/backups/trashpanda-20260521T120000

# 1. Stop the node
systemctl stop trashpandadb   # or kill the process

# 2. Wipe the stale data directory
rm -rf "$DATA_DIR"
mkdir -p "$DATA_DIR"

# 3. Restore snapshot files
cp "$BACKUP_DIR/raft_snapshot.db"   "$DATA_DIR/"
cp "$BACKUP_DIR/raft_snapshot.json" "$DATA_DIR/"

# 4. Optionally restore log files (skip to let the cluster replay from scratch)
cp "$BACKUP_DIR/raft_log.jsonl"     "$DATA_DIR/" 2>/dev/null || true
cp "$BACKUP_DIR/raft_log_meta.json" "$DATA_DIR/" 2>/dev/null || true
cp "$BACKUP_DIR/raft_state.json"    "$DATA_DIR/" 2>/dev/null || true

# 5. Restart — the node will apply the snapshot on startup, then receive
#    any missing entries from the leader via AppendEntries or InstallSnapshot.
systemctl start trashpandadb
```

> **Tip:** For automated off-site backups, schedule the copy script above with
> `cron` or a systemd timer and ship the output directory to object storage
> (S3, GCS, etc.). Because the snapshot file is written atomically, the copy
> is always consistent even if it races with an in-progress snapshot rotation.

### Client API

Each node listens on a TCP client port (default 9002). Send one JSON line per connection; the response is one JSON line.

If the server runs with `TPDB_CLIENT_TOKEN`, every request also needs a matching `"token"` field — see [Client API Authentication](#client-api-authentication). Without it the reply is `{"ok":false,"error":"unauthorized"}` and the connection is closed.

**status**
```json
{"action":"status"}
// → {"ok":true,"role":"Leader","node_id":"n1","leader_id":"n1","term":2,
//    "members":{"n1":{"raft":"10.0.0.1:9001","client":"10.0.0.1:9002"},...}}
```

**join** — add a new node to the cluster (forwarded to the leader automatically)
```json
{"action":"join","node_id":"n4","raft_addr":"10.0.0.4:9001","client_addr":"10.0.0.4:9002"}
// → {"ok":true}
```

**propose** — write (any node; followers forward to leader transparently)
```json
{"action":"propose","sql":"INSERT INTO kv VALUES ('k','v')"}
// → {"ok":true,"rows_affected":1,"last_id":1}
```

**query** — linearisable read (any node; followers forward to the leader transparently, like `propose`)
```json
{"action":"query","sql":"SELECT v FROM kv WHERE k = 'k'"}
// → {"ok":true,"cols":["v"],"rows":[["v"]]}
```

`propose`, `query`, and `join` are all forwarded verbatim from a follower to the leader (which re-enforces leadership/quorum and re-checks the client token); if the follower does not know a reachable leader it replies `{"ok":false,"error":"not the leader ..."}`.
`local_query` is the exception by design: it never forwards and reads the node's local state machine, so it may lag the leader.

Client read timeouts must outlast the server-side handling chain for a forwarded request — the follower's initial read (`CLIENT_READ_TIMEOUT`, 5s) + the follower→leader wait (`FORWARD_TIMEOUT`, 30s) + the reply write (`CLIENT_REPLY_WRITE_TIMEOUT`, 10s), i.e. `RaftNodeServer::CLIENT_HANDLING_BUDGET` (45s) in `src/trashpandadb.cr`. The shipped callers budget for this: `RaftDriver` and the `hammer` load harness both use a 45s socket read timeout.

**local_query** — read from local state machine (any node; may be slightly behind)
```json
{"action":"local_query","sql":"SELECT * FROM kv"}
// → {"ok":true,"cols":["k","v"],"rows":[["k","v"]]}
```

**Quick test with netcat:**
```bash
echo '{"action":"propose","sql":"CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"}' | nc -q1 127.0.0.1 19001
echo '{"action":"propose","sql":"INSERT INTO t VALUES (1, '\''hello'\'')"}' | nc -q1 127.0.0.1 19002
echo '{"action":"local_query","sql":"SELECT * FROM t"}' | nc -q1 127.0.0.1 19003
```

---

## Installing

### Standalone binary (any Linux, x86_64 or aarch64)

Download the static binary for your architecture from the [latest release](https://github.com/dirless/trash-panda-db/releases/latest). It has no runtime dependencies — copy it anywhere and run it:

```bash
# x86_64
curl -Lo trashpandadb https://github.com/dirless/trash-panda-db/releases/latest/download/trashpandadb-x86_64
chmod +x trashpandadb
./trashpandadb --raft 0.0.0.0:9001 --client 0.0.0.0:9002 --data-dir ./data
```

### RPM (Fedora, RHEL, AlmaLinux, Rocky)

Download the RPM for your architecture from the [latest release](https://github.com/dirless/trash-panda-db/releases/latest) and install it:

```bash
# x86_64
sudo rpm -i trash-panda-db-<version>-1.x86_64.rpm

# aarch64
sudo rpm -i trash-panda-db-<version>-1.aarch64.rpm
```

This creates a `trashpandadb` system user, installs the binary to `/usr/bin/trashpandadb`, and drops a systemd unit and config file:

```bash
# Optional: edit ports or set DNS peers
sudo vi /etc/trashpandadb/env

# Start and enable on boot
sudo systemctl enable --now trashpandadb

# Check logs
journalctl -u trashpandadb -f
```

The default config listens on `0.0.0.0:9001` (Raft) and `0.0.0.0:9002` (client). For a replicated cluster, uncomment `DNS_PEERS` in `/etc/trashpandadb/env`.

---

## Building

Requires Crystal ≥ 1.20. With [just](https://github.com/casey/just) installed:

```bash
just build-dev    # fast debug build
just build        # optimised release build
just install      # release build + install to /usr/local/bin (requires sudo)
just build-image  # build the container image (no host Crystal required)
```

Or directly:

```bash
shards install
crystal build src/trashpandadb.cr -o bin/trashpandadb --release
```

---

## Testing

```bash
crystal run spec/minitest_entry.cr --no-color         # full Minitest suite
crystal run spec/db_spec.cr --no-color                # crystal-db conformance (stdlib Spec)
crystal run spec/sql_completeness_spec.cr --no-color  # SQL engine only
crystal run spec/persistence_spec.cr --no-color       # storage / WAL
crystal run spec/replication/raft_node_spec.cr --no-color  # Raft state machine
```

The Podman integration specs (`spec/replication/podman_spec.cr`) run in a required CI job (`TPDB_REQUIRE_PODMAN=1`, so a missing/broken podman fails loudly instead of silently skipping) and via `just test-podman` locally; the default CI test matrix excludes them with `TPDB_SKIP_PODMAN=1` and every skip is announced on STDERR. See Testing.md, "Podman integration specs".

### Load Testing

`src/hammer.cr` is a standalone harness that spins up an N-node Raft cluster via
Podman (or connects to an existing one with `--connect`), hammers it with concurrent
writers, and verifies every node converges on the same row count. It also supports a
chaos-monkey mode (`--chaos`) that kills and restarts random nodes mid-test, and can
exercise the cluster with [transport encryption](#transport-encryption) enabled
(`--encrypt` / `--key`).

```bash
crystal build src/hammer.cr -o bin/hammer
bin/hammer --build --nodes 3 --writers 20 --duration 30
```

See [Testing.md](Testing.md) for the full flag reference and results. Quick summary: 3-node cluster, 20 concurrent writers, 30 seconds — **128,880 writes, 0 failures, 4,289 writes/s, all nodes consistent**.
