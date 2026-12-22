require "./spec_helper"
require "../src/trashpandadb"

# Exercises the client port of the standalone server: optional TPDB_CLIENT_TOKEN
# auth and join input validation. Everything runs on 127.0.0.1 with ephemeral
# ports and a per-test /tmp data dir — never ./test.tpdb, which sibling specs own.

private def client_api_free_port : Int32
  server = TCPServer.new("127.0.0.1", 0)
  port = server.local_address.port
  server.close
  port
end

private def client_api_tmp_dir : String
  dir = File.join(Dir.tempdir, "tpdb_client_api_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
  Dir.mkdir_p(dir)
  dir
end

private def wait_for_client_api_leader(node : TrashPandaDB::Replication::RaftNode, timeout_ms : Int32 = 6000) : Bool
  deadline = Time.instant + timeout_ms.milliseconds
  while Time.instant < deadline
    return true if node.role == TrashPandaDB::Replication::Role::Leader
    sleep 50.milliseconds
  end
  false
end

private def client_api_request(port : Int32, action : String,
                               fields : Hash(String, String) = Hash(String, String).new) : JSON::Any
  payload = JSON.build do |j|
    j.object do
      j.field "action", action
      fields.each { |k, v| j.field k, v }
    end
  end
  JSON.parse(client_api_raw(port, payload))
end

# Sends one line and returns the single reply line ("" when the peer hung up).
private def client_api_raw(port : Int32, payload : String) : String
  sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
  sock.read_timeout = 20.seconds
  sock.puts(payload)
  reply = sock.gets || ""
  sock.close
  reply
end

# Runs a RaftNode plus a client-port accept loop wired to RaftNodeServer.handle_client.
# `token` is installed as TPDB_CLIENT_TOKEN for the duration of the block (nil = unset).
private def with_client_api(peers : Array(String) = [] of String,
                            client_peers : Hash(String, String) = Hash(String, String).new,
                            token : String? = nil,
                            & : TrashPandaDB::Replication::RaftNode, Int32 ->)
  previous = ENV["TPDB_CLIENT_TOKEN"]?
  if token
    ENV["TPDB_CLIENT_TOKEN"] = token
  else
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  data_dir = client_api_tmp_dir
  db = TrashPandaDB::SQL::Database.new(
    TrashPandaDB::Storage::Pager.new(File.join(data_dir, "data.db"))
  )
  node = TrashPandaDB::Replication::RaftNode.new(
    node_id: "n1",
    listen_addr: "127.0.0.1:#{client_api_free_port}",
    peers: peers,
    client_peers: client_peers,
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

class ClientApiAuthTest < TPDBTest
  def setup
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  def teardown
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  def test_without_a_configured_token_requests_are_served
    with_client_api do |node, port|
      assert wait_for_client_api_leader(node)
      reply = client_api_request(port, "propose", {"sql" => "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"})
      assert_equal true, reply["ok"].as_bool
      reply = client_api_request(port, "propose", {"sql" => "INSERT INTO t VALUES (1, 'x')"})
      assert_equal true, reply["ok"].as_bool
      assert_equal 1_i64, reply["rows_affected"].as_i64
    end
  end

  def test_with_a_configured_token_the_matching_token_is_served
    with_client_api(token: "s3cret-token") do |node, port|
      assert wait_for_client_api_leader(node)
      reply = client_api_request(port, "propose",
        {"sql" => "CREATE TABLE t (id INTEGER PRIMARY KEY)", "token" => "s3cret-token"})
      assert_equal true, reply["ok"].as_bool
      reply = client_api_request(port, "status", {"token" => "s3cret-token"})
      assert_equal true, reply["ok"].as_bool
      assert_equal "n1", reply["node_id"].as_s
    end
  end

  def test_with_a_configured_token_a_missing_token_is_rejected_and_the_socket_closed
    with_client_api(token: "s3cret-token") do |_node, port|
      sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
      sock.read_timeout = 5.seconds
      sock.puts %({"action":"status"})
      reply = JSON.parse(sock.gets || "null")
      assert_equal false, reply["ok"].as_bool
      assert_equal "unauthorized", reply["error"].as_s
      assert_nil sock.gets
      sock.close
    end
  end

  def test_with_a_configured_token_a_wrong_token_is_rejected
    with_client_api(token: "s3cret-token") do |_node, port|
      reply = client_api_request(port, "propose",
        {"sql" => "CREATE TABLE t (id INTEGER PRIMARY KEY)", "token" => "s3cret-tokem"})
      assert_equal false, reply["ok"].as_bool
      assert_equal "unauthorized", reply["error"].as_s
    end
  end

  def test_with_a_configured_token_join_also_needs_the_token
    with_client_api(token: "s3cret-token") do |_node, port|
      reply = client_api_request(port, "join",
        {"node_id" => "n9", "raft_addr" => "10.0.0.9:9001", "client_addr" => "10.0.0.9:9002"})
      assert_equal false, reply["ok"].as_bool
      assert_equal "unauthorized", reply["error"].as_s
    end
  end

  def test_an_empty_token_env_var_leaves_the_client_port_open
    with_client_api(token: "") do |node, port|
      assert wait_for_client_api_leader(node)
      reply = client_api_request(port, "status")
      assert_equal true, reply["ok"].as_bool
    end
  end
end

class ClientApiTokenHelpersTest < TPDBTest
  def setup
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  def teardown
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  def test_client_token_reads_the_env_var
    assert_nil RaftNodeServer.client_token
    ENV["TPDB_CLIENT_TOKEN"] = "abc123"
    assert_equal "abc123", RaftNodeServer.client_token
    ENV["TPDB_CLIENT_TOKEN"] = ""
    assert_nil RaftNodeServer.client_token
  end

  def test_token_matches_requires_an_exact_match
    assert RaftNodeServer.token_matches?("abc123", "abc123")
    refute RaftNodeServer.token_matches?("abc123", "abc124")
    refute RaftNodeServer.token_matches?("abc123", "abc1234")
    refute RaftNodeServer.token_matches?("abc123", nil)
  end
end

class ClientApiJoinValidationTest < TPDBTest
  def setup
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  def teardown
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  def test_accepts_a_plain_host_and_port
    RaftNodeServer.validate_join_params("n2", "10.0.0.2:9001", "10.0.0.2:9002")
    RaftNodeServer.validate_join_params("node-2.internal", "[fd00::2]:9001", "[fd00::2]:9002")
  end

  def test_rejects_wildcard_hosts_and_port_zero
    assert_raises_matching(ArgumentError, /wildcard/) do
      RaftNodeServer.validate_join_params("n2", "0.0.0.0:9001", "10.0.0.2:9002")
    end
    assert_raises_matching(ArgumentError, /wildcard/) do
      RaftNodeServer.validate_join_params("n2", "10.0.0.2:9001", "[::]:9002")
    end
    assert_raises_matching(ArgumentError, /HOST:PORT/) do
      RaftNodeServer.validate_join_params("n2", "10.0.0.2:0", "10.0.0.2:9002")
    end
  end

  def test_rejects_malformed_addresses
    assert_raises_matching(ArgumentError, /HOST:PORT/) do
      RaftNodeServer.validate_join_params("n2", "10.0.0.2", "10.0.0.2:9002")
    end
    assert_raises_matching(ArgumentError, /HOST:PORT/) do
      RaftNodeServer.validate_join_params("n2", "", "")
    end
    assert_raises_matching(ArgumentError, /HOST:PORT/) do
      RaftNodeServer.validate_join_params("n2", "10.0.0.2:raft", "10.0.0.2:9002")
    end
  end

  def test_rejects_malformed_node_ids
    assert_raises_matching(ArgumentError, /node identifier/) do
      RaftNodeServer.validate_join_params("", "10.0.0.2:9001", "10.0.0.2:9002")
    end
    assert_raises_matching(ArgumentError, /node identifier/) do
      RaftNodeServer.validate_join_params("two words", "10.0.0.2:9001", "10.0.0.2:9002")
    end
  end

  def test_wildcard_raft_addr_is_rejected_over_the_client_api
    with_client_api do |node, port|
      assert wait_for_client_api_leader(node)
      reply = client_api_request(port, "join",
        {"node_id" => "n9", "raft_addr" => "0.0.0.0:9001", "client_addr" => "10.0.0.9:9002"})
      assert_equal false, reply["ok"].as_bool
      assert_match /wildcard/, reply["error"].as_s
      assert_nil node.members["n9"]?
    end
  end

  def test_duplicate_node_id_with_a_conflicting_address_is_rejected
    peers = ["n2=127.0.0.1:1"]
    client_peers = {"n2" => "127.0.0.1:2"}
    with_client_api(peers: peers, client_peers: client_peers) do |node, port|
      reply = client_api_request(port, "join",
        {"node_id" => "n2", "raft_addr" => "127.0.0.1:3", "client_addr" => "127.0.0.1:4"})
      assert_equal false, reply["ok"].as_bool
      assert_match /already a member/, reply["error"].as_s
      assert_equal "127.0.0.1:1", node.members["n2"][:raft]
    end
  end

  def test_duplicate_node_id_with_the_same_addresses_is_idempotent
    peers = ["n2=127.0.0.1:1"]
    client_peers = {"n2" => "127.0.0.1:2"}
    with_client_api(peers: peers, client_peers: client_peers) do |_node, port|
      reply = client_api_request(port, "join",
        {"node_id" => "n2", "raft_addr" => "127.0.0.1:1", "client_addr" => "127.0.0.1:2"})
      assert_equal true, reply["ok"].as_bool
    end
  end
end

class ClientApiAnnounceAddrTest < TPDBTest
  def test_keeps_a_routable_address
    assert_equal "10.0.0.4:9001", RaftNodeServer.announce_addr("10.0.0.4:9001", "10.0.0.9")
  end

  def test_replaces_a_wildcard_host_with_the_reachable_one
    assert_equal "10.0.0.9:9001", RaftNodeServer.announce_addr("0.0.0.0:9001", "10.0.0.9")
    assert_equal "10.0.0.9:9002", RaftNodeServer.announce_addr("[::]:9002", "10.0.0.9")
  end

  def test_keeps_a_wildcard_address_when_no_reachable_host_is_known
    assert_equal "0.0.0.0:9001", RaftNodeServer.announce_addr("0.0.0.0:9001", nil)
  end
end
