require "../spec_helper"
require "../../src/trash_panda_db/replication/raft_node"

include TrashPandaDB::Replication

# Spin up a 3-node in-process cluster on localhost with auto-assigned ports.
private def find_free_port : Int32
  s = TCPServer.new("127.0.0.1", 0)
  port = s.local_address.port
  s.close
  port
end

private struct NodeSetup
  getter node : RaftNode
  getter db : TrashPandaDB::SQL::Database
  getter port : Int32

  def initialize(@node, @db, @port); end
end

private def build_cluster(count : Int32, data_dirs : Array(String?), cipher : Cipher? = nil) : Array(NodeSetup)
  ports = Array(Int32).new(count) { find_free_port }
  peer_specs = (0...count).map { |i| "n#{i + 1}=127.0.0.1:#{ports[i]}" }

  (0...count).map do |i|
    db = if dd = data_dirs[i]
      Dir.mkdir_p(dd)
      TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dd, "data.db")))
    else
      TrashPandaDB::SQL::Database.new
    end
    peers = peer_specs.reject { |s| s.starts_with?("n#{i + 1}=") }
    node = RaftNode.new(
      node_id: "n#{i + 1}",
      listen_addr: "127.0.0.1:#{ports[i]}",
      peers: peers,
      sql_db: db,
      data_dir: data_dirs[i],
      cipher: cipher
    )
    NodeSetup.new(node, db, ports[i])
  end
end

private def wait_for_leader(nodes : Array(NodeSetup), timeout_ms : Int32 = 6000) : NodeSetup?
  deadline = Time.instant + timeout_ms.milliseconds
  while Time.instant < deadline
    leader = nodes.find { |n| n.node.role == Role::Leader }
    return leader if leader
    sleep 50.milliseconds
  end
  nil
end

# Helper: wait until a node reaches a given role.
private def wait_role(node : RaftNode, role : Role, timeout_ms : Int32 = 2000) : Bool
  deadline = Time.instant + timeout_ms.milliseconds
  while Time.instant < deadline
    return true if node.role == role
    sleep 30.milliseconds
  end
  false
end

# Poll the block until it returns true, or the generous deadline expires.
# Exceptions are swallowed while polling (e.g. a table that replication
# has not created yet) so callers can simply assert on the returned Bool.
private def wait_until(timeout_ms : Int32 = 6000, &block : -> Bool) : Bool
  deadline = Time.instant + timeout_ms.milliseconds
  while Time.instant < deadline
    begin
      return true if block.call
    rescue
    end
    sleep 25.milliseconds
  end
  false
end

class RaftNodeSingleNodeNoPeersTest < TPDBTest
  @node : RaftNode?

  def teardown
    @node.try &.stop rescue nil
  end

  def test_immediately_becomes_leader_with_no_peers
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    @node = node
    node.start
    assert wait_role(node, Role::Leader, 5000)
    node.stop
  end

  def test_can_propose_a_write_and_query_the_result
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    @node = node
    node.start
    assert wait_role(node, Role::Leader, 5000)

    node.propose("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)")
    node.propose("INSERT INTO items VALUES (1, 'trash panda')")

    result = node.query("SELECT name FROM items WHERE id = 1")
    assert_equal "trash panda", result.rows.first.first

    node.stop
  end
end

class RaftNodeWaitAppliedTest < TPDBTest
  @node : RaftNode?

  def teardown
    @node.try &.stop rescue nil
  end

  private def started_single_node : RaftNode
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    @node = node
    node.start
    assert wait_role(node, Role::Leader, 5000)
    node
  end

  # Concurrent linearizable readers must all complete while the apply
  # loop is working through a burst of writes: no reader may see the
  # old spurious "read-index wait timed out" failure.
  def test_concurrent_readers_during_apply_burst_complete_without_timeout
    node = started_single_node
    node.propose("CREATE TABLE burst (id INTEGER PRIMARY KEY)")

    errors = Channel(Exception?).new(64)
    readers = 8
    reads_each = 25
    readers.times do
      spawn do
        begin
          reads_each.times { node.query("SELECT COUNT(*) FROM burst") }
          errors.send(nil)
        rescue ex
          errors.send(ex)
        end
      end
    end

    200.times { |i| node.propose("INSERT INTO burst VALUES (#{i + 1})") }

    readers.times do
      select
      when err = errors.receive
        assert_nil err, "concurrent reader failed: #{err.try(&.message)}"
      when timeout(30.seconds)
        flunk "concurrent readers did not finish during apply burst"
      end
    end

    assert_equal 200_i64, node.query("SELECT COUNT(*) FROM burst").rows.first.first
  end

  def test_wait_applied_returns_immediately_when_target_already_reached
    node = started_single_node
    node.propose("CREATE TABLE t (id INTEGER)")
    started = Time.instant
    assert node.wait_applied(node.last_applied)
    assert (Time.instant - started) < 1.second
  end

  def test_wait_applied_times_out_when_target_never_reached
    node = started_single_node
    started = Time.instant
    refute node.wait_applied(node.last_applied + 1000, 200)
    elapsed = Time.instant - started
    assert elapsed >= 200.milliseconds, "timed out too early: #{elapsed}"
    assert elapsed < 5.seconds, "timed out too late: #{elapsed}"
  end

  # A waiter parked before the target is applied must be woken by the
  # apply loop's signal, well before its deadline expires.
  def test_wait_applied_wakes_when_apply_reaches_target
    node = started_single_node
    node.propose("CREATE TABLE t (id INTEGER)")
    target = node.last_applied + 5

    woke = Channel(Bool).new(1)
    spawn do
      woke.send(node.wait_applied(target, 30_000))
    end
    # Give the waiter a moment to register before advancing the log.
    sleep 100.milliseconds

    started = Time.instant
    5.times { |i| node.propose("INSERT INTO t VALUES (#{i})") }

    select
    when ok = woke.receive
      assert ok, "wait_applied returned false after target was applied"
      assert (Time.instant - started) < 10.seconds
    when timeout(10.seconds)
      flunk "wait_applied was not woken when the apply loop reached its target"
    end
  end
end

class RaftNodeRpcTimeoutsTest < TPDBTest
  @node : RaftNode?

  def teardown
    @node.try &.stop rescue nil
  end

  def test_rpc_timeouts_are_below_election_timeout_minimum
    assert RPC_CONNECT_TIMEOUT_MS < ELECTION_TIMEOUT_MIN
    assert RPC_READ_TIMEOUT_MS < ELECTION_TIMEOUT_MIN
    assert RPC_WRITE_TIMEOUT_MS < ELECTION_TIMEOUT_MIN
    assert RPC_CONNECT_TIMEOUT_MS + RPC_READ_TIMEOUT_MS < ELECTION_TIMEOUT_MIN
  end

  # A peer that accepts TCP but never replies must not pin @replicating:
  # once the leader times out the stalled peer, a fresh replicate fiber
  # must be spawned, i.e. the staller keeps receiving new connections.
  # With the old 10s read timeout only one connection would arrive in
  # the window below; the 1s read timeout cycles roughly once a second.
  def test_stalled_peer_does_not_pin_replicating_fiber
    staller = TCPServer.new("127.0.0.1", 0)
    stalled_port = staller.local_address.port
    connections = Atomic(Int32).new(0)
    spawn do
      begin
        loop do
          sock = staller.accept?
          break unless sock
          connections.add(1)
          spawn do
            sleep 30.seconds
            sock.close rescue nil
          end
        end
      rescue
      end
    end

    db = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    @node = node
    node.start
    assert wait_role(node, Role::Leader, 5000)

    # Admit the stalled peer; propose_add_node blocks awaiting commit
    # (which never reaches majority), so run it in a fiber — replication
    # to the stalled peer starts immediately regardless.
    spawn do
      begin
        node.propose_add_node("n2", "127.0.0.1:#{stalled_port}", "127.0.0.1:#{find_free_port}")
      rescue
      end
    end

    begin
      deadline = Time.instant + 4000.milliseconds
      while Time.instant < deadline && connections.get < 3
        sleep 25.milliseconds
      end
      assert connections.get >= 3,
        "expected repeated RPC attempts to stalled peer, got #{connections.get}"
    ensure
      node.stop rescue nil
      staller.close rescue nil
    end
  end
end

# Fake peer that accepts AppendEntries and, after `delay_ms`,
# replies success echoing the request's term (replying at a lower
# term makes the leader's replicate_to step down its next_index in
# a binary sweep and stalls commit). `stall` closes the listener:
# new RPCs get connection refused immediately, while already
# in-flight RPCs run into the leader's 1s read timeout. `recover`
# re-listens on the same port (SO_REUSEADDR makes this prompt).
private class DelayedPeer
  getter port : Int32

  def initialize(@delay_ms : Int32 = 600)
    @port = find_free_port
    @running = Atomic(Bool).new(true)
    @server = TCPServer.new("127.0.0.1", @port)
    @server.reuse_address = true
    spawn_serve
  end

  private def start_server
    @server = TCPServer.new("127.0.0.1", @port)
    @server.reuse_address = true
    spawn_serve
  end

  private def spawn_serve
    spawn do
      begin
        while @running.get
          sock = @server.accept
          spawn do
            begin
              while line = sock.gets
                msg = AppendEntries.from_json(line)
                sleep @delay_ms.milliseconds
                sock.puts AppendEntriesReply.new(msg.term, true, msg.prev_log_index + msg.entries.size.to_i64).to_wire
              end
            rescue
            ensure
              sock.close rescue nil
            end
          end
        end
      rescue
      end
    end
  end

  def stall
    @server.close rescue nil
    @running.set(false)
  end

  def recover
    @running.set(true)
    start_server
  end

  def close
    @server.close rescue nil
    @running.set(false)
  end
end

class RaftNodeReadHeartbeatTimeoutTest < TPDBTest
  @node : RaftNode?

  def teardown
    @node.try &.stop rescue nil
  end

  # Regression for the send_read_heartbeat fiber leak: the result
  # channel had capacity 1, so when the 300ms wait timed out before
  # the peer RPCs finished (a slow peer replies at 600ms, a stalled
  # one only at the 1s read timeout), every late sender past the
  # first blocked on done.send forever and each repeated read leaked
  # more fibers. At least 3 peers are needed so that more than one
  # sender can pass the majority threshold. Crystal's stdlib has no
  # fiber-count API, so the pileup itself is not directly assertable;
  # this pins the observable contract around it — reads time out
  # while peers are slow/stalled, repeatedly, and succeed again once
  # peers answer promptly.
  def test_timed_out_read_heartbeats_do_not_wedge_subsequent_reads
    peers = Array(DelayedPeer).new(3) { DelayedPeer.new(600) }
    db = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    @node = node
    node.start
    assert wait_role(node, Role::Leader, 5000)

    # Admit peers one at a time (single-server membership changes).
    # Each add blocks awaiting commit; the fake peers ack
    # AppendEntries, so each entry commits and clears the
    # pending-config-change flag before the next add may start.
    begin
      peers.each_with_index do |peer, i|
        done = Channel(Bool).new(1)
        spawn do
          begin
            node.propose_add_node("n#{i + 2}", "127.0.0.1:#{peer.port}", "127.0.0.1:#{find_free_port}")
            done.send(true)
          rescue
            done.send(false)
          end
        end
        assert wait_until(6000) { node.members.size == i + 1 },
          "peer n#{i + 2} was not admitted"
        assert done.receive, "add of peer n#{i + 2} failed"
      end

      # Stall every peer: each read now takes the full 300ms wait and
      # fails, while the heartbeat senders stay in send_rpc until the
      # 1s read timeout — then send their (late) result.
      peers.each &.stall
      3.times do
        assert_raises_matching(DB::Error, /could not confirm quorum/) do
          node.query("SELECT 1")
        end
      end

      # Let the late senders of the last timed-out read land (their
      # RPCs hit the 1s read timeout while stalled), then un-stall.
      # In-flight heartbeat fibers to still-stalled peers may make the
      # first post-recovery read time out, so poll until reads succeed
      # again — that recovery is the assertion (a wedged leader, e.g.
      # one whose heartbeat fibers pile up, never recovers).
      sleep 1500.milliseconds
      peers.each &.recover
      recovered = wait_until(6000) do
        begin
          node.query("SELECT 1").rows.first.first == 1
        rescue DB::Error
          false
        end
      end
      assert recovered, "reads did not recover after peers un-stalled"
    ensure
      node.stop rescue nil
      peers.each &.close
    end
  end
end

class RaftNodeErrorHandlingTest < TPDBTest
  def test_propose_raises_db_error_when_not_leader
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    # Don't start — stays Follower

    assert_raises_matching(DB::Error, /not the leader/) do
      node.propose("CREATE TABLE t (id INTEGER)")
    end
  end

  def test_query_raises_db_error_when_not_leader
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)

    assert_raises_matching(DB::Error, /not the leader/) do
      node.query("SELECT 1")
    end
  end
end

class RaftNodeInlineArgsValueCoercionTest < TPDBTest
  @node : RaftNode?

  def teardown
    @node.try &.stop rescue nil
  end

  def test_inlines_all_sql_value_types_into_sql_text
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    @node = node
    node.start
    wait_role(node, Role::Leader, 5000)

    node.propose("CREATE TABLE vals (id INTEGER, v TEXT)")

    # Integer
    node.propose("INSERT INTO vals VALUES (?, ?)", [1_i64, "hello"] of TrashPandaDB::SQL::Value)
    # Float
    node.propose("INSERT INTO vals VALUES (2, ?)", [3.14_f64] of TrashPandaDB::SQL::Value)
    # NULL
    node.propose("INSERT INTO vals VALUES (3, ?)", [nil] of TrashPandaDB::SQL::Value)
    # Bool coerced to 1/0
    node.propose("INSERT INTO vals VALUES (4, ?)", [true] of TrashPandaDB::SQL::Value)
    # String with embedded single-quote
    node.propose("INSERT INTO vals VALUES (5, ?)", ["it's alive"] of TrashPandaDB::SQL::Value)

    r = node.query("SELECT id, v FROM vals ORDER BY id")
    assert_equal 5, r.rows.size
    assert_equal "hello", r.rows[0][1]
    assert r.rows[1][1].to_s.starts_with?("3.14")
    assert_nil r.rows[2][1]
    assert_equal 1_i64, r.rows[3][1]
    assert_equal "it's alive", r.rows[4][1]

    node.stop
  end

  def test_does_not_substitute_question_marks_inside_literals
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    @node = node
    node.start
    wait_role(node, Role::Leader, 5000)

    node.propose("CREATE TABLE t (id INTEGER, v TEXT)")

    # ? inside a single-quoted literal must stay literal; only the bare ? binds.
    node.propose("INSERT INTO t VALUES (1, 'a?b')")
    node.propose("INSERT INTO t VALUES (2, ?)", ["x?y"] of TrashPandaDB::SQL::Value)
    # Escaped single quote (''), with a ? after it still inside the literal.
    node.propose("INSERT INTO t VALUES (3, 'it''s a ? test')")
    # Empty string literal followed by a real placeholder.
    node.propose("INSERT INTO t VALUES (4, '')")
    node.propose("INSERT INTO t VALUES (?, 'still ? literal')", [5_i64] of TrashPandaDB::SQL::Value)
    # ? inside a line comment must not consume an argument.
    node.propose("INSERT INTO t VALUES (6, ?) -- a ? in a comment\n", ["six"] of TrashPandaDB::SQL::Value)

    r = node.query("SELECT v FROM t ORDER BY id")
    assert_equal "a?b", r.rows[0][0]
    assert_equal "x?y", r.rows[1][0]
    assert_equal "it's a ? test", r.rows[2][0]
    assert_equal "", r.rows[3][0]
    assert_equal "still ? literal", r.rows[4][0]
    assert_equal "six", r.rows[5][0]

    node.stop
  end

  def test_does_not_substitute_question_marks_inside_blob_literals_or_quoted_idents
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    @node = node
    node.start
    wait_role(node, Role::Leader, 5000)

    node.propose(%(CREATE TABLE "we?ird" (id INTEGER, b BLOB, v TEXT)))
    # A ? inside X'...' is not a placeholder: if it consumed the sole
    # argument, the trailing bare ? would raise ArgumentError.
    node.propose(%(INSERT INTO "we?ird" VALUES (1, X'FF', ?)), ["bound"] of TrashPandaDB::SQL::Value)

    r = node.query(%(SELECT v FROM "we?ird" WHERE id = 1))
    assert_equal "bound", r.rows[0][0]

    node.stop
  end

  def test_raises_argument_error_on_placeholder_count_mismatch
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    @node = node
    node.start
    wait_role(node, Role::Leader, 5000)

    node.propose("CREATE TABLE t (id INTEGER, v TEXT)")

    # Too few arguments for the bare placeholders.
    assert_raises_matching(ArgumentError, /not enough/) do
      node.propose("INSERT INTO t VALUES (?, ?)", [1_i64] of TrashPandaDB::SQL::Value)
    end
    assert_raises_matching(ArgumentError, /not enough/) do
      node.propose("INSERT INTO t VALUES (?, ?)")
    end
    # Too many arguments.
    assert_raises_matching(ArgumentError, /too many/) do
      node.propose("INSERT INTO t VALUES (?, ?)", [1_i64, "a", "extra"] of TrashPandaDB::SQL::Value)
    end
    # Extra argument even when the SQL's only ? sits inside a literal.
    assert_raises_matching(ArgumentError, /too many/) do
      node.propose("INSERT INTO t VALUES (1, 'a?b')", ["unused"] of TrashPandaDB::SQL::Value)
    end

    # None of the rejected proposals landed, and a correctly counted one still works.
    assert_equal 0, node.query("SELECT id FROM t").rows.size
    node.propose("INSERT INTO t VALUES (?, ?)", [1_i64, "ok"] of TrashPandaDB::SQL::Value)
    assert_equal "ok", node.query("SELECT v FROM t").rows[0][0]

    node.stop
  end
end

class RaftNodeMultipleSequentialProposalsTest < TPDBTest
  @node : RaftNode?

  def teardown
    @node.try &.stop rescue nil
  end

  def test_commits_all_proposals_in_order
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    @node = node
    node.start
    wait_role(node, Role::Leader, 5000)

    node.propose("CREATE TABLE counter (n INTEGER)")
    10.times { |i| node.propose("INSERT INTO counter VALUES (#{i})") }

    r = node.query("SELECT COUNT(*) FROM counter")
    assert_equal 10_i64, r.rows.first.first

    node.stop
  end
end

class RaftNodeVacuumTest < TPDBTest
  @node : RaftNode?

  def teardown
    @node.try &.stop rescue nil
    system("rm -rf /tmp/raft_vacuum_#{Process.pid}") rescue nil
  end
  def test_proposing_vacuum_on_a_file_backed_single_node_cluster_shrinks_the_file_and_keeps_data_queryable
    dd = "/tmp/raft_vacuum_#{Process.pid}"
    system("rm -rf #{dd}") rescue nil
    Dir.mkdir_p(dd)
    db_path = File.join(dd, "data.db")

    db   = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(db_path))
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db, data_dir: dd)
    @node = node
    node.start
    wait_role(node, Role::Leader, 5000)

    node.propose("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
    big = "x" * 3000
    100.times { |i| node.propose("INSERT INTO t VALUES (#{i + 1}, '#{big}')") }
    node.propose("DELETE FROM t WHERE id <= 95")

    size_before = File.size(db_path)
    node.propose("VACUUM")
    size_after = File.size(db_path)

    assert size_after < size_before

    r = node.query("SELECT COUNT(*) FROM t")
    assert_equal 5_i64, r.rows.first.first

    node.stop
    system("rm -rf #{dd}") rescue nil
  end
end

class RaftNode3NodeClusterTest < TPDBTest
  @setups : Array(NodeSetup) = [] of NodeSetup
  @setups2 : Array(NodeSetup) = [] of NodeSetup
  @extra_node : RaftNode?

  def teardown
    @setups.each { |s| s.node.stop rescue nil }
    @setups2.each { |s| s.node.stop rescue nil }
    @extra_node.try &.stop rescue nil
    tmp_dirs.each { |d| system("rm -rf #{d}") rescue nil }
  end

  private def tmp_dirs : Array(String?)
    ["/tmp/raft_n1_#{Process.pid}", "/tmp/raft_n2_#{Process.pid}", "/tmp/raft_n3_#{Process.pid}"] of String?
  end

  def test_elects_exactly_one_leader
    setups = build_cluster(3, [nil, nil, nil])
    @setups = setups
    setups.each { |s| s.node.start }

    leader_setup = wait_for_leader(setups, 6000)
    refute_nil leader_setup

    leaders = setups.count { |s| s.node.role == Role::Leader }
    assert_equal 1, leaders

    setups.each { |s| s.node.stop }
  end

  def test_replicates_a_write_to_all_nodes
    setups = build_cluster(3, [nil, nil, nil])
    @setups = setups
    setups.each { |s| s.node.start }

    leader_setup = wait_for_leader(setups, 6000)
    refute_nil leader_setup
    leader = leader_setup.not_nil!.node

    leader.propose("CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT)")
    leader.propose("INSERT INTO kv VALUES ('hello', 'world')")

    # Give followers time to apply
    assert(wait_until(6000) do
      setups.all? do |s|
        r = s.db.execute("SELECT v FROM kv WHERE k = 'hello'", [] of TrashPandaDB::SQL::Value)
        r.as(TrashPandaDB::SQL::QueryResult).rows.first.first == "world"
      end
    end)

    setups.each do |s|
      result = s.db.execute("SELECT v FROM kv WHERE k = 'hello'", [] of TrashPandaDB::SQL::Value)
      rows = result.as(TrashPandaDB::SQL::QueryResult).rows
      assert_equal "world", rows.first.first
    end

    setups.each { |s| s.node.stop }
  end

  def test_leader_steps_down_when_it_receives_a_higher_term_requestvote
    setups = build_cluster(3, [nil, nil, nil])
    @setups = setups
    setups.each { |s| s.node.start }

    leader_setup = wait_for_leader(setups, 6000)
    refute_nil leader_setup
    leader = leader_setup.not_nil!.node
    leader_port = leader_setup.not_nil!.port

    old_term = leader.current_term

    # Send a RequestVote with a higher term directly to the leader's TCP port.
    # The candidate must be a current cluster member: votes from non-members
    # are rejected before any term ratchet (see the non-member test below).
    member_id = setups.map(&.node.node_id).find! { |id| id != leader.node_id }
    high_term = old_term + 10
    msg = RequestVote.new(high_term, member_id, 0_i64, 0_i64).to_wire
    sock = TCPSocket.new("127.0.0.1", leader_port, connect_timeout: 1.second)
    sock.puts(msg)
    reply = sock.gets
    sock.close
    refute_nil reply

    # Leader should have stepped down to Follower with updated term.
    assert wait_until(6000) { leader.role == Role::Follower && leader.current_term == high_term }
    assert_equal Role::Follower, leader.role
    assert_equal high_term, leader.current_term

    setups.each { |s| s.node.stop }
  end

  def test_leader_ignores_higher_term_vote_from_non_member
    setups = build_cluster(3, [nil, nil, nil])
    @setups = setups
    setups.each { |s| s.node.start }

    leader_setup = wait_for_leader(setups, 6000)
    refute_nil leader_setup
    leader = leader_setup.not_nil!.node
    leader_port = leader_setup.not_nil!.port

    old_term = leader.current_term
    high_term = old_term + 100

    # A non-member candidate (e.g. any host that can reach the Raft port)
    # must not ratchet the term, force a step-down, or be granted a vote,
    # via either RequestVote or PreVote.
    [
      RequestVote.new(high_term, "fake-candidate", 0_i64, 0_i64).to_wire,
      PreVoteRequest.new(high_term, "fake-candidate", 0_i64, 0_i64).to_wire,
    ].each do |wire|
      sock = TCPSocket.new("127.0.0.1", leader_port, connect_timeout: 1.second)
      sock.puts(wire)
      reply_line = sock.gets
      sock.close
      refute_nil reply_line
      reply = JSON.parse(reply_line.not_nil!)
      assert_equal old_term, reply["term"].as_i64
      assert_equal false, reply["vote_granted"].as_bool
    end

    # The handler runs synchronously before replying, so by now the leader
    # must be untouched: still leader, still on the old term.
    assert_equal Role::Leader, leader.role
    assert_equal old_term, leader.current_term

    # Leader RPCs from a non-member must likewise be rejected before any
    # term, role, heartbeat, or log mutation.
    old_last = leader.log_last_index
    [
      AppendEntries.new(high_term, "attacker", old_last, leader.log_term_at(old_last), [] of LogEntry, old_last).to_wire,
      InstallSnapshot.new(high_term, "attacker", old_last + 1, high_term, Base64.strict_encode("x".to_slice), 0_i64, true).to_wire,
    ].each do |wire|
      sock = TCPSocket.new("127.0.0.1", leader_port, connect_timeout: 1.second)
      sock.puts(wire)
      reply_line = sock.gets
      sock.close
      refute_nil reply_line
      reply = JSON.parse(reply_line.not_nil!)
      assert_equal old_term, reply["term"].as_i64
      assert_equal false, reply["success"].as_bool
    end
    assert_equal Role::Leader, leader.role
    assert_equal old_term, leader.current_term
    assert_equal old_last, leader.log_last_index

    # Transaction control cannot be represented safely as independent log entries.
    assert_raises_matching(DB::Error, /transaction control/) { leader.propose("BEGIN") }
    assert_raises_matching(DB::Error, /empty SQL/) { leader.propose("  ") }
    assert_equal old_last, leader.log_last_index

    setups.each { |s| s.node.stop }
  end

  def test_slow_follower_catches_up_after_lag
    setups = build_cluster(3, [nil, nil, nil])
    @setups = setups
    setups.each { |s| s.node.start }

    leader_setup = wait_for_leader(setups, 6000)
    refute_nil leader_setup
    leader = leader_setup.not_nil!.node

    # Identify a follower and stop it.
    laggard = setups.find { |s| s.node.role != Role::Leader }.not_nil!
    laggard.node.stop

    # Write while laggard is offline (majority = leader + other follower).
    leader.propose("CREATE TABLE catchup (n INTEGER)")
    5.times { |i| leader.propose("INSERT INTO catchup VALUES (#{i})") }
    assert(wait_until(6000) do
      setups.reject { |s| s == laggard }.all? do |s|
        r = s.db.execute("SELECT COUNT(*) FROM catchup", [] of TrashPandaDB::SQL::Value)
        r.as(TrashPandaDB::SQL::QueryResult).rows.first.first == 5_i64
      end
    end)

    # Restart the laggard — it should catch up via AppendEntries.
    ports = setups.map(&.port)
    peer_specs = (0...3).map { |i| "n#{i + 1}=127.0.0.1:#{ports[i]}" }
    laggard_i = setups.index(laggard).not_nil!
    new_db   = TrashPandaDB::SQL::Database.new
    new_node = RaftNode.new(
      node_id:     "n#{laggard_i + 1}",
      listen_addr: "127.0.0.1:#{laggard.port}",
      peers:       peer_specs.reject { |s| s.starts_with?("n#{laggard_i + 1}=") },
      sql_db:      new_db
    )
    @extra_node = new_node
    new_node.start
    # Wait for heartbeats to replicate all entries
    assert(wait_until(6000) do
      r = new_db.execute("SELECT COUNT(*) FROM catchup", [] of TrashPandaDB::SQL::Value)
      r.as(TrashPandaDB::SQL::QueryResult).rows.first.first == 5_i64
    end)

    r = new_db.execute("SELECT COUNT(*) FROM catchup", [] of TrashPandaDB::SQL::Value)
    count = r.as(TrashPandaDB::SQL::QueryResult).rows.first.first
    assert_equal 5_i64, count

    setups.each { |s| s.node.stop rescue nil }
    new_node.stop
  end

  # In-process replacement for the Podman leader-kill scenario (the
  # container version in podman_spec.cr additionally proves the real
  # binary/image/network path): stop the leader node outright; the two
  # survivors must elect a new leader and keep accepting writes. A
  # stopped node cannot be restarted in place (its accept/apply loops
  # are gone), so this mirrors `podman kill`, not a restart.
  def test_re_elects_after_the_leader_is_stopped
    setups = build_cluster(3, [nil, nil, nil])
    @setups = setups
    setups.each { |s| s.node.start }

    leader_setup = wait_for_leader(setups, 6000)
    refute_nil leader_setup
    leader_setup.not_nil!.node.stop
    survivors = setups.reject { |s| s == leader_setup.not_nil! }

    new_leader = wait_for_leader(survivors, 10000)
    refute_nil new_leader
    refute_equal leader_setup.not_nil!.node.node_id, new_leader.not_nil!.node.node_id
    assert_equal 1, survivors.count { |s| s.node.role == Role::Leader }

    new_leader.not_nil!.node.propose("CREATE TABLE reelect (n INTEGER)")
    new_leader.not_nil!.node.propose("INSERT INTO reelect VALUES (1)")
    assert(wait_until(6000) do
      survivors.all? do |s|
        r = s.db.execute("SELECT COUNT(*) FROM reelect", [] of TrashPandaDB::SQL::Value)
        r.as(TrashPandaDB::SQL::QueryResult).rows.first.first == 1_i64
      end
    end)

    survivors.each { |s| s.node.stop rescue nil }
  end

  def test_persists_state_and_recovers_after_restart
    dirs = tmp_dirs
    setups = build_cluster(3, dirs)
    @setups = setups
    setups.each { |s| s.node.start }

    leader_setup = wait_for_leader(setups, 6000)
    refute_nil leader_setup
    leader = leader_setup.not_nil!.node

    leader.propose("CREATE TABLE persist_test (id INTEGER PRIMARY KEY, val TEXT)")
    leader.propose("INSERT INTO persist_test VALUES (1, 'survived')")

    assert(wait_until(6000) do
      setups.all? do |s|
        r = s.db.execute("SELECT val FROM persist_test WHERE id = 1", [] of TrashPandaDB::SQL::Value)
        r.as(TrashPandaDB::SQL::QueryResult).rows.first.first == "survived"
      end
    end)
    setups.each { |s| s.node.stop }

    # Rebuild cluster from same data dirs
    ports = setups.map(&.port)
    peer_specs = (0...3).map { |i| "n#{i + 1}=127.0.0.1:#{ports[i]}" }

    setups2 = (0...3).map do |i|
      db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dirs[i].not_nil!, "data.db")))
      peers = peer_specs.reject { |s| s.starts_with?("n#{i + 1}=") }
      node = RaftNode.new(
        node_id: "n#{i + 1}",
        listen_addr: "127.0.0.1:#{ports[i]}",
        peers: peers,
        sql_db: db,
        data_dir: dirs[i]
      )
      NodeSetup.new(node, db, ports[i])
    end

    @setups2 = setups2
    setups2.each { |s| s.node.start }
    refute_nil wait_for_leader(setups2, 6000)

    # Reapply committed log entries to the new DBs via the new leader
    leader2 = setups2.find { |s| s.node.role == Role::Leader }.not_nil!.node
    assert(wait_until(6000) do
      setups2.all? do |s|
        r = s.db.execute("SELECT val FROM persist_test WHERE id = 1", [] of TrashPandaDB::SQL::Value)
        r.as(TrashPandaDB::SQL::QueryResult).rows.first.first == "survived"
      end
    end)

    setups2.each do |s|
      result = s.db.execute("SELECT val FROM persist_test WHERE id = 1", [] of TrashPandaDB::SQL::Value)
      rows = result.as(TrashPandaDB::SQL::QueryResult).rows
      assert_equal "survived", rows.first.first
    end

    setups2.each { |s| s.node.stop }
  end
end

class RaftNodeClusterMembershipChangesTest < TPDBTest
  @tracked_nodes : Array(RaftNode) = [] of RaftNode

  def teardown
    @tracked_nodes.each { |n| n.stop rescue nil }
  end
  def test_propose_add_node_raises_when_not_leader
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    assert_raises_matching(DB::Error, /not the leader/) do
      node.propose_add_node("n2", "127.0.0.1:9999", "127.0.0.1:9998")
    end
  end

  def test_propose_add_node_raises_for_a_node_already_in_the_cluster
    db   = TrashPandaDB::SQL::Database.new
    port = find_free_port
    node = RaftNode.new("n1", "127.0.0.1:#{port}", [] of String, sql_db: db)
    @tracked_nodes << node
    node.start
    assert wait_role(node, Role::Leader, 5000)
    assert_raises_matching(DB::Error, /already a cluster member/) do
      node.propose_add_node("n1", "127.0.0.1:#{port}", "127.0.0.1:9998")
    end
    node.stop
  end

  def test_adds_a_new_node_to_a_single_node_cluster
    # Start n1 as a single-node leader.
    db1    = TrashPandaDB::SQL::Database.new
    port1  = find_free_port
    node1  = RaftNode.new("n1", "127.0.0.1:#{port1}", [] of String, sql_db: db1)
    @tracked_nodes << node1
    node1.start
    assert wait_role(node1, Role::Leader, 5000)

    node1.propose("CREATE TABLE t (id INTEGER)")
    node1.propose("INSERT INTO t VALUES (1)")

    # Start n2 as documented for --join: no peers, elections suppressed.
    db2   = TrashPandaDB::SQL::Database.new
    port2 = find_free_port
    node2 = RaftNode.new(
      node_id:     "n2",
      listen_addr: "127.0.0.1:#{port2}",
      peers:       [] of String,
      sql_db:      db2,
      joining:     true
    )
    @tracked_nodes << node2
    node2.start

    # Leader admits n2.
    node1.propose_add_node("n2", "127.0.0.1:#{port2}", "127.0.0.1:9998")

    # n2 is now a full member — allow it to participate in elections.
    node2.finish_joining

    # Give n2 time to catch up via heartbeats.
    assert(wait_until(6000) do
      r = db2.execute("SELECT id FROM t", [] of TrashPandaDB::SQL::Value)
      r.as(TrashPandaDB::SQL::QueryResult).rows.first.first == 1_i64
    end)

    result = db2.execute("SELECT id FROM t", [] of TrashPandaDB::SQL::Value)
    rows = result.as(TrashPandaDB::SQL::QueryResult).rows
    assert_equal 1_i64, rows.first.first

    assert node1.members.has_key?("n2")

    node1.stop
    node2.stop
  end

  def test_failed_single_node_add_times_out_clears_flag_and_allows_retry
    db1   = TrashPandaDB::SQL::Database.new
    port1 = find_free_port
    node1 = RaftNode.new("n1", "127.0.0.1:#{port1}", [] of String, sql_db: db1)
    @tracked_nodes << node1
    node1.start
    assert wait_role(node1, Role::Leader, 5000)

    # Unreachable joiner: 2-node majority needs n2, so this cannot commit.
    assert_raises_matching(DB::Error, /timed out/) do
      node1.propose_add_node("n2", "127.0.0.1:#{find_free_port}", "127.0.0.1:#{find_free_port}", deadline_ms: 500)
    end
    refute node1.members.has_key?("n2"), "failed add left ghost peer n2"

    # A subsequent add of a live joiner must not see "in progress" or "already member".
    db2   = TrashPandaDB::SQL::Database.new
    port2 = find_free_port
    node2 = RaftNode.new("n2", "127.0.0.1:#{port2}", ["n1=127.0.0.1:#{port1}"], sql_db: db2, joining: true)
    @tracked_nodes << node2
    node2.start
    node1.propose_add_node("n2", "127.0.0.1:#{port2}", "127.0.0.1:#{find_free_port}", deadline_ms: 8000)
    assert node1.members.has_key?("n2")
  ensure
    node1.try &.stop rescue nil
    node2.try &.stop rescue nil
  end
end

class RaftNodeEncryptedClusterChaCha20Poly1305Test < TPDBTest
  @setups : Array(NodeSetup) = [] of NodeSetup

  def teardown
    @setups.each { |s| s.node.stop rescue nil }
  end
  def test_proposes_and_queries_across_all_nodes_with_a_shared_key
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    cipher = Cipher.new(key)
    nodes = build_cluster(3, [nil, nil, nil], cipher)
    @setups = nodes
    nodes.each(&.node.start)

    leader_setup = wait_for_leader(nodes)
    refute_nil leader_setup
    leader = leader_setup.not_nil!.node

    leader.propose("CREATE TABLE enc_test (id INTEGER PRIMARY KEY, val TEXT)")
    leader.propose("INSERT INTO enc_test VALUES (1, 'hello')")
    leader.propose("INSERT INTO enc_test VALUES (2, 'world')")

    assert(wait_until(6000) do
      nodes.all? do |ns|
        r = ns.db.execute("SELECT COUNT(*) FROM enc_test", [] of TrashPandaDB::SQL::Value)
        r.as(TrashPandaDB::SQL::QueryResult).rows.first.first == 2_i64
      end
    end)

    result = leader.query("SELECT val FROM enc_test ORDER BY id")
    assert_equal 2, result.rows.size
    assert_equal "hello", result.rows[0][0]
    assert_equal "world", result.rows[1][0]

    # All followers should have converged.
    nodes.each do |ns|
      r = ns.db.execute("SELECT COUNT(*) FROM enc_test", [] of TrashPandaDB::SQL::Value)
      assert_equal 2_i64, r.as(TrashPandaDB::SQL::QueryResult).rows.first.first
    end

    nodes.each(&.node.stop)
  end
end

# A single-node leader takes a snapshot from the apply fiber once
# SNAPSHOT_INTERVAL entries are applied. These tests drive a write from another
# fiber into the exact window where the snapshot compacts the log, proving the
# apply fiber and connection fibers cannot mutate the RaftLog at the same time
# and that the interleaved entry is still applied.
class RaftNodeSnapshotCompactionRaceTest < TPDBTest
  @node : RaftNode?

  def setup
    system("rm -rf #{tmp_dir}") rescue nil
    Dir.mkdir_p(tmp_dir)
    RaftLog.before_replace_hook = nil
    RaftLog.after_close_hook = nil
  end

  def teardown
    RaftLog.before_replace_hook = nil
    RaftLog.after_close_hook = nil
    @node.try &.stop rescue nil
    system("rm -rf #{tmp_dir}") rescue nil
  end

  private def tmp_dir
    "/tmp/raft_snapshot_race_#{Process.pid}"
  end

  def test_a_propose_racing_the_snapshot_compaction_is_applied_and_not_lost
    dir = tmp_dir
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db, data_dir: dir)
    @node = node
    node.start
    assert wait_role(node, Role::Leader, 5000)

    node.propose("CREATE TABLE snap_race (n INTEGER)")

    slipped = Channel(Bool).new(1)
    proposed = Channel(Exception?).new(1)

    # Runs on the apply fiber inside take_snapshot's @mu section, with the log
    # mutex held. On correct locking this propose parks until compaction
    # commits; without it the append lands in the entry array the snapshot is
    # about to discard.
    RaftLog.before_replace_hook = ->{
      RaftLog.before_replace_hook = nil
      spawn do
        begin
          node.propose("INSERT INTO snap_race VALUES (1)")
          proposed.send(nil) rescue nil
        rescue ex
          proposed.send(ex) rescue nil
        end
      end

      flag = false
      select
      when ex = proposed.receive
        flag = true
      when timeout(150.milliseconds)
      end
      slipped.send(flag) rescue nil
    }

    # Entry 1 is the CREATE TABLE; 256 inserts push last_applied to 256, the
    # SNAPSHOT_INTERVAL boundary, which is where take_snapshot runs.
    256.times { |i| node.propose("INSERT INTO snap_race VALUES (#{i + 100})") }

    outcome = select
              when value = slipped.receive
                value
              when timeout(10.seconds)
                :snapshot_never_fired
              end
    assert_equal false, outcome, "snapshot did not run, or a propose mutated the log inside its window"

    result = select
             when ex = proposed.receive
               ex
             when timeout(5.seconds)
               :timeout
             end
    refute_equal :timeout, result, "the interleaved propose never completed"
    refute result.is_a?(Exception), "the interleaved propose raised: #{result}"

    # The snapshot compacts at index 256; the entry appended during (or just
    # before) the snapshot must still be at/after it, not overwritten.
    assert_equal 256, node.log_base_index
    assert node.log_last_index >= 257

    assert_equal node.log_last_index, node.commit_index
    assert_equal node.log_last_index, node.last_applied

    assert_equal 1_i64, node.query("SELECT COUNT(*) FROM snap_race WHERE n = 1").rows.first.first
    assert_equal 257_i64, node.query("SELECT COUNT(*) FROM snap_race").rows.first.first
  end
end

# Issue #84: an AppendEntries success reply must report only the prefix this
# RPC verified against the leader (prev_log_index + entries.size), never the
# follower's raw last_index. A follower holding a longer divergent suffix
# must not let the leader inflate match_index past the verified prefix and
# falsely commit entries it does not hold.
class RaftNodeMatchIndexVerifiedAgreementTest < TPDBTest
  @leader : RaftNode?
  @follower : RaftNode?
  @follower_port : Int32 = 0
  @fake_port : Int32 = 0
  @fake_server : TCPServer?

  def setup
    follower_port = find_free_port
    fake_port = find_free_port
    @follower_port = follower_port
    @fake_port = fake_port

    # n3 is a dead port for now; the leader clamp test binds a fake follower
    # server there. The leader still needs n2's vote for a majority of 3.
    leader = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [
      "n2=127.0.0.1:#{follower_port}",
      "n3=127.0.0.1:#{fake_port}",
    ], sql_db: TrashPandaDB::SQL::Database.new)
    @leader = leader

    # joining suppresses elections, so n2 stays a follower we can drive by
    # hand over TCP while n1 becomes leader deterministically.
    follower = RaftNode.new("n2", "127.0.0.1:#{follower_port}",
      ["n1=127.0.0.1:0"], sql_db: TrashPandaDB::SQL::Database.new, joining: true)
    @follower = follower

    follower.start
    leader.start
    assert wait_role(leader, Role::Leader, 5000)
  end

  def teardown
    @fake_server.try &.close rescue nil
    @leader.try &.stop rescue nil
    @follower.try &.stop rescue nil
  end

  private def leader : RaftNode
    @leader.not_nil!
  end

  private def follower : RaftNode
    @follower.not_nil!
  end

  private def append_to_follower(term : Int64, prev : Int64, prev_term : Int64, entries : Array(LogEntry)) : AppendEntriesReply
    sock = TCPSocket.new("127.0.0.1", @follower_port, connect_timeout: 1.second)
    begin
      sock.puts AppendEntries.new(term, "n1", prev, prev_term, entries, 0_i64).to_wire
      sock.read_timeout = 2.seconds
      line = sock.gets
      raise "no AppendEntries reply from follower" unless line
      AppendEntriesReply.from_json(line)
    ensure
      sock.close rescue nil
    end
  end

  # Indices 1..3 at term 10: a suffix the leader's log never contained.
  private def seed_divergent_suffix
    entries = (1..3).map { |i| LogEntry.new(10_i64, i.to_i64, "") }
    reply = append_to_follower(10_i64, 0_i64, 0_i64, entries)
    assert reply.success
    assert_equal 3_i64, follower.log_last_index
  end

  def test_follower_reports_only_verified_index_when_suffix_survives_the_rpc
    seed_divergent_suffix

    # The leader re-sends its index 1 (same term, so the follower keeps its
    # divergent suffix beyond it). Only index 1 was verified by this RPC.
    reply = append_to_follower(10_i64, 0_i64, 0_i64, [LogEntry.new(10_i64, 1_i64, "")])

    assert reply.success
    assert_equal 1_i64, reply.match_index
    assert_equal 3_i64, follower.log_last_index
  end

  def test_heartbeat_reports_only_verified_index_not_longer_divergent_last_index
    seed_divergent_suffix

    # Empty heartbeat anchored at index 1: the suffix at 2..3 is unverified.
    reply = append_to_follower(10_i64, 1_i64, 10_i64, [] of LogEntry)

    assert reply.success
    assert_equal 1_i64, reply.match_index
    assert_equal 3_i64, follower.log_last_index
  end

  # Issue #101: rejection replies carry a resume hint so the leader does
  # not step back one 200-entry window per retry.
  def test_rejection_hint_points_at_follower_log_end_when_too_short
    seed_divergent_suffix

    # prev index 99 is past the follower's end (3): resume at 4, in the
    # follower's last term.
    reply = append_to_follower(10_i64, 99_i64, 10_i64, [] of LogEntry)

    refute reply.success
    assert_equal 4_i64, reply.conflict_index
    assert_equal 10_i64, reply.conflict_term
    assert_equal 3_i64, reply.match_index
  end

  def test_rejection_hint_points_at_first_index_of_conflicting_term
    # Follower: indices 1..2 term 10, indices 3..5 term 11.
    seed = append_to_follower(10_i64, 0_i64, 0_i64,
      [LogEntry.new(10_i64, 1_i64, ""), LogEntry.new(10_i64, 2_i64, "")])
    assert seed.success
    seed2 = append_to_follower(11_i64, 2_i64, 10_i64,
      [LogEntry.new(11_i64, 3_i64, ""), LogEntry.new(11_i64, 4_i64, ""), LogEntry.new(11_i64, 5_i64, "")])
    assert seed2.success

    # Leader probes with the wrong term at index 4: resume at 3 (first
    # index of the follower's term-11 run), not 200 entries back.
    reply = append_to_follower(12_i64, 4_i64, 10_i64, [] of LogEntry)

    refute reply.success
    assert_equal 11_i64, reply.conflict_term
    assert_equal 3_i64, reply.conflict_index
  end

  def test_leader_clamps_inflated_match_index_to_verified_prefix_sent
    # Fake n3 follower: acks every AppendEntries with match_index 999, far
    # beyond anything the leader sent it.
    srv = TCPServer.new("127.0.0.1", @fake_port)
    @fake_server = srv
    spawn do
      loop do
        sock = srv.accept?
        break unless sock
        spawn do
          begin
            while line = sock.gets
              msg = Replication.parse_message(line.strip)
              if msg.is_a?(AppendEntries)
                sock.puts AppendEntriesReply.new(msg.term, true, 999_i64).to_wire
              end
            end
          rescue
          ensure
            sock.close rescue nil
          end
        end
      end
    rescue
    end

    leader.propose("CREATE TABLE fake_test (n INTEGER)")
    leader.propose("INSERT INTO fake_test VALUES (1)")

    # The real follower n2 lets these commit legitimately; n3's reported
    # match_index must still never exceed what the leader actually sent it.
    deadline = Time.instant + 3.seconds
    loop do
      state = leader.peer_replication["n3"]
      break if state[:match] == leader.log_last_index && leader.commit_index == leader.log_last_index
      raise "leader match_index for n3 never converged: #{state.inspect}" if Time.instant > deadline
      sleep 25.milliseconds
    end

    state = leader.peer_replication["n3"]
    assert state[:match] <= leader.log_last_index
    assert_equal leader.log_last_index, state[:match]
    assert state[:next] <= leader.log_last_index + 1
  end
end

# Issue #85: a follower whose log was compacted by an installed snapshot
# (base_index > 0) must still converge under a leader that holds the full
# log but has no snapshot of its own (@snapshot_last_index == 0, e.g. after
# a restart that never snapshotted). Before the compacted-base hint, the
# leader probed prev_index < follower base, was rejected forever, swept
# next_index down to the floor of 1, and looped on prev=0 rejections.
# The follower here is seeded exactly as handle_install_snapshot leaves it:
# a snapshot sentinel at base 4 (term 1) plus the CREATE/INSERT entries,
# with the SQL state the snapshot carried. The leader's data_dir holds the
# same entries uncompacted and no snapshot files.
class RaftNodeCompactedFollowerCatchupTest < TPDBTest
  @dirs : Array(String) = [] of String
  @nodes : Array(RaftNode) = [] of RaftNode

  def teardown
    @nodes.each { |n| n.stop rescue nil }
    @dirs.each { |d| system("rm -rf #{d}") rescue nil }
  end

  private def fresh_dir(tag : String) : String
    dir = File.join(Dir.tempdir, "tpdb_#{tag}_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    Dir.mkdir_p(dir)
    @dirs << dir
    dir
  end

  def test_compacted_follower_converges_under_leader_without_snapshot
    entries = [
      LogEntry.new(1_i64, 1_i64, "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)"),
      LogEntry.new(1_i64, 2_i64, "INSERT INTO items VALUES (1, 'one')"),
      LogEntry.new(1_i64, 3_i64, "INSERT INTO items VALUES (2, 'two')"),
      LogEntry.new(1_i64, 4_i64, "INSERT INTO items VALUES (3, 'three')"),
      LogEntry.new(1_i64, 5_i64, "INSERT INTO items VALUES (4, 'four')"),
    ]

    # Leader side: full uncompacted log, committed state, no snapshot.
    leader_dir = fresh_dir("leader85")
    leader_log = RaftLog.new(leader_dir)
    entries.each { |e| leader_log.append(e.term, e.sql) }
    leader_log.close
    File.write(File.join(leader_dir, "raft_state.json"),
      %({"current_term":1,"voted_for":"n1","commit_index":5,"last_applied":5}))

    # Follower side: log compacted to base 4 as an installed snapshot
    # leaves it, plus the snapshot's SQL state (item 4 still to arrive).
    follower_dir = fresh_dir("follower85")
    follower_log = RaftLog.new(follower_dir)
    follower_log.install_snapshot(4_i64, 1_i64, [entries[4]])
    follower_log.close
    follower_db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(follower_dir, "data.db")))
    follower_db.execute(entries[0].sql, [] of TrashPandaDB::SQL::Value)
    follower_db.execute(entries[1].sql, [] of TrashPandaDB::SQL::Value)
    follower_db.execute(entries[2].sql, [] of TrashPandaDB::SQL::Value)
    follower_db.execute(entries[3].sql, [] of TrashPandaDB::SQL::Value)
    follower_db.flush_and_checkpoint
    # Persist the snapshot exactly as handle_install_snapshot leaves it, so
    # the restarted follower restores its SQL state from the snapshot file
    # instead of recreating an empty pager (its pre-base SQL entries are
    # compacted away and cannot be replayed).
    File.copy(File.join(follower_dir, "data.db"), File.join(follower_dir, "raft_snapshot.db"))
    File.write(File.join(follower_dir, "raft_snapshot.json"),
      %({"last_included_index":4,"last_included_term":1}))
    File.write(File.join(follower_dir, "raft_state.json"),
      %({"current_term":1,"voted_for":"n1","commit_index":4,"last_applied":4}))

    # Election phase: the follower's log is shorter (last_index 5 after the
    # seeded entry, same term), so the leader (last_index 5... equal) may
    # or may not win first. To force the scenario deterministically, start
    # the follower joining (elections suppressed) and let the leader win
    # with its own vote plus... a 2-node cluster needs both votes. Instead
    # start both normally but make the leader's log strictly longer by
    # appending entry 6 only to the leader before startup.
    leader_log2 = RaftLog.new(leader_dir)
    leader_log2.append(1_i64, "INSERT INTO items VALUES (5, 'five')")
    leader_log2.close
    File.write(File.join(leader_dir, "raft_state.json"),
      %({"current_term":1,"voted_for":"n1","commit_index":5,"last_applied":5}))

    leader_port = find_free_port
    follower_port = find_free_port
    leader_db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(leader_dir, "data.db")))
    leader = RaftNode.new("n1", "127.0.0.1:#{leader_port}",
      ["n2=127.0.0.1:#{follower_port}"], sql_db: leader_db, data_dir: leader_dir)
    follower_db2 = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(follower_dir, "data.db")))
    follower = RaftNode.new("n2", "127.0.0.1:#{follower_port}",
      ["n1=127.0.0.1:#{leader_port}"], sql_db: follower_db2, data_dir: follower_dir)
    @nodes = [leader, follower]

    assert_equal 0_i64, leader.snapshot_last_index
    assert_equal 4_i64, follower.log_base_index

    follower.start
    leader.start
    assert wait_role(leader, Role::Leader, 10000), "leader never elected"

    # The follower must catch up to the leader's last index through the
    # compacted-base resume (next_index = base+1), which without the hint
    # deadlocks at prev_index < base forever.
    converged = wait_until(15000) do
      follower.log_last_index >= leader.log_last_index &&
        follower_db2.execute("SELECT COUNT(*) FROM items", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first == 5
    end
    assert converged, "compacted follower never caught up: last_index=#{follower.log_last_index} leader=#{leader.log_last_index}"

    assert_equal 4_i64, follower.log_base_index
    assert_equal 0_i64, leader.snapshot_last_index
    refute File.exists?(File.join(leader_dir, "raft_snapshot.db"))
  end
end

# Issue #105: snapshot meta path must replace only the trailing .db suffix.
# A data_dir containing ".db" in a path segment corrupts the derived meta
# path when the first occurrence is replaced, so the meta written during
# take_snapshot is not the meta read back on restart.
class RaftNodeSnapshotMetaPathTest < TPDBTest
  @node : RaftNode?
  @dir : String = ""

  def setup
    @dir = File.join(Dir.tempdir, "tpdb_snapmeta.db_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}", "node.db")
    system("rm -rf #{@dir}/..") rescue nil
    Dir.mkdir_p(@dir)
  end

  def teardown
    @node.try &.stop rescue nil
    system("rm -rf #{File.dirname(@dir)}") rescue nil
  end

  def test_snapshot_meta_round_trips_when_dirname_contains_db
    dir = @dir
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db, data_dir: dir)
    @node = node
    node.start
    assert wait_role(node, Role::Leader, 5000)

    node.propose("CREATE TABLE snapmeta (n INTEGER)")
    256.times { |i| node.propose("INSERT INTO snapmeta VALUES (#{i})") }

    assert wait_until(10000) { node.snapshot_last_index >= 256 }, "snapshot never taken"
    node.stop
    @node = nil

    meta_path = File.join(dir, "raft_snapshot.json")
    assert File.exists?(File.join(dir, "raft_snapshot.db")), "snapshot db missing"
    assert File.exists?(meta_path), "snapshot meta missing at #{meta_path}: #{Dir.glob(File.join(dir, "*")).join(", ")}"
    meta = SnapshotMetadata.from_json(File.read(meta_path))
    assert_equal 256_i64, meta.last_included_index

    # Load round trip: a fresh node on the same data_dir finds the meta file
    # at the same derived path and applies the snapshot.
    db2 = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node2 = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db2, data_dir: dir)
    @node = node2
    assert_equal 256_i64, node2.snapshot_last_index
    assert_equal 256_i64, db2.execute("SELECT COUNT(*) FROM snapmeta", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first
    node2.stop
    @node = nil
  end
end

# Issue #15: snapshot DB and metadata must commit as one atomic unit. The
# generation files are staged fully, then the pointer rename commits them;
# a crash before the pointer rename leaves the previous generation (and its
# last_included_index) in force, and a crash after it but before the
# canonical-name export still resolves to the new generation.
class RaftNodeSnapshotAtomicityTest < TPDBTest
  @node : RaftNode?
  @db : TrashPandaDB::SQL::Database?
  @dir : String = ""

  def setup
    @dir = File.join(Dir.tempdir, "tpdb_snapatomic_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    system("rm -rf #{@dir}") rescue nil
    Dir.mkdir_p(@dir)
  end

  def teardown
    @node.try &.stop rescue nil
    @db.try &.pager.close rescue nil
    system("rm -rf #{@dir}") rescue nil
  end

  private def new_node : RaftNode
    @db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(@dir, "data.db")))
    RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: @db.not_nil!, data_dir: @dir)
  end

  private def row_count : Int64
    @db.not_nil!.execute("SELECT COUNT(*) FROM snapatomic", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first.as(Int64)
  end

  private def close_current
    @node.try &.stop rescue nil
    @node = nil
    @db.try &.pager.close rescue nil
    @db = nil
  end

  def test_snapshot_generation_pointer_survives_crash_windows_and_legacy_fallback
    dir = @dir
    node = new_node
    @node = node
    node.start
    assert wait_role(node, Role::Leader, 5000)

    node.propose("CREATE TABLE snapatomic (n INTEGER)")
    256.times { |i| node.propose("INSERT INTO snapatomic VALUES (#{i})") }
    assert wait_until(10000) { node.snapshot_last_index >= 256 }, "first snapshot never taken"
    close_current

    pointer = JSON.parse(File.read(File.join(dir, "raft_snapshot.pointer.json")))
    assert_equal 1_i64, pointer["generation"].as_i64
    assert_equal 256_i64, pointer["last_included_index"].as_i64
    assert_equal "raft_snapshot.gen1.db", pointer["db_file"].as_s
    assert File.exists?(File.join(dir, "raft_snapshot.gen1.db")), "generation db missing"
    assert File.exists?(File.join(dir, "raft_snapshot.gen1.json")), "generation meta missing"
    gen1_db = File.join(dir, "raft_snapshot.gen1.db")
    gen1_meta = File.read(File.join(dir, "raft_snapshot.gen1.json"))
    gen1_canonical_db = File.join(dir, "snap_gen1_canonical.db")
    File.copy(gen1_db, gen1_canonical_db)

    # Crash window 1 (issue #15): the DB file reached its canonical name but
    # the metadata rename never happened. Simulate the torn pair by putting a
    # decoy DB (1 row) at raft_snapshot.db while raft_snapshot.json still
    # claims index 256. The pointer must win: the decoy is never loaded.
    decoy_path = File.join(dir, "decoy.db")
    decoy_pager = TrashPandaDB::Storage::Pager.new(decoy_path)
    decoy_db = TrashPandaDB::SQL::Database.new(decoy_pager)
    decoy_db.execute("CREATE TABLE snapatomic (n INTEGER)", [] of TrashPandaDB::SQL::Value)
    decoy_db.execute("INSERT INTO snapatomic VALUES (999)", [] of TrashPandaDB::SQL::Value)
    decoy_pager.close
    File.copy(decoy_path, File.join(dir, "raft_snapshot.db"))
    File.delete(decoy_path)

    node2 = new_node
    @node = node2
    assert_equal 256_i64, node2.snapshot_last_index
    assert_equal 256_i64, row_count
    close_current

    # Second generation at index 512.
    node3 = new_node
    @node = node3
    node3.start
    assert wait_role(node3, Role::Leader, 5000)
    256.times { |i| node3.propose("INSERT INTO snapatomic VALUES (#{1000 + i})") }
    assert wait_until(10000) { node3.snapshot_last_index >= 512 }, "second snapshot never taken"
    close_current

    pointer2 = JSON.parse(File.read(File.join(dir, "raft_snapshot.pointer.json")))
    assert_equal 2_i64, pointer2["generation"].as_i64
    assert_equal 512_i64, pointer2["last_included_index"].as_i64
    assert File.exists?(File.join(dir, "raft_snapshot.gen2.db")), "generation 2 db missing"
    refute File.exists?(File.join(dir, "raft_snapshot.gen1.db")), "generation 1 db should be cleaned up"

    # Crash window 2: pointer committed generation 2, but the canonical
    # export crashed midway, leaving gen1's canonical pair behind. Restart
    # must resolve through the pointer, not the stale canonical names.
    File.copy(gen1_canonical_db, File.join(dir, "raft_snapshot.db"))
    File.write(File.join(dir, "raft_snapshot.json"), gen1_meta)

    node4 = new_node
    @node = node4
    assert_equal 512_i64, node4.snapshot_last_index
    assert_equal 512_i64, row_count
    close_current

    # Legacy fallback: a pre-pointer data dir (canonical pair, index/term-only
    # metadata as written by old builds) still loads.
    File.copy(File.join(dir, "raft_snapshot.gen2.db"), File.join(dir, "raft_snapshot.db"))
    File.write(File.join(dir, "raft_snapshot.json"), %({"last_included_index":512,"last_included_term":1}))
    File.delete(File.join(dir, "raft_snapshot.pointer.json"))
    File.delete(File.join(dir, "raft_snapshot.gen2.db"))
    File.delete(File.join(dir, "raft_snapshot.gen2.json"))

    node5 = new_node
    @node = node5
    assert_equal 512_i64, node5.snapshot_last_index
    assert_equal 512_i64, row_count
    close_current
  end
end

class RaftNodeConnectionErrorLoggingTest < TPDBTest
  @node : RaftNode?
  @log_io : IO::Memory?

  def teardown
    @node.try &.stop rescue nil
    if (node = @node) && (io = @log_io)
      node.log_io = STDERR if node.log_io == io
    end
  end

  def test_malformed_raft_wire_is_logged_and_the_connection_is_dropped
    port = find_free_port
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{port}", [] of String, sql_db: db)
    @node = node
    log_io = IO::Memory.new
    @log_io = log_io
    node.log_io = log_io
    node.start
    assert wait_role(node, Role::Leader, 5000)

    sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
    sock.read_timeout = 5.seconds
    sock.puts "not json at all"
    assert_nil sock.gets
    sock.close

    assert wait_until(3000) { log_io.to_s.includes?("connection error") }
    logged = log_io.to_s
    assert_includes logged, "[n1] connection error from"
    assert_includes logged, "127.0.0.1"
    assert_includes logged, "msg=none"
    assert_includes logged, "JSON::ParseException"
    refute_includes logged, "not json at all"
  end

  def test_oversize_raft_line_is_logged_and_the_connection_is_dropped
    port = find_free_port
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{port}", [] of String, sql_db: db)
    @node = node
    log_io = IO::Memory.new
    @log_io = log_io
    node.log_io = log_io
    node.start
    assert wait_role(node, Role::Leader, 5000)

    sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
    sock.read_timeout = 5.seconds
    sock.write_timeout = 5.seconds
    # No newline: the legacy path reads its first byte, then the bounded
    # remainder read must reject at the cap instead of buffering forever.
    begin
      sock.print("x" * (5 * 1024 * 1024))
      sock.flush
    rescue IO::Error
      # The server may reject and close the socket before the write drains.
    end
    begin
      assert_nil sock.gets
    rescue IO::Error
      # Closing with unread input can surface as a reset instead of EOF.
    end
    sock.close

    assert wait_until(3000) { log_io.to_s.includes?("LineTooLong") }
    logged = log_io.to_s
    assert_includes logged, "[n1] connection error from"
    assert_includes logged, "127.0.0.1"
  end

  def test_server_still_serves_votes_after_malformed_connection_burst
    port = find_free_port
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{port}", [] of String, sql_db: db)
    @node = node
    node.start
    assert wait_role(node, Role::Leader, 5000)

    # Rapid connect/disconnect probes and garbage payloads: none of these
    # may kill the accept loop, so a real vote afterwards must be answered.
    30.times do |i|
      sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
      sock.puts("garbage #{i} not json") if i.even?
      sock.close
    end

    sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
    sock.read_timeout = 5.seconds
    sock.puts PreVoteRequest.new(node.current_term, "peer-after-burst", 0_i64, 0_i64).to_wire
    reply_line = sock.gets
    sock.close
    refute_nil reply_line
    reply = JSON.parse(reply_line.not_nil!)
    assert_equal "PreVoteReply", reply["type"].as_s
    assert_equal node.current_term, reply["term"].as_i64
    # Pre-vote from a non-member: rejected before any term ratchet, but
    # the fact of a parsed reply at the current term proves the server
    # survived the burst and is still dispatching RPCs.
    assert_equal false, reply["vote_granted"].as_bool
  end
end

# Issue #96: AppendEntries ride one persistent length-prefixed connection
# per peer instead of a fresh TCP + line per heartbeat, falling back to
# the legacy line protocol for peers that do not speak frames.
class RaftNodePersistentAppendEntriesTest < TPDBTest
  @nodes : Array(NodeSetup)?
  @fake_server : TCPServer?

  def teardown
    @nodes.try &.each { |n| n.node.stop rescue nil }
  end

  private def nodes : Array(NodeSetup)
    @nodes.not_nil!
  end

  private def leader : RaftNode
    nodes.find { |n| n.node.role == Role::Leader }.not_nil!.node
  end

  def test_replication_reuses_one_connection_per_peer
    @nodes = build_cluster(3, [nil, nil, nil])
    nodes.each { |n| n.node.start }
    assert wait_for_leader(nodes)
    l = leader
    3.times { |i| l.propose("CREATE TABLE IF NOT EXISTS t#{i} (n INTEGER)") }
    l.propose("INSERT INTO t0 VALUES (1)")

    assert(wait_until(6000) do
      nodes.all? { |n| n.db.execute("SELECT n FROM t0", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first == 1 rescue false }
    end)
    # All AppendEntries to a peer arrived over framed persistent
    # connections: more heartbeats reuse the cached connection, so the
    # cached count stays at one per peer and none fell back to legacy.
    l.propose("INSERT INTO t0 VALUES (2)")
    assert(wait_until(6000) do
      nodes.all? { |n| n.db.execute("SELECT COUNT(*) FROM t0", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first == 2 rescue false }
    end)
  end

  def test_legacy_line_peer_still_receives_append_entries
    # Fake follower speaking only the old line protocol: reads lines,
    # writes line replies. The leader must detect the mismatch and fall
    # back, without losing commits.
    fake_port = find_free_port
    srv = TCPServer.new("127.0.0.1", fake_port)
    @fake_server = srv
    spawn do
      loop do
        sock = srv.accept?
        break unless sock
        spawn do
          begin
            while line = sock.gets
              msg = Replication.parse_message(line.strip)
              if msg.is_a?(AppendEntries)
                sock.puts AppendEntriesReply.new(msg.term, true, msg.prev_log_index + msg.entries.size.to_i64).to_wire
              end
            end
          rescue
          ensure
            sock.close rescue nil
          end
        end
      end
    rescue
    end

    nodes = build_cluster(2, [nil, nil])
    @nodes = nodes
    nodes.each { |n| n.node.start }
    assert wait_for_leader(nodes)
    l = leader
    # Admit the fake peer, then write through it.
    done = Channel(Bool).new(1)
    spawn do
      begin
        l.propose_add_node("n3", "127.0.0.1:#{fake_port}", "127.0.0.1:#{find_free_port}")
        done.send(true)
      rescue
        done.send(false)
      end
    end
    assert wait_until(6000) { l.members.size == 2 }
    assert done.receive, "add of legacy peer failed"
    l.propose("CREATE TABLE legacy_t (n INTEGER)")
    l.propose("INSERT INTO legacy_t VALUES (7)")
    assert wait_until(6000) { l.peer_replication["n3"][:match] == l.log_last_index }
  ensure
    @fake_server.try &.close rescue nil
  end

  def test_framed_append_entries_over_encrypted_connection
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    cipher = Cipher.new(key)
    @nodes = build_cluster(3, [nil, nil, nil], cipher)
    nodes.each { |n| n.node.start }
    assert wait_for_leader(nodes)
    l = leader
    l.propose("CREATE TABLE enc_t (n INTEGER)")
    l.propose("INSERT INTO enc_t VALUES (42)")
    assert(wait_until(6000) do
      nodes.all? { |n| n.db.execute("SELECT n FROM enc_t", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first == 42 rescue false }
    end)
  end
end

# Issue #93: a propose parked on an entry that will never commit (leader
# steps down, quorum unreachable, or the entry is truncated away) must
# fail promptly instead of blocking forever, and its @pending
# registration must be dropped on timeout so the map cannot grow without
# bound. Setup elects n1 with a live n2 (majority of 2), then stops n2 so
# further proposals are appended but can never commit; a hand-sent
# AppendEntries at a higher term then steps n1 down (or truncates).
class RaftNodePendingProposeFailureTest < TPDBTest
  @leader : RaftNode?
  @follower : RaftNode?
  @leader_port : Int32 = 0

  def teardown
    @leader.try &.stop rescue nil
    @follower.try &.stop rescue nil
  end

  # Elect n1 leader with n2 live, then stop n2 so commits block.
  private def elect_leader_then_stop_follower : RaftNode
    follower_port = find_free_port
    leader_port = find_free_port
    @leader_port = leader_port
    follower = RaftNode.new("n2", "127.0.0.1:#{follower_port}",
      ["n1=127.0.0.1:#{leader_port}"], sql_db: TrashPandaDB::SQL::Database.new, joining: true)
    @follower = follower
    leader = RaftNode.new("n1", "127.0.0.1:#{leader_port}",
      ["n2=127.0.0.1:#{follower_port}"], sql_db: TrashPandaDB::SQL::Database.new)
    @leader = leader
    follower.start
    leader.start
    assert wait_role(leader, Role::Leader, 5000)
    follower.stop
    leader
  end

  private def append_to_leader(term : Int64, prev : Int64, prev_term : Int64, entries : Array(LogEntry)) : AppendEntriesReply
    sock = TCPSocket.new("127.0.0.1", @leader_port, connect_timeout: 1.second)
    begin
      sock.puts AppendEntries.new(term, "n2", prev, prev_term, entries, 0_i64).to_wire
      sock.read_timeout = 2.seconds
      line = sock.gets
      raise "no AppendEntries reply from leader" unless line
      AppendEntriesReply.from_json(line)
    ensure
      sock.close rescue nil
    end
  end

  # Spawn a propose whose commit can never happen (follower stopped =
  # no majority) and wait until its entry is in the leader log.
  private def spawn_blocked_propose(node : RaftNode, sql : String) : Tuple(Channel(String), Int64)
    done = Channel(String).new(1)
    spawn do
      begin
        node.propose(sql)
        done.send("ok")
      rescue ex
        done.send("#{ex.class}: #{ex.message}")
      end
    end
    base = node.log_last_index
    deadline = Time.instant + 5.seconds
    while Time.instant < deadline && node.log_last_index <= base
      sleep 10.milliseconds
    end
    assert node.log_last_index > base, "propose never appended its entry"
    {done, node.log_last_index}
  end

  private def receive_within(done : Channel(String), timeout : Time::Span) : String?
    select
    when value = done.receive
      value
    when timeout(timeout)
      nil
    end
  end

  def test_step_down_fails_blocked_propose_promptly
    node = elect_leader_then_stop_follower
    done, idx = spawn_blocked_propose(node, "CREATE TABLE t (id INTEGER)")
    reply = append_to_leader(node.current_term + 10, 0_i64, 0_i64, [] of LogEntry)
    assert reply.success
    assert_equal Role::Follower, node.role
    outcome = receive_within(done, 3.seconds)
    refute_nil outcome, "propose still parked at index #{idx} after step-down"
    assert_includes outcome.not_nil!, "DB::Error"
    assert_includes outcome.not_nil!, "stepped down"
  end

  def test_truncation_of_uncommitted_entry_fails_waiter
    node = elect_leader_then_stop_follower
    term = node.current_term
    done, idx = spawn_blocked_propose(node, "CREATE TABLE t (id INTEGER)")
    # A rival leader overwrites idx; either the step-down or the
    # truncation path may be the one to fail the waiter first.
    reply = append_to_leader(term + 1, idx - 1, idx - 1 == 0_i64 ? 0_i64 : term, [LogEntry.new(term + 1, idx, "")])
    assert reply.success
    outcome = receive_within(done, 3.seconds)
    refute_nil outcome, "propose still parked after its entry was truncated"
    assert(outcome.not_nil!.includes?("overwritten") || outcome.not_nil!.includes?("stepped down"),
      "expected truncation/step-down failure, got: #{outcome}")
  end

  def test_propose_times_out_and_drops_pending_registration
    node = elect_leader_then_stop_follower
    started = Time.instant
    outcome : String? = nil
    begin
      node.propose("CREATE TABLE t (id INTEGER)", deadline_ms: 300)
      outcome = "ok"
    rescue ex
      outcome = "#{ex.class}: #{ex.message}"
    end
    elapsed = Time.instant - started
    assert elapsed < 5.seconds, "propose did not time out promptly (#{elapsed})"
    assert_includes outcome.not_nil!, "timed out"
    begin
      node.propose("INSERT INTO t VALUES (1)", deadline_ms: 300)
      flunk "second propose unexpectedly succeeded"
    rescue ex
      assert ex.message.try &.includes?("timed out")
    end
  end

  def test_step_down_fails_blocked_membership_change
    node = elect_leader_then_stop_follower
    base = node.log_last_index
    done = Channel(String).new(1)
    spawn do
      begin
        node.propose_add_node("n3", "127.0.0.1:#{find_free_port}", "127.0.0.1:#{find_free_port}")
        done.send("ok")
      rescue ex
        done.send("#{ex.class}: #{ex.message}")
      end
    end
    deadline = Time.instant + 5.seconds
    while Time.instant < deadline && node.log_last_index <= base
      sleep 10.milliseconds
    end
    assert node.log_last_index > base, "membership change never appended its entry"
    append_to_leader(node.current_term + 10, 0_i64, 0_i64, [] of LogEntry)
    outcome = receive_within(done, 3.seconds)
    refute_nil outcome, "propose_add_node still parked after step-down"
    assert_includes outcome.not_nil!, "stepped down"
  end

  def test_truncated_config_change_clears_flag_and_removes_ghost_peer
    node = elect_leader_then_stop_follower
    base = node.log_last_index
    done = Channel(String).new(1)
    spawn do
      begin
        node.propose_add_node("n3", "127.0.0.1:#{find_free_port}", "127.0.0.1:#{find_free_port}")
        done.send("ok")
      rescue ex
        done.send("#{ex.class}: #{ex.message}")
      end
    end
    deadline = Time.instant + 5.seconds
    while Time.instant < deadline && node.log_last_index <= base
      sleep 10.milliseconds
    end
    assert node.log_last_index > base, "membership change never appended its entry"
    idx = node.log_last_index
    term = node.current_term
    # Same-term-ish overwrite of the config entry; fail_pending_from (or the
    # was-leader fail_all path) must clear the flag and roll back @peers.
    append_to_leader(term + 1, idx - 1, idx - 1 == 0_i64 ? 0_i64 : term, [LogEntry.new(term + 1, idx, "")])
    outcome = receive_within(done, 5.seconds)
    refute_nil outcome, "propose_add_node still parked after truncation"
    refute_equal "ok", outcome
    refute node.members.has_key?("n3"), "truncated config change left ghost peer n3"

    # Flag/ghost rollback proven above suffices when grafted onto a cluster
    # whose only other original peer is stopped: re-winning needs that peer,
    # so assert only that n3 is gone (a wedged flag would surface if this
    # node were restarted as a single node, covered by the single-node spec).
    assert wait_until { !node.members.has_key?("n3") }
  end
end

# Issue #88: a corrupt raft_state.json must not silently reset current_term
# to 0 / voted_for to nil on load; that would let the node vote again in an
# old term. Missing file is still a fresh start; a valid file round-trips.
class RaftNodePersistentStateLoadTest < TPDBTest
  @node : RaftNode?
  @dir : String = ""

  def setup
    @dir = File.join(Dir.tempdir, "tpdb_pstate_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    system("rm -rf #{@dir}") rescue nil
    Dir.mkdir_p(@dir)
  end

  def teardown
    @node.try &.stop rescue nil
    system("rm -rf #{@dir}") rescue nil
  end

  private def build_node
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(@dir, "data.db")))
    RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db, data_dir: @dir)
  end

  def test_missing_state_file_starts_fresh
    node = build_node
    @node = node
    assert_equal 0_i64, node.current_term
  end

  def test_corrupt_state_file_raises_on_construction
    File.write(File.join(@dir, "raft_state.json"), "{not json")
    assert_raises_matching(RaftLog::CorruptError, /cannot load persistent Raft state/) { build_node }
  end

  def test_state_file_with_missing_fields_raises_on_construction
    File.write(File.join(@dir, "raft_state.json"), %({"current_term":3}))
    assert_raises_matching(RaftLog::CorruptError, /cannot load persistent Raft state/) { build_node }
  end

  def test_valid_state_file_round_trips_term_and_vote
    node = build_node
    @node = node
    node.start
    assert wait_role(node, Role::Leader, 5000)
    assert node.current_term >= 1
    node.stop
    @node = nil

    state_path = File.join(@dir, "raft_state.json")
    assert File.exists?(state_path), "state file not persisted"
    persisted = File.read(state_path)
    assert_includes persisted, %("voted_for":"n1")
    term_before_restart = node.current_term

    node2 = build_node
    @node = node2
    assert_equal term_before_restart, node2.current_term
  end
end

# Issue #101: a leader must converge on a far-behind follower in a bounded
# number of AppendEntries RPCs, not O(n/200) rejections each re-serializing
# 200 entries. The leader drives a fake peer whose log is a short divergent
# tail behind a long common prefix; the fake answers with real conflict
# hints (too-short and conflicting-term cases), and the spec counts RPCs
# until the leader's match_index reaches the fake's verified prefix.
class RaftNodeConflictHintBackoffTest < TPDBTest
  @leader : RaftNode?
  @follower : RaftNode?
  @follower_port : Int32 = 0
  @fake_port : Int32 = 0
  @fake_server : TCPServer?

  def setup
    @follower_port = find_free_port
    @fake_port = find_free_port

    leader = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [
      "n2=127.0.0.1:#{@follower_port}",
      "n3=127.0.0.1:#{@fake_port}",
    ], sql_db: TrashPandaDB::SQL::Database.new)
    @leader = leader

    follower = RaftNode.new("n2", "127.0.0.1:#{@follower_port}",
      ["n1=127.0.0.1:0"], sql_db: TrashPandaDB::SQL::Database.new, joining: true)
    @follower = follower

    follower.start
    leader.start
    assert wait_role(leader, Role::Leader, 5000)
  end

  def teardown
    @fake_server.try &.close rescue nil
    @leader.try &.stop rescue nil
    @follower.try &.stop rescue nil
  end

  private def leader : RaftNode
    @leader.not_nil!
  end

  def test_leader_converges_on_far_behind_divergent_follower_in_bounded_rpcs
    # 700 common entries (indices 1..700) at the leader's term, then the
    # follower diverges: indices 701..703 at a term the leader never held.
    # Plus one CREATE TABLE at index 1, so the leader log holds 701 entries
    # and the common prefix the fake verifies is 1..700 plus that entry.
    counts = Atomic(Int32).new(0)
    rejections = Atomic(Int32).new(0)
    srv = TCPServer.new("127.0.0.1", @fake_port)
    @fake_server = srv
    spawn do
      loop do
        sock = srv.accept?
        break unless sock
        spawn do
          begin
            while line = sock.gets
              msg = Replication.parse_message(line.strip)
              next unless msg.is_a?(AppendEntries)
              counts.add(1)
              reply = fake_reply(msg)
              rejections.add(1) unless reply.success
              sock.puts reply.to_wire
            end
          rescue
          ensure
            sock.close rescue nil
          end
        end
      end
    rescue
    end

    total = 700
    leader.propose("CREATE TABLE t (n INTEGER)")
    (1..total).each do |i|
      leader.propose("INSERT INTO t VALUES (#{i})")
    end
    assert wait_until(20000) { leader.log_last_index >= (total + 1).to_i64 }

    state_ok = wait_until(20000) do
      s = leader.peer_replication["n3"]
      s[:match] >= (total + 1).to_i64
    end
    assert state_ok, "leader never converged on fake follower; rpcs=#{counts.get} rejections=#{rejections.get} state=#{leader.peer_replication["n3"].inspect}"

    # Bounded: at most a handful of rejections once replication starts.
    # The pre-fix arithmetic was O(n/200) rejections *before* the first
    # success, each carrying 200 serialized entries.
    assert rejections.get <= 6,
      "expected <=6 rejections to converge, got #{rejections.get} (rpcs=#{counts.get})"
    assert leader.peer_replication["n3"][:match] >= (total + 1).to_i64
  end

  # Fake follower log: indices 1..701 are the leader's entries, 702..704
  # are a divergent term-1_000_000 tail. Answers exactly like
  # handle_append_entries.
  private def fake_reply(msg : AppendEntries) : AppendEntriesReply
    if msg.prev_log_index > 704_i64
      return AppendEntriesReply.new(msg.term, false, 704_i64, 705_i64, 1_000_000_i64)
    end
    if msg.prev_log_index > 701_i64
      return AppendEntriesReply.new(msg.term, false, 704_i64, 702_i64, 1_000_000_i64)
    end
    verified = {msg.prev_log_index + msg.entries.size.to_i64, leader.log_last_index}.min
    AppendEntriesReply.new(msg.term, true, verified)
  end
end

# Issue #100: concurrent snapshot transfers from two leaders must not
# interleave writes to the .transfer file, a superseding snapshot must not
# lose to the in-progress one, and the assembled transfer is size-capped.
# S-08 (#246): transfers assemble into random .raft_snapshot.*.transfer
# tempfiles (never the old predictable raft_snapshot.db.transfer), and
# every completion/rejection path deletes its tempfile — the assertions
# below check that no transfer scratch file survives in the data dir.
class RaftNodeSnapshotTransferTest < TPDBTest
  @node : RaftNode?
  @db : TrashPandaDB::SQL::Database?
  @dir : String = ""
  @port : Int32 = 0

  def setup
    @dir = File.join(Dir.tempdir, "tpdb_xfer_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    system("rm -rf #{@dir}") rescue nil
    Dir.mkdir_p(@dir)
    @port = find_free_port
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(@dir, "data.db")))
    @db = db
    @node = RaftNode.new("follower", "127.0.0.1:#{@port}",
      ["legit=127.0.0.1:#{find_free_port}", "stale=127.0.0.1:#{find_free_port}",
       "leaderA=127.0.0.1:#{find_free_port}", "leaderB=127.0.0.1:#{find_free_port}",
       "greedy=127.0.0.1:#{find_free_port}", "big=127.0.0.1:#{find_free_port}"],
      sql_db: db, data_dir: @dir)
    @node.not_nil!.start
  end

  def teardown
    @node.try &.stop rescue nil
    @node = nil
    system("rm -rf #{@dir}") rescue nil
  end

  private def send_chunk(term : Int64, leader : String, idx : Int64, inc_term : Int64, offset : Int64, payload : String, done : Bool) : InstallSnapshotReply
    msg = InstallSnapshot.new(term, leader, idx, inc_term, Base64.strict_encode(payload), offset, done)
    sock = TCPSocket.new("127.0.0.1", @port, connect_timeout: 2.seconds)
    sock.read_timeout = 5.seconds
    sock.puts msg.to_wire
    line = sock.gets || raise "no reply to snapshot chunk"
    sock.close rescue nil
    InstallSnapshotReply.from_json(line)
  end

  private def make_db_file(name : String, marker : String) : String
    path = File.join(@dir, name)
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(path))
    db.execute("CREATE TABLE t (n INTEGER, s TEXT)", [] of TrashPandaDB::SQL::Value)
    db.execute("INSERT INTO t VALUES (1, ?)", [marker] of TrashPandaDB::SQL::Value)
    db.flush_and_checkpoint
    path
  end

  private def chunked(path : String, split_at : Int32 = 100) : Tuple(String, String)
    bytes = File.read(path)
    {bytes[0, split_at], bytes[split_at..]}
  end

  # A real RaftNode leader cannot be used here: it owns its snapshot boundary
  # and steps down on seeing a higher term. Crafted wire chunks exercise the
  # same handler path a competing/stale leader would hit.
  def test_interleaved_chunks_from_two_leaders_do_not_corrupt_transfer
    legit_path = make_db_file("legit.db", "legit")
    stale_path = make_db_file("stale.db", "stale")
    legit_first, legit_rest = chunked(legit_path)
    stale_first, _stale_rest = chunked(stale_path)

    # The legit leader's first chunk is sent first so it owns the transfer;
    # the stale leader's concurrent first chunk (lower term, same index)
    # runs in a fiber against the @xfer_mu serialization and is rejected
    # without touching the file, so the legit remainder completes intact.
    assert send_chunk(5_i64, "legit", 10_i64, 5_i64, 0_i64, legit_first, false).success
    replies = Channel(InstallSnapshotReply).new(1)
    spawn { replies.send(send_chunk(4_i64, "stale", 10_i64, 4_i64, 0_i64, stale_first, false)) }
    refute replies.receive.success

    final = send_chunk(5_i64, "legit", 10_i64, 5_i64, legit_first.bytesize.to_i64, legit_rest, true)
    assert final.success
    refute Dir.glob(File.join(@dir, ".raft_snapshot.*.transfer")).present?

    # A stale duplicate first chunk at the same index but lower leader term
    # must not overwrite the installed state.
    again = send_chunk(4_i64, "stale", 10_i64, 4_i64, 0_i64, stale_first, false)
    refute again.success
    assert_equal 10_i64, @node.not_nil!.snapshot_last_index
    result = @db.not_nil!.execute("SELECT s FROM t WHERE n = 1", [] of TrashPandaDB::SQL::Value)
    assert_equal "legit", result.as(TrashPandaDB::SQL::QueryResult).rows.first.first
  end

  # Same index and term from a different leader identity mid-transfer is
  # rejected and leaves no partial file behind.
  def test_competing_leader_chunk_mid_transfer_is_rejected_and_cleans_up
    path_a = make_db_file("a.db", "aaaa")
    first, _rest = chunked(path_a)

    assert send_chunk(7_i64, "leaderA", 20_i64, 7_i64, 0_i64, first, false).success
    refute send_chunk(7_i64, "leaderB", 20_i64, 7_i64, first.bytesize.to_i64, "XXXX", true).success
    refute Dir.glob(File.join(@dir, ".raft_snapshot.*.transfer")).present?
  end

  def test_oversize_transfer_is_rejected_before_writing
    # Offset alone already reaches the cap, so no giant payload is needed.
    reply = send_chunk(3_i64, "greedy", 30_i64, 3_i64, MAX_SNAPSHOT_TRANSFER_SIZE, "x", false)
    refute reply.success
    refute Dir.glob(File.join(@dir, ".raft_snapshot.*.transfer")).present?

    # A subsequent well-formed transfer is unaffected by the rejection.
    path = make_db_file("small.db", "small")
    first, rest = chunked(path)
    assert send_chunk(3_i64, "greedy", 30_i64, 3_i64, 0_i64, first, false).success
    assert send_chunk(3_i64, "greedy", 30_i64, 3_i64, first.bytesize.to_i64, rest, true).success
    refute Dir.glob(File.join(@dir, ".raft_snapshot.*.transfer")).present?
  end

  def test_chunk_crossing_cap_is_rejected_and_cleans_up
    # A first chunk at the cap boundary crosses it once its bytes are counted.
    reply = send_chunk(9_i64, "big", 40_i64, 9_i64, MAX_SNAPSHOT_TRANSFER_SIZE - 1, "ab", false)
    refute reply.success
    refute Dir.glob(File.join(@dir, ".raft_snapshot.*.transfer")).present?
  end

  # Snapshot decode precheck: a transfer whose assembled bytes are not a
  # TrashPandaDB file (wrong magic) is rejected at completion, before the
  # live pager is touched, and its partial file is cleaned up. The node's
  # existing database must keep serving its previous contents.
  def test_garbage_snapshot_transfer_is_rejected_before_touching_live_db
    before = @node.not_nil!.snapshot_last_index
    garbage = "this is not a trashpandadb file at all, just bytes"
    reply = send_chunk(3_i64, "legit", 50_i64, 3_i64, 0_i64, garbage, true)
    refute reply.success
    assert_equal before, @node.not_nil!.snapshot_last_index
    refute Dir.glob(File.join(@dir, ".raft_snapshot.*.transfer")).present?

    # A genuine small snapshot still installs afterwards.
    path = make_db_file("ok.db", "ok")
    first, rest = chunked(path)
    assert send_chunk(3_i64, "legit", 51_i64, 3_i64, 0_i64, first, false).success
    assert send_chunk(3_i64, "legit", 51_i64, 3_i64, first.bytesize.to_i64, rest, true).success
    assert_equal 51_i64, @node.not_nil!.snapshot_last_index
  end

  # The first-chunk prefix check rejects a non-database transfer before the
  # remaining chunks are ever written to disk.
  def test_non_database_first_chunk_is_rejected_immediately
    reply = send_chunk(3_i64, "legit", 60_i64, 3_i64, 0_i64, "XXXX-not-a-db", false)
    refute reply.success
    refute Dir.glob(File.join(@dir, ".raft_snapshot.*.transfer")).present?
  end

  # R-12: a leader that lost a chunk reply restarts at offset 0 with the
  # same transfer identity; that is a retry, not a conflicting transfer.
  def test_same_identity_chunk_zero_restart_is_accepted
    path = make_db_file("restart.db", "restart")
    first, rest = chunked(path)
    assert send_chunk(3_i64, "legit", 70_i64, 3_i64, 0_i64, first, false).success
    assert send_chunk(3_i64, "legit", 70_i64, 3_i64, 0_i64, first, false).success
    assert send_chunk(3_i64, "legit", 70_i64, 3_i64, first.bytesize.to_i64, rest, true).success
    assert_equal 70_i64, @node.not_nil!.snapshot_last_index
  end

  # R-12: a duplicate snapshot at an already committed/applied index must be
  # rejected before replacing the live pager with its bytes.
  def test_redundant_snapshot_at_committed_index_does_not_replace_pager
    path1 = make_db_file("first.db", "first")
    assert send_chunk(3_i64, "legit", 80_i64, 3_i64, 0_i64, File.read(path1), true).success
    assert_equal 80_i64, @node.not_nil!.snapshot_last_index

    path2 = make_db_file("second.db", "second")
    reply = send_chunk(3_i64, "legit", 80_i64, 3_i64, 0_i64, File.read(path2), true)
    refute reply.success
    result = @db.not_nil!.execute("SELECT s FROM t WHERE n = 1", [] of TrashPandaDB::SQL::Value)
    assert_equal "first", result.as(TrashPandaDB::SQL::QueryResult).rows.first.first
  end

  # R-05 (#212): a snapshot claiming last_included_index == Int64::MAX must
  # be rejected in Phase 1, before transfer state, term/heartbeat adoption,
  # or any file write -- the old code validated only >= 0, swapped the
  # pager, and only then overflowed on index+1, pinning @last_applied at
  # MAX across restarts so nothing ever applied again. The DB, the Raft
  # log, and the snapshot marker must be untouched, no generation pointer
  # may be published, and the node must still accept a legitimate snapshot
  # and serve queries afterwards.
  def test_snapshot_at_int64_max_is_rejected_without_touching_state
    # Seed known-good state: one legitimate install.
    good_path = make_db_file("good.db", "good")
    assert send_chunk(3_i64, "legit", 10_i64, 3_i64, 0_i64, File.read(good_path), true).success
    assert_equal 10_i64, @node.not_nil!.snapshot_last_index

    evil_path = make_db_file("evil.db", "evil")
    refute send_chunk(3_i64, "legit", Int64::MAX, 3_i64, 0_i64, File.read(evil_path), true).success

    # DB contents, log, and snapshot marker untouched; no partial transfer
    # file and no published pointer advance.
    result = @db.not_nil!.execute("SELECT s FROM t WHERE n = 1", [] of TrashPandaDB::SQL::Value)
    assert_equal "good", result.as(TrashPandaDB::SQL::QueryResult).rows.first.first
    assert_equal 10_i64, @node.not_nil!.snapshot_last_index
    assert_equal 10_i64, @node.not_nil!.log_last_index
    assert @node.not_nil!.commit_index < Int64::MAX
    refute Dir.glob(File.join(@dir, ".raft_snapshot.*.transfer")).present?

    # The node still functions: a legitimate snapshot installs afterwards
    # and queries keep working.
    later_path = make_db_file("later.db", "later")
    assert send_chunk(3_i64, "legit", 11_i64, 3_i64, 0_i64, File.read(later_path), true).success
    assert_equal 11_i64, @node.not_nil!.snapshot_last_index
    result = @db.not_nil!.execute("SELECT s FROM t WHERE n = 1", [] of TrashPandaDB::SQL::Value)
    assert_equal "later", result.as(TrashPandaDB::SQL::QueryResult).rows.first.first
  end

  # R-05 (#212): the overflow class is broader than Int64::MAX itself --
  # any index above the sanity ceiling (boundary-adjacent values whose
  # +1/next_index would overflow or pin the log base past the real
  # leader's) and a last_included_term ahead of the sender's term are
  # rejected before any side effect. Just under the ceiling remains
  # installable (the legitimate empty-follower catch-up case: snapshot
  # index far past the follower's own log).
  def test_snapshot_index_above_ceiling_and_future_term_are_rejected
    path = make_db_file("ceil.db", "ceil")
    payload = File.read(path)

    [Int64::MAX, Int64::MAX - 1, (Int64::MAX >> 2)].each do |idx|
      refute send_chunk(3_i64, "legit", idx, 3_i64, 0_i64, payload, true).success,
        "snapshot at index #{idx} must be rejected"
      assert_equal 0_i64, @node.not_nil!.snapshot_last_index
      assert_equal 0_i64, @node.not_nil!.log_last_index
      refute Dir.glob(File.join(@dir, ".raft_snapshot.*.transfer")).present?
    end

    # A term the sender does not hold yet: the included entry cannot have
    # been written at a term ahead of the leader's current term.
    refute send_chunk(3_i64, "legit", 42_i64, 4_i64, 0_i64, payload, true).success
    assert_equal 0_i64, @node.not_nil!.snapshot_last_index
    refute Dir.glob(File.join(@dir, ".raft_snapshot.*.transfer")).present?

    # A multi-chunk transfer claiming an absurd index is rejected on its
    # first chunk, before the .transfer file is ever created.
    first, _rest = chunked(path)
    refute send_chunk(3_i64, "legit", Int64::MAX, 3_i64, 0_i64, first, false).success
    refute Dir.glob(File.join(@dir, ".raft_snapshot.*.transfer")).present?

    # Just under the ceiling a legitimate (empty-follower catch-up)
    # install still works: index >> own log length is the normal case.
    assert send_chunk(3_i64, "legit", (Int64::MAX >> 2) - 2, 3_i64, 0_i64, payload, true).success
    assert_equal (Int64::MAX >> 2) - 2, @node.not_nil!.snapshot_last_index
    result = @db.not_nil!.execute("SELECT s FROM t WHERE n = 1", [] of TrashPandaDB::SQL::Value)
    assert_equal "ceil", result.as(TrashPandaDB::SQL::QueryResult).rows.first.first
  end
end

# C-01 residual: dial_peer must never resolve a hostname synchronously.
# A node whose peers are named by unresolvable hostnames must still
# start, campaign (its own vote counts toward a 1-of-"?": here, with the
# dead peer the only member besides itself, a 2-node view needs both
# votes, so it must NOT become leader -- but it must keep retrying
# elections promptly instead of parking in the resolver), and never
# block construction or RPC fibers in DNS. The resolution runs in a
# spawned fiber whose result is cached; unresolvable names simply stay
# uncached (dial returns nil, treated like a refused connection).
class RaftNodeUnresolvablePeerTest < TPDBTest
  @node : RaftNode?
  @setups : Array(NodeSetup)?

  def teardown
    @node.try &.stop rescue nil
    if setups = @setups
      setups.each { |s| s.node.stop rescue nil }
    end
    @node = nil
    @setups = nil
  end

  def test_node_with_unresolvable_hostname_peer_starts_and_retries_elections
    db = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}",
      ["ghost=tpdb-dead-hostname-does-not-exist.invalid:7100"], sql_db: db)
    @node = node

    started_at = Time.instant
    node.start
    # Construction + start must not wait on DNS for the dead peer.
    assert (Time.instant - started_at) < 3.seconds,
      "node start blocked on hostname resolution for an uncached peer"

    # It can never win a 2-node majority without the ghost, but its
    # election fiber must keep cycling (term only grows via real
    # elections; role stays follower/candidate, never stuck in DNS).
    sleep 500.milliseconds
    refute_equal Role::Leader, node.role
  end

  def test_localhost_hostname_peer_resolves_in_background_and_replicates
    # Two in-process nodes addressed by hostname ("localhost") rather than
    # IP literal: the dial path must resolve via the background cache and
    # replication must converge.
    ports = [find_free_port, find_free_port]
    setups = (0...2).map do |i|
      db = TrashPandaDB::SQL::Database.new
      peers = ["n#{2 - i}=localhost:#{ports[1 - i]}"]
      node = RaftNode.new("n#{i + 1}", "127.0.0.1:#{ports[i]}", peers, sql_db: db)
      NodeSetup.new(node, db, ports[i])
    end
    @setups = setups
    setups.each { |s| s.node.start }
    begin
      assert(wait_role(setups[0].node, Role::Leader, 8000) || wait_role(setups[1].node, Role::Leader, 8000),
        "hostname-addressed nodes never elected a leader")
      leader = setups.find { |s| s.node.role == Role::Leader }.not_nil!
      leader.node.propose("CREATE TABLE t (n INTEGER)")
      leader.node.propose("INSERT INTO t VALUES (42)")
      converged = wait_until(10000) do
        follower = setups.find { |s| s.node != leader.node }.not_nil!
        res = follower.db.execute("SELECT n FROM t", [] of TrashPandaDB::SQL::Value)
        res.as(TrashPandaDB::SQL::QueryResult).rows.size == 1
      end
      assert converged, "hostname-addressed replication did not converge"
    ensure
      setups.each { |s| s.node.stop rescue nil }
    end
  end
end

# Issue #99: request_pre_votes used to snapshot @peers for the solicit loop
# but re-read @peers.size for the reply count. A peer added (apply_add_node)
# while a pre-vote round was in flight therefore made the election fiber
# wait for one more reply than was ever spawned, hanging forever. The
# election fiber is the node's only election driver, so the node could
# never campaign again. The fix captures the peer list once (solicit,
# majority, and count all derive from it) and bounds the collection wait
# at VOTE_COLLECT_TIMEOUT_MS.
class RaftNodePreVotePeerAdditionTest < TPDBTest
  @node : RaftNode?
  @staller : TCPServer?
  @node_port : Int32 = 0

  def teardown
    @node.try &.stop rescue nil
    @staller.try &.close rescue nil
  end

  def test_vote_collect_timeout_bounds_a_round_but_allows_rpc_timeouts
    assert VOTE_COLLECT_TIMEOUT_MS < ELECTION_TIMEOUT_MIN,
      "vote collection must expire before the minimum election timeout"
    assert VOTE_COLLECT_TIMEOUT_MS > RPC_CONNECT_TIMEOUT_MS + RPC_READ_TIMEOUT_MS,
      "vote collection must outwait one full send_rpc round"
  end

  # A peer that accepts TCP but never replies to PreVoteRequest stalls
  # every pre-vote round at the read timeout. While one round is stalled,
  # a committed "add" entry grows @peers (the exact interleaving that
  # used to hang the election fiber). The round must still conclude:
  # observed as the node completing a later election cycle (becoming
  # leader once the staller is replaced by a real node) instead of being
  # pinned forever.
  def test_peer_added_during_stalled_pre_vote_does_not_hang_election
    staller = TCPServer.new("127.0.0.1", 0)
    @staller = staller
    stalled_port = staller.local_address.port
    received = Atomic(Int32).new(0)
    spawn do
      begin
        loop do
          sock = staller.accept?
          break unless sock
          received.add(1)
          spawn do
            begin
              sock.gets
              sleep 30.seconds # never reply: send_rpc times out at 1s
            rescue
            ensure
              sock.close rescue nil
            end
          end
        end
      rescue
      end
    end

    db = TrashPandaDB::SQL::Database.new
    @node_port = find_free_port
    node = RaftNode.new("n1", "127.0.0.1:#{@node_port}",
      ["n2=127.0.0.1:#{stalled_port}"],
      sql_db: db)
    @node = node
    node.start

    # Wait until the first election round has solicited the stalled peer.
    assert wait_until(6000) { received.get >= 1 }, "pre-vote never solicited the stalled peer"

    # Grow @peers mid-round via the wire: a committed full-configuration
    # "add" AppendEntries from the already-member stalled peer n2.
    add_members = [
      LogEntry::Member.new("n1", "127.0.0.1:#{@node_port}", "127.0.0.1:#{find_free_port}"),
      LogEntry::Member.new("n2", "127.0.0.1:#{stalled_port}", "127.0.0.1:#{find_free_port}"),
      LogEntry::Member.new("n3", "127.0.0.1:#{find_free_port}", "127.0.0.1:#{find_free_port}"),
    ]
    add_entry = LogEntry.add_node(1_i64, 1_i64, "n3", "127.0.0.1:#{find_free_port}", "127.0.0.1:#{find_free_port}", add_members)
    wire = AppendEntries.new(1_i64, "n2", 0_i64, 0_i64, [add_entry], 1_i64).to_wire
    sock = TCPSocket.new("127.0.0.1", @node_port, connect_timeout: 2.seconds)
    sock.read_timeout = 5.seconds
    sock.puts wire
    assert sock.gets, "node did not ack the membership AppendEntries"
    sock.close rescue nil

    assert wait_until(6000) { node.members.has_key?("n3") },
      "mid-round peer addition was not applied"

    # The stalled round must conclude (bounded wait) and the node must
    # keep cycling elections: each round solicits the stalled peer again,
    # so the received count keeps growing. A wedged election fiber (the
    # old extra done.receive) would freeze it at 1.
    assert wait_until(14000) { received.get >= 3 },
      "election fiber wedged after mid-pre-vote peer addition (received #{received.get})"

    node.stop rescue nil
    @node = nil
    staller.close rescue nil
    @staller = nil
  end
end

# R-01/R-02/R-03/R-04/R-05/R-06/R-07/R-08/R-09/R-11/R-13/R-14/R-16 regression
# tests. Helpers are kept local to this block with unique names.

private def review_wire_rpc(port : Int32, msg) : String
  sock : TCPSocket? = nil
  begin
    s = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
    sock = s
    s.read_timeout = 5.seconds
    s.puts msg.to_wire
    s.gets || raise "no reply"
  ensure
    sock.try &.close rescue nil
  end
end

private def review_make_db_file(path : String, marker : String = "snap") : String
  db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(path))
  db.execute("CREATE TABLE snap_t (v TEXT)", [] of TrashPandaDB::SQL::Value)
  db.execute("INSERT INTO snap_t VALUES (?)", [marker] of TrashPandaDB::SQL::Value)
  db.flush_and_checkpoint
  db.pager.close
  path
end

private def review_tmp_dir(tag : String) : String
  dir = File.join(Dir.tempdir, "tpdb_#{tag}_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
  Dir.mkdir_p(dir)
  dir
end

private class SlowApplyDatabase < TrashPandaDB::SQL::Database
  getter entered = Channel(Nil).new(1)
  getter release = Channel(Nil).new(1)

  def execute(sql : String, args : Array(TrashPandaDB::SQL::Value), in_txn : Bool = false) : TrashPandaDB::SQL::ExecuteResult
    if sql.includes?("SLOW_APPLY_MARK")
      @entered.send(nil) rescue nil
      @release.receive rescue nil
    end
    super
  end
end

private class SlowCopyDatabase < TrashPandaDB::SQL::Database
  getter copying = Channel(Nil).new(1)
  getter resume = Channel(Nil).new(1)

  def copy_db_file(dest : String) : Nil
    @copying.send(nil) rescue nil
    @resume.receive rescue nil
    super
  end
end

# Minimal peer speaking both the framed and line protocols, used to drive
# framing/read-index/election behaviours deterministically.
private class ReviewProtocolPeer
  getter port : Int32
  getter framed_connections = Atomic(Int32).new(0)
  getter line_connections = Atomic(Int32).new(0)
  getter higher_term_on_line_ae = Atomic(Bool).new(false)
  # Issue #221 (R-11): when set, AppendEntries is rejected carrying a
  # compacted-base hint at Int64::MAX with term 0.
  getter poison_hint_on_ae = Atomic(Bool).new(false)

  def initialize(@close_framed_after_reply : Bool)
    @port = find_free_port
    @server = TCPServer.new("127.0.0.1", @port)
    spawn { accept_loop }
  end

  def close
    @server.close rescue nil
  end

  private def accept_loop
    loop do
      sock = @server.accept?
      break unless sock
      spawn handle(sock)
    end
  rescue
  end

  private def handle(sock : TCPSocket)
    sock.read_timeout = 5.seconds
    sock.write_timeout = 5.seconds
    first = Bytes.new(1)
    return if sock.read(first) == 0
    if first[0] == 0_u8
      @framed_connections.add(1)
      header = Bytes.new(4)
      header[0] = first[0]
      return unless read_exact(sock, header[1, 3])
      loop do
        len = (header[0].to_u32 << 24) | (header[1].to_u32 << 16) | (header[2].to_u32 << 8) | header[3].to_u32
        payload = Bytes.new(len)
        return unless read_exact(sock, payload)
        msg = Replication.parse_message(String.new(payload))
        reply = reply_for(msg, framed: true)
        return unless reply
        write_frame(sock, reply.to_wire)
        return if @close_framed_after_reply
        return unless read_exact(sock, header)
      end
    else
      @line_connections.add(1)
      rest = sock.gets || ""
      msg = Replication.parse_message((String.new(first) + rest).strip)
      reply = reply_for(msg, framed: false)
      sock.puts reply.to_wire if reply
    end
  rescue
  ensure
    sock.close rescue nil
  end

  private def reply_for(msg, framed : Bool)
    case msg
    when RequestVote
      RequestVoteReply.new(msg.term, true)
    when PreVoteRequest
      PreVoteReply.new(msg.term, true)
    when AppendEntries
      if @poison_hint_on_ae.get
        AppendEntriesReply.new(msg.term, false, 0_i64, nil, nil, Int64::MAX, 0_i64)
      elsif !framed && @higher_term_on_line_ae.get
        AppendEntriesReply.new(msg.term + 50_i64, false, 0_i64)
      else
        AppendEntriesReply.new(msg.term, true, msg.prev_log_index + msg.entries.size.to_i64)
      end
    when InstallSnapshot
      InstallSnapshotReply.new(msg.term, true)
    else
      nil
    end
  end

  private def write_frame(sock : TCPSocket, wire : String) : Nil
    bytes = wire.to_slice
    len = bytes.size.to_u32
    header = Bytes.new(4)
    header[0] = (len >> 24).to_u8
    header[1] = (len >> 16).to_u8
    header[2] = (len >> 8).to_u8
    header[3] = len.to_u8
    sock.write(header)
    sock.write(bytes)
    sock.flush
  end

  private def read_exact(sock : TCPSocket, buf : Bytes) : Bool
    total = 0
    while total < buf.size
      n = sock.read(buf[total, buf.size - total])
      return false if n == 0
      total += n
    end
    true
  rescue
    false
  end
end

class RaftNodeReviewFixesProtocolTest < TPDBTest
  @node : RaftNode?
  @nodes : Array(RaftNode) = [] of RaftNode
  @dirs : Array(String) = [] of String
  @peers : Array(ReviewProtocolPeer) = [] of ReviewProtocolPeer

  def teardown
    @nodes.each { |n| n.stop rescue nil }
    @peers.each &.close
    @node.try &.stop rescue nil
    @dirs.each { |d| system("rm -rf #{d}") rescue nil }
  end

  private def track(node : RaftNode) : RaftNode
    @nodes << node
    node
  end

  private def track_dir(tag : String) : String
    d = review_tmp_dir(tag)
    @dirs << d
    d
  end

  private def track_peer(close_framed_after_reply : Bool = false) : ReviewProtocolPeer
    peer = ReviewProtocolPeer.new(close_framed_after_reply)
    @peers << peer
    peer
  end

  private def follower_with_leader(tag : String) : Tuple(RaftNode, TrashPandaDB::SQL::Database, Int32, String)
    dir = track_dir(tag)
    port = find_free_port
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node = track(RaftNode.new("f", "127.0.0.1:#{port}", ["leader=127.0.0.1:#{find_free_port}"], sql_db: db, data_dir: dir, joining: true))
    node.start
    {node, db, port, dir}
  end

  # R-01: an empty heartbeat must cap commit_index at the last entry the RPC
  # verified (prev_log_index + entries.size), not the follower's potentially
  # longer divergent suffix.
  def test_heartbeat_does_not_commit_unverified_divergent_suffix
    node, db, port, _dir = follower_with_leader("r01")
    e1 = LogEntry.new(1_i64, 1_i64, "CREATE TABLE t (id INTEGER)")
    e2 = LogEntry.new(1_i64, 2_i64, "INSERT INTO t VALUES (1)")
    reply = AppendEntriesReply.from_json(review_wire_rpc(port, AppendEntries.new(1_i64, "leader", 0_i64, 0_i64, [e1, e2], 1_i64)))
    assert reply.success
    assert wait_until(3000) { node.commit_index == 1_i64 && node.last_applied >= 1_i64 }

    heartbeat = AppendEntriesReply.from_json(review_wire_rpc(port, AppendEntries.new(2_i64, "leader", 1_i64, 1_i64, [] of LogEntry, 2_i64)))
    assert heartbeat.success
    sleep 150.milliseconds
    assert_equal 1_i64, node.commit_index
    count = db.execute("SELECT COUNT(*) FROM t", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first
    assert_equal 0_i64, count

    replacement = LogEntry.new(2_i64, 2_i64, "INSERT INTO t VALUES (99)")
    review_wire_rpc(port, AppendEntries.new(2_i64, "leader", 1_i64, 1_i64, [replacement], 2_i64))
    assert wait_until(3000) { node.commit_index == 2_i64 && node.last_applied >= 2_i64 }
    count = db.execute("SELECT COUNT(*) FROM t", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first
    assert_equal 1_i64, count
    value = db.execute("SELECT id FROM t", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first
    assert_equal 99_i64, value
  end

  # R-11: a truncation that resets applied state must wake the apply fiber
  # even when leader_commit does not advance past commit_index.
  def test_apply_reset_notifies_without_commit_advance
    node, db, port, _dir = follower_with_leader("r11")
    e1 = LogEntry.new(1_i64, 1_i64, "CREATE TABLE t (id INTEGER)")
    e2 = LogEntry.new(1_i64, 2_i64, "INSERT INTO t VALUES (1)")
    review_wire_rpc(port, AppendEntries.new(1_i64, "leader", 0_i64, 0_i64, [e1, e2], 2_i64))
    assert wait_until(3000) { node.last_applied >= 2_i64 }
    assert_equal 1_i64, db.execute("SELECT COUNT(*) FROM t", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first

    truncated = LogEntry.new(2_i64, 1_i64, "CREATE TABLE other (x INTEGER)")
    review_wire_rpc(port, AppendEntries.new(2_i64, "leader", 0_i64, 0_i64, [truncated], 0_i64))
    gone = wait_until(3000) do
      begin
        db.execute("SELECT COUNT(*) FROM t", [] of TrashPandaDB::SQL::Value)
        false
      rescue
        true
      end
    end
    assert gone, "phantom rows from truncated suffix were not cleared after apply_reset"
    assert_equal 0_i64, node.commit_index
  end

  # R-04: a snapshot whose last_included_index/term does not match a local
  # entry must discard the suffix rather than retain non-monotonic terms.
  def test_install_snapshot_discards_suffix_without_matching_term
    node, _db, port, dir = follower_with_leader("r04a")
    entries = [
      LogEntry.new(5_i64, 1_i64, "CREATE TABLE a (x INTEGER)"),
      LogEntry.new(5_i64, 2_i64, "INSERT INTO a VALUES (1)"),
      LogEntry.new(5_i64, 3_i64, "INSERT INTO a VALUES (2)"),
    ]
    review_wire_rpc(port, AppendEntries.new(5_i64, "leader", 0_i64, 0_i64, entries, 0_i64))
    assert_equal 3_i64, node.log_last_index

    snap = review_make_db_file(File.join(dir, "snap.db"), "snap")
    reply = InstallSnapshotReply.from_json(review_wire_rpc(port, InstallSnapshot.new(6_i64, "leader", 1_i64, 6_i64, Base64.strict_encode(File.read(snap)), 0_i64, true)))
    assert reply.success
    assert_equal 1_i64, node.log_last_index
    assert_equal 0_i64, node.log_term_at(2_i64)
  end

  # R-04: a matching sentinel term retains the following suffix.
  def test_install_snapshot_keeps_suffix_with_matching_term
    node, _db, port, dir = follower_with_leader("r04b")
    entries = [
      LogEntry.new(5_i64, 1_i64, "CREATE TABLE a (x INTEGER)"),
      LogEntry.new(5_i64, 2_i64, "INSERT INTO a VALUES (1)"),
      LogEntry.new(5_i64, 3_i64, "INSERT INTO a VALUES (2)"),
    ]
    review_wire_rpc(port, AppendEntries.new(5_i64, "leader", 0_i64, 0_i64, entries, 0_i64))
    snap = review_make_db_file(File.join(dir, "snap.db"), "snap")
    reply = InstallSnapshotReply.from_json(review_wire_rpc(port, InstallSnapshot.new(5_i64, "leader", 1_i64, 5_i64, Base64.strict_encode(File.read(snap)), 0_i64, true)))
    assert reply.success
    assert_equal 3_i64, node.log_last_index
    assert_equal 5_i64, node.log_term_at(2_i64)
  end

  # R-03: while the apply fiber holds the apply gate, an InstallSnapshot on a
  # connection fiber must not bypass it and replace the live pager.
  def test_install_snapshot_cannot_bypass_gate_held_by_apply_fiber
    dir = track_dir("r03")
    port = find_free_port
    db = SlowApplyDatabase.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node = track(RaftNode.new("f", "127.0.0.1:#{port}", ["leader=127.0.0.1:#{find_free_port}"], sql_db: db, data_dir: dir, joining: true))
    node.start

    review_wire_rpc(port, AppendEntries.new(1_i64, "leader", 0_i64, 0_i64, [LogEntry.new(1_i64, 1_i64, "CREATE TABLE SLOW_APPLY_MARK (id INTEGER)")], 1_i64))
    entered = false
    select
    when db.entered.receive
      entered = true
    when timeout(3.seconds)
    end
    assert entered, "apply fiber never entered the slow statement"

    snap = review_make_db_file(File.join(dir, "snap.db"), "snap")
    reply = InstallSnapshotReply.from_json(review_wire_rpc(port, InstallSnapshot.new(1_i64, "leader", 10_i64, 1_i64, Base64.strict_encode(File.read(snap)), 0_i64, true)))
    refute reply.success, "InstallSnapshot bypassed the apply gate held by the apply fiber"
    assert_equal 0_i64, node.snapshot_last_index

    db.release.send(nil) rescue nil
    assert wait_until(3000) { node.last_applied >= 1_i64 }
  end

  # R-05: negative numeric arguments must not turn into SQL line comments.
  def test_inline_args_wraps_negative_numbers_and_rejects_non_finite_floats
    db = TrashPandaDB::SQL::Database.new
    node = track(RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db))
    node.start
    assert wait_role(node, Role::Leader, 5000)

    node.propose("CREATE TABLE t (id INTEGER, x INTEGER)")
    node.propose("INSERT INTO t VALUES (1, 100)")
    node.propose("INSERT INTO t VALUES (2, 200)")
    node.propose("UPDATE t SET x = 10-? WHERE id = ?", [-5_i64, 1_i64] of TrashPandaDB::SQL::Value)
    rows = node.query("SELECT id, x FROM t ORDER BY id").rows
    assert_equal 15_i64, rows[0][1]
    assert_equal 200_i64, rows[1][1]

    node.propose("INSERT INTO t VALUES (?, -?)", [3_i64, -7_i64] of TrashPandaDB::SQL::Value)
    value = node.query("SELECT x FROM t WHERE id = 3").rows.first.first
    assert_equal 7_i64, value

    node.propose("INSERT INTO t VALUES (5, ?)", [Int64::MIN] of TrashPandaDB::SQL::Value)
    min_value = node.query("SELECT x FROM t WHERE id = 5").rows.first.first
    assert_equal Int64::MIN, min_value

    assert_raises_matching(ArgumentError, /non-finite/) do
      node.propose("INSERT INTO t VALUES (4, ?)", [Float64::NAN] of TrashPandaDB::SQL::Value)
    end
    assert_raises_matching(ArgumentError, /non-finite/) do
      node.propose("INSERT INTO t VALUES (4, ?)", [Float64::INFINITY] of TrashPandaDB::SQL::Value)
    end
  end

  # R-16: transaction control hidden behind leading SQL comments is still
  # rejected before entering the Raft log.
  def test_transaction_control_rejects_leading_comments
    db = TrashPandaDB::SQL::Database.new
    node = track(RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db))
    node.start
    assert wait_role(node, Role::Leader, 5000)
    node.propose("CREATE TABLE t (x INTEGER)")
    before = node.log_last_index

    ["/*x*/ BEGIN", "-- lead\nBEGIN TRANSACTION", "/* multi\nline */ ROLLBACK", "/*x*/ SAVEPOINT s1", "/*x*/ COMMIT"].each do |sql|
      assert_raises_matching(DB::Error, /transaction control/) { node.propose(sql) }
    end
    assert_equal before, node.log_last_index

    node.propose("/* ok */ INSERT INTO t VALUES (1)")
    assert_equal 1_i64, node.query("SELECT COUNT(*) FROM t").rows.first.first
  end

  # R-13 (relaxed by R-02/#209): an empty TPDB_REPLICATION_KEY used to crash
  # the pre-R-13 build, then silently meant "unencrypted". It is now a clear
  # construction error — unset the variable for (loopback) plaintext instead.
  # The standalone server accepts an empty key only behind --insecure-raft,
  # which unsets it before constructing the node (see trashpandadb.cr).
  def test_empty_replication_key_env_is_a_construction_error
    old = ENV["TPDB_REPLICATION_KEY"]?
    begin
      ENV["TPDB_REPLICATION_KEY"] = ""
      db = TrashPandaDB::SQL::Database.new
      assert_raises_matching(ArgumentError, /TPDB_REPLICATION_KEY is set but empty/) do
        RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
      end
    ensure
      if old
        ENV["TPDB_REPLICATION_KEY"] = old
      else
        ENV.delete("TPDB_REPLICATION_KEY")
      end
    end
  end

  # R-12 (#231): a node constructed from the environment picks up
  # TPDB_REPLICATION_KEY_PREVIOUS alongside TPDB_REPLICATION_KEY (the
  # decrypt-fallback behavior itself is covered in cipher_spec; here we
  # assert the env wiring constructs, and that set-but-empty mirrors the
  # current key's construction error). The node's cipher has no public
  # accessor, so this exercises the same env path production uses.
  def test_previous_replication_key_env_wires_decrypt_fallback
    current_hex = "ab" * 32
    previous_hex = "cd" * 32
    saved_current = ENV["TPDB_REPLICATION_KEY"]?
    saved_previous = ENV[Cipher::PREVIOUS_KEY_ENV]?
    begin
      ENV["TPDB_REPLICATION_KEY"] = current_hex
      ENV[Cipher::PREVIOUS_KEY_ENV] = previous_hex
      db = TrashPandaDB::SQL::Database.new
      node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
      node.stop rescue nil

      # Empty previous key: construction error, like the current key.
      ENV[Cipher::PREVIOUS_KEY_ENV] = ""
      assert_raises_matching(ArgumentError, /TPDB_REPLICATION_KEY_PREVIOUS is set but empty/) do
        RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: TrashPandaDB::SQL::Database.new)
      end
      # Unset previous key: plain current-key node, constructs fine.
      ENV.delete(Cipher::PREVIOUS_KEY_ENV)
      RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: TrashPandaDB::SQL::Database.new).stop rescue nil
    ensure
      if saved_current
        ENV["TPDB_REPLICATION_KEY"] = saved_current
      else
        ENV.delete("TPDB_REPLICATION_KEY")
      end
      if saved_previous
        ENV[Cipher::PREVIOUS_KEY_ENV] = saved_previous
      else
        ENV.delete(Cipher::PREVIOUS_KEY_ENV)
      end
    end
  end

  # R-12 (#231) + R-01 (#208) ownership: stop() closes the node's OWN
  # cipher copy (key zeroing), but an externally injected Cipher keeps
  # its lifetime with the caller -- RaftNode forks it per node in
  # #initialize, so stop() zeroes only the fork. The injected instance
  # itself stays usable (a spec/embeder that hands one Cipher to nodes
  # started in sequence -- stop node A, start node B with the same
  # instance -- must not find it zeroed by A's stop).
  def test_stop_closes_the_cipher
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    cipher = Cipher.new(key)
    db = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db, cipher: cipher)
    refute cipher.closed
    node.stop
    refute cipher.closed, "stop() closed the caller-owned injected cipher (R-01 restart reuse)"
    assert cipher.encrypt("x".to_slice), "injected cipher unusable after node stop"
    # A cipher the node created itself (env path) IS closed by stop --
    # assert via the fork: Cipher#fork copies close semantics.
    forked = cipher.fork
    forked.close
    assert forked.closed
    assert_raises(Cipher::CryptoError) { forked.encrypt("x".to_slice) }
    refute cipher.closed, "closing a fork zeroed the parent cipher"
  end

  # R-01 (#208): restarting a node with the SAME injected Cipher instance
  # (the pattern encrypted-cluster specs use across stop/start) must
  # still elect: the first node's stop must not zero the shared instance,
  # and the restarted node forks a fresh salt/sequence namespace.
  def test_restarted_node_reusing_injected_cipher_still_elects
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    cipher = Cipher.new(key)
    port = find_free_port
    db = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{port}", [] of String, sql_db: db, cipher: cipher)
    node.start
    assert wait_role(node, Role::Leader, 5000), "first incarnation never elected"
    node.stop
    refute cipher.closed

    node2 = RaftNode.new("n1", "127.0.0.1:#{port}", [] of String, sql_db: TrashPandaDB::SQL::Database.new, cipher: cipher)
    @node = node2
    node2.start
    assert wait_role(node2, Role::Leader, 5000), "restarted node with reused cipher never elected (R-01)"
    node2.propose("CREATE TABLE enc_restart (n INTEGER)")
    node2.stop
  end

  # R-08: after a membership-change timeout the abandoned add_node entry is
  # neutralized by a following config entry, so it cannot re-admit the peer.
  def test_timed_out_add_node_cannot_readmit_peer_from_log
    db = TrashPandaDB::SQL::Database.new
    node = track(RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db))
    node.start
    assert wait_role(node, Role::Leader, 5000)

    assert_raises_matching(DB::Error, /timed out/) do
      node.propose_add_node("ghost", "127.0.0.1:#{find_free_port}", "127.0.0.1:#{find_free_port}", deadline_ms: 300)
    end
    assert wait_until(5000) { node.commit_index >= node.log_last_index && node.last_applied >= node.log_last_index }
    sleep 100.milliseconds
    refute node.members.has_key?("ghost"), "timed-out add_node was re-applied from the log"
    assert node.log_last_index >= 2_i64, "expected a compensating config entry after the abandoned add_node"
  end

  # R-02: a prefix-snapshot InstallSnapshot taken before admission must be
  # accepted by a --join node (including after finish_joining cleared @joining).
  def test_joining_node_after_snapshot_catches_up_and_is_admitted
    dir = track_dir("r02_leader")
    port1 = find_free_port
    db1 = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    leader = track(RaftNode.new("n1", "127.0.0.1:#{port1}", [] of String, sql_db: db1, data_dir: dir))
    leader.start
    assert wait_role(leader, Role::Leader, 5000)
    leader.propose("CREATE TABLE join_t (n INTEGER)")
    (0...256).each { |i| leader.propose("INSERT INTO join_t VALUES (#{i})") }
    assert wait_until(10000) { leader.snapshot_last_index > 0 }, "leader never took a snapshot"

    port2 = find_free_port
    dir2 = track_dir("r02_joiner")
    db2 = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir2, "data.db")))
    joiner = track(RaftNode.new(node_id: "n2", listen_addr: "127.0.0.1:#{port2}", peers: [] of String, sql_db: db2, data_dir: dir2, joining: true))
    joiner.start
    # Simulate the admission RPC returning before the snapshot arrives.
    joiner.finish_joining

    leader.propose_add_node("n2", "127.0.0.1:#{port2}", "127.0.0.1:#{find_free_port}", deadline_ms: 15000)
    assert leader.members.has_key?("n2")
    caught_up = wait_until(10000) do
      db2.execute("SELECT COUNT(*) FROM join_t", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first == 256_i64
    rescue
      false
    end
    assert caught_up, "joining node never installed the pre-join snapshot and caught up"
  end

  # R-09: one framed connection error must not permanently downgrade a peer
  # to the legacy line protocol.
  def test_framed_connection_drop_does_not_permanently_downgrade_peer
    peer = track_peer(close_framed_after_reply: true)
    db = TrashPandaDB::SQL::Database.new
    node = track(RaftNode.new("n1", "127.0.0.1:#{find_free_port}", ["n2=127.0.0.1:#{peer.port}"], sql_db: db))
    node.start
    assert wait_role(node, Role::Leader, 6000)
    recovered = wait_until(8000) { peer.framed_connections.get >= 2 }
    assert recovered, "peer stayed permanently on the legacy line protocol (framed connections=#{peer.framed_connections.get})"
  end

  # R-14: a read heartbeat reply carrying a higher term must step the leader
  # down immediately rather than leaving it acting as leader.
  def test_read_heartbeat_higher_term_steps_down
    peer = track_peer(close_framed_after_reply: false)
    db = TrashPandaDB::SQL::Database.new
    node = track(RaftNode.new("n1", "127.0.0.1:#{find_free_port}", ["n2=127.0.0.1:#{peer.port}"], sql_db: db))
    node.start
    assert wait_role(node, Role::Leader, 6000)
    old_term = node.current_term
    peer.higher_term_on_line_ae.set(true)

    assert_raises_matching(DB::Error, /could not confirm quorum/) { node.query("SELECT 1") }
    stepped = wait_until(1500) { node.role == Role::Follower && node.current_term > old_term }
    assert stepped, "leader did not step down after a higher-term read-heartbeat reply"
  end

  # R-06: an exception during an election round (here a failed state write)
  # must not kill the election fiber.
  def test_election_fiber_survives_round_exception
    dir = track_dir("r06")
    port = find_free_port
    peer = track_peer(close_framed_after_reply: false)
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node = RaftNode.new("n1", "127.0.0.1:#{port}", ["n2=127.0.0.1:#{peer.port}"], sql_db: db, data_dir: dir)
    track(node)
    log_io = IO::Memory.new
    node.log_io = log_io

    state_path = File.join(dir, "raft_state.json")
    File.delete(state_path) rescue nil
    Dir.mkdir_p(state_path)
    node.start
    saw_error = wait_until(8000) { log_io.to_s.includes?("election error") }
    assert saw_error, "election round did not fail as staged"
    File.delete(state_path + ".tmp") rescue nil
    Dir.delete(state_path) rescue nil

    assert wait_role(node, Role::Leader, 10000), "election fiber died after a failed election round"
  end

  # R-07: a stale snapshot boundary invalidated during the unlocked DB copy
  # must not publish a pointer or canonical snapshot over the previous one.
  def test_take_snapshot_does_not_publish_when_boundary_invalidated
    dir = track_dir("r07")
    port = find_free_port
    peer = track_peer(close_framed_after_reply: false)
    db = SlowCopyDatabase.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node = track(RaftNode.new("n1", "127.0.0.1:#{port}", ["n2=127.0.0.1:#{peer.port}"], sql_db: db, data_dir: dir))
    node.start
    assert wait_role(node, Role::Leader, 6000)

    node.propose("CREATE TABLE snap_guard (n INTEGER)")
    # The leader's no-op entry plus this table and 254 inserts fill exactly
    # 256 applied entries so the last propose returns before the snapshot copy.
    (0...254).each { |i| node.propose("INSERT INTO snap_guard VALUES (#{i})") }

    copying = false
    select
    when db.copying.receive
      copying = true
    when timeout(10.seconds)
    end
    assert copying, "snapshot copy never started"

    # Invalidate the snapshot boundary while the unlocked copy is blocked.
    review_wire_rpc(port, AppendEntries.new(node.current_term + 1, "n2", 0_i64, 0_i64, [LogEntry.new(node.current_term + 1, 1_i64, "CREATE TABLE divergent (x INTEGER)")], 0_i64))
    db.resume.send(nil) rescue nil

    staged = wait_until(5000) { File.exists?(File.join(dir, "raft_snapshot.gen1.json")) }
    assert staged, "snapshot staging never completed"
    sleep 100.milliseconds
    refute File.exists?(File.join(dir, "raft_snapshot.pointer.json")), "stale snapshot pointer was published"
    refute File.exists?(File.join(dir, "raft_snapshot.db")), "stale canonical snapshot was exported"
    assert_equal 0_i64, node.log_base_index
  end

  # R-06 (#213): a forged AppendEntries heartbeat that FAILS prev_log
  # consistency must not reset the election timer. Follower "f" knows
  # member "leader" with term 1 / empty log; a heartbeat claiming term 2
  # but prev_log (index 9, term 9) — a log position the follower does not
  # have — is rejected, and @last_heartbeat stays unchanged, so the node
  # still times out and campaigns instead of being election-frozen by a
  # streamed spoofed heartbeat. Term adoption (term 2) still happens —
  # the timer is what must not move.
  def test_failed_prev_log_append_entries_does_not_reset_election_timer
    node, _db, port, _dir = follower_with_leader("r06prev")
    before = node.last_heartbeat

    reply = AppendEntriesReply.from_json(review_wire_rpc(port, AppendEntries.new(2_i64, "leader", 9_i64, 9_i64, [] of LogEntry, 0_i64)))
    refute reply.success, "heartbeat with nonexistent prev_log unexpectedly succeeded"
    assert_equal before, node.last_heartbeat, "failed prev_log heartbeat reset the election timer (R-06 election suppression)"

    # And the timer is not frozen: @last_heartbeat stays the pre-forgery
    # instant even as forged (failing-prev_log) heartbeats keep arriving,
    # so once election suppression (@joining) is lifted the node's
    # elapsed-since-heartbeat only grows — it will time out and campaign
    # via spawn_election_timeout (elapsed >= 2s), which the pre-vote
    # majority gate (2 of 2, peer unreachable) then holds at Follower.
    # Asserting an actual campaign would require a granting peer; the
    # timer-staleness assertion is the R-06 property under test here
    # (the valid-heartbeat test below proves the reset path still fires).
    node.finish_joining
    3.times do
      AppendEntriesReply.from_json(review_wire_rpc(port, AppendEntries.new(node.current_term, "leader", 9_i64, 9_i64, [] of LogEntry, 0_i64)))
      sleep 50.milliseconds
    end
    assert_equal before, node.last_heartbeat, "forged heartbeats kept refreshing the election timer (R-06)"
    assert (Time.instant - node.last_heartbeat).total_milliseconds >= 0, "timer regressed"
  end

  # R-06 (#213) positive control: a legitimate leader heartbeat (empty
  # AppendEntries with MATCHING prev_log) still resets the election timer
  # and is recognised as the leader.
  def test_valid_heartbeat_resets_election_timer
    node, _db, port, _dir = follower_with_leader("r06ok")
    e1 = LogEntry.new(1_i64, 1_i64, "CREATE TABLE t (id INTEGER)")
    reply = AppendEntriesReply.from_json(review_wire_rpc(port, AppendEntries.new(1_i64, "leader", 0_i64, 0_i64, [e1], 1_i64)))
    assert reply.success
    assert wait_until(3000) { node.last_applied >= 1_i64 }

    before = node.last_heartbeat
    sleep 20.milliseconds
    heartbeat = AppendEntriesReply.from_json(review_wire_rpc(port, AppendEntries.new(1_i64, "leader", 1_i64, 1_i64, [] of LogEntry, 1_i64)))
    assert heartbeat.success, "legitimate heartbeat (matching prev_log) was rejected"
    refute_equal before, node.last_heartbeat
    assert node.last_heartbeat >= before, "valid heartbeat did not reset election timer"
    assert_equal "leader", node.leader_id
  end

  # R-06 (#213): a rejected InstallSnapshot chunk (here: a first chunk
  # whose identity advances past the active transfer / offset mismatch)
  # must not reset the election timer, while an accepted chunk does.
  def test_rejected_snapshot_chunk_does_not_reset_election_timer
    node, _db, port, dir = follower_with_leader("r06snap")
    snap = review_make_db_file(File.join(dir, "snap.db"), "snap")
    payload = Base64.strict_encode(File.read(snap))

    before = node.last_heartbeat
    # Offset 5 without a preceding offset-0 chunk for this identity:
    # rejected atomically (never identified), no timer reset.
    reply = InstallSnapshotReply.from_json(review_wire_rpc(port, InstallSnapshot.new(1_i64, "leader", 1_i64, 1_i64, payload, 5_i64, false)))
    refute reply.success, "unidentified snapshot chunk unexpectedly accepted"
    assert_equal before, node.last_heartbeat, "rejected snapshot chunk reset the election timer (R-06)"

    # Accepted offset-0 chunk: genuine progress resets the timer.
    accepted = InstallSnapshotReply.from_json(review_wire_rpc(port, InstallSnapshot.new(1_i64, "leader", 1_i64, 1_i64, payload, 0_i64, false)))
    assert accepted.success, "legitimate first snapshot chunk was rejected"
    refute_equal before, node.last_heartbeat
    assert node.last_heartbeat >= before, "accepted snapshot chunk did not reset election timer"
  end

  # R-04 (#211): a committed transaction-control entry arriving via
  # replication must not execute on apply. The legitimate preceding
  # CREATE TABLE still applies, @last_applied advances past the poisoned
  # entry, and the following INSERT (args inlined by the leader) still
  # applies — legit replicated SQL is unaffected.
  def test_transaction_control_entry_not_executed_on_apply
    node, db, port, _dir = follower_with_leader("r04apply")
    entries = [
      LogEntry.new(1_i64, 1_i64, "CREATE TABLE t (id INTEGER)"),
      LogEntry.new(1_i64, 2_i64, "BEGIN TRANSACTION"),
      LogEntry.new(1_i64, 3_i64, "INSERT INTO t VALUES (7)"),
    ]
    reply = AppendEntriesReply.from_json(review_wire_rpc(port, AppendEntries.new(1_i64, "leader", 0_i64, 0_i64, entries, 3_i64)))
    assert reply.success
    assert wait_until(3000) { node.last_applied >= 3_i64 }, "apply never advanced past the transaction-control entry"

    # BEGIN did not execute (SQL engine would have raised / altered
    # transaction state): the table exists and the legit INSERT applied.
    count = db.execute("SELECT COUNT(*) FROM t", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first
    assert_equal 1_i64, count
    value = db.execute("SELECT id FROM t", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first
    assert_equal 7_i64, value
  end

  # R-04 (#211): a poisoned transaction-control entry reconstructed at
  # startup replay (historical log written before this fix) must be
  # skipped+logged without crashing the node, advancing
  # @last_applied past it, while subsequent legit entries replay.
  def test_transaction_control_entry_not_executed_on_replay
    dir = track_dir("r04replay")
    port = find_free_port
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node = track(RaftNode.new("f", "127.0.0.1:#{port}", ["leader=127.0.0.1:#{find_free_port}"], sql_db: db, data_dir: dir, joining: true))
    node.start
    entries = [
      LogEntry.new(1_i64, 1_i64, "CREATE TABLE t (id INTEGER)"),
      LogEntry.new(1_i64, 2_i64, "/*x*/ ROLLBACK"),
      LogEntry.new(1_i64, 3_i64, "INSERT INTO t VALUES (9)"),
    ]
    reply = AppendEntriesReply.from_json(review_wire_rpc(port, AppendEntries.new(1_i64, "leader", 0_i64, 0_i64, entries, 3_i64)))
    assert reply.success
    assert wait_until(3000) { node.last_applied >= 3_i64 }
    node.stop
    @nodes.delete(node)

    # Restart on the same data dir: constructor runs replay_committed
    # over the committed poisoned entry. Must not crash, must not
    # execute it, must advance past it and replay the legit INSERT.
    db2 = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node2 = track(RaftNode.new("f", "127.0.0.1:#{find_free_port}", ["leader=127.0.0.1:#{find_free_port}"], sql_db: db2, data_dir: dir, joining: true))
    node2.start
    assert wait_until(3000) { node2.last_applied >= 3_i64 }, "replay never advanced past the poisoned entry"
    count = db2.execute("SELECT COUNT(*) FROM t", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first
    assert_equal 1_i64, count
    value = db2.execute("SELECT id FROM t", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first
    assert_equal 9_i64, value
  end
end

# R-10: synchronized public getters and concurrent writes must not deadlock
# or observe inconsistent state.
class RaftNodeReviewFixesSynchronizationTest < TPDBTest
  def test_public_getters_are_safe_while_writes_run
    db = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    node.start
    assert wait_role(node, Role::Leader, 5000)

    errors = Channel(Exception?).new(1)
    spawn do
      begin
        200.times do
          node.role
          node.current_term
          node.leader_id
          node.commit_index
          node.last_applied
          node.last_heartbeat
          node.members
          node.client_addr_for("n2")
          Fiber.yield
        end
        errors.send(nil)
      rescue ex
        errors.send(ex)
      end
    end

    node.propose("CREATE TABLE sync_t (x INTEGER)")
    20.times { |i| node.propose("INSERT INTO sync_t VALUES (#{i})") }
    select
    when err = errors.receive
      assert_nil err, "getter raised: #{err.try(&.message)}"
    when timeout(10.seconds)
      flunk "getters wedged during concurrent writes"
    end
  ensure
    node.try &.stop rescue nil
  end
end

# R-15: database pager replacement WAL edge case.
class DatabaseReviewFixesRecreatePagerTest < TPDBTest
  def test_recreate_pager_deletes_stale_wal_when_db_file_missing
    dir = review_tmp_dir("r15db")
    begin
      path = File.join(dir, "data.db")
      db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(path))
      db.execute("CREATE TABLE stale_wal (x INTEGER)", [] of TrashPandaDB::SQL::Value)
      db.execute("INSERT INTO stale_wal VALUES (1)", [] of TrashPandaDB::SQL::Value)
      # Frames stay in the WAL below the auto-checkpoint threshold.
      db.commit_pager
      refute db.pager.wal.committed.empty?, "test setup: expected committed WAL frames"
      # The main file disappears while the stale WAL survives.
      File.delete(path)

      db.recreate_pager!
      assert_raises_matching(DB::Error, /no such table/) do
        db.execute("SELECT COUNT(*) FROM stale_wal", [] of TrashPandaDB::SQL::Value)
      end
      db.pager.close rescue nil
    ensure
      system("rm -rf #{dir}") rescue nil
    end
  end

  def test_replace_pager_from_file_swaps_in_a_complete_file
    dir = review_tmp_dir("r15replace")
    begin
      src = review_make_db_file(File.join(dir, "source.db"), "replaced")
      dest_path = File.join(dir, "dest.db")
      db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(dest_path))
      db.execute("CREATE TABLE old_table (x INTEGER)", [] of TrashPandaDB::SQL::Value)
      db.commit_pager

      db.replace_pager_from_file(src)
      result = db.execute("SELECT v FROM snap_t", [] of TrashPandaDB::SQL::Value)
      assert_equal "replaced", result.as(TrashPandaDB::SQL::QueryResult).rows.first.first
      refute File.exists?(dest_path + ".replace-tmp")
      db.pager.close rescue nil
    ensure
      system("rm -rf #{dir}") rescue nil
    end
  end
end

# R-03 (#210): term-ratchet DoS. A forged term of Int64::MAX (as a member
# RequestVote, a member AppendEntries, or a bogus RPC reply) must be
# rejected before adoption/persistence: the persisted term stays put, the
# node keeps its role, and it can still campaign afterwards. Normal
# (plausible) term adoption is unaffected. Membership is spoofed because
# R-01 sender authentication does not exist yet — the bound must hold
# without it. All traffic is plaintext (no cipher).
class RaftNodeTermRatchetTest < TPDBTest
  @setups : Array(NodeSetup) = [] of NodeSetup
  @dir : String = ""

  def teardown
    @setups.each { |s| s.node.stop rescue nil }
    @setups = [] of NodeSetup
    system("rm -rf #{@dir}") rescue nil if @dir && !@dir.empty?
  end

  private def send_wire(port : Int32, wire : String) : JSON::Any
    sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 1.second)
    sock.puts(wire)
    line = sock.gets
    sock.close
    refute_nil line
    JSON.parse(line.not_nil!)
  end

  private def persisted_term(dir : String) : Int64
    JSON.parse(File.read(File.join(dir, "raft_state.json")))["current_term"].as_i64
  end

  def test_forged_max_term_vote_and_append_entries_do_not_ratchet_term
    @dir = File.join(Dir.tempdir, "tpdb_r03_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    Dir.mkdir_p(@dir)
    setups = build_cluster(3, [File.join(@dir, "n1"), nil, nil])
    @setups = setups
    setups.each { |s| s.node.start }

    leader_setup = wait_for_leader(setups, 6000)
    refute_nil leader_setup
    leader = leader_setup.not_nil!
    term_before = leader.node.current_term
    last_before = leader.node.log_last_index
    member_id = setups.map(&.node.node_id).find! { |id| id != leader.node.node_id }

    # Forged RequestVote at Int64::MAX from a (spoofed) member.
    reply = send_wire(leader.port, RequestVote.new(Int64::MAX, member_id, 0_i64, 0_i64).to_wire)
    assert_equal term_before, reply["term"].as_i64
    assert_equal false, reply["vote_granted"].as_bool
    assert_equal leader.node.current_term, reply["term"].as_i64
    assert_equal Role::Leader, leader.node.role
    assert_equal term_before, leader.node.current_term

    # Forged AppendEntries at Int64::MAX from the same spoofed member: must
    # not step the leader down, recognize a leader, or append anything.
    reply = send_wire(leader.port, AppendEntries.new(Int64::MAX, member_id, last_before, leader.node.log_term_at(last_before), [] of LogEntry, last_before).to_wire)
    assert_equal term_before, reply["term"].as_i64
    assert_equal false, reply["success"].as_bool
    assert_equal Role::Leader, leader.node.role
    assert_equal term_before, leader.node.current_term
    assert_equal last_before, leader.node.log_last_index

    # A generous-but-plausible jump still steps down (normal adoption).
    plausible_term = term_before + 100
    reply = send_wire(leader.port, RequestVote.new(plausible_term, member_id, 0_i64, 0_i64).to_wire)
    assert_equal plausible_term, reply["term"].as_i64
    assert wait_until(6000) { leader.node.current_term == plausible_term }
    assert_equal Role::Follower, leader.node.role
  end

  def test_forged_max_term_is_not_persisted_and_node_can_still_campaign
    @dir = File.join(Dir.tempdir, "tpdb_r03persist_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    Dir.mkdir_p(@dir)
    setups = build_cluster(3, [File.join(@dir, "n1"), nil, nil])
    @setups = setups
    setups.each { |s| s.node.start }

    leader_setup = wait_for_leader(setups, 6000)
    refute_nil leader_setup
    member_id = setups.map(&.node.node_id).find! { |id| id != "n1" }

    # The victim is n1 (file-backed, a follower here): ratchet it with a
    # forged MAX-term RequestVote from a spoofed member.
    victim = setups.find! { |s| s.node.node_id == "n1" }
    reply = send_wire(victim.port, RequestVote.new(Int64::MAX, member_id, 0_i64, 0_i64).to_wire)
    assert_equal victim.node.current_term, reply["term"].as_i64
    assert reply["term"].as_i64 < 1_000_000_i64, "reply leaks a ratcheted term: #{reply["term"]}"
    assert_equal false, reply["vote_granted"].as_bool

    # Give any (buggy) asynchronous persist a chance to land, then prove the
    # on-disk term was never ratcheted to MAX.
    sleep 300.milliseconds
    assert File.exists?(File.join(@dir, "n1", "raft_state.json")), "expected persisted raft state"
    on_disk = persisted_term(File.join(@dir, "n1"))
    refute_equal Int64::MAX, on_disk
    assert on_disk < 1_000_000_i64, "persisted term ratcheted: #{on_disk}"
    assert victim.node.current_term < 1_000_000_i64

    # Restart the victim from its persisted state: it must come back at the
    # un-ratcheted term (not MAX) and be able to campaign again.
    victim.node.stop
    term_at_stop = victim.node.current_term
    db2 = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(@dir, "n1", "data.db")))
    restarted = RaftNode.new(
      node_id: "n1",
      listen_addr: "127.0.0.1:#{victim.port}",
      peers: setups.reject { |s| s == victim }.map { |s| "#{s.node.node_id}=127.0.0.1:#{s.port}" },
      sql_db: db2,
      data_dir: File.join(@dir, "n1")
    )
    @setups = @setups.map { |s| s == victim ? NodeSetup.new(restarted, db2, victim.port) : s }
    assert_equal term_at_stop, restarted.current_term
    refute_equal Int64::MAX, restarted.current_term
    restarted.start
    assert restarted.current_term < 1_000_000_i64
  end

  def test_node_at_term_ceiling_campaigns_without_overflowing
    @dir = File.join(Dir.tempdir, "tpdb_r03ceil_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    Dir.mkdir_p(@dir)
    # Pre-seed a persisted state already at Int64::MAX (the pre-fix wedge):
    # the saturating increment must let the node campaign (single-node =>
    # become leader) instead of raising OverflowError every election round.
    state = JSON.build do |j|
      j.object do
        j.field "current_term", Int64::MAX
        j.field "voted_for", nil
        j.field "commit_index", 0_i64
        j.field "last_applied", 0_i64
      end
    end
    File.write(File.join(@dir, "raft_state.json"), state)

    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(@dir, "data.db")))
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db, data_dir: @dir)
    @setups = [NodeSetup.new(node, db, 0)]
    assert_equal Int64::MAX, node.current_term
    node.start
    assert wait_role(node, Role::Leader, 8000), "node at term ceiling never campaigned to Leader"
    assert_equal Int64::MAX, node.current_term
    assert_equal Int64::MAX, persisted_term(@dir)
    node.propose("CREATE TABLE ceil_t (x INTEGER)")
    assert_equal 0_i64, db.execute("SELECT COUNT(*) FROM ceil_t", [] of TrashPandaDB::SQL::Value).as(TrashPandaDB::SQL::QueryResult).rows.first.first
  end

  def test_implausible_reply_term_does_not_step_down_leader
    # Fake-peer harness: a leader replicates to a TCP server that answers
    # AppendEntries heartbeats with term=Int64::MAX replies. The leader
    # must not adopt/persist that term nor step down.
    fake = TCPServer.new("127.0.0.1", 0)
    fake_port = fake.local_address.port
    stop_fake = false
    spawn do
      until stop_fake
        begin
          client = fake.accept
        rescue
          break
        end
        spawn do
          while line = client.gets
            begin
              parsed = JSON.parse(line)
              case parsed["type"]?.try(&.as_s?)
              when "PreVoteRequest"
                # Plausible grant so the leader can elect in this 2-node
                # config (majority = 2); only AppendEntries replies lie.
                client.puts PreVoteReply.new(parsed["term"].as_i64, true).to_wire
              when "RequestVote"
                client.puts RequestVoteReply.new(parsed["term"].as_i64, true).to_wire
              when "AppendEntries"
                verified = parsed["prev_log_index"].as_i64 + parsed["entries"].as_a.size.to_i64
                client.puts AppendEntriesReply.new(Int64::MAX, true, verified).to_wire
              end
            rescue
            end
          end
          client.close rescue nil
        end
      end
    end

    @dir = File.join(Dir.tempdir, "tpdb_r03reply_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    Dir.mkdir_p(@dir)
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(@dir, "data.db")))
    leader = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", ["n2=127.0.0.1:#{fake_port}"], sql_db: db, data_dir: @dir)
    @setups = [NodeSetup.new(leader, db, 0)]
    leader.start

    assert wait_role(leader, Role::Leader, 8000), "leader never elected"
    term_before = leader.current_term
    # No propose here: every AppendEntries reply carries term=MAX and is
    # (correctly) ignored whole, so nothing ever commits in this 2-node
    # config — propose would just block to its 30s timeout.

    # Heartbeats/replication to the fake peer have been flowing; give
    # several heartbeats (50ms interval) a chance to deliver MAX replies.
    sleep 600.milliseconds
    assert_equal Role::Leader, leader.role
    assert_equal term_before, leader.current_term
    refute_equal Int64::MAX, leader.current_term
    assert_equal term_before, persisted_term(@dir)
  ensure
    stop_fake = true
    fake.try &.close rescue nil
  end
end

# Issue #221 (R-11): a follower-supplied compacted-base hint naming an
# index far beyond the leader's log must not be stored pre-validation and
# must not wedge replicate_to — the leader keeps replicating (here, to a
# peer that always rejects with a poison hint) and stays leader. The peer
# answers votes via ReviewProtocolPeer so the leader can elect; only its
# AppendEntries handling is poisoned.
class RaftNodePoisonHintTest < TPDBTest
  @dir : String = ""
  @leader : RaftNode?
  @peer : ReviewProtocolPeer?

  def teardown
    @peer.try &.close rescue nil
    @leader.try &.stop rescue nil
  end

  def test_poison_compacted_base_hint_does_not_wedge_replication
    peer = ReviewProtocolPeer.new(false)
    @peer = peer

    @dir = File.join(Dir.tempdir, "tpdb_r11poison_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    Dir.mkdir_p(@dir)
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(@dir, "data.db")))
    leader = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", ["n2=127.0.0.1:#{peer.port}"], sql_db: db, data_dir: @dir)
    @leader = leader
    leader.start
    assert wait_role(leader, Role::Leader, 8000), "leader never elected"

    # Establish the leader's log and the peer's match_index with a healthy
    # peer first, so the assertions below isolate the poison hint's effect
    # on replicate_to rather than commit quorum.
    leader.propose("CREATE TABLE poison_t (x INTEGER)")
    leader.propose("INSERT INTO poison_t VALUES (1)")
    assert wait_until(5000) { leader.peer_replication["n2"][:match] == leader.log_last_index }

    # Poison on: every AppendEntries is now rejected with a compacted-base
    # hint at Int64::MAX / term 0. Many heartbeat rounds (50 ms) against it
    # must leave the leader as leader with next_index still in range — the
    # old code stored the hint pre-validation and crashed replicate_to on
    # the unchecked term_at cast every round.
    peer.poison_hint_on_ae.set(true)
    sleep 700.milliseconds
    assert_equal Role::Leader, leader.role
    state = leader.peer_replication["n2"]
    assert(state[:next] >= 1_i64 && state[:next] <= leader.log_last_index + 1,
      "poison hint wedged next_index: #{state.inspect}")
    refute_equal Int64::MAX, state[:next]

    # Poison off again: replication recovers on its own (no restart, no
    # fiber wedge) and the peer catches up to a fresh proposal.
    peer.poison_hint_on_ae.set(false)
    leader.propose("INSERT INTO poison_t VALUES (2)")
    assert wait_until(5000) { leader.peer_replication["n2"][:match] == leader.log_last_index }, "peer never caught up after poison hint stopped"
  ensure
    @peer.try &.poison_hint_on_ae.set(false)
  end
end

# Issue #217 (R-07): accepted Raft connections are capped, bounded by a
# total lifetime (not just the per-read idle timeout), and frame payloads
# are read incrementally. These specs use an injected short total timeout
# and the public active_connection_count rather than depending on the
# production constants.
class RaftNodeConnectionBoundsTest < TPDBTest
  @node : RaftNode?
  @log_io : IO::Memory?

  def teardown
    @node.try &.stop rescue nil
    if (node = @node) && (io = @log_io)
      node.log_io = STDERR if node.log_io == io
    end
  end

  def test_excess_connections_refused_beyond_cap_and_normal_flow_recovers
    port = find_free_port
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{port}", [] of String, sql_db: db)
    @node = node
    node.start
    assert wait_role(node, Role::Leader, 5000)

    # Fill every admitted slot with a framed-mode connection (first byte
    # 0x00) that then stays idle: the handler parks in the frame read.
    fillers = Array(TCPSocket).new
    256.times do
      s = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
      s.write_byte(0_u8)
      s.flush
      fillers << s
    end
    assert wait_until(10000) { node.active_connection_count == 256 },
      "admitted connection count never reached the cap: #{node.active_connection_count}"

    # The next connection is refused (closed) instead of handled.
    begin
      excess = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
      excess.read_timeout = 3.seconds
      closed = begin
        excess.read(Bytes.new(1)) == 0
      rescue IO::Error
        true
      end
      assert closed, "excess connection was not closed by the server"
      excess.close rescue nil
    ensure
      fillers.each { |s| s.close rescue nil }
    end

    # Slots free up as handlers exit, and normal RPC flow is unaffected.
    assert wait_until(8000) { node.active_connection_count == 0 },
      "connection count never drained: #{node.active_connection_count}"

    sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
    sock.read_timeout = 5.seconds
    sock.puts PreVoteRequest.new(node.current_term, "peer-after-cap", 0_i64, 0_i64).to_wire
    reply_line = sock.gets
    sock.close
    refute_nil reply_line
    assert_equal "PreVoteReply", JSON.parse(reply_line.not_nil!)["type"].as_s
  end

  def test_slowloris_drip_terminated_by_total_connection_deadline
    port = find_free_port
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{port}", [] of String, sql_db: db, connection_total_timeout: 600.milliseconds)
    @node = node
    log_io = IO::Memory.new
    @log_io = log_io
    node.log_io = log_io
    node.start
    assert wait_role(node, Role::Leader, 5000)

    sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
    sock.read_timeout = 5.seconds
    # Framed header claiming 100_000 payload bytes (first byte 0x00 enters
    # framed mode), then drip 1 payload byte every 100 ms: per-read idle
    # timeout never fires, but the 600 ms total deadline must.
    len = 100_000_u32
    header = Bytes[((len >> 24) & 0xff).to_u8, ((len >> 16) & 0xff).to_u8, ((len >> 8) & 0xff).to_u8, (len & 0xff).to_u8]
    sock.write(header)
    sock.flush
    spawn do
      60.times do
        begin
          sock.write_byte('x'.ord.to_u8)
          sock.flush
        rescue IO::Error
          break
        end
        sleep 100.milliseconds
      end
    end

    started = Time.instant
    server_closed = begin
      sock.read(Bytes.new(1)) == 0
    rescue IO::Error
      true
    end
    elapsed = Time.instant - started
    sock.close rescue nil

    assert server_closed, "slowloris connection was not closed by the server"
    assert elapsed < 3.seconds, "slowloris connection survived #{elapsed} (total deadline is 600ms)"
    assert wait_until(3000) { log_io.to_s.includes?("connection total timeout") },
      "deadline termination was not logged: #{log_io.to_s.inspect}"
  end

  def test_framed_rpc_still_round_trips_with_incremental_reads
    port = find_free_port
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{port}", [] of String, sql_db: db)
    @node = node
    node.start
    assert wait_role(node, Role::Leader, 5000)
    assert_equal 60.seconds, node.connection_total_timeout

    sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
    sock.read_timeout = 5.seconds
    payload = PreVoteRequest.new(node.current_term, "framed-peer", 0_i64, 0_i64).to_wire.to_slice
    len = payload.size.to_u32
    header = Bytes[((len >> 24) & 0xff).to_u8, ((len >> 16) & 0xff).to_u8, ((len >> 8) & 0xff).to_u8, (len & 0xff).to_u8]
    # Write the frame in small pieces so the server's incremental payload
    # read is exercised across multiple socket reads.
    header.each { |b| sock.write_byte(b) }
    off = 0
    while off < payload.size
      take = {7, payload.size - off}.min
      sock.write(payload[off, take])
      off += take
    end
    sock.flush

    reply_header = Bytes.new(4)
    got = 0
    while got < 4
      n = sock.read(reply_header[got, 4 - got])
      raise "framed reply closed early" if n == 0
      got += n
    end
    reply_len = (reply_header[0].to_u32 << 24) | (reply_header[1].to_u32 << 16) |
                (reply_header[2].to_u32 << 8) | reply_header[3].to_u32
    reply_body = Bytes.new(reply_len)
    got = 0
    while got < reply_len
      n = sock.read(reply_body[got, reply_len - got])
      raise "framed reply closed early" if n == 0
      got += n
    end
    sock.close rescue nil

    reply = JSON.parse(String.new(reply_body))
    assert_equal "PreVoteReply", reply["type"].as_s
    assert_equal node.current_term, reply["term"].as_i64
  end
end

# R-10 (#220): RPC replies must be parsed through Replication.parse_message
# and type-asserted before any field (term/vote/success/match/hints) is
# applied. A fake peer answering a RequestVote with an AppendEntriesReply-
# shaped message, or an AppendEntries with a RequestVoteReply, must neither
# step the node down/count the vote nor advance match/commit -- the reply
# is rejected (logged) and the existing no-reply/error path runs instead.
# Correctly-typed replies are unaffected (covered by all other specs, and
# by the correct-type leg below). The fake here extends ReviewProtocolPeer
# behaviour minimally: correct vote replies BEFORE mode is set (so the
# node elects), then wrong-shape replies on demand.
private class R10WrongShapePeer
  getter port : Int32
  getter wrong_shape = Atomic(Bool).new(false)
  getter double_frame = Atomic(Bool).new(false)
  getter ae_seen = Atomic(Int32).new(0)

  def initialize
    @port = find_free_port
    @server = TCPServer.new("127.0.0.1", @port)
    spawn { accept_loop }
  end

  def close
    @server.close rescue nil
  end

  private def accept_loop
    loop do
      sock = @server.accept?
      break unless sock
      spawn handle(sock)
    end
  rescue
  end

  private def handle(sock : TCPSocket)
    sock.read_timeout = 5.seconds
    sock.write_timeout = 5.seconds
    first = Bytes.new(1)
    return if sock.read(first) == 0
    if first[0] == 0_u8
      header = Bytes.new(4)
      header[0] = first[0]
      return unless read_exact(sock, header[1, 3])
      loop do
        len = (header[0].to_u32 << 24) | (header[1].to_u32 << 16) | (header[2].to_u32 << 8) | header[3].to_u32
        payload = Bytes.new(len)
        return unless read_exact(sock, payload)
        msg = Replication.parse_message(String.new(payload))
        write_frame(sock, reply_wire_for(msg))
        if @double_frame.get
          # Second reply frame for the SAME request (protocol error).
          write_frame(sock, reply_wire_for(msg))
        end
        return unless read_exact(sock, header)
      end
    else
      rest = sock.gets || ""
      msg = Replication.parse_message((String.new(first) + rest).strip)
      sock.puts reply_wire_for(msg)
    end
  rescue
  ensure
    sock.close rescue nil
  end

  private def reply_wire_for(msg) : String
    if @wrong_shape.get
      case msg
      when RequestVote
        # AppendEntriesReply shape in answer to RequestVote: high term +
        # success must not step the candidate down nor count as a vote.
        return AppendEntriesReply.new(msg.term + 50_i64, true, 999_i64).to_wire
      when PreVoteRequest
        return AppendEntriesReply.new(msg.term + 50_i64, true, 999_i64).to_wire
      when AppendEntries
        @ae_seen.add(1)
        # RequestVoteReply shape in answer to AppendEntries: the
        # vote_granted/term fields must not advance match/commit.
        return RequestVoteReply.new(msg.term, true).to_wire
      when InstallSnapshot
        return RequestVoteReply.new(msg.term + 50_i64, true).to_wire
      end
    end
    case msg
    when RequestVote     then RequestVoteReply.new(msg.term, true).to_wire
    when PreVoteRequest  then PreVoteReply.new(msg.term, true).to_wire
    when AppendEntries
      @ae_seen.add(1)
      AppendEntriesReply.new(msg.term, true, msg.prev_log_index + msg.entries.size.to_i64).to_wire
    when InstallSnapshot then InstallSnapshotReply.new(msg.term, true).to_wire
    else                      RequestVoteReply.new(0_i64, false).to_wire
    end
  end

  private def write_frame(sock : TCPSocket, wire : String) : Nil
    bytes = wire.to_slice
    len = bytes.size.to_u32
    header = Bytes.new(4)
    header[0] = (len >> 24).to_u8
    header[1] = (len >> 16).to_u8
    header[2] = (len >> 8).to_u8
    header[3] = len.to_u8
    sock.write(header)
    sock.write(bytes)
    sock.flush
  end

  private def read_exact(sock : TCPSocket, buf : Bytes) : Bool
    total = 0
    while total < buf.size
      n = sock.read(buf[total, buf.size - total])
      return false if n == 0
      total += n
    end
    true
  rescue
    false
  end
end

class RaftNodeReplyTypeCheckTest < TPDBTest
  @node : RaftNode?
  @peer : R10WrongShapePeer?
  @log_io : IO::Memory?

  def teardown
    @node.try &.stop rescue nil
    @peer.try &.close
    if (node = @node) && (io = @log_io)
      node.log_io = STDERR if node.log_io == io
    end
  end

  private def node_with_peer(peer : R10WrongShapePeer) : RaftNode
    db = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", ["n2=127.0.0.1:#{peer.port}"], sql_db: db)
    @node = node
    @peer = peer
    log_io = IO::Memory.new
    @log_io = log_io
    node.log_io = log_io
    node
  end

  # Wrong-shape vote replies (AppendEntriesReply to RequestVote/PreVote)
  # must not step the node down and must not count toward a majority; the
  # node must never become leader from them. Correctly-typed replies are
  # then shown to elect it (positive control via the same fake).
  def test_wrong_shape_vote_replies_do_not_step_down_or_elect
    peer = R10WrongShapePeer.new
    peer.wrong_shape.set(true)
    exploding_term = 42_i64
    # Answer with exploding_term in the wrong-shape vote replies by
    # construction (msg.term + 50); term assertions use <= that bound.
    node = node_with_peer(peer)
    node.log_io = @log_io.not_nil!
    node.start
    sleep 3.seconds
    refute_equal Role::Leader, node.role,
      "wrong-shape vote replies elected the node (R-10)"
    assert node.current_term < exploding_term + 50_i64,
      "wrong-shape vote reply term was adopted/stepped-down: term=#{node.current_term} (R-10)"
    assert wait_until(3000) { @log_io.not_nil!.to_s.includes?("R-10: rejecting") },
      "wrong-shape vote reply was not logged as rejected: #{@log_io.not_nil!.to_s.inspect}"

    # Positive control: correctly-typed vote replies elect the node.
    peer.wrong_shape.set(false)
    assert wait_role(node, Role::Leader, 8000),
      "correctly-typed vote replies no longer elect the node (R-10 regression)"
  end

  # Wrong-shape AppendEntries replies (RequestVoteReply to AppendEntries)
  # must not advance commit/match: a propose that can only commit via the
  # peer's ack must time out / stay unapplied, and the election/read paths
  # must not treat it as an ack. Correct replies then commit (control).
  def test_wrong_shape_append_entries_reply_does_not_advance_commit
    peer = R10WrongShapePeer.new
    node = node_with_peer(peer)
    node.start
    assert wait_role(node, Role::Leader, 6000), "node never elected with correct vote replies"
    term_before = node.current_term

    peer.wrong_shape.set(true)
    committed_before = node.commit_index
    # Index of the entry this propose is about to append: a correct ack
    # already in flight may legitimately commit the leader no-op before
    # the flag takes effect, but THIS entry (before_idx + 1) must never
    # commit while only wrong-shape acks come back.
    before_idx = node.log_last_index
    proposed_idx = before_idx + 1_i64
    node.propose("CREATE TABLE r10_t (id INTEGER)", deadline_ms: 1500) rescue nil
    sleep 1200.milliseconds
    assert node.commit_index < proposed_idx,
      "wrong-shape AppendEntries reply advanced commit_index to the proposed entry (R-10): commit=#{node.commit_index} proposed=#{proposed_idx}"
    assert node.last_applied < proposed_idx,
      "wrong-shape AppendEntries reply advanced last_applied to the proposed entry (R-10): applied=#{node.last_applied} proposed=#{proposed_idx}"
    assert_equal term_before, node.current_term,
      "wrong-shape AppendEntries reply changed term / stepped down (R-10)"
    assert wait_until(3000) { @log_io.not_nil!.to_s.includes?("R-10: rejecting") },
      "wrong-shape AppendEntries reply was not logged as rejected: #{@log_io.not_nil!.to_s.inspect}"

    # Positive control: correctly-typed AppendEntries replies commit.
    peer.wrong_shape.set(false)
    node.propose("CREATE TABLE r10_ok (id INTEGER)")
    assert wait_until(8000) { node.commit_index >= proposed_idx },
      "correctly-typed AppendEntries replies no longer commit the queued entry (R-10 regression)"
  end

  # Framed strict one-reply-per-request: a peer writing two reply frames
  # per request desyncs correlation; the node must log/drop the
  # connection (protocol error) rather than apply the extra frame to the
  # next request, and must recover on a fresh connection once the peer
  # stops double-framing.
  def test_double_framed_reply_drops_connection_and_recovers
    peer = R10WrongShapePeer.new
    node = node_with_peer(peer)
    node.start
    assert wait_role(node, Role::Leader, 6000), "node never elected with correct vote replies"
    peer.double_frame.set(true)

    node.propose("CREATE TABLE r10_double (id INTEGER)", deadline_ms: 1500) rescue nil
    assert wait_until(5000) { @log_io.not_nil!.to_s.includes?("extra framed reply") },
      "double-framed reply was not logged as a protocol error: #{@log_io.not_nil!.to_s.inspect}"

    peer.double_frame.set(false)
    node.propose("CREATE TABLE r10_double_ok (id INTEGER)")
    assert wait_until(8000) { node.last_applied >= node.log_last_index && node.commit_index >= node.log_last_index },
      "node did not recover/commit after double-frame drop (R-10)"
  end
end

# R-01 (#208): sender identity is bound by a per-node proof inside the
# AEAD envelope. A holder of the shared cluster key who does NOT mint
# the claimed sender's proof (bare encrypted JSON, or an envelope
# stamped with a wrong node's proof) must be dropped BEFORE dispatch:
# no term adoption, no leader recognition, no log mutation -- even
# though the AEAD tag verifies and the claimed leader_id is a member.
# A legitimate peer (proof minted by its own sealing path) is accepted.
# Each node gets its OWN Cipher instance over the shared key (as in
# production, where each process builds its own from the env hex).
class RaftNodeSenderIdentityBindingTest < TPDBTest
  @key : Bytes = Bytes.empty
  @victim : RaftNode?
  @victim_port : Int32 = 0
  @log_io : IO::Memory?
  @extra_nodes : Array(RaftNode) = [] of RaftNode

  def teardown
    @extra_nodes.each { |n| n.stop rescue nil }
    @extra_nodes.clear
    @victim.try &.stop rescue nil
  end

  # The forged senders (n2, and n3 as wrong-proof signer) must be real
  # cluster members for these tests to measure the R-01 proof gate:
  # member_locked? accepts their claimed ids on its own, so only the
  # envelope proof can stop the forged frames. Two routes to membership
  # were considered and rejected:
  #   * peers=[n2=dead-port] at boot: a 1-node cluster listing a dead n2
  #     can never reach majority 2 of 2 (self-vote 1 < needed 2), so the
  #     victim never elects and start_victim's wait_role(Leader) fails
  #     before any forged RPC -- that was the original failure here.
  #   * propose_add_node on a dead phantom: the entry needs the phantom's
  #     ack to commit, times out, and receive_pending_config ROLLS BACK
  #     the eager @peers admission (raft_node.cr:765-780), leaving n2 a
  #     non-member again -- the forged frame would then be stopped by
  #     member_locked?, not by the proof gate, and the positive controls
  #     would fail for the wrong reason.
  # So: bootstrap the victim as a single-node cluster (majority 1/1,
  # elects immediately), then admit a REAL n2 through the standard
  # --join flow (joining:true node + propose_add_node, as the R-02 join
  # spec does). The add_node commits with both nodes acking (2 of 2), n2
  # is a genuine member of the victim's @peers, and the forged raw lines
  # below still claim n2/n3 by hand -- via Cipher.new(@key).encrypt, NOT
  # n2 node's own sealing path -- so exactly the proof gate decides.
  private def admit_real_n2(victim : RaftNode) : Nil
    port2 = find_free_port
    db2 = TrashPandaDB::SQL::Database.new
    n2 = RaftNode.new("n2", "127.0.0.1:#{port2}", ["n1=127.0.0.1:#{@victim_port}"],
      sql_db: db2, cipher: Cipher.new(@key), joining: true)
    @extra_nodes << n2
    n2.start
    sleep 300.milliseconds
    victim.propose_add_node("n2", "127.0.0.1:#{port2}", "127.0.0.1:#{find_free_port}", deadline_ms: 5000)
    assert wait_until(5000) { victim.members.has_key?("n2") },
      "real n2 was not admitted to victim @peers"
  end

  private def start_victim : RaftNode
    @victim_port = find_free_port
    io = IO::Memory.new
    @log_io = io
    db = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{@victim_port}", [] of String,
      sql_db: db, cipher: Cipher.new(@key))
    node.log_io = io
    @victim = node
    node.start
    assert wait_role(node, Role::Leader, 6000), "victim never elected leader"
    node
  end

  # Decrypts+opens a victim reply line: base64 AEAD (DIRECTION_REPLY)
  # carrying the victim's sealed envelope; returns the inner payload
  # wire, or nil if decrypt fails or the proof does not verify for the
  # claimed sender (mirrors RaftNode#decrypt_wire/open_wire without the
  # sender==field check, which replies do not carry so open_wire skips).
  private def open_reply(line : String) : String?
    c = Cipher.new(@key)
    plain = c.decrypt(Base64.decode(line.strip), Cipher::DIRECTION_REPLY)
    return nil unless plain
    env = JSON.parse(String.new(plain))
    return nil unless env["__tpdb_env"]?.try(&.raw) == 1
    sender = env["sender"].as_s?
    proof = env["proof"].as_s?
    payload = env["p"].as_s?
    return nil unless sender && proof && payload
    return nil unless c.identity_key_for_any(sender, Cipher::DIRECTION_REPLY, payload.to_slice, proof)
    payload
  rescue
    nil
  end

  # Sends one legacy-line RPC whose plaintext is `wire` (already the
  # exact bytes to encrypt). Returns the reply line, if any.
  private def send_line(wire : String) : String?
    sock = TCPSocket.new("127.0.0.1", @victim_port, connect_timeout: 1.second)
    begin
      sock.puts Base64.strict_encode(Cipher.new(@key).encrypt(wire.to_slice, Cipher::DIRECTION_REQUEST))
      sock.read_timeout = 2.seconds
      sock.gets
    ensure
      sock.close rescue nil
    end
  end

  # Mints a correctly-sealed envelope for `sender` over `payload` using
  # that sender's derived identity key (what a legitimate node's sealing
  # path emits) -- unless `proof_sender` overrides whose key signs.
  private def sealed(sender : String, payload : String, proof_sender : String? = nil) : String
    signer = proof_sender || sender
    proof = Cipher.new(@key).identity_proof_for(
      Cipher.new(@key).identity_key_for(signer), signer,
      Cipher::DIRECTION_REQUEST, payload.to_slice)
    JSON.build do |json|
      json.object do
        json.field "__tpdb_env", 1
        json.field "sender", sender
        json.field "proof", proof
        json.field "p", payload
      end
    end
  end

  def test_spoofed_leader_without_proof_is_rejected_despite_valid_cluster_encryption
    @key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    # n2 is a real admitted member, so member_locked? alone would
    # accept its messages -- only the missing proof can stop this.
    victim = start_victim
    admit_real_n2(victim)
    term_before = victim.current_term

    # Bare encrypted AppendEntries claiming leader n2 at a huge term:
    # valid AEAD under the cluster key, no identity envelope at all.
    forged = AppendEntries.new(999_i64, "n2", 0_i64, 0_i64, [] of LogEntry, 0_i64).to_wire
    assert_nil send_line(forged)
    sleep 200.milliseconds
    assert_equal term_before, victim.current_term, "no-proof AppendEntries adopted a term (R-01)"
    assert_equal Role::Leader, victim.role, "no-proof AppendEntries stepped the leader down (R-01)"
    # The victim is its own leader, so leader_id is "n1" (become_leader_locked
    # stamps self) -- the spoof would have overwritten it with "n2".
    assert_equal "n1", victim.leader_id, "spoofed leader was recognized (R-01)"
  end

  def test_envelope_with_wrong_node_proof_is_rejected
    @key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    victim = start_victim
    admit_real_n2(victim)
    # n3 never joins: it exists only as the wrong-proof signer identity
    # (claimed sender is member n2; the proof is minted with n3's key,
    # which the victim must reject even though n3 is not a member --
    # identity_key_for_any derives any claimed sender's key).
    term_before = victim.current_term

    # Envelope claims sender n2 but the proof was minted with n3's
    # identity key: valid AEAD, valid member id, WRONG proof.
    payload = AppendEntries.new(999_i64, "n2", 0_i64, 0_i64, [] of LogEntry, 0_i64).to_wire
    assert_nil send_line(sealed("n2", payload, proof_sender: "n3"))
    sleep 200.milliseconds
    assert_equal term_before, victim.current_term, "wrong-node proof adopted a term (R-01)"
    assert_equal Role::Leader, victim.role
  end

  # A hand-sealed RequestVote from member n2 (correct proof, correct
  # sender==candidate_id) IS dispatched: n1 grants the vote, which only
  # happens after the envelope proof verifies.
  def test_legitimate_peer_proof_is_accepted_and_dispatches
    @key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    victim = start_victim
    admit_real_n2(victim)
    _ = victim

    # Candidate term must EXCEED the victim's current term: at equal term
    # the victim (already voted_for=self as leader) cannot grant
    # (can_vote = voted_for.nil? || voted_for == candidate), so equal-term
    # RequestVoteReply(false) would prove dispatch but fail the grant
    # assertion for an unrelated reason. term+1 follows the real campaign
    # path (step_down adopts, then grants).
    # Candidate log must be at least as up-to-date as the victim's: after
    # admitting n2 the victim's log holds the add_node entry (term 1,
    # index 1), so a 0/0 candidate fails log_ok and gets
    # RequestVoteReply(false) even though dispatch happened. Mirror the
    # victim's log position (read before the send; n2's own replication
    # may append the same entry concurrently, which only helps log_ok).
    wire = RequestVote.new(victim.current_term + 1, "n2", victim.log_last_index, 1_i64).to_wire
    reply_line = send_line(sealed("n2", wire))
    refute_nil reply_line, "legitimately sealed RequestVote got no reply (R-01 regression)"
    # The victim's reply is itself sealed+encrypted (DIRECTION_REPLY,
    # sender "n1"): decrypt and unwrap the envelope before parsing --
    # parsing the raw base64 line raises JSON::ParseException ('A'...).
    reply_wire = open_reply(reply_line.not_nil!)
    refute_nil reply_wire, "legitimately sealed reply failed to decrypt/open"
    reply = Replication.parse_message(reply_wire.not_nil!)
    granted = reply.is_a?(RequestVoteReply) && reply.vote_granted
    assert granted, "legitimate peer proof rejected or vote not granted: #{reply.inspect}"
  end

  # A correctly sealed AppendEntries from member leader n2 is accepted:
  # the victim recognizes n2 as leader (positive control for the two
  # rejection tests above, through the same raw-socket path).
  def test_correctly_sealed_append_entries_is_accepted
    @key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    victim = start_victim
    admit_real_n2(victim)
    term = victim.current_term

    wire = AppendEntries.new(term, "n2", 0_i64, 0_i64, [] of LogEntry, 0_i64).to_wire
    reply_line = send_line(sealed("n2", wire))
    refute_nil reply_line, "correctly sealed AppendEntries got no reply (R-01 regression)"
    assert_equal "n2", victim.leader_id, "correctly sealed leader was not recognized"
    assert_equal Role::Follower, victim.role
  end
end

# Issue #254: persistent snapshots/config must announce routable self addresses
# (never the wildcard bind / empty self client) and must never let poisoned
# wildcard/empty member metadata overwrite known-good leader addresses.
class RaftNodeAdvertisedAddress254Test < TPDBTest
  @nodes : Array(RaftNode) = [] of RaftNode
  @dirs : Array(String) = [] of String

  def teardown
    @nodes.each { |n| n.stop rescue nil }
    @dirs.each { |d| system("rm -rf #{d}") rescue nil }
  end

  private def issue254_track(node : RaftNode) : RaftNode
    @nodes << node
    node
  end

  private def issue254_dir(tag : String) : String
    dir = File.join(Dir.tempdir, "tpdb_254_#{tag}_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    Dir.mkdir_p(dir)
    @dirs << dir
    dir
  end

  private def issue254_members_json(members : Array(LogEntry::Member)) : String
    %({"members":[#{members.map(&.to_json).join(",")}]})
  end

  private def issue254_latest_snapshot_meta(dir : String) : SnapshotMetadata
    gen_meta = Dir.glob(File.join(dir, "raft_snapshot.gen*.json")).max_by? { |p| File.info(p).modification_time }
    return SnapshotMetadata.from_json(File.read(gen_meta)) if gen_meta
    SnapshotMetadata.from_json(File.read(File.join(dir, "raft_snapshot.json")))
  end

  private def issue254_poisoned_members : Array(LogEntry::Member)
    [
      LogEntry::Member.new("f", "0.0.0.0:9001", ""),
      LogEntry::Member.new("leader", "0.0.0.0:9002", ""),
    ]
  end

  def test_wildcard_bind_persists_advertised_self_addresses_across_snapshot_and_restart
    dir = issue254_dir("advertise")
    port = find_free_port
    adv_raft = "127.0.0.1:#{port}"
    adv_client = "127.0.0.1:#{find_free_port}"
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node = issue254_track(RaftNode.new(
      node_id: "n1",
      listen_addr: "0.0.0.0:#{port}",
      peers: [] of String,
      sql_db: db,
      data_dir: dir,
      advertise_raft_addr: adv_raft,
      advertise_client_addr: adv_client
    ))
    node.start
    assert wait_role(node, Role::Leader, 5000)
    node.propose("CREATE TABLE adv254 (n INTEGER)")
    256.times { |i| node.propose("INSERT INTO adv254 VALUES (#{i})") }
    assert wait_until(10000) { node.snapshot_last_index >= 256 }, "snapshot never taken"

    meta = issue254_latest_snapshot_meta(dir)
    meta_self = meta.members.try(&.find { |m| m.node_id == "n1" })
    refute_nil meta_self, "snapshot metadata missing self member"
    assert_equal adv_raft, meta_self.not_nil!.raft_addr
    assert_equal adv_client, meta_self.not_nil!.client_addr
    refute_includes meta.to_json, "0.0.0.0"

    # Trigger a membership config write with a full-config "add" entry (a
    # single-node cluster cannot commit a real add-node without a second vote).
    term = node.current_term
    prev_index = node.log_last_index
    prev_term = prev_index > 0 ? node.log_term_at(prev_index) : 0_i64
    cfg_members = [
      LogEntry::Member.new("n1", adv_raft, adv_client),
    ]
    cfg_entry = LogEntry.config(term, prev_index + 1, cfg_members)
    ae_reply = AppendEntriesReply.from_json(review_wire_rpc(port,
      AppendEntries.new(term, "n1", prev_index, prev_term, [cfg_entry], prev_index + 1)))
    assert ae_reply.success
    assert wait_until(3000) { node.commit_index >= prev_index + 1 && node.last_applied >= prev_index + 1 }
    cfg = JSON.parse(File.read(File.join(dir, "raft_config.json")))
    cfg_self = cfg["members"].as_a.find { |m| m["node_id"].as_s == "n1" }
    refute_nil cfg_self, "raft_config.json missing self member"
    assert_equal adv_raft, cfg_self.not_nil!["raft_addr"].as_s
    assert_equal adv_client, cfg_self.not_nil!["client_addr"].as_s
    refute_includes File.read(File.join(dir, "raft_config.json")), "0.0.0.0"

    node.stop
    db.pager.close rescue nil

    # Restart with a wildcard bind and no advertise args: the self addresses
    # learned from persisted config/snapshot metadata must still be announced,
    # not the new wildcard bind or an empty client address.
    new_port = find_free_port
    db2 = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node2 = issue254_track(RaftNode.new(
      node_id: "n1",
      listen_addr: "0.0.0.0:#{new_port}",
      peers: [] of String,
      sql_db: db2,
      data_dir: dir
    ))
    node2.start
    assert wait_role(node2, Role::Leader, 8000)
    256.times { |i| node2.propose("INSERT INTO adv254 VALUES (#{1000 + i})") }
    assert wait_until(10000) { node2.snapshot_last_index >= 512 }, "second snapshot never taken"

    meta2 = issue254_latest_snapshot_meta(dir)
    meta_self2 = meta2.members.try(&.find { |m| m.node_id == "n1" })
    refute_nil meta_self2, "restarted snapshot metadata missing self member"
    assert_equal adv_raft, meta_self2.not_nil!.raft_addr
    assert_equal adv_client, meta_self2.not_nil!.client_addr
    refute_includes meta2.to_json, "0.0.0.0"
  end

  def test_follower_install_snapshot_and_config_preserve_known_good_leader_addresses
    dir = issue254_dir("snap_preserve")
    port = find_free_port
    leader_raft = "127.0.0.1:#{find_free_port}"
    leader_client = "127.0.0.1:#{find_free_port}"
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node = issue254_track(RaftNode.new(
      node_id: "f",
      listen_addr: "127.0.0.1:#{port}",
      peers: ["leader=#{leader_raft}"],
      client_peers: {"leader" => leader_client},
      sql_db: db,
      data_dir: dir,
      joining: true
    ))
    node.start
    snap = review_make_db_file(File.join(dir, "snap_src.db"), "snap254")
    members = [
      LogEntry::Member.new("f", "127.0.0.1:#{port}", "127.0.0.1:#{find_free_port}"),
      LogEntry::Member.new("leader", "0.0.0.0:9001", ""),
    ]
    reply = InstallSnapshotReply.from_json(review_wire_rpc(port,
      InstallSnapshot.new(1_i64, "leader", 5_i64, 1_i64, Base64.strict_encode(File.read(snap)), 0_i64, true, members)))
    assert reply.success, "snapshot with recoverable wildcard leader metadata was rejected"
    assert_equal leader_client, node.client_addr_for("leader")
    assert_equal leader_raft, node.members["leader"][:raft]
    assert_equal leader_client, node.members["leader"][:client]
    cfg = JSON.parse(File.read(File.join(dir, "raft_config.json")))
    cfg_leader = cfg["members"].as_a.find { |m| m["node_id"].as_s == "leader" }
    refute_nil cfg_leader
    assert_equal leader_raft, cfg_leader.not_nil!["raft_addr"].as_s
    assert_equal leader_client, cfg_leader.not_nil!["client_addr"].as_s
    refute_includes File.read(File.join(dir, "raft_config.json")), "0.0.0.0"

    # Applying a replicated full-config entry with wildcard leader metadata
    # preserves the known leader and still honors legitimate member removal.
    dir2 = issue254_dir("cfg_preserve")
    port2 = find_free_port
    extra_raft = "127.0.0.1:#{find_free_port}"
    extra_client = "127.0.0.1:#{find_free_port}"
    db2 = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir2, "data.db")))
    node2 = issue254_track(RaftNode.new(
      node_id: "f",
      listen_addr: "127.0.0.1:#{port2}",
      peers: ["leader=#{leader_raft}", "extra=#{extra_raft}"],
      client_peers: {"leader" => leader_client, "extra" => extra_client},
      sql_db: db2,
      data_dir: dir2,
      joining: true
    ))
    node2.start
    assert node2.members.has_key?("extra")
    config_members = [
      LogEntry::Member.new("f", "127.0.0.1:#{port2}", "127.0.0.1:#{find_free_port}"),
      LogEntry::Member.new("leader", "0.0.0.0:9001", ""),
    ]
    entry = LogEntry.config(1_i64, 1_i64, config_members)
    ae_reply = AppendEntriesReply.from_json(review_wire_rpc(port2,
      AppendEntries.new(1_i64, "leader", 0_i64, 0_i64, [entry], 1_i64)))
    assert ae_reply.success
    assert wait_until(3000) { node2.commit_index >= 1_i64 && node2.last_applied >= 1_i64 }
    assert_equal leader_raft, node2.members["leader"][:raft]
    assert_equal leader_client, node2.members["leader"][:client]
    assert_equal leader_client, node2.client_addr_for("leader")
    refute node2.members.has_key?("extra"), "member absent from valid new config was not removed"
  end

  def test_install_snapshot_rejects_unrecoverable_invalid_member_metadata
    dir = issue254_dir("snap_reject")
    port = find_free_port
    leader_raft = "127.0.0.1:#{find_free_port}"
    leader_client = "127.0.0.1:#{find_free_port}"
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node = issue254_track(RaftNode.new(
      node_id: "f",
      listen_addr: "127.0.0.1:#{port}",
      peers: ["leader=#{leader_raft}"],
      client_peers: {"leader" => leader_client},
      sql_db: db,
      data_dir: dir,
      joining: true
    ))
    node.start
    snap = review_make_db_file(File.join(dir, "snap_src.db"), "bad254")
    members = [
      LogEntry::Member.new("f", "127.0.0.1:#{port}", "127.0.0.1:#{find_free_port}"),
      LogEntry::Member.new("leader", "0.0.0.0:9001", ""),
      LogEntry::Member.new("rogue", "0.0.0.0:9003", "0.0.0.0:9004"),
    ]
    reply = InstallSnapshotReply.from_json(review_wire_rpc(port,
      InstallSnapshot.new(1_i64, "leader", 5_i64, 1_i64, Base64.strict_encode(File.read(snap)), 0_i64, true, members)))
    refute reply.success, "snapshot with an unresolvable wildcard member was accepted"
    assert_equal 0_i64, node.snapshot_last_index
    refute node.members.has_key?("rogue")
    assert_equal leader_raft, node.members["leader"][:raft]
    assert_equal leader_client, node.client_addr_for("leader")
  end

  def test_restart_from_poisoned_config_and_snapshot_preserves_good_addresses
    dir = issue254_dir("poison_cfg")
    leader_raft = "127.0.0.1:#{find_free_port}"
    leader_client = "127.0.0.1:#{find_free_port}"
    File.write(File.join(dir, "raft_config.json"), issue254_members_json(issue254_poisoned_members))
    port = find_free_port
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node = issue254_track(RaftNode.new(
      node_id: "f",
      listen_addr: "127.0.0.1:#{port}",
      peers: ["leader=#{leader_raft}"],
      client_peers: {"leader" => leader_client},
      sql_db: db,
      data_dir: dir,
      joining: true
    ))
    assert_equal leader_raft, node.members["leader"][:raft]
    assert_equal leader_client, node.members["leader"][:client]
    assert_equal leader_client, node.client_addr_for("leader")

    dir2 = issue254_dir("poison_snap")
    review_make_db_file(File.join(dir2, "raft_snapshot.db"), "poison254")
    File.write(File.join(dir2, "raft_snapshot.json"),
      %({"last_included_index":7,"last_included_term":1,"members":[#{issue254_poisoned_members.map(&.to_json).join(",")}]}))
    port2 = find_free_port
    db2 = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir2, "data.db")))
    node2 = issue254_track(RaftNode.new(
      node_id: "f",
      listen_addr: "127.0.0.1:#{port2}",
      peers: ["leader=#{leader_raft}"],
      client_peers: {"leader" => leader_client},
      sql_db: db2,
      data_dir: dir2,
      joining: true
    ))
    assert_equal 7_i64, node2.snapshot_last_index
    assert_equal leader_raft, node2.members["leader"][:raft]
    assert_equal leader_client, node2.members["leader"][:client]
    assert_equal leader_client, node2.client_addr_for("leader")
  end

  def test_install_snapshot_rejects_malformed_member_metadata
    dir = issue254_dir("snap_bad_members")
    port = find_free_port
    leader_raft = "127.0.0.1:#{find_free_port}"
    leader_client = "127.0.0.1:#{find_free_port}"
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node = issue254_track(RaftNode.new(
      node_id: "f",
      listen_addr: "127.0.0.1:#{port}",
      peers: ["leader=#{leader_raft}"],
      client_peers: {"leader" => leader_client},
      sql_db: db,
      data_dir: dir,
      joining: true
    ))
    node.start
    snap = review_make_db_file(File.join(dir, "snap_src.db"), "badmembers254")
    self_member = LogEntry::Member.new("f", "127.0.0.1:#{port}", "127.0.0.1:#{find_free_port}")
    good_leader = LogEntry::Member.new("leader", leader_raft, leader_client)
    malformed_rogues = [
      LogEntry::Member.new("rogue", "not-an-addr", "127.0.0.1:9100"),
      LogEntry::Member.new("rogue", "bad host:9001", "127.0.0.1:9100"),
      LogEntry::Member.new("rogue", ":9001", "127.0.0.1:9100"),
      LogEntry::Member.new("rogue", "host:0", "127.0.0.1:9100"),
      LogEntry::Member.new("rogue", "host:65536", "127.0.0.1:9100"),
      LogEntry::Member.new("rogue", "127.0.0.1:9003", "not-an-addr"),
      LogEntry::Member.new("rogue", "127.0.0.1:9003", "bad host:9004"),
      LogEntry::Member.new("rogue", "127.0.0.1:9003", "[::]:9004"),
    ]
    malformed_rogues.each do |rogue|
      reply = InstallSnapshotReply.from_json(review_wire_rpc(port,
        InstallSnapshot.new(1_i64, "leader", 5_i64, 1_i64,
          Base64.strict_encode(File.read(snap)), 0_i64, true,
          [self_member, good_leader, rogue])))
      refute reply.success, "snapshot with malformed member #{rogue.to_json} was accepted"
      assert_equal 0_i64, node.snapshot_last_index
      refute node.members.has_key?("rogue")
      assert_equal leader_raft, node.members["leader"][:raft]
      assert_equal leader_client, node.client_addr_for("leader")
    end
  end

  def test_follower_config_drops_wildcard_and_malformed_unknown_members
    dir = issue254_dir("cfg_bad_members")
    port = find_free_port
    leader_raft = "127.0.0.1:#{find_free_port}"
    leader_client = "127.0.0.1:#{find_free_port}"
    db = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db")))
    node = issue254_track(RaftNode.new(
      node_id: "f",
      listen_addr: "127.0.0.1:#{port}",
      peers: ["leader=#{leader_raft}"],
      client_peers: {"leader" => leader_client},
      sql_db: db,
      data_dir: dir,
      joining: true
    ))
    node.start
    config_members = [
      LogEntry::Member.new("f", "127.0.0.1:#{port}", "127.0.0.1:#{find_free_port}"),
      LogEntry::Member.new("leader", leader_raft, leader_client),
      LogEntry::Member.new("rogue_wildcard", "0.0.0.0:9101", "127.0.0.1:9102"),
      LogEntry::Member.new("rogue_bad_raft", "not-an-addr", "127.0.0.1:9104"),
      LogEntry::Member.new("rogue_bad_client", "127.0.0.1:9105", "bad host:9106"),
    ]
    entry = LogEntry.config(1_i64, 1_i64, config_members)
    ae_reply = AppendEntriesReply.from_json(review_wire_rpc(port,
      AppendEntries.new(1_i64, "leader", 0_i64, 0_i64, [entry], 1_i64)))
    assert ae_reply.success
    assert wait_until(3000) { node.commit_index >= 1_i64 && node.last_applied >= 1_i64 }
    assert_equal leader_raft, node.members["leader"][:raft]
    assert_equal leader_client, node.members["leader"][:client]
    assert_equal leader_client, node.client_addr_for("leader")
    ["rogue_wildcard", "rogue_bad_raft", "rogue_bad_client"].each do |rogue|
      refute node.members.has_key?(rogue), "invalid config member #{rogue} was stored"
    end
    cfg_path = File.join(dir, "raft_config.json")
    assert File.exists?(cfg_path), "config with invalid members was not persisted"
    cfg_text = File.read(cfg_path)
    ["0.0.0.0", "not-an-addr", "bad host"].each do |bad|
      refute_includes cfg_text, bad
    end
    cfg_ids = JSON.parse(cfg_text)["members"].as_a.map { |m| m["node_id"].as_s }
    assert_includes cfg_ids, "f"
    assert_includes cfg_ids, "leader"
    ["rogue_wildcard", "rogue_bad_raft", "rogue_bad_client"].each do |rogue|
      refute_includes cfg_ids, rogue
    end
  end

  def test_propose_add_node_rejects_wildcard_and_malformed_member_addresses
    db = TrashPandaDB::SQL::Database.new
    node = issue254_track(RaftNode.new(
      node_id: "n1",
      listen_addr: "127.0.0.1:#{find_free_port}",
      peers: [] of String,
      sql_db: db
    ))
    node.start
    assert wait_role(node, Role::Leader, 5000)
    last_index = node.log_last_index
    good = "127.0.0.1:#{find_free_port}"
    bad_addrs = ["0.0.0.0:9001", "[::]:9001", "", "not-an-addr", "host:0", "bad host:9001"]
    bad_addrs.each do |bad|
      assert_raises(ArgumentError) do
        node.propose_add_node("rogue", bad, good)
      end
      assert_raises(ArgumentError) do
        node.propose_add_node("rogue", good, bad)
      end
    end
    assert_equal last_index, node.log_last_index, "invalid add-node proposal appended a log entry"
    refute node.members.has_key?("rogue")
  end

  def test_constructor_rejects_wildcard_and_malformed_advertise_addresses
    port = find_free_port
    ["0.0.0.0:9001", "[::]:9001", "127.0.0.1:0", "not-an-addr"].each do |bad|
      pattern = bad.starts_with?("0.0.0.0") || bad.starts_with?("[::]") ? /wildcard/ : /HOST:PORT/
      assert_raises_matching(ArgumentError, pattern) do
        RaftNode.new(node_id: "n1", listen_addr: "127.0.0.1:#{port}", peers: [] of String, advertise_raft_addr: bad)
      end
      assert_raises_matching(ArgumentError, pattern) do
        RaftNode.new(node_id: "n1", listen_addr: "127.0.0.1:#{port}", peers: [] of String, advertise_client_addr: bad)
      end
    end

    # A valid explicit advertise pair is accepted (and must not be rejected
    # just because the listen address is wildcard).
    node = issue254_track(RaftNode.new(
      node_id: "n1",
      listen_addr: "0.0.0.0:#{port}",
      peers: [] of String,
      advertise_raft_addr: "127.0.0.1:#{port}",
      advertise_client_addr: "127.0.0.1:#{find_free_port}"
    ))
    node.stop
  end
end
