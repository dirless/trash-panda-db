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
%global debug_package %{nil}

%description
TrashPandaDB is a pure Crystal embedded SQL database with Raft consensus
replication and crystal-db compatibility. No C bindings. No system library
dependencies beyond libpcre2.

The trashpandadb binary provides a standalone replicated cluster with a
JSON-over-TCP client API, follower-to-leader write forwarding, and DNS-based
peer discovery.

%pre
getent group trashpandadb >/dev/null || groupadd -r trashpandadb
getent passwd trashpandadb >/dev/null || \
    useradd -r -g trashpandadb -d /var/lib/trashpandadb -s /sbin/nologin \
            -c "TrashPandaDB service account" trashpandadb
exit 0

%install
mkdir -p %{buildroot}%{_bindir}
mkdir -p %{buildroot}%{_unitdir}
mkdir -p %{buildroot}%{_sysconfdir}/trashpandadb
mkdir -p %{buildroot}%{_sharedstatedir}/trashpandadb

install -m 0755 /tmp/trashpandadb        %{buildroot}%{_bindir}/trashpandadb
install -m 0644 /tmp/package/trashpandadb.service %{buildroot}%{_unitdir}/trashpandadb.service
install -m 0640 /tmp/package/trashpandadb.env     %{buildroot}%{_sysconfdir}/trashpandadb/env

%post
%systemd_post trashpandadb.service

%preun
%systemd_preun trashpandadb.service

%postun
%systemd_postun_with_restart trashpandadb.service

%files
%license LICENSE
%doc README.md
%{_bindir}/trashpandadb
%{_unitdir}/trashpandadb.service
%config(noreplace) %{_sysconfdir}/trashpandadb/env
%attr(0750, trashpandadb, trashpandadb) %dir %{_sharedstatedir}/trashpandadb

%changelog
* Sun May 25 2026 Lampros Chaidas <info@dirless.com> - 0.8.5-1
- Fix: align RPM spec version with shard.yml (was stuck at 0.8.0)
- Includes all fixes from 0.8.1–0.8.4: pre-migration NOT NULL DEFAULT semantics,
  typed read overloads for crystal-db, SQL string functions (CAST, INSTR, SUBSTR,
  LENGTH, UPPER, LOWER, TRIM, REPLACE, ABS, ROUND), shared pager fix,
  stale cache entry fix, Raft test timeout fixes

* Sat May 23 2026 Lampros Chaidas <info@dirless.com> - 0.8.0-1
- Breaking: PAGE_SIZE reduced from 32768 to 4096 (overflow pages now handle large values)
- Fix: checkpoint threshold lowered from 64 pages to 1 page (data no longer silently lost in WAL)

* Thu May 22 2026 Lampros Chaidas <info@dirless.com> - 0.6.3-1
- Fix spec Version bump — RPM filenames now match the git tag

* Thu May 22 2026 Lampros Chaidas <info@dirless.com> - 0.6.1-1
- Build static binary via Alpine/musl (--static); zero runtime dependencies
- Remove Requires: pcre2 — static binary needs no system libraries
- All Containerfiles migrated to crystallang/crystal:latest-alpine
- Add openssl-libs-static to builder (required for ChaCha20-Poly1305 cipher)

* Wed May 21 2026 Lampros Chaidas <info@dirless.com> - 0.5.0-1
- SELECT DISTINCT support (full table scan, JOIN, subquery, ORDER BY, LIMIT)
- Raft §8 read-index protocol: query() now confirms quorum before serving reads
- Fix 10 correctness/safety bugs: socket leak, propose deadlock, TOCTOU in
  snapshot sender, stuck config flag, silent state loss, @mu held during
  snapshot I/O, unbounded replication fibers, pre-vote data race, pending
  channel drain on stop, in-memory pager FD leak
- Collapse triple @mu reads in start_election/request_pre_votes
- 544 specs, 0 failures

* Mon May 19 2026 Lampros Chaidas <info@dirless.com> - 0.4.0-1
- Transparent cluster membership changes via --join ADDR flag
- New client API action: join (admits a new node, forwarded to leader)
- status response now includes members object with raft/client addrs
- 418 specs, 0 failures

* Mon May 19 2026 Lampros Chaidas <info@dirless.com> - 0.2.0-1
- Add systemd unit, trashpandadb system user, and /etc/trashpandadb/env config
- Rename --dns-cluster-size to --dns-minimum-cluster-size; now accepts >= N nodes
- Strip debug info from binary (--no-debug + strip)

* Mon May 18 2026 Lampros Chaidas <info@dirless.com> - 0.1.0-1
- Initial package
