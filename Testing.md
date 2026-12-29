# TrashPandaDB — Load Testing

## Podman integration specs

`spec/replication/podman_spec.cr` spins up a real 3-container Raft cluster (image built from `Containerfile`, private Podman network, per-node `--data-dir` volumes) and covers: image build, leader election, leader-write propagation to all nodes, follower write forwarding, leader kill + re-election, writes after re-election, and committed-data survival across a container restart.

**Policy — where they run:**

- **CI (`podman` job in `.github/workflows/rpm.yml`, ubuntu-latest):** they run there and are *required* (`TPDB_REQUIRE_PODMAN=1`): if podman is missing or `podman info` fails, the specs fail loudly instead of skipping, so cluster coverage cannot silently disappear.
- **Default CI test matrix:** excluded via `TPDB_SKIP_PODMAN=1` (they would otherwise rebuild the image on every leg, including ARM/macOS where podman is unavailable). The skip is announced on STDERR at load (`[podman_spec] SKIP: ...`) and in each skipped example.
- **Locally:** `just test-podman` (same required semantics), or plain `crystal run spec/replication/podman_spec.cr --no-color` (skips with a printed reason when podman is unusable). The full suite (`just test`) includes them the same way when podman works.

**In-process counterparts:** most cluster semantics are also covered without containers — `spec/replication/raft_node_spec.cr` (election, replication, leader-stop re-election, restart persistence from data dirs) and `spec/client_api_handlers_spec.cr` (follower forwarding over the real client API). The Podman specs uniquely prove the shipped binary + image + networking path; keep both layers.

**Known local failure (root-caused, fixed):** containers stuck in `Created` with `rootlessport listen tcp ... bind: address already in use` — the spec held its probe/reservation socket bound to the published host port while podman tried to bind it. The probe socket is now closed per-container just before `podman run` (with fresh-port retry). If you see that error again, check for a leaked probe socket or another process on the port.

## Hammer tool

`src/hammer.cr` spins up an N-node Raft cluster via Podman, hammers it with concurrent writers, and verifies that every node ends up with the same row count.

```
Usage: hammer [options]
  --nodes N             Replicas to start via Podman (default: 3)
  --writers M           Concurrent write fibers (default: 20)
  --duration D          Write phase in seconds (default: 30)
  --image TAG           Podman image tag (default: trash-panda-raft)
  --build               Build binary + image before starting
  --keep                Leave containers running after test
  --connect ADDR        host:port[,host:port] — skip Podman, use existing cluster
  --persistent          Use --data-dir with host volumes (survive restarts)
  --chaos               Enable chaos monkey (kill/restart random nodes)
  --chaos-interval S    Seconds between kills (default: 5)
  --chaos-recover S     Seconds before restarting a killed node (default: 3)
  --chaos-min-alive N   Minimum live nodes (default: quorum = nodes/2+1)
  --encrypt             Auto-generate a key and encrypt Raft RPC traffic
  --key HEX             Hex-encoded 32-byte key for Raft RPC encryption
```

Writes are spread round-robin across **all** nodes. Followers transparently forward writes to the current leader, so the tool exercises the full follower-forwarding path.

**Chaos mode** (`--chaos`) randomly kills and restarts nodes throughout the write phase, down to `--chaos-min-alive` live nodes at any time (default: quorum), then verifies every node still converges on the same row count once the cluster settles. Chaos only applies to clusters started by `hammer` via Podman (`--connect` skips it).

**Encryption** (`--encrypt` / `--key`) wires the same `TPDB_REPLICATION_KEY` into every container so the cluster's Raft RPC traffic is exercised under ChaCha20-Poly1305 encryption — see [README.md § Transport Encryption](README.md#transport-encryption).

**Client auth**: `TPDB_CLIENT_TOKEN` protects the client port (see [README.md § Client API Authentication](README.md#client-api-authentication)). `hammer` sends the token from the environment (and generates one for a cluster it starts itself), passing it to every container; the token-gated client API is covered by `spec/client_api_auth_spec.cr`.

Build and run:

```bash
just build-hammer
bin/hammer --build --nodes 3 --writers 20 --duration 30
```

### In-memory vs persistent modes

Hammer has two storage modes, and they exercise very different code paths:

| Mode | Flag | Storage | What it actually exercises |
|------|------|---------|----------------------------|
| **In-memory** (default) | *(none)* | No `--data-dir`; Raft log and SQLite pager live in process memory | Leader election, replication, follower forwarding, throughput scaling |
| **Persistent** | `--persistent` | Per-node host volume `/tmp/raft-data-hammer-<pid>-nN` mounted at `/data`, container started with `--data-dir /data` | File-backed SQLite pages + WAL, Raft log file, staged/published snapshot generations, snapshot membership metadata, log compaction, and restart persistence |

**In-memory runs do not test snapshots.** In this mode there is no snapshot path, so `take_snapshot` is a no-op: no snapshot file is written, no snapshot generation is staged/published, and no snapshot membership metadata or restart recovery is exercised. An in-memory run can therefore pass with 0 failures while a persistent run is corrupting snapshots or failing to forward after them (the class of bug tracked in issue #254). The historical benchmark results below are in-memory runs and say nothing about file-backed behaviour.

**Persistent runs** mount one host directory per node and pass it as `--data-dir`, so every node writes its database, WAL, log and snapshot generations to disk. Chaos restarts reuse the same volume, which is what proves restart persistence. Unless `--keep` is set, `hammer` removes containers, the Podman network and all `/tmp/raft-data-hammer-*` data directories at exit; with `--keep` they remain for inspection and must be cleaned up manually. `--persistent` has no effect with `--connect` (hammer only controls containers it starts).

### Persistent encrypted regression (required gate)

The canonical persistent regression crosses `SNAPSHOT_INTERVAL = 256` by a wide margin:

```bash
just test-hammer-persistent
# equivalent direct invocation (the recipe also passes --keep, then runs
# hammer-verify-snapshots and cleanup):
bin/hammer --persistent --encrypt --nodes 3 --writers 20 --duration 30
```

`just test-hammer-persistent` builds `bin/hammer` and the `trash-panda-raft` image, runs the 3-node / 20-writer / 30-second persistent encrypted cluster with `--keep`, asserts `Failed: 0`, runs `just hammer-verify-snapshots` against the host data dirs, then runs `just hammer-cleanup` and `just hammer-verify-cleanup`. Twenty writers sustain roughly a thousand writes per second, so a 30-second run commits tens of thousands of entries — dozens of `SNAPSHOT_INTERVAL` boundaries. That forces snapshot generation staging, pointer publication, old-generation cleanup, log compaction, snapshot membership metadata serialisation, follower catch-up via `InstallSnapshot`, and restart recovery from file-backed state.

**Expected result:** exit 0, `Failed: 0`, all 3 nodes report the same row count, and the persistent verification block confirms:

- `Written > 256` (the run actually crossed `SNAPSHOT_INTERVAL`).
- At least one node reports `has_snapshot_file=true` with `snapshot_last_index >= 256`. In a stable run every node may show `snap=true`, but a follower that has not lagged enough may keep the full log instead; the check therefore requires at least one file-backed snapshot rather than claiming every follower has one.
- Snapshot membership is complete for all nodes (`n1`, `n2`, `n3` present and routable).
- Every node's data directory contains `data.db`, `raft_state.json`, and `raft_log.jsonl`.
- The post-run forwarding probe succeeds on every node (see below).
- Cleanup leaves no `raft-n*-hammer-*` containers/network or `/tmp/raft-data-hammer-*` directories behind (unless `--keep` was passed, in which case `just hammer-cleanup` / `hammer-verify-cleanup` handles them).

**Policy:** this is a required regression run — it must pass before tagging a release (pre-release gate). Locally, run `just test-hammer-persistent` (and `just test-hammer-persistent-chaos` for the chaos variant). In CI it is the `persistent-hammer` job in `.github/workflows/rpm.yml`, which runs both recipes and is listed in `release.needs` (alongside `binary` and `rpm`), so a failure blocks the release. Do not fall back to the in-memory run, because in-memory cannot see snapshot or WAL regressions.

### Persistent chaos coverage

Exercise kills/restarts on top of file-backed state:

```bash
just test-hammer-persistent-chaos
# equivalent direct invocation:
bin/hammer --nodes 3 --writers 20 --duration 45 --persistent --encrypt \
  --chaos --chaos-interval 5 --chaos-recover 3 --chaos-min-alive 2
```

The recipe uses a 45-second write phase so multiple kill/restart cycles happen; every 5 seconds a random node is killed (down to `--chaos-min-alive 2`, i.e. quorum) and restarted 3 seconds later. It also asserts `Kills >= 1` and `Restarts >= Kills` from the run log, then runs `just hammer-verify-snapshots`, `just hammer-cleanup`, and `just hammer-verify-cleanup`. With hammer's default `--chaos-min-alive` = quorum the same behaviour applies if you omit the flag.

**Expected failure/failover behaviour:**

- Some writes may fail while a node is being killed or restarted (connection errors/timeouts), so `Failed` can be non-zero; this is expected during the kill window, not a regression by itself.
- A write that reported an error may still have committed before the node died. Verification therefore accepts a final row count in `[Written, Written + Failed]` and checks that every acknowledged ID is present.
- Any node left dead at the end of the write phase is restarted before verification; the convergence timeout is 120s in chaos mode (10s otherwise).
- All nodes must converge on the same row count, and forwarding must work after snapshots: restarted nodes recover from their data directory and catch up via snapshots, and subsequent writes — including those sent through followers — must still reach and commit on the leader. A cluster that cannot converge or forward fails with a non-zero exit.

### Post-run forwarding diagnostic

At the end of the run, after the write/snapshot phase and the consistency check, hammer runs a forwarding probe on the current cluster state. It proposes one uniquely identified `probe_<i>_<pid>` row through **each** node's client API (so followers must forward to the current leader), then waits for that exact row ID to be visible on **every** node. If any node fails to forward or the row is not visible everywhere, hammer prints the failing node and missing nodes, and exits non-zero. This turns post-snapshot forwarding corruption (issue #254) into an immediate, attributable failure.

---

## Historical results — pre-0.9.0, in-memory

> **Historical only.** The results in this section were captured before 0.9.0 with the default **in-memory** (non-persistent) hammer mode. `take_snapshot` is a no-op in that mode, so these numbers do not cover file-backed storage, WAL, snapshots, or restart persistence, and should not be compared against persistent runs. For current coverage see [Results: v0.9.0+ persistent and encrypted](#results-v090-persistent-and-encrypted).

### 3-node cluster, 30 seconds

| Parameter      | Value                |
|----------------|----------------------|
| Nodes          | 3                    |
| Writers        | 20 concurrent fibers |
| Duration       | 30 s                 |
| Image          | trash-panda-raft     |

```
► Starting 3-node cluster (image: trash-panda-raft)
  n1  →  127.0.0.1:44551
  n2  →  127.0.0.1:37797
  n3  →  127.0.0.1:46105
► Waiting for leader  →  leader: n1(127.0.0.1:44551)
► Hammering  writers=20  duration=30s  nodes=3
  (writes spread round-robin across all nodes — followers forward to leader)

────────────────────────────────────────────────────────
  Write phase complete
  Duration   : 30.1s
  Written    : 128880
  Failed     : 0
  Throughput : 4289 writes/s
────────────────────────────────────────────────────────

► Waiting for all nodes to converge (timeout 10s)... converged in 2s

► Verifying 3 nodes:
  n1(127.0.0.1:44551)       128880 rows  ✓
  n2(127.0.0.1:37797)       128880 rows  ✓
  n3(127.0.0.1:46105)       128880 rows  ✓

► Diagnostics (commit_index / last_applied / log_last_index / heartbeat_ms):
  n1(127.0.0.1:44551)  ci=128882  la=128882  li=128882  hb=32652ms  [LEADER]
    n2     next=128883  match=128882
    n3     next=128883  match=128882
  n2(127.0.0.1:37797)  ci=128882  la=128882  li=128882  hb=14ms
  n3(127.0.0.1:46105)  ci=128882  la=128882  li=128882  hb=1ms

✓  All 3 nodes consistent: 128880 rows confirmed on every node.
```

**0 failed writes. All 3 nodes converged to the same 128,880 rows.**

---

### 6-node cluster, 30 seconds

| Parameter      | Value                |
|----------------|----------------------|
| Nodes          | 6                    |
| Writers        | 20 concurrent fibers |
| Duration       | 30 s                 |
| Image          | trash-panda-raft     |

```
► Starting 6-node cluster (image: trash-panda-raft)
  n1  →  127.0.0.1:42491
  n2  →  127.0.0.1:36143
  n3  →  127.0.0.1:43541
  n4  →  127.0.0.1:43957
  n5  →  127.0.0.1:41681
  n6  →  127.0.0.1:44099
► Waiting for leader  →  leader: n1(127.0.0.1:42491)
► Hammering  writers=20  duration=30s  nodes=6
  (writes spread round-robin across all nodes — followers forward to leader)

────────────────────────────────────────────────────────
  Write phase complete
  Duration   : 30.0s
  Written    : 88706
  Failed     : 0
  Throughput : 2956 writes/s
────────────────────────────────────────────────────────

► Waiting for all nodes to converge (timeout 10s)... converged in 2s

► Verifying 6 nodes:
  n1(127.0.0.1:42491)        88706 rows  ✓
  n2(127.0.0.1:36143)        88706 rows  ✓
  n3(127.0.0.1:43541)        88706 rows  ✓
  n4(127.0.0.1:43957)        88706 rows  ✓
  n5(127.0.0.1:41681)        88706 rows  ✓
  n6(127.0.0.1:44099)        88706 rows  ✓

✓  All 6 nodes consistent: 88706 rows confirmed on every node.
```

**0 failed writes. All 6 nodes converged to the same 88,706 rows.**

Throughput drops from 4,289 (3-node) to 2,956 (6-node) as the majority requirement grows from 2 to 4 nodes — the expected quorum cost.

---

### 9-node cluster, 30 seconds

| Parameter      | Value                |
|----------------|----------------------|
| Nodes          | 9                    |
| Writers        | 20 concurrent fibers |
| Duration       | 30 s                 |
| Image          | trash-panda-raft     |

```
► Starting 9-node cluster (image: trash-panda-raft)
  n1  →  127.0.0.1:39343
  n2  →  127.0.0.1:33367
  n3  →  127.0.0.1:40719
  n4  →  127.0.0.1:37731
  n5  →  127.0.0.1:43003
  n6  →  127.0.0.1:40333
  n7  →  127.0.0.1:36205
  n8  →  127.0.0.1:46733
  n9  →  127.0.0.1:42499
► Waiting for leader  →  leader: n5(127.0.0.1:43003)
► Hammering  writers=20  duration=30s  nodes=9
  (writes spread round-robin across all nodes — followers forward to leader)

────────────────────────────────────────────────────────
  Write phase complete
  Duration   : 30.0s
  Written    : 62704
  Failed     : 0
  Throughput : 2087 writes/s
────────────────────────────────────────────────────────

► Waiting for all nodes to converge (timeout 10s)... converged in 2s

► Verifying 9 nodes:
  n1..n9   62704 rows each  ✓

✓  All 9 nodes consistent: 62704 rows confirmed on every node.
```

**0 failed writes. All 9 nodes converged to the same 62,704 rows.**

---

### 12-node cluster, 30 seconds

| Parameter      | Value                |
|----------------|----------------------|
| Nodes          | 12                   |
| Writers        | 20 concurrent fibers |
| Duration       | 30 s                 |
| Image          | trash-panda-raft     |

```
► Starting 12-node cluster (image: trash-panda-raft)
  n1  →  127.0.0.1:41111   n2  →  127.0.0.1:41765
  n3  →  127.0.0.1:42211   n4  →  127.0.0.1:44177
  n5  →  127.0.0.1:35899   n6  →  127.0.0.1:33819
  n7  →  127.0.0.1:33963   n8  →  127.0.0.1:39285
  n9  →  127.0.0.1:34091   n10 →  127.0.0.1:38483
  n11 →  127.0.0.1:38373   n12 →  127.0.0.1:35617
► Waiting for leader  →  leader: n2(127.0.0.1:41765)
► Hammering  writers=20  duration=30s  nodes=12
  (writes spread round-robin across all nodes — followers forward to leader)

────────────────────────────────────────────────────────
  Write phase complete
  Duration   : 30.0s
  Written    : 34650
  Failed     : 0
  Throughput : 1154 writes/s
────────────────────────────────────────────────────────

► Waiting for all nodes to converge (timeout 10s)... converged in 2s

► Verifying 12 nodes:
  n1..n12   34650 rows each  ✓

✓  All 12 nodes consistent: 34650 rows confirmed on every node.
```

**0 failed writes. All 12 nodes converged to the same 34,650 rows.**

---

### 15-node cluster, 30 seconds

| Parameter      | Value                |
|----------------|----------------------|
| Nodes          | 15                   |
| Writers        | 20 concurrent fibers |
| Duration       | 30 s                 |
| Image          | trash-panda-raft     |

```
► Starting 15-node cluster (image: trash-panda-raft)
  n1  →  127.0.0.1:33557   n2  →  127.0.0.1:45979
  n3  →  127.0.0.1:38669   n4  →  127.0.0.1:36767
  n5  →  127.0.0.1:43413   n6  →  127.0.0.1:35333
  n7  →  127.0.0.1:36437   n8  →  127.0.0.1:33017
  n9  →  127.0.0.1:35207   n10 →  127.0.0.1:39791
  n11 →  127.0.0.1:41817   n12 →  127.0.0.1:33457
  n13 →  127.0.0.1:42675   n14 →  127.0.0.1:33447
  n15 →  127.0.0.1:46615
► Waiting for leader  →  leader: n14(127.0.0.1:33447)
► Hammering  writers=20  duration=30s  nodes=15
  (writes spread round-robin across all nodes — followers forward to leader)

────────────────────────────────────────────────────────
  Write phase complete
  Duration   : 30.0s
  Written    : 27032
  Failed     : 0
  Throughput : 900 writes/s
────────────────────────────────────────────────────────

► Waiting for all nodes to converge (timeout 10s)... converged in 2s

► Verifying 15 nodes:
  n1..n15   27032 rows each  ✓

✓  All 15 nodes consistent: 27032 rows confirmed on every node.
```

**0 failed writes. All 15 nodes converged to the same 27,032 rows.**

---

### Summary — historical in-memory

| Nodes | Quorum | Written  | Failed | Throughput  | Consistent |
|-------|--------|----------|--------|-------------|------------|
| 3     | 2      | 128,880  | 0      | 4,289 w/s   | ✓          |
| 6     | 4      | 88,706   | 0      | 2,956 w/s   | ✓          |
| 9     | 5      | 62,704   | 0      | 2,087 w/s   | ✓          |
| 12    | 7      | 34,650   | 0      | 1,154 w/s   | ✓          |
| 15    | 8      | 27,032   | 0      | 900 w/s     | ✓          |

Throughput scales down with quorum size as expected: each additional majority node adds one more round-trip per write commit.

---

## Results: v0.9.0+ persistent and encrypted

Captured from a real run of the canonical persistent encrypted regression:

```bash
just build-hammer
bin/hammer --image trash-panda-raft --nodes 3 --writers 20 --duration 30 --persistent --encrypt
```

**Captured 2026-12-29, exit status 0.** `just hammer-verify-cleanup` afterwards reported `✓ hammer cleanup verified: no containers, networks, or data dirs left behind`.

| Parameter      | Value                                            |
|----------------|--------------------------------------------------|
| Nodes          | 3                                                |
| Writers        | 20 concurrent fibers                             |
| Duration       | 30 s                                             |
| Mode           | `--persistent --encrypt` (file-backed)           |
| Image          | trash-panda-raft                                 |
| Written        | 32,163                                           |
| Failed         | 0                                                |
| Throughput     | 1,070 writes/s                                   |
| Snapshots      | `snap=true` on n1, n2, n3; `sni` = 14570 (n1), 31935 (n2), 31935 (n3); `bi` = 14570 / 31935 / 31935 |
| Forwarding probe | Passed on all 3 nodes (forwarded + visible on all 3) |
| Consistent     | ✓ All 3 nodes: 32,163 acknowledged rows          |

Only the leader n3 (127.0.0.1:40109) had `hb=32605ms`; n1 and n2 were followers. In this run every node happened to report `snap=true` (n1 at an earlier snapshot index than n2/n3), but that is not required by the check: followers that have not lagged may retain the full log, and hammer only requires at least one node with `has_snapshot_file=true` and `snapshot_last_index >= 256`.

Output (lightly trimmed: port numbers kept, per-second progress meter omitted):

```text
► Starting 3-node cluster (image: trash-panda-raft)
  encryption enabled (ChaCha20-Poly1305)
  n1  →  127.0.0.1:46879
  n2  →  127.0.0.1:35225
  n3  →  127.0.0.1:40109
► Waiting for leader  →  leader: n3(127.0.0.1:40109)

► Hammering  writers=20  duration=30s  nodes=3
  (writes spread round-robin across all nodes — followers forward to leader)

────────────────────────────────────────────────────────
  Write phase complete
  Duration   : 30.1s
  Written    : 32163
  Failed     : 0
  Throughput : 1070 writes/s
────────────────────────────────────────────────────────

► Waiting for all nodes to converge (timeout 10s)... converged in 2s

► Verifying 3 nodes:
  n1(127.0.0.1:46879)        32163 rows
  n2(127.0.0.1:35225)        32163 rows
  n3(127.0.0.1:40109)        32163 rows

► Diagnostics (ci / la / li / bi / sni / snap / hb):
  n1(127.0.0.1:46879)      ci=32165   la=32165   li=32165   bi=14570   sni=14570   snap=true  hb=0ms
  n2(127.0.0.1:35225)      ci=32165   la=32165   li=32165   bi=31935   sni=31935   snap=true  hb=0ms
  n3(127.0.0.1:40109)      ci=32165   la=32165   li=32165   bi=31935   sni=31935   snap=true  hb=32605ms  [LEADER]
    n1     next=32166 match=32165
    n2     next=32166 match=32165

► Verifying persistent snapshot/data-dir regression coverage (SNAPSHOT_INTERVAL=256):
  ✓ Row count 32163 exceeds SNAPSHOT_INTERVAL=256 by 31907.
  ✓ n1(127.0.0.1:46879)      snapshot_last_index=14570 has_snapshot_file=true
  ✓ n2(127.0.0.1:35225)      snapshot_last_index=31935 has_snapshot_file=true
  ✓ n3(127.0.0.1:40109)      snapshot_last_index=31935 has_snapshot_file=true
  ✓ File-backed snapshot present on: n1(127.0.0.1:46879), n2(127.0.0.1:35225), n3(127.0.0.1:40109)
  Data directories:
  ✓ n1(127.0.0.1:46879)      /tmp/raft-data-hammer-3005845-n1 (11 files)
  ✓ n2(127.0.0.1:35225)      /tmp/raft-data-hammer-3005845-n2 (11 files)
  ✓ n3(127.0.0.1:40109)      /tmp/raft-data-hammer-3005845-n3 (10 files)

✓  All 3 nodes consistent: 32163 acknowledged rows confirmed on every node.
► Forwarding probe (propose via each node, then verify visibility on all nodes):
  leader: n3(127.0.0.1:40109)
  ✓ n1(127.0.0.1:46879)      forwarded+visible on all 3 nodes
  ✓ n2(127.0.0.1:35225)      forwarded+visible on all 3 nodes
  ✓ n3(127.0.0.1:40109)      forwarded+visible on all 3 nodes
✓ Forwarding probe passed on every node after snapshots.

Tearing down cluster... done.
```

Zero failed writes. All 3 nodes converged on 32,163 acknowledged rows, and the verification confirmed file-backed snapshots, data-dir files, membership, and post-snapshot forwarding through every node.
