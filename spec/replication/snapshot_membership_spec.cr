ENV["CRYSTAL_SPEC_CONTEXT"] = "1"
require "../spec_helper"
require "../../src/trashpandadb"

include TrashPandaDB::Replication

# Issue #254 regression: a file-backed 3-node cluster with wildcard bind
# addresses must persist routable advertised member addresses through
# snapshots, snapshot install, and restart so follower forwarding keeps
# working instead of routing to 0.0.0.0 or an empty client address.
private class SnapshotMembershipBundle
  getter node : RaftNode
  getter db : TrashPandaDB::SQL::Database
  getter dir : String
  getter raft_port : Int32
  getter client_port : Int32
  getter client_server : TCPServer

  def initialize(@node, @db, @dir, @raft_port, @client_port, @client_server)
  end
end

class SnapshotMembershipIntegration254Test < TPDBTest
  @nodes : Array(RaftNode) = [] of RaftNode
  @dbs : Array(TrashPandaDB::SQL::Database) = [] of TrashPandaDB::SQL::Database
  @servers : Array(TCPServer) = [] of TCPServer
  @dirs : Array(String) = [] of String

  def setup
    ENV.delete("TPDB_CLIENT_TOKEN")
    ENV.delete("TPDB_CLIENT_TOKEN_READONLY")
    @nodes = [] of RaftNode
    @dbs = [] of TrashPandaDB::SQL::Database
    @servers = [] of TCPServer
    @dirs = [] of String
  end

  def teardown
    @servers.each { |s| s.close rescue nil }
    @nodes.each { |n| n.stop rescue nil }
    @dbs.each { |db| db.pager.close rescue nil }
    @dirs.each { |d| system("rm -rf #{d}") rescue nil }
    ENV.delete("TPDB_CLIENT_TOKEN")
    ENV.delete("TPDB_CLIENT_TOKEN_READONLY")
  end

  private def snapshot_membership_free_port : Int32
    server = TCPServer.new("0.0.0.0", 0)
    port = server.local_address.port
    server.close
    port
  end

  private def snapshot_membership_dir(tag : String) : String
    dir = File.join(Dir.tempdir, "tpdb_snap254_#{tag}_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    Dir.mkdir_p(dir)
    @dirs << dir
    dir
  end

  private def snapshot_membership_wait_until(timeout_ms : Int32, &block : -> Bool) : Bool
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

  private def snapshot_membership_wait_leader(bundles : Array(SnapshotMembershipBundle), timeout_ms : Int32 = 15000) : SnapshotMembershipBundle?
    deadline = Time.instant + timeout_ms.milliseconds
    while Time.instant < deadline
      leader = bundles.find { |b| b.node.role == Role::Leader }
      if leader
        others = bundles.reject { |b| b.node.node_id == leader.node.node_id }
        if others.all? { |b| b.node.role == Role::Follower && b.node.leader_id == leader.node.node_id }
          return leader
        end
      end
      sleep 50.milliseconds
    end
    nil
  end

  private def snapshot_membership_create_node(
    id : String,
    raft_port : Int32,
    client_port : Int32,
    peers : Array(String),
    client_peers : Hash(String, String),
    dir : String
  ) : SnapshotMembershipBundle
    db = TrashPandaDB::SQL::Database.new(
      TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db"))
    )
    node = RaftNode.new(
      node_id: id,
      listen_addr: "0.0.0.0:#{raft_port}",
      peers: peers,
      client_peers: client_peers,
      sql_db: db,
      data_dir: dir,
      advertise_raft_addr: "127.0.0.1:#{raft_port}",
      advertise_client_addr: "127.0.0.1:#{client_port}"
    )
    server = TCPServer.new("0.0.0.0", client_port)
    @dbs << db
    @nodes << node
    @servers << server
    spawn do
      loop do
        sock = server.accept? || break
        spawn RaftNodeServer.handle_client(sock, node, db)
      end
    end
    node.start
    SnapshotMembershipBundle.new(node, db, dir, raft_port, client_port, server)
  end

  private def snapshot_membership_stop_node(bundle : SnapshotMembershipBundle) : Nil
    bundle.client_server.close rescue nil
    bundle.node.stop rescue nil
    bundle.db.pager.close rescue nil
  end

  private def snapshot_membership_snapshot_meta(dir : String) : SnapshotMetadata
    pointer_path = File.join(dir, "raft_snapshot.pointer.json")
    if File.exists?(pointer_path)
      pointer = JSON.parse(File.read(pointer_path))
      gen = pointer["generation"].as_i64
      meta_path = File.join(dir, "raft_snapshot.gen#{gen}.json")
      return SnapshotMetadata.from_json(File.read(meta_path)) if File.exists?(meta_path)
    end
    SnapshotMetadata.from_json(File.read(File.join(dir, "raft_snapshot.json")))
  end

  private def snapshot_membership_request(port : Int32, action : String, sql : String) : JSON::Any
    payload = JSON.build do |j|
      j.object do
        j.field "action", action
        j.field "sql", sql
      end
    end
    sock : TCPSocket? = nil
    begin
      s = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
      sock = s
      s.read_timeout = 20.seconds
      s.puts(payload)
      line = s.gets || ""
      line.empty? ? JSON.parse(%({"ok":false,"error":"no reply"})) : JSON.parse(line)
    rescue ex
      JSON.parse({"ok" => false, "error" => ex.message || ex.class.name}.to_json)
    ensure
      sock.try &.close rescue nil
    end
  end

  private def snapshot_membership_assert_routable_members(
    members : Array(LogEntry::Member),
    expected : Hash(String, Tuple(String, String))
  ) : Nil
    assert_equal expected.size, members.size
    members.each do |member|
      raft, client = expected[member.node_id]
      assert_equal raft, member.raft_addr, "unexpected raft_addr for #{member.node_id}"
      assert_equal client, member.client_addr, "unexpected client_addr for #{member.node_id}"
      refute_includes member.raft_addr, "0.0.0.0"
      refute_includes member.raft_addr, "[::]"
      refute_includes member.client_addr, "0.0.0.0"
      refute member.client_addr.empty?, "client_addr for #{member.node_id} became empty"
    end
  end

  def test_three_node_snapshot_round_trip_preserves_routable_membership_and_forwarding
    ids = ["n1", "n2", "n3"]
    raft_ports = ids.to_h { |id| {id, snapshot_membership_free_port} }
    client_ports = ids.to_h { |id| {id, snapshot_membership_free_port} }
    expected = ids.to_h do |id|
      {id, {"127.0.0.1:#{raft_ports[id]}", "127.0.0.1:#{client_ports[id]}"}}
    end

    bundles = ids.map do |id|
      peers = ids.reject { |other| other == id }.map { |other| "#{other}=127.0.0.1:#{raft_ports[other]}" }
      client_peers = ids.reject { |other| other == id }.to_h do |other|
        {other, "127.0.0.1:#{client_ports[other]}"}
      end
      snapshot_membership_create_node(id, raft_ports[id], client_ports[id], peers, client_peers,
        snapshot_membership_dir(id))
    end

    leader = snapshot_membership_wait_leader(bundles)
    refute_nil leader, "3-node cluster never elected a stable leader"
    leader = leader.not_nil!
    followers = bundles.reject { |b| b.node.node_id == leader.node.node_id }

    # Take one follower down before the writes so the leader compacts its log
    # past SNAPSHOT_INTERVAL and must transfer the snapshot on rejoin.
    lagging = followers.first
    snapshot_membership_stop_node(lagging)
    remaining_leader = snapshot_membership_wait_until(3000) do
      leader.node.role == Role::Leader
    end
    assert remaining_leader, "leader stepped down after stopping one follower"

    leader.node.propose("CREATE TABLE snap254 (id INTEGER PRIMARY KEY, v TEXT)")
    # Pipeline the writes so replication batches them into a handful of RPCs
    # instead of paying a full round trip per entry; sequential writes need
    # ~30s to cross SNAPSHOT_INTERVAL on loopback.
    write_done = Channel(Exception?).new(300)
    300.times do |i|
      spawn do
        begin
          leader.node.propose("INSERT INTO snap254 VALUES (#{i}, 'value-#{i}')")
          write_done.send(nil)
        rescue ex
          write_done.send(ex)
        end
      end
    end
    300.times do
      if err = write_done.receive
        raise err
      end
    end

    leader_snapshotted = snapshot_membership_wait_until(15000) do
      leader.node.snapshot_last_index >= 256 && leader.node.has_snapshot_file
    end
    assert leader_snapshotted, "leader never wrote a file-backed snapshot (last=#{leader.node.snapshot_last_index})"

    leader_meta = snapshot_membership_snapshot_meta(leader.dir)
    assert leader_meta.last_included_index >= 256
    refute_nil leader_meta.members, "leader snapshot metadata has no membership"
    snapshot_membership_assert_routable_members(leader_meta.members.not_nil!, expected)
    refute_includes leader_meta.to_json, "0.0.0.0"
    refute_includes leader.node.members.values.map { |m| "#{m[:raft]}|#{m[:client]}" }.join(" "), "0.0.0.0"

    # Rejoin the lagging follower: the leader has truncated its log, so the
    # follower must receive and install the snapshot over Raft.
    rejoined = snapshot_membership_create_node(lagging.node.node_id, lagging.raft_port,
      lagging.client_port,
      ids.reject { |other| other == lagging.node.node_id }.map { |other| "#{other}=127.0.0.1:#{raft_ports[other]}" },
      ids.reject { |other| other == lagging.node.node_id }.to_h { |other| {other, "127.0.0.1:#{client_ports[other]}"} },
      lagging.dir)

    installed = snapshot_membership_wait_until(20000) do
      rejoined.node.snapshot_last_index >= 256 && rejoined.node.has_snapshot_file
    end
    assert installed, "follower never installed snapshot (last=#{rejoined.node.snapshot_last_index})"
    assert snapshot_membership_wait_until(10000) {
      rejoined.node.role == Role::Follower && rejoined.node.leader_id == leader.node.node_id
    }, "rejoined follower did not learn leader #{leader.node.node_id}"

    leader_id = leader.node.node_id
    assert_equal expected[leader_id][0], rejoined.node.members[leader_id][:raft]
    assert_equal expected[leader_id][1], rejoined.node.members[leader_id][:client]
    assert_equal expected[leader_id][1], rejoined.node.client_addr_for(leader_id)
    rejoined.node.members.each do |id, addrs|
      assert_equal expected[id][0], addrs[:raft]
      assert_equal expected[id][1], addrs[:client]
      refute_includes addrs[:raft], "0.0.0.0"
      refute addrs[:client].empty?
    end

    installed_meta = snapshot_membership_snapshot_meta(rejoined.dir)
    refute_nil installed_meta.members, "installed snapshot metadata has no membership"
    snapshot_membership_assert_routable_members(installed_meta.members.not_nil!, expected)
    refute_includes installed_meta.to_json, "0.0.0.0"

    cfg_path = File.join(rejoined.dir, "raft_config.json")
    assert File.exists?(cfg_path), "snapshot install did not persist raft_config.json"
    cfg_text = File.read(cfg_path)
    refute_includes cfg_text, "0.0.0.0"
    cfg = JSON.parse(cfg_text)
    cfg_members = cfg["members"].as_a
    assert_equal 3, cfg_members.size
    cfg_members.each do |m|
      id = m["node_id"].as_s
      assert_equal expected[id][0], m["raft_addr"].as_s
      assert_equal expected[id][1], m["client_addr"].as_s
    end

    # Follower forwarding must use the round-tripped routable leader client
    # address both for writes and linearizable reads.
    propose_reply = snapshot_membership_request(rejoined.client_port, "propose",
      "INSERT INTO snap254 VALUES (1001, 'after-install')")
    assert_equal true, propose_reply["ok"]?.try(&.as_bool?), "forwarded write after install failed: #{propose_reply.to_json}"
    query_reply = snapshot_membership_request(rejoined.client_port, "query",
      "SELECT v FROM snap254 WHERE id = 1001")
    assert_equal true, query_reply["ok"]?.try(&.as_bool?), "forwarded query after install failed: #{query_reply.to_json}"
    assert_equal "after-install", query_reply["rows"].as_a.first.as_a.first.as_s

    # Restart the follower from disk: its snapshot/config membership must be
    # loaded without network help and keep the leader forwarding target.
    snapshot_membership_stop_node(rejoined)
    restarted = snapshot_membership_create_node(lagging.node.node_id, lagging.raft_port,
      lagging.client_port,
      ids.reject { |other| other == lagging.node.node_id }.map { |other| "#{other}=127.0.0.1:#{raft_ports[other]}" },
      ids.reject { |other| other == lagging.node.node_id }.to_h { |other| {other, "127.0.0.1:#{client_ports[other]}"} },
      lagging.dir)

    assert restarted.node.snapshot_last_index >= 256, "restarted follower did not load snapshot"
    assert restarted.node.has_snapshot_file
    assert_equal expected[leader_id][0], restarted.node.members[leader_id][:raft]
    assert_equal expected[leader_id][1], restarted.node.members[leader_id][:client]
    assert_equal expected[leader_id][1], restarted.node.client_addr_for(leader_id)
    restarted.node.members.each do |id, addrs|
      assert_equal expected[id][0], addrs[:raft]
      assert_equal expected[id][1], addrs[:client]
      refute_includes addrs[:raft], "0.0.0.0"
      refute addrs[:client].empty?
    end

    assert snapshot_membership_wait_until(10000) {
      restarted.node.role == Role::Follower && restarted.node.leader_id == leader_id
    }, "restarted follower did not learn leader #{leader_id}"

    propose_reply2 = snapshot_membership_request(restarted.client_port, "propose",
      "INSERT INTO snap254 VALUES (1002, 'after-restart')")
    assert_equal true, propose_reply2["ok"]?.try(&.as_bool?), "forwarded write after restart failed: #{propose_reply2.to_json}"
    query_reply2 = snapshot_membership_request(restarted.client_port, "query",
      "SELECT v FROM snap254 WHERE id = 1002")
    assert_equal true, query_reply2["ok"]?.try(&.as_bool?), "forwarded query after restart failed: #{query_reply2.to_json}"
    assert_equal "after-restart", query_reply2["rows"].as_a.first.as_a.first.as_s
  end
end
