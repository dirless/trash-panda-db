# Produces a fully static binary via Alpine/musl.
# Use --platform to control target arch:
#   podman build --platform linux/amd64 -f Containerfile .
#   podman build --platform linux/arm64 -f Containerfile .

FROM docker.io/crystallang/crystal:1.20-alpine@sha256:0e8bfa2eba31977ce50e6d4522de6cb4b0036f1115eaa3383d559cce38fcd08d AS builder
WORKDIR /build
RUN apk add --no-cache binutils pcre2-dev pcre2-static openssl-dev openssl-libs-static
COPY shard.yml shard.lock ./
# --frozen (implied by --production, spelled out for I-02/#230): fail rather
# than re-resolve if shard.lock and shard.yml disagree. shard.lock also pins
# each shard's exact git commit via `+git.commit.<sha>` version suffixes, so a
# moved upstream tag cannot silently change what gets built here.
RUN shards install --production --frozen
COPY src/ src/
RUN crystal build src/trashpandadb.cr -o trashpandadb --release --no-debug --static \
    && strip trashpandadb

FROM scratch
COPY --from=builder /build/trashpandadb /trashpandadb
# I-04 (#248): run unprivileged (nobody). With no /etc/passwd in scratch the
# numeric form is the portable one; note the image ships no writable data
# dir, so persistent runs still need a volume mounted at the data-dir with
# ownership/mode writable by 65534 (see README container guidance).
USER 65534:65534
# 9001: Raft RPC   9002: client JSON API
EXPOSE 9001 9002
ENTRYPOINT ["/trashpandadb"]
