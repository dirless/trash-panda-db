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
