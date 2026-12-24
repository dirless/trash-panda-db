require "../spec_helper"
require "../../src/trash_panda_db/replication/raft_log"

include TrashPandaDB::Replication

class RaftLogInMemoryTest < TPDBTest
  def test_starts_with_sentinel_at_index_0
    log = RaftLog.new
    assert_equal 0, log.last_index
    assert_equal 0, log.last_term
    assert_equal 0, log.term_at(0)
  end

  def test_appends_entries_and_updates_last_index_last_term
    log = RaftLog.new
    e1 = log.append(1_i64, "INSERT INTO t VALUES (1)")
    assert_equal 1, e1.index
    assert_equal 1, e1.term
    assert_equal 1, log.last_index
    assert_equal 1, log.last_term

    e2 = log.append(1_i64, "INSERT INTO t VALUES (2)")
    assert_equal 2, e2.index
    assert_equal 2, log.last_index
  end

  def test_entries_from_returns_entries_after_start
    log = RaftLog.new
    log.append(1_i64, "A")
    log.append(1_i64, "B")
    log.append(2_i64, "C")

    slice = log.entries_from(0_i64)
    assert_equal 3, slice.size
    assert_equal "A", slice[0].sql
    assert_equal "C", slice[2].sql

    slice2 = log.entries_from(2_i64)
    assert_equal 1, slice2.size
    assert_equal "C", slice2[0].sql
  end

  def test_append_entries_accepts_valid_entries
    log = RaftLog.new
    log.append(1_i64, "X")

    entries = [LogEntry.new(1_i64, 2_i64, "Y")]
    ok = log.append_entries(1_i64, 1_i64, entries)
    assert ok
    assert_equal 2, log.last_index
  end

  def test_append_entries_rejects_mismatched_prev_term
    log = RaftLog.new
    log.append(1_i64, "X")

    entries = [LogEntry.new(2_i64, 2_i64, "Y")]
    ok = log.append_entries(1_i64, 2_i64, entries)  # prev_term mismatch
    refute ok
    assert_equal 1, log.last_index
  end

  # Issue #101: helpers behind the AppendEntries conflict hint.
  def test_first_index_of_term_and_last_index_at_least
    log = RaftLog.new
    log.append(1_i64, "A")          # index 1, term 1
    log.append(1_i64, "B")          # index 2, term 1
    log.append(2_i64, "C")          # index 3, term 2
    log.append(3_i64, "D")          # index 4, term 3

    assert_equal 1_i64, log.first_index_of_term(1_i64)
    assert_equal 3_i64, log.first_index_of_term(2_i64)
    assert_equal 4_i64, log.first_index_of_term(3_i64)
    assert_equal 5_i64, log.first_index_of_term(9_i64)   # absent: last + 1

    assert_equal 4_i64, log.last_index_at_least(3_i64)
    assert_equal 2_i64, log.last_index_at_least(1_i64)
    assert_equal 0_i64, log.last_index_at_least(0_i64)
  end

  def test_append_entries_rejects_mismatched_entry_index
    log = RaftLog.new
    log.append(1_i64, "X")

    entries = [LogEntry.new(1_i64, 3_i64, "Y")]
    ok = log.append_entries(1_i64, 1_i64, entries)
    refute ok
    assert_equal 1, log.last_index
    assert_nil log.entry_at(2)
    assert_nil log.entry_at(3)
  end

  def test_append_entries_rejects_batch_when_later_entry_index_mismatches
    log = RaftLog.new
    log.append(1_i64, "A")
    log.append(1_i64, "B")

    entries = [LogEntry.new(2_i64, 2_i64, "B2"), LogEntry.new(2_i64, 99_i64, "C")]
    ok = log.append_entries(1_i64, 1_i64, entries)
    refute ok
    assert_equal 2, log.last_index
    assert_equal 1, log.term_at(2)
    assert_equal "B", log.entry_at(2).not_nil!.sql
  end

  def test_append_entries_truncates_conflicting_suffix
    log = RaftLog.new
    log.append(1_i64, "A")
    log.append(1_i64, "B")   # term 1 at index 2

    # Leader sends term 2 at index 2 — conflict, must truncate
    entries = [LogEntry.new(2_i64, 2_i64, "B2")]
    ok = log.append_entries(1_i64, 1_i64, entries)
    assert ok
    assert_equal 2, log.last_index
    assert_equal 2, log.term_at(2)
    assert_equal "B2", log.entry_at(2).not_nil!.sql
  end

  # Issue #221 (R-11): hostile indices must never raise OverflowError from
  # an unchecked to_i32, and out-of-range slices must never wrap to the
  # array tail (wrong entries). Every accessor answers its documented
  # empty result instead.
  def test_hostile_indices_do_not_raise_or_wrap
    log = RaftLog.new
    log.append(1_i64, "A")
    log.append(1_i64, "B")
    log.append(2_i64, "C")
    huge = Int64::MAX

    # term_at / entry_at: 0 / nil at and beyond both ends.
    assert_equal 0_i64, log.term_at(huge)
    assert_equal 0_i64, log.term_at(Int64::MIN)
    assert_nil log.entry_at(huge)
    assert_nil log.entry_at(Int64::MIN)

    # entries_from / entries_after: huge -> empty; below base -> the
    # retained suffix from base+1, never the tail entries alone.
    assert_empty log.entries_from(huge)
    below = log.entries_from(-5_i64)
    assert_equal ["A", "B", "C"], below.map(&.sql)
    after_below = log.entries_after(-5_i64)
    assert_equal ["A", "B", "C"], after_below.map(&.sql)
    assert_empty log.entries_after(huge)
    assert_empty log.entries_after(Int64::MAX - 1)

    # append_entries: huge prev_index rejected (even with prev_term 0,
    # which term_at's out-of-range answer would otherwise satisfy);
    # negative prev_term / mismatched huge entry.index rejected too.
    refute log.append_entries(huge, 0_i64, [] of LogEntry)
    refute log.append_entries(Int64::MIN, 0_i64, [] of LogEntry)
    refute log.append_entries(1_i64, 1_i64, [LogEntry.new(1_i64, huge, "X")])

    # compact_to: huge index is a clean false, log untouched.
    refute log.compact_to(huge, 1_i64)
    refute log.compact_to(Int64::MIN, 1_i64)
    assert_equal 3, log.last_index
    assert_equal "C", log.entry_at(3).not_nil!.sql
  end

  def test_append_entries_rejects_entry_term_above_leader_term
    log = RaftLog.new
    log.append(1_i64, "A")

    # Entry from a future term than the leader's RPC term: rejected, and
    # the batch leaves no partial append behind.
    future = [LogEntry.new(9_i64, 2_i64, "B")]
    refute log.append_entries(1_i64, 1_i64, future, 2_i64)
    assert_equal 1, log.last_index

    # Same entry accepted once the leader term covers it.
    assert log.append_entries(1_i64, 1_i64, [LogEntry.new(2_i64, 2_i64, "B")], 2_i64)
    assert_equal 2, log.last_index
  end

  # Issue #218 (R-08): a spoofed leader must not be able to grow the
  # retained log without bound. Per-entry sql is capped (mirroring the
  # sender's MAX_BATCH_BYTES / apply-side MAX_REPLICATED_SQL_BYTES),
  # and the retained log is capped on entries and sql bytes; either
  # breach rejects the whole batch with no mutation.
  def test_append_entries_rejects_oversize_sql_entry_without_mutation
    log = RaftLog.new
    log.append(1_i64, "A")

    oversize = "x" * (RaftLog::MAX_ENTRY_SQL_BYTES + 1)
    batch = [LogEntry.new(1_i64, 2_i64, "ok"), LogEntry.new(1_i64, 3_i64, oversize)]
    refute log.append_entries(1_i64, 1_i64, batch)
    # No partial append: even the legitimate first entry is rolled back.
    assert_equal 1, log.last_index
    assert_nil log.entry_at(2)
    assert_nil log.entry_at(3)

    # Exactly at the cap is a legitimate entry (single-statement bound).
    at_cap = "y" * RaftLog::MAX_ENTRY_SQL_BYTES
    assert log.append_entries(1_i64, 1_i64, [LogEntry.new(1_i64, 2_i64, at_cap)])
    assert_equal 2, log.last_index
    assert_equal RaftLog::MAX_ENTRY_SQL_BYTES, log.entry_at(2).not_nil!.sql.bytesize
  end

  def test_append_entries_rejects_oversize_sql_on_idempotent_resend
    log = RaftLog.new
    log.append(1_i64, "A")
    oversize = "x" * (RaftLog::MAX_ENTRY_SQL_BYTES + 1)
    # Same term/index as a held entry would be an idempotent skip in
    # the apply walk, but the oversize entry is rejected before that.
    log.append(1_i64, oversize)
    refute log.append_entries(1_i64, 1_i64, [LogEntry.new(1_i64, 2_i64, oversize)])
    assert_equal oversize.bytesize, log.entry_at(2).not_nil!.sql.bytesize
  end

  def test_append_entries_enforces_retained_entry_bound
    log = RaftLog.new
    # Fill to exactly the retained-entry bound through the receive path.
    batch = (1..RaftLog::MAX_RETAINED_ENTRIES).map { |i| LogEntry.new(1_i64, i.to_i64, "x") }
    assert log.append_entries(0_i64, 0_i64, batch)
    assert_equal RaftLog::MAX_RETAINED_ENTRIES, log.last_index

    # One more entry is net growth past the bound: rejected whole.
    refute log.append_entries(RaftLog::MAX_RETAINED_ENTRIES.to_i64, 1_i64,
      [LogEntry.new(1_i64, RaftLog::MAX_RETAINED_ENTRIES.to_i64 + 1, "x")])
    assert_equal RaftLog::MAX_RETAINED_ENTRIES, log.last_index

    # Heartbeats and idempotent resends do not grow the log: admitted.
    assert log.append_entries(RaftLog::MAX_RETAINED_ENTRIES.to_i64, 1_i64, [] of LogEntry)
    assert log.append_entries(RaftLog::MAX_RETAINED_ENTRIES.to_i64 - 1, 1_i64,
      [LogEntry.new(1_i64, RaftLog::MAX_RETAINED_ENTRIES.to_i64, "x")])
    assert_equal RaftLog::MAX_RETAINED_ENTRIES, log.last_index
  end

  def test_append_entries_enforces_retained_byte_bound
    log = RaftLog.new
    # Entries at the per-entry cap: retained bytes bind long before
    # the entry-count bound (256 MiB / 3 MiB = 85 entries + change).
    per = RaftLog::MAX_ENTRY_SQL_BYTES
    n_full = RaftLog::MAX_RETAINED_SQL_BYTES // per         # 85
    remainder = RaftLog::MAX_RETAINED_SQL_BYTES % per       # 1 MiB left
    entries = (1..n_full).map { |i| LogEntry.new(1_i64, i.to_i64, "x" * per) }
    entries << LogEntry.new(1_i64, (n_full + 1).to_i64, "x" * remainder)
    assert log.append_entries(0_i64, 0_i64, entries)
    assert_equal n_full + 1, log.last_index

    # Any further entry — even 1 byte — exceeds retained bytes.
    refute log.append_entries((n_full + 1).to_i64, 1_i64,
      [LogEntry.new(1_i64, (n_full + 2).to_i64, "x")])
    assert_equal n_full + 1, log.last_index
  end

  def test_append_entries_truncation_can_shrink_an_at_bound_log
    log = RaftLog.new
    batch = (1..RaftLog::MAX_RETAINED_ENTRIES).map { |i| LogEntry.new(1_i64, i.to_i64, "x") }
    assert log.append_entries(0_i64, 0_i64, batch)

    # A conflicting suffix (term 2) truncates 50k entries and replaces
    # them with 1: net shrink, so admitted even though the log is full.
    assert log.append_entries(49_999_i64, 1_i64,
      [LogEntry.new(2_i64, 50_000_i64, "replacement")])
    assert_equal 50_000, log.last_index
    assert_equal 2, log.term_at(50_000)

    # And ordinary growth is admitted again below the bound.
    assert log.append_entries(50_000_i64, 2_i64, [LogEntry.new(2_i64, 50_001_i64, "next")])
    assert_equal 50_001, log.last_index
  end

  def test_legitimate_entries_unaffected_by_bounds
    log = RaftLog.new
    log.append(1_i64, "CREATE TABLE t (id INTEGER)")
    # A realistic mixed batch: small statements plus a 3000-byte value
    # (the largest entry shape the node specs propose).
    big = "x" * 3000
    batch = [
      LogEntry.new(1_i64, 2_i64, "INSERT INTO t VALUES (1)"),
      LogEntry.new(1_i64, 3_i64, "INSERT INTO t VALUES ('#{big}')"),
      LogEntry.new(1_i64, 4_i64, ""),
    ]
    assert log.append_entries(1_i64, 1_i64, batch)
    assert_equal 4, log.last_index
    assert_equal big.bytesize + "INSERT INTO t VALUES ('')".bytesize, log.entry_at(3).not_nil!.sql.bytesize
  end
end

class RaftLogEdgeCasesTest < TPDBTest
  def test_term_at_returns_0_for_out_of_bounds_indices
    log = RaftLog.new
    log.append(3_i64, "X")
    assert_equal 0, log.term_at(-1_i64)
    assert_equal 0, log.term_at(99_i64)
  end

  def test_entry_at_returns_nil_for_out_of_bounds
    log = RaftLog.new
    log.append(1_i64, "X")
    assert_nil log.entry_at(-1_i64)
    assert_nil log.entry_at(99_i64)
  end

  def test_entries_from_returns_empty_when_start_last_index
    log = RaftLog.new
    log.append(1_i64, "A")
    assert_empty log.entries_from(1_i64)
    assert_empty log.entries_from(99_i64)
  end

  def test_append_entries_with_empty_new_entries_is_a_valid_heartbeat
    log = RaftLog.new
    log.append(1_i64, "A")
    ok = log.append_entries(1_i64, 1_i64, [] of LogEntry)
    assert ok
    assert_equal 1, log.last_index
  end

  def test_append_entries_with_prev_index_out_of_bounds_is_rejected
    log = RaftLog.new
    log.append(1_i64, "A")
    ok = log.append_entries(99_i64, 1_i64, [] of LogEntry)
    refute ok
  end

  def test_append_entries_skips_already_matching_entries_idempotent
    log = RaftLog.new
    log.append(1_i64, "A")
    log.append(1_i64, "B")

    # Send same entries again — same term, same index
    entries = [LogEntry.new(1_i64, 2_i64, "B")]
    ok = log.append_entries(1_i64, 1_i64, entries)
    assert ok
    assert_equal 2, log.last_index  # no duplicate appended
    assert_equal "B", log.entry_at(2).not_nil!.sql
  end

  def test_appends_multiple_entries_across_different_terms
    log = RaftLog.new
    (1..5).each { |i| log.append(i.to_i64, "op-#{i}") }
    assert_equal 5, log.last_index
    assert_equal 5, log.last_term
    assert_equal 3, log.term_at(3)
  end
end

class RaftLogPersistenceTest < TPDBTest
  def teardown
    system("rm -rf /tmp/raft_log_spec_#{Process.pid}")
  end

  private def tmp_dir
    "/tmp/raft_log_spec_#{Process.pid}"
  end

  def test_replays_entries_after_reopen
    log = RaftLog.new(tmp_dir)
    log.append(1_i64, "CREATE TABLE t (id INTEGER)")
    log.append(1_i64, "INSERT INTO t VALUES (42)")
    log.close

    log2 = RaftLog.new(tmp_dir)
    assert_equal 2, log2.last_index
    assert_equal "CREATE TABLE t (id INTEGER)", log2.entry_at(1).not_nil!.sql
    assert_equal "INSERT INTO t VALUES (42)", log2.entry_at(2).not_nil!.sql
    log2.close
  end

  def test_rewrite_file_survives_truncation_reopen
    log = RaftLog.new(tmp_dir)
    log.append(1_i64, "A")
    log.append(1_i64, "B")
    log.append(1_i64, "C")

    # Simulate a conflict at index 2: entries with term 2 replace B and C
    entries = [LogEntry.new(2_i64, 2_i64, "B2"), LogEntry.new(2_i64, 3_i64, "C2")]
    log.append_entries(1_i64, 1_i64, entries)
    log.close

    log2 = RaftLog.new(tmp_dir)
    assert_equal 3, log2.last_index
    assert_equal "B2", log2.entry_at(2).not_nil!.sql
    assert_equal "C2", log2.entry_at(3).not_nil!.sql
    log2.close
  end
end

# Installing a snapshot replaces everything below the new base index. These
# tests pin the on-disk ordering: an interrupted install must reopen to a
# consistent log, never one where entry_at answers with the wrong entries.
class RaftLogSnapshotInstallTest < TPDBTest
  def setup
    system("rm -rf #{tmp_dir}")
    Dir.mkdir_p(tmp_dir)
  end

  def teardown
    system("rm -rf #{tmp_dir}")
  end

  private def tmp_dir
    "/tmp/raft_log_snapshot_spec_#{Process.pid}"
  end

  private def log_path
    File.join(tmp_dir, "raft_log.jsonl")
  end

  private def meta_path
    File.join(tmp_dir, "raft_log_meta.json")
  end

  # Entries 1..6 in terms 1,1,2,2,3,3 so every index and term is distinct.
  private def append_six(log : RaftLog)
    [1_i64, 1_i64, 2_i64, 2_i64, 3_i64, 3_i64].each_with_index do |term, i|
      log.append(term, "op-#{i + 1}")
    end
  end

  private def write_v1_log(entries : Array(LogEntry))
    File.write(log_path, entries.map(&.to_json).join('\n') + "\n")
  end

  def test_install_snapshot_keeps_entries_at_their_indices
    log = RaftLog.new(tmp_dir)
    append_six(log)
    log.install_snapshot(4_i64, log.term_at(4), log.entries_after(4_i64))

    assert_equal 4, log.base_index
    assert_equal 6, log.last_index
    assert_nil log.entry_at(3)
    assert_equal 4, log.entry_at(4).not_nil!.index
    assert_equal 2, log.term_at(4)
    assert_equal "op-5", log.entry_at(5).not_nil!.sql
    assert_equal 3, log.term_at(5)
    assert_equal "op-6", log.entry_at(6).not_nil!.sql
    log.close

    reopened = RaftLog.new(tmp_dir)
    assert_equal 4, reopened.base_index
    assert_equal 6, reopened.last_index
    assert_equal "op-5", reopened.entry_at(5).not_nil!.sql
    assert_equal 3, reopened.term_at(6)
    reopened.close
  end

  def test_entries_survive_repeated_reopen_after_snapshot
    log = RaftLog.new(tmp_dir)
    append_six(log)
    log.install_snapshot(4_i64, 2_i64, log.entries_after(4_i64))
    log.close

    log = RaftLog.new(tmp_dir)
    log.append(4_i64, "op-7")
    log.close

    log = RaftLog.new(tmp_dir)
    assert_equal 4, log.base_index
    assert_equal 7, log.last_index
    assert_equal "op-6", log.entry_at(6).not_nil!.sql
    assert_equal "op-7", log.entry_at(7).not_nil!.sql
    assert_equal 4, log.term_at(7)
    log.close
  end

  # Crash window: the metadata holds the new base but the log file was never
  # rewritten (the old write order). The file is authoritative, so the log must
  # reopen unchanged instead of re-slotting its entries under the new base.
  def test_reopen_with_metadata_ahead_of_the_log_file
    log = RaftLog.new(tmp_dir)
    append_six(log)
    log.close

    File.write(meta_path, RaftLogMeta.new(4_i64, 2_i64).to_json)

    reopened = RaftLog.new(tmp_dir)
    assert_equal 0, reopened.base_index
    assert_equal 6, reopened.last_index
    assert_equal "op-1", reopened.entry_at(1).not_nil!.sql
    assert_equal "op-5", reopened.entry_at(5).not_nil!.sql
    reopened.close

    # the derived copy is refreshed to agree with the file
    assert_equal 0, RaftLogMeta.from_json(File.read(meta_path)).base_index
  end

  # Crash window: the log file was rewritten but the metadata was not. The
  # first line of the file carries the base, so this reopens correctly too.
  def test_reopen_with_metadata_behind_the_log_file
    log = RaftLog.new(tmp_dir)
    append_six(log)
    log.install_snapshot(4_i64, 2_i64, log.entries_after(4_i64))
    log.close

    File.write(meta_path, RaftLogMeta.new(0_i64, 0_i64).to_json)

    reopened = RaftLog.new(tmp_dir)
    assert_equal 4, reopened.base_index
    assert_equal 2, reopened.term_at(4)
    assert_equal 6, reopened.last_index
    assert_equal "op-5", reopened.entry_at(5).not_nil!.sql
    reopened.close
  end

  # Crash window: a partially written last line. Replay drops it and rewrites
  # the file, so later appends are not stranded behind the torn record.
  def test_reopen_drops_a_torn_last_line
    log = RaftLog.new(tmp_dir)
    log.append(1_i64, "A")
    log.append(1_i64, "B")
    log.close

    File.open(log_path, "a") { |f| f.print(%({"term":1,"index":3,"sql":"torn)) }

    reopened = RaftLog.new(tmp_dir)
    assert_equal 2, reopened.last_index
    assert_equal "B", reopened.entry_at(2).not_nil!.sql
    reopened.append(2_i64, "C")
    reopened.close

    refute File.read(log_path).includes?("torn")

    again = RaftLog.new(tmp_dir)
    assert_equal 3, again.last_index
    assert_equal "C", again.entry_at(3).not_nil!.sql
    again.close
  end

  def test_missing_meta_file_is_not_an_error
    log = RaftLog.new(tmp_dir)
    append_six(log)
    log.install_snapshot(4_i64, 2_i64, log.entries_after(4_i64))
    log.close
    File.delete(meta_path)

    reopened = RaftLog.new(tmp_dir)
    assert_equal 4, reopened.base_index
    assert_equal "op-6", reopened.entry_at(6).not_nil!.sql
    reopened.close
  end

  def test_corrupt_meta_raises_instead_of_resetting_the_base
    log = RaftLog.new(tmp_dir)
    append_six(log)
    log.close
    File.write(meta_path, %({"base_index":4,))

    error = assert_raises_matching(RaftLog::CorruptError, /cannot read/) do
      RaftLog.new(tmp_dir)
    end
    assert_match(/raft_log_meta\.json/, error.message.to_s)
  end

  def test_meta_with_the_wrong_shape_raises
    log = RaftLog.new(tmp_dir)
    append_six(log)
    log.close
    File.write(meta_path, %({"base_index":"four","base_term":0}))

    assert_raises_matching(RaftLog::CorruptError, /cannot read/) do
      RaftLog.new(tmp_dir)
    end
  end

  # A pre-change (format 1) directory: bare entry lines, base index only in the
  # metadata file. It must still load, and open migrates it.
  def test_reads_and_migrates_a_pre_change_log_file
    write_v1_log([LogEntry.new(1_i64, 1_i64, "op-1"), LogEntry.new(2_i64, 2_i64, "op-2")])
    File.write(meta_path, %({"base_index":0,"base_term":0}))

    log = RaftLog.new(tmp_dir)
    assert_equal 0, log.base_index
    assert_equal 2, log.last_index
    assert_equal "op-2", log.entry_at(2).not_nil!.sql
    log.close

    lines = File.read_lines(log_path)
    assert_equal 3, lines.size   # header + the two entries
    assert_equal RaftLog::LOG_FORMAT, JSON.parse(lines.first)["log_format"].as_i
    assert_equal "op-1", LogEntry.from_json(lines[1]).sql
    assert_equal "op-2", LogEntry.from_json(lines[2]).sql
  end

  def test_reads_a_pre_change_log_file_written_after_a_snapshot
    write_v1_log([LogEntry.new(3_i64, 11_i64, "op-11"), LogEntry.new(3_i64, 12_i64, "op-12")])
    File.write(meta_path, %({"base_index":10,"base_term":2}))

    log = RaftLog.new(tmp_dir)
    assert_equal 10, log.base_index
    assert_equal 2, log.term_at(10)
    assert_equal 12, log.last_index
    assert_equal "op-11", log.entry_at(11).not_nil!.sql
    log.close
  end

  # A directory that already hit the old bug: the metadata advanced to the new
  # base while the pre-snapshot entries stayed on disk. Those entries sit at or
  # below the base, so they are dropped rather than shifted above it.
  def test_heals_a_pre_change_directory_scrambled_by_the_old_write_order
    stale = (1..6).map { |i| LogEntry.new(i <= 2 ? 1_i64 : 2_i64, i.to_i64, "op-#{i}") }
    write_v1_log(stale)
    File.write(meta_path, %({"base_index":4,"base_term":2}))

    log = RaftLog.new(tmp_dir)
    assert_equal 4, log.base_index
    assert_equal 6, log.last_index
    assert_nil log.entry_at(3)
    assert_equal "op-5", log.entry_at(5).not_nil!.sql
    assert_equal "op-6", log.entry_at(6).not_nil!.sql
    log.close

    lines = File.read_lines(log_path)
    assert_equal 3, lines.size   # header + the two entries above the base
    assert_equal 5, LogEntry.from_json(lines[1]).index
  end

  def test_a_gap_in_a_pre_change_log_file_raises
    write_v1_log([LogEntry.new(1_i64, 1_i64, "op-1"), LogEntry.new(1_i64, 3_i64, "op-3")])
    File.write(meta_path, %({"base_index":0,"base_term":0}))

    assert_raises_matching(RaftLog::CorruptError, /inconsistent/) do
      RaftLog.new(tmp_dir)
    end
  end

  def test_a_mis_indexed_entry_in_a_current_format_log_raises
    header = %({"type":"sentinel","term":2,"index":10,"sql":"","log_format":2})
    File.write(log_path, header + "\n" + LogEntry.new(2_i64, 12_i64, "op-12").to_json + "\n")

    assert_raises_matching(RaftLog::CorruptError, /inconsistent/) do
      RaftLog.new(tmp_dir)
    end
  end

  # Format 3 appends a CRC32 field to every entry line. A line whose CRC is
  # wrong (torn write, bit-rot that keeps the JSON parseable) is skipped and
  # the file rewritten without it, exactly like an unparseable line; the
  # index-consistency check still guards every accepted entry.
  def test_format3_lines_carry_crc32_and_bad_crc_is_dropped_on_reopen
    log = RaftLog.new(tmp_dir)
    log.append(1_i64, "op-1")
    log.append(1_i64, "op-2")
    log.append(1_i64, "op-3")
    log.close

    lines = File.read_lines(log_path)
    assert_equal RaftLog::LOG_FORMAT, JSON.parse(lines.first)["log_format"].as_i
    assert_match(/,"crc":"[0-9a-f]{8}"\}$/, lines[1])

    # Corrupt the SQL of entry 2 without fixing its CRC: still valid JSON,
    # wrong checksum. Reopen must drop it (and heal the file) rather than
    # replay altered SQL.
    corrupted = lines.map { |l| l.gsub("op-2", "op-X") }
    File.write(log_path, corrupted.join("\n") + "\n")

    reopened = RaftLog.new(tmp_dir)
    assert_equal 1, reopened.last_index # op-3 skipped too: index check would
    # misplace it after the dropped op-2, so it is dropped as torn as well.
    reopened.close
    healed = File.read_lines(log_path)
    refute healed.join("\n").includes?("op-X")
  end

  def test_a_newer_log_format_raises_instead_of_being_guessed_at
    header = %({"type":"sentinel","term":2,"index":10,"sql":"","log_format":99})
    File.write(log_path, header + "\n")

    assert_raises_matching(RaftLog::CorruptError, /log format 99/) do
      RaftLog.new(tmp_dir)
    end
  end
end

# Compaction swaps the whole entry array and reassigns the file handle. These
# tests pin that a concurrent append cannot land in the array being discarded
# or on the handle that is being closed: the log's own mutex must serialise it
# against the rewrite. The hooks below run on the rewriting fiber while that
# mutex is held, so the spawned append is guaranteed to park until compaction
# commits.
class RaftLogConcurrentRewriteTest < TPDBTest
  def setup
    system("rm -rf #{tmp_dir}")
    Dir.mkdir_p(tmp_dir)
    RaftLog.before_replace_hook = nil
    RaftLog.after_close_hook = nil
  end

  def teardown
    RaftLog.before_replace_hook = nil
    RaftLog.after_close_hook = nil
    system("rm -rf #{tmp_dir}")
  end

  private def tmp_dir
    "/tmp/raft_log_concurrent_spec_#{Process.pid}"
  end

  def test_an_append_cannot_slip_into_the_compaction_window_and_is_not_lost
    log = RaftLog.new(tmp_dir)
    [1_i64, 1_i64, 2_i64, 2_i64, 3_i64, 3_i64].each_with_index do |term, i|
      log.append(term, "op-#{i + 1}")
    end

    slipped = Channel(Bool).new(1)
    append_result = Channel(Exception?).new(1)
    appended_index = Channel(Int64).new(1)

    RaftLog.before_replace_hook = ->{
      RaftLog.before_replace_hook = nil
      spawn do
        begin
          entry = log.append(4_i64, "appended-during-compaction")
          appended_index.send(entry.index) rescue nil
          append_result.send(nil) rescue nil
        rescue ex
          append_result.send(ex) rescue nil
        end
      end

      flag = false
      select
      when ex = append_result.receive
        flag = true
      when timeout(150.milliseconds)
      end
      slipped.send(flag) rescue nil
    }

    assert log.compact_to(4_i64, 2_i64)
    refute slipped.receive, "the append mutated the log while compaction held the lock"

    result = select
             when ex = append_result.receive
               ex
             when timeout(2.seconds)
               :timeout
             end
    refute_equal :timeout, result, "the append never completed after compaction"
    refute result.is_a?(Exception), "append raised from the rewrite window: #{result}"

    assert_equal 7, appended_index.receive
    assert_equal 4, log.base_index
    assert_equal 7, log.last_index
    assert_equal [4_i64, 5_i64, 6_i64, 7_i64], log.entries.map(&.index)
    assert_equal "appended-during-compaction", log.entry_at(7).not_nil!.sql
    (4_i64..7_i64).each { |i| assert_equal i, log.entry_at(i).not_nil!.index }
    log.close
  end

  def test_an_append_during_the_rewrite_does_not_hit_a_closed_file
    log = RaftLog.new(tmp_dir)
    (1..6).each { |i| log.append(1_i64, "op-#{i}") }

    slipped = Channel(Bool).new(1)
    append_result = Channel(Exception?).new(1)

    RaftLog.after_close_hook = ->{
      RaftLog.after_close_hook = nil
      spawn do
        begin
          log.append(2_i64, "appended-while-closed")
          append_result.send(nil) rescue nil
        rescue ex
          append_result.send(ex) rescue nil
        end
      end

      flag = false
      select
      when ex = append_result.receive
        flag = true
      when timeout(150.milliseconds)
      end
      slipped.send(flag) rescue nil
    }

    assert log.compact_to(4_i64, 1_i64)
    refute slipped.receive, "the append ran while the log file was closed"

    result = select
             when ex = append_result.receive
               ex
             when timeout(2.seconds)
               :timeout
             end
    refute_equal :timeout, result, "the append never completed after the rewrite"
    refute result.is_a?(Exception), "append raised from a closed log file: #{result}"

    assert_equal 7, log.last_index
    assert_equal "appended-while-closed", log.entry_at(7).not_nil!.sql
    assert_equal [4_i64, 5_i64, 6_i64, 7_i64], log.entries.map(&.index)
    log.close
  end
end


class RaftLogReviewFixesCrcTest < TPDBTest
  def setup
    system("rm -rf #{tmp_dir}")
    Dir.mkdir_p(tmp_dir)
  end

  def teardown
    system("rm -rf #{tmp_dir}")
  end

  private def tmp_dir
    "/tmp/raft_log_review_crc_spec_#{Process.pid}"
  end

  private def log_path
    File.join(tmp_dir, "raft_log.jsonl")
  end

  # R-15: a corrupt multi-byte line whose byte length exceeds 18 but whose
  # character length does not must be treated as torn, not raise while
  # slicing the CRC suffix by characters.
  def test_corrupt_multibyte_line_with_short_char_length_is_dropped
    log = RaftLog.new(tmp_dir)
    log.append(1_i64, "op-1")
    log.close

    lines = File.read_lines(log_path)
    corrupt = "é" * 10 + "}"
    assert corrupt.bytesize > 18
    assert corrupt.size < 18
    File.write(log_path, (lines + [corrupt]).join("\n") + "\n")

    reopened = RaftLog.new(tmp_dir)
    assert_equal 1_i64, reopened.last_index
    reopened.close
    refute File.read(log_path).includes?(corrupt)
  end

  # R-15: valid entries whose JSON carries multi-byte UTF-8 still verify.
  def test_valid_multibyte_entry_survives_reopen
    log = RaftLog.new(tmp_dir)
    log.append(1_i64, "INSERT INTO t VALUES ('trash panda 🐼')")
    log.append(1_i64, "INSERT INTO t VALUES ('é')")
    log.close

    reopened = RaftLog.new(tmp_dir)
    assert_equal 2_i64, reopened.last_index
    assert_equal "INSERT INTO t VALUES ('é')", reopened.entry_at(2).not_nil!.sql
    reopened.close
  end
end
