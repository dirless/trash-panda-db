bin     := "bin/trashpandadb"
hammer  := "bin/hammer"
src     := "src/trashpandadb.cr"
src_ham := "src/hammer.cr"

# Version is read from shard.yml — the single source of truth.
# Bump it there and everything else (RPM filename, release tag) picks it up.
version := `grep '^version:' shard.yml | sed 's/version: *//'`

# List available recipes
default:
    @just --list

# Run the full test suite (Minitest specs, then the crystal-db conformance suite)
test:
    crystal run spec/minitest_entry.cr --no-color
    crystal run spec/db_spec.cr --no-color

# Run only the Podman 3-node cluster specs, failing loudly if podman is unusable (never silently skipped)
test-podman:
    TPDB_REQUIRE_PODMAN=1 crystal run spec/replication/podman_spec.cr --no-color

# Lint sources and specs with Ameba 1.7.0 (rules in .ameba.yml)
lint:
    ameba src spec

# Fast debug build (no-debug keeps symbols out of DWARF to speed up link)
build-dev:
    mkdir -p bin
    crystal build {{src}} -o {{bin}} --no-debug

# Optimised release build
build:
    mkdir -p bin
    crystal build {{src}} -o {{bin}} --release --no-debug
    strip --strip-all {{bin}}

# Build the chaos/load testing tool
build-hammer:
    mkdir -p bin
    crystal build {{src_ham}} -o {{hammer}} --release --no-debug
    strip --strip-all {{hammer}}

# Release build and install to /usr/bin (requires sudo; matches the systemd unit)
install: build
    sudo install -m 755 {{bin}} /usr/bin/trashpandadb

# Build the container image
build-image:
    podman build -t trash-panda-raft -f Containerfile .

# Build RPM for x86_64
rpm-x86:
    mkdir -p dist
    podman build --platform linux/amd64 --build-arg VERSION={{version}} \
        -t trash-panda-rpm:x86_64 -f Containerfile.rpm .
    podman run --rm -v "$(pwd)/dist:/dist:z" trash-panda-rpm:x86_64 \
        sh -c 'cp /rpms/**/*.rpm /dist/'

# Build RPM for aarch64 (requires qemu-user-static on the host)
rpm-aarch64:
    mkdir -p dist
    podman build --platform linux/arm64 --build-arg VERSION={{version}} \
        -t trash-panda-rpm:aarch64 -f Containerfile.rpm .
    podman run --rm -v "$(pwd)/dist:/dist:z" trash-panda-rpm:aarch64 \
        sh -c 'cp /rpms/**/*.rpm /dist/'

# Build RPMs for both architectures
rpm-all: rpm-x86 rpm-aarch64

# Test, tag, and push the new tag; CI publishes the GitHub release (RPMs and binaries for both arches) on the tag
release: test
    git tag v{{version}}
    git push origin v{{version}}

# ── Persistent hammer regressions (#255) ─────────────────────────────────────
# Persistent + encrypted hammer runs exercise file-backed snapshots (leader
# compacts at SNAPSHOT_INTERVAL=256), snapshot membership metadata, and the
# follower -> leader write-forwarding path. Writes are spread round-robin
# across all nodes, so the follower forwarding path is hit continuously.
hammer_image := "trash-panda-raft"
hammer_persistent_flags := "--nodes 3 --writers 20 --duration 30 --persistent --encrypt"
# Chaos expected behaviour: every 5s a random node is killed (down to
# quorum=2 alive) and restarted 3s later. Writes that hit the dead node may
# fail (Failed > 0 is expected); hammer exits 0 only when all nodes restart,
# converge on one row count in [Written, Written + Failed], and contain every
# acknowledged row. A kill/restart/failover or snapshot-membership regression
# surfaces as non-zero exit, missing acknowledged rows, or node disagreement.
hammer_chaos_flags := "--nodes 3 --writers 20 --duration 45 --persistent --encrypt --chaos --chaos-interval 5 --chaos-recover 3 --chaos-min-alive 2"

# Remove all Podman containers/networks and host data dirs left by hammer.
# Scoped to hammer's naming (raft-n*-hammer-<pid>, raft-hammer-<pid>,
# /tmp/raft-data-hammer-<pid>-n*); idempotent when nothing is left.
hammer-cleanup:
    #!/usr/bin/env bash
    set -euo pipefail
    containers=$(podman ps -aq --filter name=hammer-)
    if [ -n "$containers" ]; then
        podman rm -f $containers >/dev/null
    fi
    networks=$(podman network ls -q --filter name=hammer-)
    if [ -n "$networks" ]; then
        podman network rm -f $networks >/dev/null
    fi
    rm -rf /tmp/raft-data-hammer-*
    rm -f /tmp/tpdb-hammer-*.env

# Fail loudly if any hammer container, network, or data dir survived cleanup.
hammer-verify-cleanup:
    #!/usr/bin/env bash
    set -euo pipefail
    leaked_containers=$(podman ps -aq --filter name=hammer-)
    if [ -n "$leaked_containers" ]; then
        echo "Leaked hammer containers:" >&2
        podman ps -a --filter name=hammer- >&2
        exit 1
    fi
    leaked_networks=$(podman network ls -q --filter name=hammer-)
    if [ -n "$leaked_networks" ]; then
        echo "Leaked hammer networks:" >&2
        podman network ls --filter name=hammer- >&2
        exit 1
    fi
    shopt -s nullglob
    leaked_dirs=(/tmp/raft-data-hammer-*)
    if [ ${#leaked_dirs[@]} -gt 0 ]; then
        echo "Leaked hammer data dirs: ${leaked_dirs[*]}" >&2
        exit 1
    fi
    echo "✓ hammer cleanup verified: no containers, networks, or data dirs left behind"

# Inspect the persistent data dirs while the cluster is still up (--keep) and
# assert at least one node wrote a valid file-backed snapshot that crossed
# SNAPSHOT_INTERVAL=256 with complete, routable membership metadata. Only the
# leader snapshots (followers receive InstallSnapshot when they lag), so every
# snapshot that exists must be valid, and at least one must exist.
hammer-verify-snapshots:
    #!/usr/bin/env python3
    import glob
    import json
    import os
    import sys

    SNAPSHOT_INTERVAL = 256
    EXPECTED_NODES = {"n1", "n2", "n3"}

    dirs = sorted(d for d in glob.glob("/tmp/raft-data-hammer-*-n*") if os.path.isdir(d))
    if len(dirs) != 3:
        sys.exit(f"expected 3 persistent hammer data dirs, found {len(dirs)}: {dirs}")

    valid = []
    for d in dirs:
        ptr_path = os.path.join(d, "raft_snapshot.pointer.json")
        if not os.path.isfile(ptr_path):
            continue
        with open(ptr_path) as f:
            ptr = json.load(f)
        db_file = ptr.get("db_file", "")
        if os.path.basename(db_file) != db_file or not db_file:
            sys.exit(f"{d}: pointer names unsafe/missing snapshot DB {db_file!r}")
        db_path = os.path.join(d, db_file)
        if not os.path.isfile(db_path) or os.path.getsize(db_path) == 0:
            sys.exit(f"{d}: pointer names missing/empty snapshot DB {db_file!r}")
        meta_path = db_path[:-3] + ".json" if db_path.endswith(".db") else db_path + ".json"
        if not os.path.isfile(meta_path):
            sys.exit(f"{d}: missing snapshot generation metadata {os.path.basename(meta_path)}")
        with open(meta_path) as f:
            meta = json.load(f)
        idx = meta.get("last_included_index", 0)
        if idx < SNAPSHOT_INTERVAL:
            sys.exit(f"{d}: snapshot last_included_index={idx} did not cross SNAPSHOT_INTERVAL={SNAPSHOT_INTERVAL}")
        if idx != ptr.get("last_included_index"):
            sys.exit(f"{d}: pointer index {ptr.get('last_included_index')} != metadata index {idx}")
        members = meta.get("members")
        if not isinstance(members, list) or len(members) != 3:
            sys.exit(f"{d}: snapshot membership missing/incomplete: {members!r}")
        ids = set()
        for m in members:
            if not isinstance(m, dict):
                sys.exit(f"{d}: malformed snapshot member: {m!r}")
            ids.add(m.get("node_id"))
            for key in ("raft_addr", "client_addr"):
                addr = m.get(key) or ""
                if not addr or "0.0.0.0" in addr or addr.startswith(":"):
                    sys.exit(f"{d}: snapshot member {m.get('node_id')} has unusable {key}={addr!r}")
        if ids != EXPECTED_NODES:
            sys.exit(f"{d}: snapshot membership ids {sorted(ids)} != {sorted(EXPECTED_NODES)}")
        valid.append((os.path.basename(d), idx))

    if not valid:
        sys.exit("no file-backed snapshot found on any persistent node (SNAPSHOT_INTERVAL not crossed)")
    for name, idx in valid:
        print(f"✓ {name}: file-backed snapshot last_included_index={idx}, membership n1,n2,n3 routable")

# Persistent encrypted hammer regression, required in CI (issue #255).
# Crosses SNAPSHOT_INTERVAL=256 and fails CI on row-count/forwarding or
# snapshot membership regressions; cleanup runs even on failure.
test-hammer-persistent: build-hammer build-image
    #!/usr/bin/env bash
    set -euo pipefail
    log=$(mktemp)
    cleanup() {
        rc=$?
        rm -f "$log"
        just hammer-cleanup >/dev/null 2>&1 || true
        exit "$rc"
    }
    trap cleanup EXIT
    just hammer-cleanup
    # --keep leaves the cluster and host data dirs up so the snapshot check
    # can inspect them; the EXIT trap (and CI's always step) tears them down.
    ./{{hammer}} --image {{hammer_image}} {{hammer_persistent_flags}} --keep | tee "$log"
    if ! grep -Eq '^[[:space:]]*Failed[[:space:]]*:[[:space:]]*0[[:space:]]*$' "$log"; then
        echo "✗ persistent hammer regression: expected 0 failed writes (forwarding regression?)" >&2
        grep -E 'Written|Failed|Throughput' "$log" >&2 || true
        exit 1
    fi
    just hammer-verify-snapshots
    just hammer-cleanup
    just hammer-verify-cleanup

# Persistent encrypted chaos hammer regression, required in CI (issue #255).
# Expected: random kills/restarts down to quorum, some failed writes allowed,
# all nodes restart and converge to the same row count with every acknowledged
# write present; also checks snapshot membership metadata after failover.
test-hammer-persistent-chaos: build-hammer build-image
    #!/usr/bin/env bash
    set -euo pipefail
    log=$(mktemp)
    cleanup() {
        rc=$?
        rm -f "$log"
        just hammer-cleanup >/dev/null 2>&1 || true
        exit "$rc"
    }
    trap cleanup EXIT
    just hammer-cleanup
    ./{{hammer}} --image {{hammer_image}} {{hammer_chaos_flags}} --keep | tee "$log"
    kills=$(sed -nE 's/^[[:space:]]*Kills[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' "$log" | tail -n 1)
    restarts=$(sed -nE 's/^[[:space:]]*Restarts[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' "$log" | tail -n 1)
    if [ -z "$kills" ] || [ "$kills" -lt 1 ]; then
        echo "✗ persistent chaos regression: chaos monkey never killed a node (kills=${kills:-missing})" >&2
        exit 1
    fi
    if [ -z "$restarts" ] || [ "$restarts" -lt "$kills" ]; then
        echo "✗ persistent chaos regression: not every killed node was restarted (kills=$kills restarts=${restarts:-missing})" >&2
        exit 1
    fi
    just hammer-verify-snapshots
    just hammer-cleanup
    just hammer-verify-cleanup
