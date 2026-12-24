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
# `write_timeout` is forwarded to handle_client; `done`, when given, receives one
# nil per finished handler fiber so specs can assert a handler exited.
private def with_client_api(peers : Array(String) = [] of String,
                            client_peers : Hash(String, String) = Hash(String, String).new,
                            token : String? = nil,
                            readonly_token : String? = nil,
                            write_timeout : Time::Span = RaftNodeServer::CLIENT_REPLY_WRITE_TIMEOUT,
                            done : Channel(Nil)? = nil,
                            & : TrashPandaDB::Replication::RaftNode, Int32, TrashPandaDB::SQL::Database ->)
  previous = ENV["TPDB_CLIENT_TOKEN"]?
  previous_readonly = ENV["TPDB_CLIENT_TOKEN_READONLY"]?
  if token
    ENV["TPDB_CLIENT_TOKEN"] = token
  else
    ENV.delete("TPDB_CLIENT_TOKEN")
  end
  if readonly_token
    ENV["TPDB_CLIENT_TOKEN_READONLY"] = readonly_token
  else
    ENV.delete("TPDB_CLIENT_TOKEN_READONLY")
  end
  # The auth-failure tracker is process-global; start each harness clean
  # so failures from an earlier spec cannot lock this one out.
  RaftNodeServer.reset_auth_failures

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
        spawn do
          RaftNodeServer.handle_client(sock, node, db, write_timeout: write_timeout)
          done.try &.send(nil)
        end
      end
    end
    node.start
    yield node, client_server.local_address.port, db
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
    if previous_readonly
      ENV["TPDB_CLIENT_TOKEN_READONLY"] = previous_readonly
    else
      ENV.delete("TPDB_CLIENT_TOKEN_READONLY")
    end
    RaftNodeServer.reset_auth_failures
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

  def test_query_sql_error_on_leader_is_not_forwarded_to_itself
    with_client_api(client_peers: {"n1" => "127.0.0.1:1"}) do |node, port|
      assert wait_for_client_api_leader(node)
      reply = client_api_request(port, "query",
        {"sql" => "SELECT * FROM no_such_table_anywhere"})
      assert_equal false, reply["ok"].as_bool
      assert_includes reply["error"].as_s, "no such table: no_such_table_anywhere"
      refute_includes reply["error"].as_s, "forward failed"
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

# S-01 (#227): capability split — a read-only token authorizes read
# actions only; propose/join still need the full token.
class ClientApiReadonlyTokenTest < TPDBTest
  private FULL = "full-token-for-specs-0123456789"
  private RO   = "readonly-token-for-specs-012345"

  def setup
    ENV.delete("TPDB_CLIENT_TOKEN")
    ENV.delete("TPDB_CLIENT_TOKEN_READONLY")
  end

  def teardown
    ENV.delete("TPDB_CLIENT_TOKEN")
    ENV.delete("TPDB_CLIENT_TOKEN_READONLY")
  end

  def test_readonly_token_may_status_metrics_query_and_local_query
    with_client_api(token: FULL, readonly_token: RO) do |node, port|
      assert wait_for_client_api_leader(node)
      reply = client_api_request(port, "propose",
        {"sql" => "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)", "token" => FULL})
      assert_equal true, reply["ok"].as_bool
      reply = client_api_request(port, "propose",
        {"sql" => "INSERT INTO t VALUES (1, 'x')", "token" => FULL})
      assert_equal true, reply["ok"].as_bool

      assert_equal true, client_api_request(port, "status", {"token" => RO})["ok"].as_bool
      # metrics replies carry no "ok" field; presence of its counters is success.
      reply = client_api_request(port, "metrics", {"token" => RO})
      assert reply["queries_total"]?
      reply = client_api_request(port, "query",
        {"sql" => "SELECT v FROM t WHERE id = 1", "token" => RO})
      assert_equal true, reply["ok"].as_bool
      assert_equal "x", reply["rows"][0][0].as_s
      reply = client_api_request(port, "local_query",
        {"sql" => "SELECT v FROM t WHERE id = 1", "token" => RO})
      assert_equal true, reply["ok"].as_bool
      assert_equal "x", reply["rows"][0][0].as_s
    end
  end

  def test_readonly_token_may_not_propose_or_join
    with_client_api(token: FULL, readonly_token: RO) do |node, port|
      assert wait_for_client_api_leader(node)
      reply = client_api_request(port, "propose",
        {"sql" => "CREATE TABLE t (id INTEGER PRIMARY KEY)", "token" => RO})
      assert_equal false, reply["ok"].as_bool
      assert_equal "unauthorized", reply["error"].as_s

      reply = client_api_request(port, "join",
        {"node_id" => "n9", "raft_addr" => "10.0.0.9:9001",
         "client_addr" => "10.0.0.9:9002", "token" => RO})
      assert_equal false, reply["ok"].as_bool
      assert_equal "unauthorized", reply["error"].as_s

      # The full token still does everything, and state is unharmed.
      reply = client_api_request(port, "propose",
        {"sql" => "CREATE TABLE t (id INTEGER PRIMARY KEY)", "token" => FULL})
      assert_equal true, reply["ok"].as_bool
    end
  end

  def test_readonly_token_alone_refuses_writes_but_authenticates_reads
    with_client_api(token: nil, readonly_token: RO) do |_node, port|
      reply = client_api_request(port, "status", {"token" => RO})
      assert_equal true, reply["ok"].as_bool
      reply = client_api_request(port, "propose",
        {"sql" => "CREATE TABLE t (id INTEGER PRIMARY KEY)", "token" => RO})
      assert_equal false, reply["ok"].as_bool
      assert_equal "unauthorized", reply["error"].as_s
      # No token at all is unauthenticated, not silently allowed.
      reply = client_api_request(port, "status")
      assert_equal false, reply["ok"].as_bool
      assert_equal "unauthorized", reply["error"].as_s
    end
  end

  def test_readonly_action_classification
    assert RaftNodeServer.readonly_action?("status")
    assert RaftNodeServer.readonly_action?("metrics")
    assert RaftNodeServer.readonly_action?("query")
    assert RaftNodeServer.readonly_action?("local_query")
    refute RaftNodeServer.readonly_action?("propose")
    refute RaftNodeServer.readonly_action?("join")
    refute RaftNodeServer.readonly_action?("unknown")
  end
end

# S-01 (#227): per-source-IP auth-failure rate limiting in handle_client.
class ClientApiAuthRateLimitTest < TPDBTest
  private TOK = "rate-limit-token-for-specs-01234"

  def setup
    ENV.delete("TPDB_CLIENT_TOKEN")
    ENV.delete("TPDB_CLIENT_TOKEN_READONLY")
    RaftNodeServer.reset_auth_failures
  end

  def teardown
    ENV.delete("TPDB_CLIENT_TOKEN")
    ENV.delete("TPDB_CLIENT_TOKEN_READONLY")
    RaftNodeServer.reset_auth_failures
  end

  def test_repeated_failures_lock_the_source_out_even_with_the_right_token
    with_client_api(token: TOK) do |_node, port|
      RaftNodeServer::AUTH_MAX_FAILURES.times do |i|
        reply = client_api_request(port, "status", {"token" => "wrong-#{i}"})
        assert_equal false, reply["ok"].as_bool
        assert_equal "unauthorized", reply["error"].as_s
      end
      # Locked out: even the correct token is now refused as rate limited.
      reply = client_api_request(port, "status", {"token" => TOK})
      assert_equal false, reply["ok"].as_bool
      assert_equal "rate limited", reply["error"].as_s
    end
  end

  def test_a_successful_auth_clears_the_failure_count
    with_client_api(token: TOK) do |_node, port|
      2.times do |i|
        client_api_request(port, "status", {"token" => "wrong-#{i}"})
      end
      reply = client_api_request(port, "status", {"token" => TOK})
      assert_equal true, reply["ok"].as_bool
      # Counter cleared: MAX-1 fresh failures must not lock out yet.
      (RaftNodeServer::AUTH_MAX_FAILURES - 1).times do |i|
        client_api_request(port, "status", {"token" => "again-#{i}"})
      end
      reply = client_api_request(port, "status", {"token" => TOK})
      assert_equal true, reply["ok"].as_bool
    end
  end

  def test_lockout_window_helpers_with_injected_time
    t0 = Time.instant
    refute RaftNodeServer.auth_rate_limited?("203.0.113.7", t0)
    (RaftNodeServer::AUTH_MAX_FAILURES - 1).times do
      RaftNodeServer.record_auth_failure("203.0.113.7", t0)
    end
    refute RaftNodeServer.auth_rate_limited?("203.0.113.7", t0)
    RaftNodeServer.record_auth_failure("203.0.113.7", t0)
    assert RaftNodeServer.auth_rate_limited?("203.0.113.7", t0)
    assert RaftNodeServer.auth_lockout_remaining("203.0.113.7", t0) > 0.seconds
    # Still locked just inside the lockout, free after it.
    assert RaftNodeServer.auth_rate_limited?("203.0.113.7", t0 + RaftNodeServer::AUTH_LOCKOUT - 1.second)
    refute RaftNodeServer.auth_rate_limited?("203.0.113.7", t0 + RaftNodeServer::AUTH_LOCKOUT + 1.second)
    # A stale failure outside the window restarts the count at 1.
    RaftNodeServer.record_auth_failure("203.0.113.7", t0 + RaftNodeServer::AUTH_FAILURE_WINDOW + 1.second)
    refute RaftNodeServer.auth_rate_limited?("203.0.113.7", t0 + RaftNodeServer::AUTH_FAILURE_WINDOW + 1.second)
    # Success clears; a fresh burst re-locks. (Recording at t0 after the
    # stale entry above would reset the count — the window check — so
    # drive the re-lock forward in time.)
    t1 = t0 + RaftNodeServer::AUTH_FAILURE_WINDOW + 2.seconds
    RaftNodeServer::AUTH_MAX_FAILURES.times do
      RaftNodeServer.record_auth_failure("203.0.113.7", t1)
    end
    assert RaftNodeServer.auth_rate_limited?("203.0.113.7", t1)
    refute RaftNodeServer.auth_rate_limited?("203.0.113.9", t1)
    RaftNodeServer.record_auth_success("203.0.113.7")
    refute RaftNodeServer.auth_rate_limited?("203.0.113.7", t1)
  end
end

class ClientApiReplyWriteTimeoutTest < TPDBTest
  def setup
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  def teardown
    ENV.delete("TPDB_CLIENT_TOKEN")
  end

  def test_reply_write_timeout_is_named_and_bounded
    assert RaftNodeServer::CLIENT_REPLY_WRITE_TIMEOUT > 0.seconds
    assert RaftNodeServer::CLIENT_REPLY_WRITE_TIMEOUT <= 30.seconds
  end

  # Issue #102: the timeout chain must be ordered outermost-budget-first.
  # A forwarded request's caller waits at least the follower's whole
  # handling budget (its initial read + the forward wait + its reply
  # write); the in-tree callers (RaftDriver, hammer) use 45s, which must
  # therefore cover CLIENT_HANDLING_BUDGET exactly.
  def test_forward_timeout_chain_is_aligned
    assert RaftNodeServer::CLIENT_READ_TIMEOUT > 0.seconds
    assert RaftNodeServer::FORWARD_TIMEOUT > 0.seconds
    assert RaftNodeServer::FORWARD_TIMEOUT >= 30.seconds,
           "forwarding wait must cover the leader's 30s proposal timeout"
    assert_equal RaftNodeServer::CLIENT_READ_TIMEOUT +
                   RaftNodeServer::FORWARD_TIMEOUT +
                   RaftNodeServer::CLIENT_REPLY_WRITE_TIMEOUT,
                 RaftNodeServer::CLIENT_HANDLING_BUDGET
    assert RaftNodeServer::CLIENT_HANDLING_BUDGET <= 45.seconds,
           "callers (RaftDriver/hammer read_timeout) must budget at least CLIENT_HANDLING_BUDGET"
  end

  # A reply only blocks once it outgrows the socket buffers (a 4MB probe
  # fit entirely in the kernel buffers here and never stalled), so the row
  # value is an 8MB string inserted via a params payload. SQL-side
  # generators for the same job (printf, recursive CTEs) are not supported
  # by this engine.
  def test_client_that_never_reads_a_large_reply_does_not_pin_the_handler
    done = Channel(Nil).new
    with_client_api(write_timeout: 300.milliseconds, done: done) do |node, port, db|
      assert wait_for_client_api_leader(node)
      reply = client_api_request(port, "propose",
        {"sql" => "CREATE TABLE big (id INTEGER PRIMARY KEY, v TEXT)"})
      assert_equal true, reply["ok"].as_bool

      # Seed bypassing Raft: propose replicates the SQL verbatim, so an 8MB
      # literal would bloat the log. Insert straight into the node's DB and
      # drain only the one CREATE handler signal.
      db.execute("INSERT INTO big VALUES (1, ?)", ["x" * 8_000_000].map { |s| s.as(TrashPandaDB::SQL::Value) })

      # Drain the done signal from the CREATE above so the next signal
      # unambiguously belongs to the stalled handler.
      1.times do
        select
        when done.receive
        when timeout(10.seconds)
          flunk "handler for propose did not finish"
        end
      end

      sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
      sock.puts %({"action":"query","sql":"SELECT v FROM big WHERE id = 1"})
      # Never read: the handler must give up at the write timeout, close the
      # socket (observable as EOF after buffered data), and exit its fiber.
      select
      when done.receive
      when timeout(10.seconds)
        flunk "handler pinned by a client that never reads"
      end
      sock.read_timeout = 5.seconds
      drained = 0
      begin
        while sock.gets
          drained += 1
        end
      rescue
      end
      sock.close rescue nil
      assert drained > 0, "expected buffered reply bytes before EOF"
    end
  end

  def test_write_timeout_does_not_disturb_a_normal_reading_client
    with_client_api(write_timeout: 300.milliseconds) do |node, port|
      assert wait_for_client_api_leader(node)
      reply = client_api_request(port, "propose",
        {"sql" => "CREATE TABLE t2 (id INTEGER PRIMARY KEY, v TEXT)"})
      assert_equal true, reply["ok"].as_bool
      reply = client_api_request(port, "propose",
        {"sql" => "INSERT INTO t2 VALUES (1, 'x')"})
      assert_equal true, reply["ok"].as_bool
      reply = client_api_request(port, "query", {"sql" => "SELECT v FROM t2 WHERE id = 1"})
      assert_equal true, reply["ok"].as_bool
      assert_equal "x", reply["rows"][0][0].as_s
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

  def test_client_token_readonly_reads_its_env_var
    assert_nil RaftNodeServer.client_token_readonly
    ENV["TPDB_CLIENT_TOKEN_READONLY"] = "ro-token-value"
    assert_equal "ro-token-value", RaftNodeServer.client_token_readonly
    ENV["TPDB_CLIENT_TOKEN_READONLY"] = ""
    assert_nil RaftNodeServer.client_token_readonly
  ensure
    ENV.delete("TPDB_CLIENT_TOKEN_READONLY")
  end

  # S-01 (#227): the entropy floor is validated only at standalone
  # startup (run calls validate_client_tokens!); client_token itself
  # still returns short values so in-process paths keep working.
  def test_validate_client_tokens_enforces_the_length_floor
    assert RaftNodeServer::MIN_CLIENT_TOKEN_LENGTH >= 16
    # Unset is valid (loopback unauthenticated bind is gated elsewhere).
    RaftNodeServer.validate_client_tokens!(nil, nil)
    RaftNodeServer.validate_client_tokens!("a" * RaftNodeServer::MIN_CLIENT_TOKEN_LENGTH,
      "b" * RaftNodeServer::MIN_CLIENT_TOKEN_LENGTH)
    assert_raises_matching(ArgumentError, /TPDB_CLIENT_TOKEN is too short/) do
      RaftNodeServer.validate_client_tokens!("test", nil)
    end
    assert_raises_matching(ArgumentError, /TPDB_CLIENT_TOKEN_READONLY is too short/) do
      RaftNodeServer.validate_client_tokens!(nil, "short")
    end
    assert_raises_matching(ArgumentError, /minimum #{RaftNodeServer::MIN_CLIENT_TOKEN_LENGTH}/) do
      RaftNodeServer.validate_client_tokens!("a" * 15, nil)
    end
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

  def test_wildcard_raft_addr_is_substituted_with_the_remote_host_over_the_client_api
    # A pre-announce_addr joiner (or one whose source-host probe failed) sends
    # its wildcard bind address verbatim; the leader substitutes the observed
    # remote IP so the wildcard is never stored as a reachable member address.
    # The joiner is a real listening node on 127.0.0.1 so the membership change
    # can commit (the leader needs a majority ack).
    server = TCPServer.new("127.0.0.1", 0)
    join_port = server.local_address.port
    server.close
    dir = File.join(Dir.tempdir, "tpdb_join_subst_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    Dir.mkdir_p(dir)
    join_db = TrashPandaDB::SQL::Database.new(
      TrashPandaDB::Storage::Pager.new(File.join(dir, "data.db"))
    )
    joiner = TrashPandaDB::Replication::RaftNode.new(
      node_id: "n9", listen_addr: "127.0.0.1:#{join_port}", peers: [] of String,
      sql_db: join_db, data_dir: dir, joining: true
    )
    begin
      joiner.start
      with_client_api do |node, port|
        assert wait_for_client_api_leader(node)
        reply = client_api_request(port, "join",
          {"node_id" => "n9", "raft_addr" => "0.0.0.0:#{join_port}", "client_addr" => "[::]:9002"})
        assert_equal true, reply["ok"].as_bool
        assert_equal "127.0.0.1:#{join_port}", node.members["n9"][:raft]
        assert_equal "127.0.0.1:9002", node.members["n9"][:client]
      end
    ensure
      joiner.stop rescue nil
      Dir.glob(File.join(dir, "*")).each { |f| File.delete(f) rescue nil }
      Dir.delete(dir) rescue nil
    end
  end

  def test_wildcard_addr_is_kept_and_rejected_when_no_remote_host_is_known
    assert_equal({"0.0.0.0:9001", "0.0.0.0:9002"},
      RaftNodeServer.substituted_join_addrs("0.0.0.0:9001", "0.0.0.0:9002", nil))
    assert_raises_matching(ArgumentError, /wildcard/) do
      raft, client = RaftNodeServer.substituted_join_addrs("0.0.0.0:9001", "10.0.0.2:9002", nil)
      RaftNodeServer.validate_join_params("n2", raft, client)
    end
    assert_equal({"10.0.0.9:9001", "10.0.0.2:9002"},
      RaftNodeServer.substituted_join_addrs("0.0.0.0:9001", "10.0.0.2:9002", "10.0.0.9"))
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

class ClientApiJoinReplyActionTest < TPDBTest
  # The joiner-side classifier behind the --join retry loop: :finish must be
  # the *only* path to finish_joining, and an already-committed admission
  # retrying with the same addresses is :finish, never a hard failure.
  private def action(ok : Bool, error : String?) : Symbol
    raw = error ? %({"ok":#{ok},"error":#{error.to_json}}) : %({"ok":#{ok}})
    RaftNodeServer.join_reply_action(JSON.parse(raw), "n2", "10.0.0.2:9001", "10.0.0.2:9002")
  end

  def test_ok_finishes_joining
    assert_equal :finish, action(true, nil)
  end

  def test_idempotent_retry_with_the_same_addresses_finishes
    assert_equal :finish, action(false, "'n2' is already a member with raft=10.0.0.2:9001 client=10.0.0.2:9002")
  end

  def test_already_a_cluster_member_finishes
    # propose_add_node's own membership error surfacing when a retry races the
    # commit of its first attempt.
    assert_equal :finish, action(false, "'n2' is already a cluster member")
  end

  def test_conflicting_addresses_are_fatal
    assert_equal :fatal, action(false, "'n2' is already a member with raft=10.0.0.99:9001 client=10.0.0.2:9002")
    assert_equal :fatal, action(false, "'n2' is already a member with raft=10.0.0.2:9001 client=10.0.0.99:9002")
  end

  def test_joining_as_the_receiving_node_is_fatal
    assert_equal :fatal, action(false, "'n2' is already a member receiving this join")
  end

  def test_transient_errors_retry
    assert_equal :retry, action(false, "membership change in progress, retry in a moment")
    assert_equal :retry, action(false, "not the leader (leader=n1)")
    assert_equal :retry, action(false, "forward failed: connection refused")
  end

  def test_same_address_prefix_does_not_match_longer_port
    assert_equal :fatal, action(false, "'n2' is already a member with raft=10.0.0.2:9001 client=10.0.0.2:90020")
    assert_equal :fatal, action(false, "'n2' is already a member with raft=10.0.0.2:90010 client=10.0.0.2:9002")
  end

  def test_other_errors_are_fatal
    assert_equal :fatal, action(false, "raft_addr \"0.0.0.0:9001\" uses the wildcard host")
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


class ClientApiExposurePolicyTest < TPDBTest
  def test_loopback_hosts_are_recognised
    assert RaftNodeServer.loopback_host?("127.0.0.1")
    assert RaftNodeServer.loopback_host?("127.0.0.42")
    assert RaftNodeServer.loopback_host?("localhost")
    assert RaftNodeServer.loopback_host?("::1")
    refute RaftNodeServer.loopback_host?("0.0.0.0")
    refute RaftNodeServer.loopback_host?("::")
    refute RaftNodeServer.loopback_host?("10.0.0.1")
  end

  # S-03 (#241): a hostname that merely starts with "127." must not pass as
  # loopback — only the resolved addresses count. The injected resolver
  # stands in for attacker-controlled DNS without touching the network.
  def test_hostname_resolving_to_public_ip_is_not_loopback
    public_dns = ->(_h : String) { [Socket::IPAddress.new("203.0.113.7", 9002)] }
    refute RaftNodeServer.loopback_host?("127.attacker.example", public_dns)
    assert RaftNodeServer.client_bind_is_exposed?("127.attacker.example:9002", public_dns)
  end

  def test_hostname_resolving_only_to_loopback_is_loopback
    v4_dns = ->(_h : String) { [Socket::IPAddress.new("127.0.0.1", 9002)] }
    v6_dns = ->(_h : String) { [Socket::IPAddress.new("::1", 9002)] }
    mixed_dns = ->(_h : String) { [Socket::IPAddress.new("::1", 9002), Socket::IPAddress.new("127.0.0.1", 9002)] }
    assert RaftNodeServer.loopback_host?("localhost", v4_dns)
    assert RaftNodeServer.loopback_host?("localhost", v6_dns)
    assert RaftNodeServer.loopback_host?("localhost", mixed_dns)
  end

  # TCPServer may bind any resolved address, so one public answer among
  # loopback ones is still exposed.
  def test_hostname_with_any_public_resolution_is_not_loopback
    mixed = ->(_h : String) { [Socket::IPAddress.new("127.0.0.1", 9002), Socket::IPAddress.new("203.0.113.7", 9002)] }
    refute RaftNodeServer.loopback_host?("dual.example", mixed)
  end

  # Resolution failure (or no addresses) fails closed: treated as exposed
  # rather than silently allowed as loopback.
  def test_unresolvable_hostname_fails_closed
    empty_dns = ->(_h : String) { Array(Socket::IPAddress).new }
    raising_dns = ->(_h : String) { raise Socket::Addrinfo::Error.new("nope") }
    refute RaftNodeServer.loopback_host?("unresolvable.example", empty_dns)
    refute RaftNodeServer.loopback_host?("unresolvable.example", raising_dns)
    assert RaftNodeServer.client_bind_is_exposed?("unresolvable.example:9002", raising_dns)
  end

  # The literal fast path never consults the resolver, so a textual "127."
  # name that is not a valid literal IP (e.g. "127.0.0.256") cannot sneak
  # through it either — it falls to resolution, which here fails closed.
  def test_malformed_literal_is_not_loopback
    raising_dns = ->(_h : String) { raise Socket::Addrinfo::Error.new("nope") }
    refute RaftNodeServer.loopback_host?("127.0.0.256", raising_dns)
    refute RaftNodeServer.loopback_host?("999.1.2.3", raising_dns)
  end

  def test_unauthenticated_listener_only_allowed_on_loopback
    refute RaftNodeServer.unauthenticated_client_bind?("127.0.0.1:9002", nil)
    refute RaftNodeServer.unauthenticated_client_bind?("[::1]:9002", nil)
    assert RaftNodeServer.unauthenticated_client_bind?("0.0.0.0:9002", nil)
    assert RaftNodeServer.unauthenticated_client_bind?("[::]:9002", nil)
    assert RaftNodeServer.unauthenticated_client_bind?("10.0.0.2:9002", nil)
    refute RaftNodeServer.unauthenticated_client_bind?("0.0.0.0:9002", "secret")
  end

  # R-02 (#209): plaintext Raft is refused on non-loopback binds unless a
  # replication key is configured or --insecure-raft was passed explicitly.
  def test_plaintext_raft_refused_on_non_loopback_without_key_or_flag
    valid_key = "cd" * 32
    assert RaftNodeServer.raft_bind_requires_encryption?("0.0.0.0:9001", nil, false)
    assert RaftNodeServer.raft_bind_requires_encryption?("[::]:9001", nil, false)
    assert RaftNodeServer.raft_bind_requires_encryption?("10.0.0.2:9001", nil, false)
    # An empty key is not a configured key either; run() rejects it
    # separately via validate_replication_key! (see below) before this gate.
    assert RaftNodeServer.raft_bind_requires_encryption?("0.0.0.0:9001", "", false)
    # Loopback plaintext is allowed without a key.
    refute RaftNodeServer.raft_bind_requires_encryption?("127.0.0.1:9001", nil, false)
    refute RaftNodeServer.raft_bind_requires_encryption?("[::1]:9001", nil, false)
    refute RaftNodeServer.raft_bind_requires_encryption?("localhost:9001", nil, false)
    # A configured (non-empty) key satisfies the requirement on any bind.
    refute RaftNodeServer.raft_bind_requires_encryption?("0.0.0.0:9001", valid_key, false)
    # --insecure-raft is the explicit opt-out on any bind.
    refute RaftNodeServer.raft_bind_requires_encryption?("0.0.0.0:9001", nil, true)
    refute RaftNodeServer.raft_bind_requires_encryption?("10.0.0.2:9001", nil, true)
  end

  def test_validate_replication_key_rejects_empty_and_malformed_keys
    assert_raises_matching(ArgumentError, /TPDB_REPLICATION_KEY is set but empty/) do
      RaftNodeServer.validate_replication_key!("")
    end
    assert_raises(ArgumentError) { RaftNodeServer.validate_replication_key!("short") }
    assert_raises(ArgumentError) { RaftNodeServer.validate_replication_key!("zz" * 32) }
    # Unset and valid 64-char hex keys pass.
    RaftNodeServer.validate_replication_key!(nil)
    RaftNodeServer.validate_replication_key!("cd" * 32)
  end

  # R-12 (#231): the previous (rotating-out) key validates the same way --
  # unset fine, set-but-empty/malformed an error naming
  # TPDB_REPLICATION_KEY_PREVIOUS -- and must differ from the current key.
  def test_validate_replication_key_previous_rejects_empty_malformed_and_identical_keys
    assert_raises_matching(ArgumentError, /TPDB_REPLICATION_KEY_PREVIOUS is set but empty/) do
      RaftNodeServer.validate_replication_key_previous!("")
    end
    assert_raises(ArgumentError) { RaftNodeServer.validate_replication_key_previous!("short") }
    assert_raises(ArgumentError) { RaftNodeServer.validate_replication_key_previous!("zz" * 32) }
    assert_raises_matching(ArgumentError, /must differ/) do
      RaftNodeServer.validate_replication_key_previous!("cd" * 32, "cd" * 32)
    end
    # Unset and a distinct valid key pass.
    RaftNodeServer.validate_replication_key_previous!(nil)
    RaftNodeServer.validate_replication_key_previous!("cd" * 32, "ab" * 32)
    RaftNodeServer.validate_replication_key_previous!("CD" * 32, "ab" * 32)
  end
end
