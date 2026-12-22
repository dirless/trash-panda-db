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

class RaftNodeSingleNodeNoPeersTest < TPDBTest
  def test_immediately_becomes_leader_with_no_peers
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    node.start
    assert wait_role(node, Role::Leader, 5000)
    node.stop
  end

  def test_can_propose_a_write_and_query_the_result
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
    node.start
    assert wait_role(node, Role::Leader, 5000)

    node.propose("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)")
    node.propose("INSERT INTO items VALUES (1, 'trash panda')")

    result = node.query("SELECT name FROM items WHERE id = 1")
    assert_equal "trash panda", result.rows.first.first

    node.stop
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
  def test_inlines_all_sql_value_types_into_sql_text
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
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
end

class RaftNodeMultipleSequentialProposalsTest < TPDBTest
  def test_commits_all_proposals_in_order
    db   = TrashPandaDB::SQL::Database.new
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db)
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
  def test_proposing_vacuum_on_a_file_backed_single_node_cluster_shrinks_the_file_and_keeps_data_queryable
    dd = "/tmp/raft_vacuum_#{Process.pid}"
    system("rm -rf #{dd}") rescue nil
    Dir.mkdir_p(dd)
    db_path = File.join(dd, "data.db")

    db   = TrashPandaDB::SQL::Database.new(TrashPandaDB::Storage::Pager.new(db_path))
    node = RaftNode.new("n1", "127.0.0.1:#{find_free_port}", [] of String, sql_db: db, data_dir: dd)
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
  def teardown
    tmp_dirs.each { |d| system("rm -rf #{d}") rescue nil }
  end

  private def tmp_dirs : Array(String?)
    ["/tmp/raft_n1_#{Process.pid}", "/tmp/raft_n2_#{Process.pid}", "/tmp/raft_n3_#{Process.pid}"] of String?
  end

  def test_elects_exactly_one_leader
    setups = build_cluster(3, [nil, nil, nil])
    setups.each { |s| s.node.start }

    leader_setup = wait_for_leader(setups, 6000)
    refute_nil leader_setup

    leaders = setups.count { |s| s.node.role == Role::Leader }
    assert_equal 1, leaders

    setups.each { |s| s.node.stop }
  end

  def test_replicates_a_write_to_all_nodes
    setups = build_cluster(3, [nil, nil, nil])
    setups.each { |s| s.node.start }

    leader_setup = wait_for_leader(setups, 6000)
    refute_nil leader_setup
    leader = leader_setup.not_nil!.node

    leader.propose("CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT)")
    leader.propose("INSERT INTO kv VALUES ('hello', 'world')")

    # Give followers time to apply
    sleep 200.milliseconds

    setups.each do |s|
      result = s.db.execute("SELECT v FROM kv WHERE k = 'hello'", [] of TrashPandaDB::SQL::Value)
      rows = result.as(TrashPandaDB::SQL::QueryResult).rows
      assert_equal "world", rows.first.first
    end

    setups.each { |s| s.node.stop }
  end

  def test_leader_steps_down_when_it_receives_a_higher_term_requestvote
    setups = build_cluster(3, [nil, nil, nil])
    setups.each { |s| s.node.start }

    leader_setup = wait_for_leader(setups, 6000)
    refute_nil leader_setup
    leader = leader_setup.not_nil!.node
    leader_port = leader_setup.not_nil!.port

    old_term = leader.current_term

    # Send a RequestVote with a higher term directly to the leader's TCP port.
    high_term = old_term + 10
    msg = RequestVote.new(high_term, "fake-candidate", 0_i64, 0_i64).to_wire
    sock = TCPSocket.new("127.0.0.1", leader_port, connect_timeout: 1.second)
    sock.puts(msg)
    sock.gets  # read reply (we don't care about its content)
    sock.close

    # Leader should have stepped down to Follower with updated term.
    sleep 100.milliseconds
    assert_equal Role::Follower, leader.role
    assert_equal high_term, leader.current_term

    setups.each { |s| s.node.stop }
  end

  def test_slow_follower_catches_up_after_lag
    setups = build_cluster(3, [nil, nil, nil])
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
    sleep 200.milliseconds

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
    new_node.start
    sleep 600.milliseconds  # wait for heartbeats to replicate all entries

    r = new_db.execute("SELECT COUNT(*) FROM catchup", [] of TrashPandaDB::SQL::Value)
    count = r.as(TrashPandaDB::SQL::QueryResult).rows.first.first
    assert_equal 5_i64, count

    setups.each { |s| s.node.stop rescue nil }
    new_node.stop
  end

  def test_persists_state_and_recovers_after_restart
    dirs = tmp_dirs
    setups = build_cluster(3, dirs)
    setups.each { |s| s.node.start }

    leader_setup = wait_for_leader(setups, 6000)
    refute_nil leader_setup
    leader = leader_setup.not_nil!.node

    leader.propose("CREATE TABLE persist_test (id INTEGER PRIMARY KEY, val TEXT)")
    leader.propose("INSERT INTO persist_test VALUES (1, 'survived')")

    sleep 200.milliseconds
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

    setups2.each { |s| s.node.start }
    refute_nil wait_for_leader(setups2, 6000)

    # Reapply committed log entries to the new DBs via the new leader
    leader2 = setups2.find { |s| s.node.role == Role::Leader }.not_nil!.node
    sleep 300.milliseconds

    setups2.each do |s|
      result = s.db.execute("SELECT val FROM persist_test WHERE id = 1", [] of TrashPandaDB::SQL::Value)
      rows = result.as(TrashPandaDB::SQL::QueryResult).rows
      assert_equal "survived", rows.first.first
    end

    setups2.each { |s| s.node.stop }
  end
end

class RaftNodeClusterMembershipChangesTest < TPDBTest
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
    node1.start
    assert wait_role(node1, Role::Leader, 5000)

    node1.propose("CREATE TABLE t (id INTEGER)")
    node1.propose("INSERT INTO t VALUES (1)")

    # Start n2 with n1 as a peer (joining mode suppresses elections).
    db2   = TrashPandaDB::SQL::Database.new
    port2 = find_free_port
    node2 = RaftNode.new(
      node_id:     "n2",
      listen_addr: "127.0.0.1:#{port2}",
      peers:       ["n1=127.0.0.1:#{port1}"],
      sql_db:      db2,
      joining:     true
    )
    node2.start

    # Leader admits n2.
    node1.propose_add_node("n2", "127.0.0.1:#{port2}", "127.0.0.1:9998")

    # n2 is now a full member — allow it to participate in elections.
    node2.finish_joining

    # Give n2 time to catch up via heartbeats.
    sleep 300.milliseconds

    result = db2.execute("SELECT id FROM t", [] of TrashPandaDB::SQL::Value)
    rows = result.as(TrashPandaDB::SQL::QueryResult).rows
    assert_equal 1_i64, rows.first.first

    assert node1.members.has_key?("n2")

    node1.stop
    node2.stop
  end
end

class RaftNodeEncryptedClusterChaCha20Poly1305Test < TPDBTest
  def test_proposes_and_queries_across_all_nodes_with_a_shared_key
    key = Random::Secure.random_bytes(Cipher::KEY_SIZE)
    cipher = Cipher.new(key)
    nodes = build_cluster(3, [nil, nil, nil], cipher)
    nodes.each(&.node.start)

    leader_setup = wait_for_leader(nodes)
    refute_nil leader_setup
    leader = leader_setup.not_nil!.node

    leader.propose("CREATE TABLE enc_test (id INTEGER PRIMARY KEY, val TEXT)")
    leader.propose("INSERT INTO enc_test VALUES (1, 'hello')")
    leader.propose("INSERT INTO enc_test VALUES (2, 'world')")

    sleep 150.milliseconds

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
