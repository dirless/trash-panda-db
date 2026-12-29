ENV["CRYSTAL_SPEC_CONTEXT"] = "1"
require "./spec_helper"
require "./client_api_auth_spec"
require "../src/trashpandadb"

# Covers the client-plane handlers in src/trashpandadb.cr (RaftNodeServer):
# propose/query/local_query/status/metrics/join over real TCP connections,
# plus the check_snapshot.cr debug utility. The auth/token gate and join
# input validation live in client_api_auth_spec.cr; this file reuses its
# with_client_api / client_api_request helpers.

module ClientApiHandlersHelpers
  def client_api_handlers_free_port : Int32
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    server.close
    port
  end

  def client_api_handlers_tmp_dir : String
    dir = File.join(Dir.tempdir, "tpdb_client_api_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    Dir.mkdir_p(dir)
    dir
  end

  def client_api_handlers_wait_leader(node : TrashPandaDB::Replication::RaftNode, timeout_ms : Int32 = 6000) : Bool
    deadline = Time.instant + timeout_ms.milliseconds
    while Time.instant < deadline
      return true if node.role == TrashPandaDB::Replication::Role::Leader
      sleep 50.milliseconds
    end
    false
  end

  # Sends one line and returns the single reply line ("" when the peer hung up).
  def client_api_handlers_raw(port : Int32, payload : String) : String
    sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
    sock.read_timeout = 20.seconds
    sock.puts(payload)
    reply = sock.gets || ""
    sock.close
    reply
  end

  def client_api_handlers_request2(port : Int32, action : String,
                                   fields : Hash(String, String) = Hash(String, String).new) : JSON::Any
    payload = JSON.build do |j|
      j.object do
        j.field "action", action
        fields.each { |k, v| j.field k, v }
      end
    end
    JSON.parse(client_api_handlers_raw(port, payload))
  end

  # Runs a RaftNode plus a client-port accept loop wired to RaftNodeServer.handle_client.
  def client_api_handlers_with(& : TrashPandaDB::Replication::RaftNode, Int32 ->)
    previous = ENV["TPDB_CLIENT_TOKEN"]?
    ENV.delete("TPDB_CLIENT_TOKEN")

    data_dir = client_api_handlers_tmp_dir
    db = TrashPandaDB::SQL::Database.new(
      TrashPandaDB::Storage::Pager.new(File.join(data_dir, "data.db"))
    )
    node = TrashPandaDB::Replication::RaftNode.new(
      node_id: "n1",
      listen_addr: "127.0.0.1:#{client_api_handlers_free_port}",
      peers: [] of String,
      client_peers: Hash(String, String).new,
      sql_db: db,
      data_dir: data_dir
    )
    client_server = TCPServer.new("127.0.0.1", 0)
    begin
      spawn do
        loop do
          sock = client_server.accept? || break
          spawn RaftNodeServer.handle_client(sock, node, db)
        end
      end
      node.start
      yield node, client_server.local_address.port
    ensure
      client_server.close rescue nil
      node.stop rescue nil
      Dir.glob("#{data_dir}/*").each { |f| File.delete(f) rescue nil }
      Dir.delete(data_dir) rescue nil
      if previous
        ENV["TPDB_CLIENT_TOKEN"] = previous
      else
        ENV.delete("TPDB_CLIENT_TOKEN")
      end
    end
  end

  # Builds a propose/query payload with a JSON params array, e.g.
  # params_json = "[7, \"seven\", null]".
  def client_api_handlers_params_payload(action : String, sql : String, params_json : String) : String
    %({"action":#{action.to_json},"sql":#{sql.to_json},"params":#{params_json}})
  end
end

# check_snapshot is exercised by spawning `crystal run src/check_snapshot.cr`.
module CheckSnapshotHelpers
  def check_snapshot_run(dir : String?) : {Bool, String}
    script = File.expand_path("../src/check_snapshot.cr", __DIR__)
    output = IO::Memory.new
    status = Process.run("crystal", ["run", script, "--"] + (dir ? [dir] : [] of String),
      output: output, error: output)
    {status.success?, output.to_s}
  end
end

class ClientApiQueryHandlersTest < TPDBTest
  include ClientApiHandlersHelpers
  def setup
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  def teardown
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  def test_propose_then_query_round_trip_with_params
    client_api_handlers_with do |node, port|
      assert client_api_handlers_wait_leader(node)
      reply = client_api_handlers_request2(port, "propose",
        {"sql" => "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"})
      assert_equal true, reply["ok"].as_bool

      reply = JSON.parse(client_api_handlers_raw(port,
        client_api_handlers_params_payload("propose", "INSERT INTO t VALUES (?, ?)", %([7, "seven"]))))
      assert_equal true, reply["ok"].as_bool
      assert_equal 1_i64, reply["rows_affected"].as_i64

      reply = JSON.parse(client_api_handlers_raw(port,
        client_api_handlers_params_payload("propose", "INSERT INTO t VALUES (?, ?)", "[8, null]")))
      assert_equal true, reply["ok"].as_bool

      reply = JSON.parse(client_api_handlers_raw(port,
        client_api_handlers_params_payload("query", "SELECT v FROM t WHERE id = ?", "[7]")))
      assert_equal true, reply["ok"].as_bool
      assert_equal ["v"], reply["cols"].as_a.map(&.as_s)
      assert_equal "seven", reply["rows"].as_a.first.as_a.first.as_s

      reply = JSON.parse(client_api_handlers_raw(port,
        client_api_handlers_params_payload("query", "SELECT v FROM t WHERE id = ?", "[8]")))
      assert reply["rows"].as_a.first.as_a.first.raw.nil?
    end
  end

  def test_query_serializes_each_sql_value_type
    client_api_handlers_with do |node, port|
      assert client_api_handlers_wait_leader(node)
      client_api_handlers_request2(port, "propose",
        {"sql" => "CREATE TABLE vals (id INTEGER PRIMARY KEY, b BLOB, f REAL, v TEXT)"})
      client_api_handlers_request2(port, "propose",
        {"sql" => "INSERT INTO vals VALUES (1, X'DEADBEEF', 1.5, 'x')"})
      client_api_handlers_request2(port, "propose",
        {"sql" => "INSERT INTO vals VALUES (2, NULL, NULL, NULL)"})

      reply = client_api_handlers_request2(port, "query",
        {"sql" => "SELECT b, f, v FROM vals ORDER BY id"})
      assert_equal true, reply["ok"].as_bool
      rows = reply["rows"].as_a
      assert_equal "blob", rows[0].as_a[0]["type"].as_s
      assert_equal "deadbeef", rows[0].as_a[0]["hex"].as_s.downcase
      assert_in_delta 1.5, rows[0].as_a[1].as_f, 0.0001
      assert_equal "x", rows[0].as_a[2].as_s
      assert rows[1].as_a.all? { |v| v.raw.nil? }
    end
  end

  def test_local_query_reads_locally_without_raft
    client_api_handlers_with do |node, port|
      assert client_api_handlers_wait_leader(node)
      client_api_handlers_request2(port, "propose",
        {"sql" => "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"})
      client_api_handlers_request2(port, "propose",
        {"sql" => "INSERT INTO t VALUES (1, 'local')"})

      reply = client_api_handlers_request2(port, "local_query",
        {"sql" => "SELECT v FROM t WHERE id = 1"})
      assert_equal true, reply["ok"].as_bool
      assert_equal "local", reply["rows"].as_a.first.as_a.first.as_s

      reply = client_api_handlers_request2(port, "local_query",
        {"sql" => "INSERT INTO t VALUES (2, 'nope')"})
      assert_equal false, reply["ok"].as_bool
      refute_empty reply["error"].as_s
      count = client_api_handlers_request2(port, "local_query",
        {"sql" => "SELECT COUNT(*) FROM t"})
      assert_equal 1_i64, count["rows"].as_a.first.as_a.first.as_i64
    end
  end

  def test_status_reports_node_topology
    client_api_handlers_with do |node, port|
      assert client_api_handlers_wait_leader(node)
      reply = client_api_handlers_request2(port, "status")
      assert_equal true, reply["ok"].as_bool
      assert_equal "Leader", reply["role"].as_s
      assert_equal "n1", reply["node_id"].as_s
      assert_equal "n1", reply["leader_id"].as_s
      assert reply["term"].as_i64 >= 1_i64
      assert reply["commit_index"].as_i64 >= 0_i64
      assert reply["last_applied"].as_i64 >= 0_i64
      assert reply["log_last_index"].as_i64 >= reply["commit_index"].as_i64
      assert reply["log_base_index"].as_i64 >= 0_i64
      assert reply["snapshot_last_index"].as_i64 >= 0_i64
      assert [true, false].includes?(reply["has_snapshot_file"].as_bool)
      assert reply["heartbeat_ms"].as_i64 >= 0_i64
      assert reply["peers"].as_h.is_a?(Hash(String, JSON::Any))
      assert reply["members"].as_h.is_a?(Hash(String, JSON::Any))
    end
  end

  def test_metrics_reports_counters
    client_api_handlers_with do |node, port|
      assert client_api_handlers_wait_leader(node)
      client_api_handlers_request2(port, "propose", {"sql" => "CREATE TABLE t (id INTEGER)"})
      client_api_handlers_request2(port, "propose", {"sql" => "INSERT INTO t VALUES (1)"})
      client_api_handlers_request2(port, "query", {"sql" => "SELECT COUNT(*) FROM t"})

      reply = JSON.parse(client_api_handlers_raw(port, %({"action":"metrics"})))
      assert reply["queries_total"].as_i64 >= 1_i64
      assert reply["writes_total"].as_i64 >= 1_i64
      assert reply["slow_queries_total"].as_i64 >= 0_i64
      assert_equal "Leader", reply["role"].as_s
      assert reply["term"].as_i64 >= 1_i64
      assert reply["peers"].as_h.is_a?(Hash(String, JSON::Any))
    end
  end

  def test_unknown_action_and_malformed_json_are_error_replies
    client_api_handlers_with do |node, port|
      assert client_api_handlers_wait_leader(node)

      reply = client_api_handlers_request2(port, "bogus")
      assert_equal false, reply["ok"].as_bool
      assert_match /unknown action/, reply["error"].as_s

      reply = JSON.parse(client_api_handlers_raw(port, "this is not json"))
      assert_equal false, reply["ok"].as_bool
      refute_empty reply["error"].as_s

      reply = JSON.parse(client_api_handlers_raw(port, ""))
      assert_equal false, reply["ok"].as_bool
    end
  end

  def test_error_messages_with_quotes_newlines_and_backslashes_are_valid_json
    # Error messages carrying JSON-special characters must round-trip as
    # valid JSON: a value interpolated raw inside "..." (the old hand-built
    # replies) breaks as soon as the message contains a quote, a newline, or
    # a backslash. Each of these requests puts one such character into the
    # error text the client API builds.
    client_api_handlers_with do |node, port|
      assert client_api_handlers_wait_leader(node)

      # Unknown action: the action string is echoed into the error reply.
      reply = client_api_handlers_request2(port, %(bad"action\\x\ny))
      assert_equal false, reply["ok"].as_bool
      assert_includes reply["error"].as_s, %(bad"action\\x\ny)

      # A quoted table name with a newline and a backslash lands verbatim in
      # the "no such table" error message.
      reply = client_api_handlers_request2(port, "propose",
        {"sql" => "INSERT INTO \"no\\such\ntable\" VALUES (1)"})
      assert_equal false, reply["ok"].as_bool
      assert_includes reply["error"].as_s, "no\\such\ntable"

      # Same round-trip through the query path.
      reply = client_api_handlers_request2(port, "query",
        {"sql" => "SELECT * FROM \"no\\such\ntable\""})
      assert_equal false, reply["ok"].as_bool
      assert_includes reply["error"].as_s, "no\\such\ntable"
    end
  end

  def test_propose_of_invalid_sql_is_an_error_reply_and_the_server_survives
    client_api_handlers_with do |node, port|
      assert client_api_handlers_wait_leader(node)
      reply = client_api_handlers_request2(port, "propose",
        {"sql" => "INSERT INTO no_such_table VALUES (1)"})
      assert_equal false, reply["ok"].as_bool
      refute_empty reply["error"].as_s

      reply = client_api_handlers_request2(port, "status")
      assert_equal true, reply["ok"].as_bool
    end
  end

  def test_a_client_that_disconnects_without_sending_does_not_break_the_server
    client_api_handlers_with do |node, port|
      assert client_api_handlers_wait_leader(node)
      sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
      sock.close

      reply = client_api_handlers_request2(port, "status")
      assert_equal true, reply["ok"].as_bool
    end
  end
end

class ClientApiJoinHandlerTest < TPDBTest
  include ClientApiHandlersHelpers
  def setup
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  def teardown
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  def test_join_admits_a_new_member_and_status_shows_it
    # The joining node must be a real, listening RaftNode: the leader
    # replicates the config entry to it and blocks until a majority
    # (itself + the joiner) has it, so a bare listening socket times out.
    join_raft_port = client_api_handlers_free_port
    join_dir = client_api_handlers_tmp_dir
    join_db = TrashPandaDB::SQL::Database.new(
      TrashPandaDB::Storage::Pager.new(File.join(join_dir, "data.db"))
    )
    joiner = TrashPandaDB::Replication::RaftNode.new(
      node_id: "n9",
      listen_addr: "127.0.0.1:#{join_raft_port}",
      peers: [] of String,
      sql_db: join_db,
      data_dir: join_dir,
      joining: true
    )
    begin
      joiner.start
      client_api_handlers_with do |node, port|
        assert client_api_handlers_wait_leader(node)
        raft_addr   = "127.0.0.1:#{join_raft_port}"
        client_addr = "127.0.0.1:#{client_api_handlers_free_port}"

        reply = client_api_handlers_request2(port, "join",
          {"node_id" => "n9", "raft_addr" => raft_addr, "client_addr" => client_addr})
        assert_equal true, reply["ok"].as_bool

        reply = client_api_handlers_request2(port, "status")
        assert_equal true, reply["ok"].as_bool
        members = reply["members"].as_h
        assert members.has_key?("n9")
        assert_equal raft_addr, members["n9"].as_h["raft"].as_s
        assert_equal client_addr, members["n9"].as_h["client"].as_s

        # Retrying the same admission is idempotent, a different address is not.
        reply = client_api_handlers_request2(port, "join",
          {"node_id" => "n9", "raft_addr" => raft_addr, "client_addr" => client_addr})
        assert_equal true, reply["ok"].as_bool
        reply = client_api_handlers_request2(port, "join",
          {"node_id" => "n9", "raft_addr" => raft_addr,
           "client_addr" => "127.0.0.1:#{client_api_handlers_free_port}"})
        assert_equal false, reply["ok"].as_bool
        assert_match /already a member/, reply["error"].as_s
      end
    ensure
      joiner.stop rescue nil
      Dir.glob(File.join(join_dir, "*")).each { |f| File.delete(f) rescue nil }
      Dir.delete(join_dir) rescue nil
    end
  end

  def test_joining_as_the_existing_node_is_rejected
    client_api_handlers_with do |node, port|
      reply = client_api_handlers_request2(port, "join",
        {"node_id"       => "n1",
         "raft_addr"     => "127.0.0.1:#{client_api_handlers_free_port}",
         "client_addr"   => "127.0.0.1:#{client_api_handlers_free_port}"})
      assert_equal false, reply["ok"].as_bool
      assert_match /already a member receiving this join/, reply["error"].as_s
    end
  end

  def test_idempotent_retry_finishes_joining_end_to_end
    # The scenario behind #94: a joiner's first admission commits but the reply
    # is lost, so it retries the identical join. That retry must be a success
    # the joiner acts on (finish_joining), not a permanent refusal that leaves
    # the node non-electing. Exercised through the real client API here; the
    # retry loop's own classification is covered by join_reply_action specs.
    join_dir = client_api_handlers_tmp_dir
    join_raft_port = client_api_handlers_free_port
    join_db = TrashPandaDB::SQL::Database.new(
      TrashPandaDB::Storage::Pager.new(File.join(join_dir, "data.db"))
    )
    joiner = TrashPandaDB::Replication::RaftNode.new(
      node_id: "n9",
      listen_addr: "127.0.0.1:#{join_raft_port}",
      peers: [] of String,
      sql_db: join_db,
      data_dir: join_dir,
      joining: true
    )
    begin
      joiner.start
      client_api_handlers_with do |node, port|
        assert client_api_handlers_wait_leader(node)
        raft_addr   = "127.0.0.1:#{join_raft_port}"
        client_addr = "127.0.0.1:#{client_api_handlers_free_port}"

        reply = client_api_handlers_request2(port, "join",
          {"node_id" => "n9", "raft_addr" => raft_addr, "client_addr" => client_addr})
        assert_equal true, reply["ok"].as_bool

        # Lost-reply retry: same identity, same addresses.
        assert joiner.joining?
        reply = client_api_handlers_request2(port, "join",
          {"node_id" => "n9", "raft_addr" => raft_addr, "client_addr" => client_addr})
        assert_equal true, reply["ok"].as_bool
        assert_equal :finish,
          RaftNodeServer.join_reply_action(reply, "n9", raft_addr, client_addr)
        joiner.finish_joining
        refute joiner.joining?
      end
    ensure
      joiner.stop rescue nil
      Dir.glob(File.join(join_dir, "*")).each { |f| File.delete(f) rescue nil }
      Dir.delete(join_dir) rescue nil
    end
  end
end

class ClientApiTwoNodeForwardingTest < TPDBTest
  include ClientApiHandlersHelpers
  @servers = [] of TCPServer
  @nodes   = [] of TrashPandaDB::Replication::RaftNode
  @dirs    = [] of String

  def setup
    ENV.delete("TPDB_CLIENT_TOKEN")
    @servers = [] of TCPServer
    @nodes   = [] of TrashPandaDB::Replication::RaftNode
    @dirs    = [] of String
  end

  def teardown
    @servers.each { |s| s.close rescue nil }
    @nodes.each { |n| n.stop rescue nil }
    @dirs.each do |d|
      Dir.glob(File.join(d, "*")).each { |f| File.delete(f) rescue nil }
      Dir.delete(d) rescue nil
    end
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  private def start_node(id : String, raft_port : Int32, client_port : Int32, peers : Array(String),
                         client_peers : Hash(String, String)) : {TrashPandaDB::Replication::RaftNode, Int32}
    dir = client_api_handlers_tmp_dir
    @dirs << dir
    db = TrashPandaDB::SQL::Database.new(
      TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db"))
    )
    node = TrashPandaDB::Replication::RaftNode.new(
      node_id: id,
      listen_addr: "127.0.0.1:#{raft_port}",
      peers: peers,
      client_peers: client_peers,
      sql_db: db,
      data_dir: dir
    )
    server = TCPServer.new("127.0.0.1", client_port)
    @servers << server
    @nodes << node
    spawn do
      loop do
        sock = server.accept? || break
        spawn RaftNodeServer.handle_client(sock, node, db)
      end
    end
    node.start
    {node, server.local_address.port}
  end

  def test_follower_forwards_propose_and_query_to_leader
    r1 = client_api_handlers_free_port
    r2 = client_api_handlers_free_port
    c1 = client_api_handlers_free_port
    c2 = client_api_handlers_free_port

    node1, p1 = start_node("n1", r1, c1, ["n2=127.0.0.1:#{r2}"], {"n2" => "127.0.0.1:#{c2}"})
    node2, p2 = start_node("n2", r2, c2, ["n1=127.0.0.1:#{r1}"], {"n1" => "127.0.0.1:#{c1}"})
    nodes_by_port = {p1 => node1, p2 => node2}

    leader_port = nil.as(Int32?)
    follower_port = nil.as(Int32?)
    deadline = Time.instant + 10.seconds
    while Time.instant < deadline
      if node = nodes_by_port.values.find { |n| n.role == TrashPandaDB::Replication::Role::Leader }
        leader_port = nodes_by_port.key_for(node).not_nil!
        # wait until the other node knows this leader (stable follower)
        other = nodes_by_port.values.find { |n| n != node }
        break if other && other.leader_id == node.node_id
      end
      sleep 50.milliseconds
    end
    refute_nil leader_port
    follower_port = leader_port == p1 ? p2 : p1

    # Writes forwarded from the follower land on the leader.
    reply = client_api_handlers_request2(leader_port.not_nil!, "propose",
      {"sql" => "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"})
    assert_equal true, reply["ok"].as_bool
    reply = client_api_handlers_request2(follower_port.not_nil!, "propose",
      {"sql" => "INSERT INTO t VALUES (1, 'via follower')"})
    assert_equal true, reply["ok"].as_bool

    reply = client_api_handlers_request2(leader_port.not_nil!, "query",
      {"sql" => "SELECT v FROM t WHERE id = 1"})
    assert_equal "via follower", reply["rows"].as_a.first.as_a.first.as_s

    # Symmetric with propose/join: a follower forwards a linearisable query
    # to the leader (whose Raft query then enforces leadership/quorum), so
    # any node answers query. local_query still reads local state.
    reply = client_api_handlers_request2(follower_port.not_nil!, "query",
      {"sql" => "SELECT v FROM t WHERE id = 1"})
    assert_equal true, reply["ok"].as_bool
    assert_equal "via follower", reply["rows"].as_a.first.as_a.first.as_s

    reply = client_api_handlers_request2(follower_port.not_nil!, "local_query",
      {"sql" => "SELECT v FROM t WHERE id = 1"})
    assert_equal true, reply["ok"].as_bool
    assert_equal "via follower", reply["rows"].as_a.first.as_a.first.as_s

    # A write the leader itself rejects (bad SQL) must come back verbatim,
    # once: forwarding on any DB::Error would bounce it leader -> follower
    # -> leader, re-appending/re-applying the entry until it times out
    # instead of returning the leader's error.
    reply = client_api_handlers_request2(follower_port.not_nil!, "propose",
      {"sql" => "INSERT INTO missing_table VALUES (1)"})
    assert_equal false, reply["ok"].as_bool
    assert_includes reply["error"].as_s, "no such table: missing_table"
    leader_reply = client_api_handlers_request2(leader_port.not_nil!, "propose",
      {"sql" => "INSERT INTO missing_table VALUES (1)"})
    assert_equal false, leader_reply["ok"].as_bool
    assert_equal leader_reply["error"].as_s, reply["error"].as_s

    # Followers forward joins to the leader, which re-runs the checks.
    # The joiner must be a real listening node for the leader to reach a
    # majority (2 of 3) and commit the membership change.
    join_raft_port = client_api_handlers_free_port
    join_dir = client_api_handlers_tmp_dir
    join_db = TrashPandaDB::SQL::Database.new(
      TrashPandaDB::Storage::Pager.new(File.join(join_dir, "data.db"))
    )
    joiner = TrashPandaDB::Replication::RaftNode.new(
      node_id: "n7",
      listen_addr: "127.0.0.1:#{join_raft_port}",
      peers: [] of String,
      sql_db: join_db,
      data_dir: join_dir,
      joining: true
    )
    begin
      joiner.start
      reply = client_api_handlers_request2(follower_port.not_nil!, "join",
        {"node_id"       => "n7",
         "raft_addr"     => "127.0.0.1:#{join_raft_port}",
         "client_addr"   => "127.0.0.1:#{client_api_handlers_free_port}"})
      assert_equal true, reply["ok"].as_bool
      assert nodes_by_port[leader_port.not_nil!].members.has_key?("n7")
    ensure
      joiner.stop rescue nil
      Dir.glob(File.join(join_dir, "*")).each { |f| File.delete(f) rescue nil }
      Dir.delete(join_dir) rescue nil
    end
  end

  def test_propose_to_follower_with_unknown_leader_errors_cleanly
    # A follower that has never heard of a leader has nowhere to forward:
    # propose must fail promptly with its not-leader error, not hang,
    # forward to itself, or fabricate a success.
    dir = client_api_handlers_tmp_dir
    db = TrashPandaDB::SQL::Database.new(
      TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db"))
    )
    follower = TrashPandaDB::Replication::RaftNode.new(
      node_id: "lonely",
      listen_addr: "127.0.0.1:#{client_api_handlers_free_port}",
      peers: [] of String,
      client_peers: Hash(String, String).new,
      sql_db: db,
      data_dir: dir
    )
    server = TCPServer.new("127.0.0.1", 0)
    spawn do
      loop do
        sock = server.accept? || break
        spawn RaftNodeServer.handle_client(sock, follower, db)
      end
    end
    begin
      assert_nil follower.leader_id
      reply = client_api_handlers_request2(server.local_address.port, "propose",
        {"sql" => "CREATE TABLE t (id INTEGER)"})
      assert_equal false, reply["ok"].as_bool
      assert_includes reply["error"].as_s, "not the leader"
    ensure
      server.close rescue nil
      Dir.glob(File.join(dir, "*")).each { |f| File.delete(f) rescue nil }
      Dir.delete(dir) rescue nil
    end
  end
end

class ClientApiValueToJsonTest < TPDBTest
  def test_value_to_json_serializes_each_sql_value_type
    assert_equal 42_i64, RaftNodeServer.value_to_json(42_i64.as(TrashPandaDB::SQL::Value)).as_i64
    assert_in_delta 2.5, RaftNodeServer.value_to_json(2.5.as(TrashPandaDB::SQL::Value)).as_f, 0.0001
    assert_equal "hi", RaftNodeServer.value_to_json("hi".as(TrashPandaDB::SQL::Value)).as_s
    assert RaftNodeServer.value_to_json(nil.as(TrashPandaDB::SQL::Value)).raw.nil?
    blob = RaftNodeServer.value_to_json(Bytes[0xDE_u8, 0xAD_u8].as(TrashPandaDB::SQL::Value))
    assert_equal "blob", blob["type"].as_s
    assert_equal "dead", blob["hex"].as_s
  end
end

# ── check_snapshot.cr ────────────────────────────────────────────────────────

class CheckSnapshotTest < TPDBTest
  include CheckSnapshotHelpers
  @dirs = [] of String

  def teardown
    @dirs.each do |d|
      Dir.glob(File.join(d, "*")).each { |f| File.delete(f) rescue nil }
      Dir.delete(d) rescue nil
    end
  end

  private def fixture_dir : String
    dir = File.join(Dir.tempdir, "tpdb_checksnp_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    Dir.mkdir_p(dir)
    @dirs << dir
    dir
  end

  # Crafts a snapshot dir in the layout check_snapshot.cr reads:
  # raft_snapshot.db (+ .json meta), raft_state.json, raft_log.jsonl.
  private def write_snapshot_db(dir : String, with_hammer : Bool)
    empty = [] of TrashPandaDB::SQL::Value
    pager = TrashPandaDB::Storage::Pager.new(File.join(dir, "raft_snapshot.db"))
    db = TrashPandaDB::SQL::Database.new(pager)
    db.execute("CREATE TABLE widgets (id INTEGER PRIMARY KEY, name TEXT)", empty)
    db.execute("INSERT INTO widgets VALUES (1, 'gadget')", empty)
    db.execute("INSERT INTO widgets VALUES (2, 'gizmo')", empty)
    if with_hammer
      db.execute("CREATE TABLE hammer (id INTEGER)", empty)
      db.execute("INSERT INTO hammer VALUES (7)", empty)
    end
    db.flush_and_checkpoint
    pager.close
    File.write(File.join(dir, "raft_snapshot.json"),
      %({"last_included_index":42,"last_included_term":3,"node_id":"n1"}))
    File.write(File.join(dir, "raft_state.json"),
      %({"current_term":3,"voted_for":"n1","commit_index":42}))
    File.write(File.join(dir, "raft_log.jsonl"),
      %({"index":41,"term":3,"entry_type":"command","sql":"CREATE TABLE widgets (id INTEGER PRIMARY KEY, name TEXT)"}\n) +
      %({"index":42,"term":3,"entry_type":"command","sql":"INSERT INTO widgets VALUES (1, 'gadget')"}\n) +
      %({"index":43,"term":3,"entry_type":"command","sql":"INSERT INTO widgets VALUES (2, 'gizmo')"}\n))
  end

  def test_reports_snapshot_state_log_and_snapshot_contents
    dir = fixture_dir
    write_snapshot_db(dir, with_hammer: true)

    ok, output_text = check_snapshot_run(dir)
    assert ok, "check_snapshot failed: #{output_text}"
    assert_includes output_text, "=== Snapshot ==="
    assert_includes output_text, "last_included_index"
    assert_includes output_text, "=== State ==="
    assert_includes output_text, "commit_index"
    assert_includes output_text, "=== Log ==="
    assert_includes output_text, "entries: 3"
    assert_includes output_text, "idx=41"
    assert_includes output_text, "idx=43"
    assert_includes output_text, "=== Opening snapshot DB ==="
    assert_includes output_text, "Tables: hammer, widgets"
    assert_includes output_text, "hammer rows: 1"
    assert_includes output_text, "widgets rows: 2"
  end

  def test_tables_other_than_hammer_are_reported
    dir = fixture_dir
    write_snapshot_db(dir, with_hammer: false)

    ok, output_text = check_snapshot_run(dir)
    assert ok, "check_snapshot failed: #{output_text}"
    assert_includes output_text, "Tables: widgets"
    assert_includes output_text, "widgets rows: 2"
    refute_includes output_text, "hammer"
  end

  def test_does_not_mutate_live_snapshot_files
    dir = fixture_dir
    write_snapshot_db(dir, with_hammer: true)
    File.write(File.join(dir, "raft_snapshot.db.vacuum-tmp"), "stale")
    before = Dir.glob(File.join(dir, "*")).sort.map { |f| {f, File.read(f)} }.to_h

    ok, output_text = check_snapshot_run(dir)
    assert ok, "check_snapshot failed: #{output_text}"

    after = Dir.glob(File.join(dir, "*")).sort.map { |f| {f, File.read(f)} }.to_h
    assert_equal before, after
  end

  def test_empty_dir_is_reported_not_fatal
    dir = fixture_dir

    ok, output_text = check_snapshot_run(dir)
    assert ok, "check_snapshot failed: #{output_text}"
    assert_includes output_text, "=== Snapshot ==="
    assert_includes output_text, "=== Opening snapshot DB ==="
  end

  def test_no_argument_aborts_when_no_hammer_snapshot_exists
    skip "a hammer snapshot exists under /tmp, so the no-arg path finds it" \
      unless Dir.glob("/tmp/raft-data-hammer-*/raft_snapshot.db").empty?

    ok, output_text = check_snapshot_run(nil)
    refute ok
    assert_includes output_text, "No snapshot files found"
  end
end

class ClientApiErrorSanitizationTest < TPDBTest
  include ClientApiHandlersHelpers

  @log_io : IO::Memory?

  def teardown
    if (io = @log_io) && RaftNodeServer.log_io == io
      RaftNodeServer.log_io = STDERR
    end
    super()
  end

  # S-06 (#244): a raw non-DB exception must reach the client only as the
  # generic "internal error" — never its message (which can carry paths,
  # peer addresses, or stack detail). The detail is still logged
  # server-side. Triggered here with a JSON body whose "sql" field is an
  # object: req["sql"].as_s raises JSON::Error (not DB::Error) in the
  # propose handler.
  def test_non_db_exception_returns_generic_internal_error
    log_io = IO::Memory.new
    @log_io = log_io
    RaftNodeServer.log_io = log_io
    client_api_handlers_with do |node, port|
      assert client_api_handlers_wait_leader(node)
      reply = JSON.parse(client_api_handlers_raw(port,
        %({"action":"propose","sql":{"nested":1}})))
      assert_equal false, reply["ok"].as_bool
      assert_equal "internal error", reply["error"].as_s
      refute reply["error"].as_s.includes?("nested")
    end
    assert_includes log_io.to_s, "client connection error from"
    assert_includes log_io.to_s, "action=propose"
  end

  # S-06 (#244): the client-supplied action is sanitized before it lands
  # in the connection-error log line — embedded newlines cannot forge
  # additional log entries, and the value is capped.
  def test_action_is_sanitized_in_connection_error_log
    log_io = IO::Memory.new
    @log_io = log_io
    RaftNodeServer.log_io = log_io
    client_api_handlers_with do |node, port|
      assert client_api_handlers_wait_leader(node)
      # A forged action that still routes to a handler ("propose" plus
      # junk) with a non-DB::Error trigger, so the generic rescue logs it.
      forged = "propose\nfake log line from 10.0.0.1 action=status: ok"
      reply = JSON.parse(client_api_handlers_raw(port,
        %({"action":#{forged.to_json},"sql":{"nested":1}})))
      assert_equal false, reply["ok"].as_bool
    end
    # Direct seam check (the raw request above takes the unknown-action
    # branch, which never logs): the log helper itself must flatten it.
    RaftNodeServer.log_connection_error(nil, "propose\nfake log line from 10.0.0.1 action=status: ok", JSON::Error.new("boom"))
    logged = log_io.to_s
    refute_includes logged, "\nfake log line"
    # The sanitized action reads "propose fake log line from ..." on the one
    # connection-error line; no second, forged line was emitted.
    assert_equal 1, logged.scan(/client connection error/).size
  end

  def test_sanitize_for_log_caps_and_flattens
    assert_equal "none", RaftNodeServer.sanitize_for_log(nil)
    assert_equal "none", RaftNodeServer.sanitize_for_log("")
    cleaned = RaftNodeServer.sanitize_for_log("a\nb\tc")
    assert_equal "a b c", cleaned
    assert_equal 64, RaftNodeServer.sanitize_for_log("x" * 200).size
  end
end

class ClientApiConnectionErrorLoggingTest < TPDBTest
  include ClientApiHandlersHelpers

  @log_io : IO::Memory?

  def teardown
    if (io = @log_io) && RaftNodeServer.log_io == io
      RaftNodeServer.log_io = STDERR
    end
    super()
  end

  def test_malformed_client_wire_is_logged_and_the_connection_is_dropped
    log_io = IO::Memory.new
    @log_io = log_io
    RaftNodeServer.log_io = log_io
    client_api_handlers_with do |node, port|
      assert client_api_handlers_wait_leader(node)

      sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
      sock.read_timeout = 5.seconds
      sock.puts "not json at all"
      reply = JSON.parse(sock.gets || "null")
      assert_equal false, reply["ok"].as_bool
      refute reply["error"].as_s.includes?("not json at all")
      assert_nil sock.gets
      sock.close
    end
    logged = log_io.to_s
    assert_includes logged, "client connection error from"
    assert_includes logged, "127.0.0.1"
    assert_includes logged, "action=none"
    assert_includes logged, "JSON::ParseException"
    refute_includes logged, "not json at all"
  end

  def test_oversize_client_line_is_rejected_without_a_reply
    log_io = IO::Memory.new
    @log_io = log_io
    RaftNodeServer.log_io = log_io
    client_api_handlers_with do |node, port|
      assert client_api_handlers_wait_leader(node)
      sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
      sock.read_timeout = 5.seconds
      sock.write_timeout = 5.seconds
      # No newline at all: the server must stop at its cap rather than
      # buffering until the client gives up.
      sock.print("x" * (RaftNodeServer::MAX_CLIENT_LINE_SIZE + 4096))
      # The server closes while unread bytes remain, so the client may see a
      # clean EOF or a connection reset (RST) depending on TCP timing.
      line = begin
        sock.gets
      rescue IO::Error
        nil
      end
      assert_nil line
      sock.close
    end
    logged = log_io.to_s
    assert_includes logged, "client connection error from"
    assert_includes logged, "LineTooLong"
  end
end
