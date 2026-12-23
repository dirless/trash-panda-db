require "../spec_helper"
require "../../src/trash_panda_db/replication/messages"
require "../../src/trash_panda_db/replication/log_entry"

include TrashPandaDB::Replication

class ReplicationMessagesRequestVoteTest < TPDBTest
  def test_round_trips_through_json
    msg = RequestVote.new(3_i64, "n1", 5_i64, 2_i64)
    msg2 = RequestVote.from_json(msg.to_json)
    assert_equal 3, msg2.term
    assert_equal "n1", msg2.candidate_id
    assert_equal 5, msg2.last_log_index
    assert_equal 2, msg2.last_log_term
  end

  def test_to_wire_injects_type_field
    wire = RequestVote.new(1_i64, "n2", 0_i64, 0_i64).to_wire
    parsed = JSON.parse(wire)
    assert_equal "RequestVote", parsed["type"].as_s
    assert_equal "n2", parsed["candidate_id"].as_s
  end
end

class ReplicationMessagesRequestVoteReplyTest < TPDBTest
  def test_round_trips_granted_true
    wire = RequestVoteReply.new(2_i64, true).to_wire
    parsed = JSON.parse(wire)
    assert_equal "RequestVoteReply", parsed["type"].as_s
    assert parsed["vote_granted"].as_bool
  end

  def test_round_trips_granted_false
    r = RequestVoteReply.from_json(RequestVoteReply.new(1_i64, false).to_json)
    refute r.vote_granted
  end
end

class ReplicationMessagesAppendEntriesTest < TPDBTest
  def test_round_trips_with_entries
    entries = [LogEntry.new(1_i64, 1_i64, "INSERT INTO t VALUES (1)")]
    msg = AppendEntries.new(1_i64, "n1", 0_i64, 0_i64, entries, 0_i64)
    msg2 = AppendEntries.from_json(msg.to_json)
    assert_equal "n1", msg2.leader_id
    assert_equal 1, msg2.entries.size
    assert_equal "INSERT INTO t VALUES (1)", msg2.entries[0].sql
  end

  def test_to_wire_includes_type_and_leader_commit
    wire = AppendEntries.new(2_i64, "n3", 4_i64, 1_i64, [] of LogEntry, 3_i64).to_wire
    parsed = JSON.parse(wire)
    assert_equal "AppendEntries", parsed["type"].as_s
    assert_equal 3, parsed["leader_commit"].as_i64
  end
end

class ReplicationMessagesAppendEntriesReplyTest < TPDBTest
  def test_round_trips_success_with_match_index
    r = AppendEntriesReply.new(1_i64, true, 7_i64)
    r2 = AppendEntriesReply.from_json(r.to_json)
    assert r2.success
    assert_equal 7, r2.match_index
  end
  # Issue #101: conflict hints must round-trip, and both mixed-version
  # directions must parse — an old leader ignores the new fields, a new
  # leader reads an old reply's missing fields as nil.
  def test_round_trips_conflict_hint_and_tolerates_old_wire_format
    r = AppendEntriesReply.new(4_i64, false, 9_i64, 3_i64, 2_i64)
    r2 = AppendEntriesReply.from_json(r.to_wire)
    refute r2.success
    assert_equal 3_i64, r2.conflict_index
    assert_equal 2_i64, r2.conflict_term

    wire = r.to_wire
    parsed = JSON.parse(wire)
    assert_equal 3, parsed["conflict_index"].as_i64
    assert_equal 2, parsed["conflict_term"].as_i64

    old_wire = %({"type":"AppendEntriesReply","term":4,"success":false,"match_index":9})
    old = AppendEntriesReply.from_json(old_wire)
    assert_nil old.conflict_index
    assert_nil old.conflict_term
  end
  def test_round_trips_compacted_base_hints
    r = AppendEntriesReply.new(2_i64, false, 9_i64, nil, nil, 4_i64, 1_i64)
    r2 = AppendEntriesReply.from_json(r.to_wire)
    refute r2.success
    assert_equal 4_i64, r2.compacted_base_index
    assert_equal 1_i64, r2.compacted_base_term
  end

  def test_hints_omitted_when_absent
    wire = AppendEntriesReply.new(1_i64, true, 7_i64).to_wire
    parsed = JSON.parse(wire)
    refute parsed.as_h.has_key?("compacted_base_index")
    refute parsed.as_h.has_key?("compacted_base_term")
  end

  def test_legacy_reply_without_hint_fields_parses_with_nil_hints
    r = AppendEntriesReply.from_json(%({"term":1,"success":false,"match_index":3}))
    assert_nil r.compacted_base_index
    assert_nil r.compacted_base_term
  end

end

class ReplicationMessagesInstallSnapshotTest < TPDBTest
  def test_round_trips_a_non_final_chunk
    msg = InstallSnapshot.new(3_i64, "n1", 10_i64, 2_i64, "AAAA", 0_i64, false)
    msg2 = InstallSnapshot.from_json(msg.to_json)
    assert_equal 3, msg2.term
    assert_equal "n1", msg2.leader_id
    assert_equal 10, msg2.last_included_index
    assert_equal 2, msg2.last_included_term
    assert_equal "AAAA", msg2.data
    assert_equal 0, msg2.offset
    refute msg2.done
  end

  def test_round_trips_the_final_chunk_with_non_zero_offset
    msg = InstallSnapshot.new(5_i64, "n2", 20_i64, 4_i64, "BBBB", 262144_i64, true)
    wire = msg.to_wire
    parsed = JSON.parse(wire)
    assert_equal "InstallSnapshot", parsed["type"].as_s
    assert_equal 262144, parsed["offset"].as_i64
    assert parsed["done"].as_bool
    msg2 = InstallSnapshot.from_json(msg.to_json)
    assert_equal 262144, msg2.offset
    assert msg2.done
  end
end

class ReplicationMessagesParseMessageTest < TPDBTest
  def test_dispatches_requestvote
    wire = RequestVote.new(1_i64, "n1", 0_i64, 0_i64).to_wire
    msg = Replication.parse_message(wire)
    assert msg.is_a?(RequestVote)
  end

  def test_dispatches_requestvotereply
    wire = RequestVoteReply.new(1_i64, true).to_wire
    msg = Replication.parse_message(wire)
    assert msg.is_a?(RequestVoteReply)
  end

  def test_dispatches_appendentries
    wire = AppendEntries.new(1_i64, "n1", 0_i64, 0_i64, [] of LogEntry, 0_i64).to_wire
    msg = Replication.parse_message(wire)
    assert msg.is_a?(AppendEntries)
  end

  def test_dispatches_appendentriesreply
    wire = AppendEntriesReply.new(1_i64, false, 0_i64).to_wire
    msg = Replication.parse_message(wire)
    assert msg.is_a?(AppendEntriesReply)
  end

  def test_raises_on_unknown_type
    assert_raises(Exception) do
      Replication.parse_message(%({"type":"Unknown","x":1}))
    end
  end
end
