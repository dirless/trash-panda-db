require "json"
require "./log_entry"

module TrashPandaDB::Replication
  # ── RPC message types ────────────────────────────────────────────────────────

  struct RequestVote
    include JSON::Serializable

    getter term : Int64
    getter candidate_id : String
    getter last_log_index : Int64
    getter last_log_term : Int64

    def initialize(@term, @candidate_id, @last_log_index, @last_log_term); end

    def to_wire : String
      %({"type":"RequestVote",) + to_json[1..]
    end
  end

  struct RequestVoteReply
    include JSON::Serializable

    getter term : Int64
    getter vote_granted : Bool

    def initialize(@term, @vote_granted); end

    def to_wire : String
      %({"type":"RequestVoteReply",) + to_json[1..]
    end
  end

  struct AppendEntries
    include JSON::Serializable

    getter term : Int64
    getter leader_id : String
    getter prev_log_index : Int64
    getter prev_log_term : Int64
    getter entries : Array(LogEntry)
    getter leader_commit : Int64

    def initialize(@term, @leader_id, @prev_log_index, @prev_log_term, @entries, @leader_commit); end

    def to_wire : String
      %({"type":"AppendEntries",) + to_json[1..]
    end
  end

  struct AppendEntriesReply
    include JSON::Serializable

    getter term : Int64
    getter success : Bool
    getter match_index : Int64  # highest index verified by this RPC: prev_log_index + entries.size on success

    # Rejection hints (issue #101): on failure, conflict_index/conflict_term
    # tell the leader where to resume instead of stepping back blindly.
    # conflict_term is the follower's term at prev_log_index (when its log
    # covers it) or the term at its last index (when it is too short), and
    # conflict_index is the first index of that term, resp. last_index + 1
    # when the log is too short. Nullable with emit_null: false so a new
    # leader talking to an old follower (which never sends the fields)
    # parses them as nil and falls back to exponential backoff, and an old
    # leader talking to a new follower simply ignores the extra fields
    # (JSON::Serializable tolerates unknown keys).
    @[JSON::Field(emit_null: false)]
    getter conflict_index : Int64?
    @[JSON::Field(emit_null: false)]
    getter conflict_term : Int64?

    # Rejection hints for a follower log compacted below the leader's probe:
    # its retained prefix ends at compacted_base_index with compacted_base_term
    # (both nil when not compacted or the cause is unrelated). Older builds omit
    # or ignore these; emit_null:false keeps successful/ordinary replies
    # byte-compatible with them.
    @[JSON::Field(emit_null: false)]
    getter compacted_base_index : Int64?

    @[JSON::Field(emit_null: false)]
    getter compacted_base_term : Int64?

    def initialize(@term, @success, @match_index, @conflict_index : Int64? = nil, @conflict_term : Int64? = nil, @compacted_base_index : Int64? = nil, @compacted_base_term : Int64? = nil); end

    def to_wire : String
      %({"type":"AppendEntriesReply",) + to_json[1..]
    end
  end

  struct PreVoteRequest
    include JSON::Serializable

    getter term : Int64
    getter candidate_id : String
    getter last_log_index : Int64
    getter last_log_term : Int64

    def initialize(@term, @candidate_id, @last_log_index, @last_log_term); end

    def to_wire : String
      %({"type":"PreVoteRequest",) + to_json[1..]
    end
  end

  struct PreVoteReply
    include JSON::Serializable

    getter term : Int64
    getter vote_granted : Bool

    def initialize(@term, @vote_granted); end

    def to_wire : String
      %({"type":"PreVoteReply",) + to_json[1..]
    end
  end

  struct InstallSnapshot
    include JSON::Serializable

    getter term : Int64
    getter leader_id : String
    getter last_included_index : Int64
    getter last_included_term : Int64
    getter data : String   # base64-encoded chunk bytes
    getter offset : Int64  # byte offset of this chunk in the snapshot file
    getter done : Bool     # true iff this is the last chunk

    @[JSON::Field(emit_null: false)]
    getter members : Array(LogEntry::Member)?

    def initialize(@term, @leader_id, @last_included_index, @last_included_term, @data, @offset, @done, @members : Array(LogEntry::Member)? = nil); end

    def to_wire : String
      %({"type":"InstallSnapshot",) + to_json[1..]
    end
  end

  struct InstallSnapshotReply
    include JSON::Serializable

    getter term : Int64
    getter success : Bool

    def initialize(@term, @success); end

    def to_wire : String
      %({"type":"InstallSnapshotReply",) + to_json[1..]
    end
  end

  # Dispatch from a raw wire line to a typed message.
  def self.parse_message(line : String) : RequestVote | RequestVoteReply | AppendEntries | AppendEntriesReply | PreVoteRequest | PreVoteReply | InstallSnapshot | InstallSnapshotReply
    parsed = JSON.parse(line)
    type = parsed["type"].as_s
    case type
    when "RequestVote"          then RequestVote.from_json(line)
    when "RequestVoteReply"     then RequestVoteReply.from_json(line)
    when "AppendEntries"        then AppendEntries.from_json(line)
    when "AppendEntriesReply"   then AppendEntriesReply.from_json(line)
    when "PreVoteRequest"       then PreVoteRequest.from_json(line)
    when "PreVoteReply"         then PreVoteReply.from_json(line)
    when "InstallSnapshot"      then InstallSnapshot.from_json(line)
    when "InstallSnapshotReply" then InstallSnapshotReply.from_json(line)
    else
      raise "unknown message type: #{type}"
    end
  end
end
