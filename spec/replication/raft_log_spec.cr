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
