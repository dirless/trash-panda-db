Name:           trash-panda-db
# Version is injected at build time via: rpmbuild --define "version X.Y.Z"
# Source of truth: shard.yml. Do not edit this line manually.
Version:        %{version}
Release:        1
Summary:        Pure Crystal embedded SQL database with Raft replication
License:        Apache-2.0
URL:            https://github.com/dirless/trash-panda-db

BuildRequires:  systemd-rpm-macros
Requires(pre):  shadow-utils
Requires(post): systemd
Requires(preun): systemd
Requires(postun): systemd
%global debug_package %{nil}

%description
TrashPandaDB is a pure Crystal embedded SQL database with Raft consensus
replication and crystal-db compatibility. No C bindings. Fully static
binary, no runtime dependencies.

The trashpandadb binary provides a standalone replicated cluster with a
JSON-over-TCP client API, follower-to-leader write forwarding, and DNS-based
peer discovery.

%pre
getent group trashpandadb >/dev/null || groupadd -r trashpandadb
getent passwd trashpandadb >/dev/null || \
    useradd -r -g trashpandadb -d /var/lib/trashpandadb -s /sbin/nologin \
            -c "TrashPandaDB service account" trashpandadb

%install
mkdir -p %{buildroot}%{_bindir}
mkdir -p %{buildroot}%{_unitdir}
mkdir -p %{buildroot}%{_sysconfdir}/trashpandadb
mkdir -p %{buildroot}%{_sharedstatedir}/trashpandadb

install -m 0755 /tmp/trashpandadb        %{buildroot}%{_bindir}/trashpandadb
install -m 0644 /tmp/package/trashpandadb.service %{buildroot}%{_unitdir}/trashpandadb.service
install -m 0640 /tmp/package/trashpandadb.env     %{buildroot}%{_sysconfdir}/trashpandadb/env
mkdir -p %{buildroot}/usr/share/doc/trash-panda-db
mkdir -p %{buildroot}/usr/share/licenses/trash-panda-db
install -m 0644 /tmp/README.md %{buildroot}/usr/share/doc/trash-panda-db/README.md
install -m 0644 /tmp/LICENSE   %{buildroot}/usr/share/licenses/trash-panda-db/LICENSE

%post
%systemd_post trashpandadb.service

%preun
%systemd_preun trashpandadb.service

%postun
%systemd_postun_with_restart trashpandadb.service

%files
/usr/share/licenses/trash-panda-db/LICENSE
/usr/share/doc/trash-panda-db/README.md
%{_bindir}/trashpandadb
%{_unitdir}/trashpandadb.service
%attr(0750, root, trashpandadb) %dir %{_sysconfdir}/trashpandadb
%attr(0640, root, trashpandadb) %config(noreplace) %{_sysconfdir}/trashpandadb/env
%attr(0750, trashpandadb, trashpandadb) %dir %{_sharedstatedir}/trashpandadb

%changelog
* Tue Dec 29 2026 Lampros Chaidas <info@dirless.com> - 0.9.1-1
- Advertise routable self addresses in Raft snapshots and config
- Complete Raft snapshot membership and catch-up fixes
- Add persistent encrypted hammer regression gate (file-backed snapshots,
  snapshot membership metadata, follower-to-leader write forwarding)

* Tue Dec 29 2026 Lampros Chaidas <info@dirless.com> - 0.9.0-1
- Security hardening: require replication encryption on non-loopback binds,
  require a shared token for the client API (with read-only tokens and rate
  limiting), per-node Raft sender keys with rotation, optional TLS on the
  client plane and driver, and bounded parser, Raft, WAL, and B-tree inputs
- SQL: CTEs including recursive queries, compound selects, RIGHT and FULL
  OUTER JOINs, CASE WHEN, window frames (ROWS/RANGE/GROUPS), REGEXP, GLOB,
  LIKE ESCAPE, bitwise operators, TRUE/FALSE, and full SELECT-list expressions
- Storage and durability: transactional free-list, crash-safe Raft log and
  snapshots, atomic Raft snapshot generations, v1 migration command, and
  bounded WAL replay and page caches
- Packaging and CI: hardened container user and systemd unit, pinned shard
  commits and workflow actions, release checksums, and macOS/minimum Crystal CI

* Sat Jul 04 2026 Lampros Chaidas <info@dirless.com> - 0.8.12-1
- Add truncating VACUUM: on file-backed databases, rebuild into a new
  fully-checkpointed file and atomically swap it in, so the file actually
  shrinks (in-memory databases keep the in-place rebuild)

* Sat Jun 27 2026 Lampros Chaidas <info@dirless.com> - 0.8.11-1
- Implement LIKE / NOT LIKE pattern matching (% and _ wildcards,
  case-insensitive)
- Update README: document ALTER TABLE, window functions, RETURNING and
  NOT LIKE; remove unimplemented REGEXP

* Tue Jun 23 2026 Lampros Chaidas <info@dirless.com> - 0.8.10-1
- Revert crystal-db requirement to >= 0.13.1 (the >= 0.14.0 requirement
  in 0.8.9 was too strict and broke granite compatibility)

* Tue Jun 23 2026 Lampros Chaidas <info@dirless.com> - 0.8.9-1
- Require crystal-db >= 0.14.0

* Sun Jun 21 2026 Lampros Chaidas <info@dirless.com> - 0.8.8-1
- Catch Socket::BindError on startup and exit with a clear message when
  the Raft or client port is already in use, instead of a stack trace
- Update license to Apache-2.0, add LICENSE file, update author email
- Remove CLAUDE.md from version control; add license badge to README

* Sat May 30 2026 Lampros Chaidas <info@dirless.com> - 0.8.7-1
- Fix leaf page bloat: compact cell content on removal so freed space is
  reusable; a full-table DELETE no longer leaves leaf pages reporting
  near-zero free space and growing the file permanently on re-insert
- Add regression specs for leaf compaction and delete+insert stability

* Tue May 26 2026 Lampros Chaidas <info@dirless.com> - 0.8.6-1
- Fix scalar subquery: (SELECT ...) is now valid as an expression (in
  SELECT lists, WHERE comparisons, UPDATE SET, and INSERT VALUES);
  non-correlated backfill UPDATEs such as
  UPDATE ... SET col = (SELECT ...) now execute instead of failing to parse
- CI: pass VERSION build-arg to Containerfile.rpm so the RPM build
  receives the spec version

* Mon May 25 2026 Lampros Chaidas <info@dirless.com> - 0.8.5-1
- Fix: align RPM spec version with shard.yml (was stuck at 0.8.0)
- Includes all fixes from 0.8.1–0.8.4: pre-migration NOT NULL DEFAULT semantics,
  typed read overloads for crystal-db, SQL string functions (CAST, INSTR, SUBSTR,
  LENGTH, UPPER, LOWER, TRIM, REPLACE, ABS, ROUND), shared pager fix,
  stale cache entry fix, Raft test timeout fixes

* Sat May 23 2026 Lampros Chaidas <info@dirless.com> - 0.8.0-1
- Breaking: PAGE_SIZE reduced from 32768 to 4096 (overflow pages now handle large values)
- Fix: checkpoint threshold lowered from 64 pages to 1 page (data no longer silently lost in WAL)

* Fri May 22 2026 Lampros Chaidas <info@dirless.com> - 0.6.3-1
- Fix spec Version bump — RPM filenames now match the git tag

* Fri May 22 2026 Lampros Chaidas <info@dirless.com> - 0.6.1-1
- Build static binary via Alpine/musl (--static); zero runtime dependencies
- Remove Requires: pcre2 — static binary needs no system libraries
- All Containerfiles migrated to crystallang/crystal:latest-alpine
- Add openssl-libs-static to builder (required for ChaCha20-Poly1305 cipher)

* Thu May 21 2026 Lampros Chaidas <info@dirless.com> - 0.5.0-1
- SELECT DISTINCT support (full table scan, JOIN, subquery, ORDER BY, LIMIT)
- Raft §8 read-index protocol: query() now confirms quorum before serving reads
- Fix 10 correctness/safety bugs: socket leak, propose deadlock, TOCTOU in
  snapshot sender, stuck config flag, silent state loss, @mu held during
  snapshot I/O, unbounded replication fibers, pre-vote data race, pending
  channel drain on stop, in-memory pager FD leak
- Collapse triple @mu reads in start_election/request_pre_votes
- 544 specs, 0 failures

* Tue May 19 2026 Lampros Chaidas <info@dirless.com> - 0.4.0-1
- Transparent cluster membership changes via --join ADDR flag
- New client API action: join (admits a new node, forwarded to leader)
- status response now includes members object with raft/client addrs
- 418 specs, 0 failures

* Tue May 19 2026 Lampros Chaidas <info@dirless.com> - 0.2.0-1
- Add systemd unit, trashpandadb system user, and /etc/trashpandadb/env config
- Rename --dns-cluster-size to --dns-minimum-cluster-size; now accepts >= N nodes
- Strip debug info from binary (--no-debug + strip)

* Mon May 18 2026 Lampros Chaidas <info@dirless.com> - 0.1.0-1
- Initial package
