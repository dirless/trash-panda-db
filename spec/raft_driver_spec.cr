ENV["CRYSTAL_SPEC_CONTEXT"] = "1"
require "./spec_helper"
require "./driver_spec"
require "../src/trashpandadb"

# A fake client-API TCP server: records every parsed request and replies
# with a caller-supplied JSON line (or, when reply_for is set, a per-request
# reply). Lets the specs pin RaftDriver's routing and decoding without a
# node, and against the in-process node (via with_driver_raft) for the
# round-trips the real server produces (real BLOBs are hex strings there).
class RaftDriverFakeServer
  getter requests : Array(JSON::Any)
  getter port : Int32

  def initialize(@reply : String)
    @reply_for = nil.as(Proc(JSON::Any, String)?)
    @requests = [] of JSON::Any
    @lock = Mutex.new
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn accept_loop
  end

  def initialize(&block : JSON::Any -> String)
    @reply = ""
    @reply_for = block
    @requests = [] of JSON::Any
    @lock = Mutex.new
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn accept_loop
  end

  def close
    @server.close rescue nil
  end

  def recorded : Array(JSON::Any)
    @lock.synchronize { @requests.dup }
  end

  def actions : Array(String)
    recorded.map { |r| r["action"].as_s }
  end

  private def accept_loop
    loop do
      sock = @server.accept? || break
      spawn handle(sock)
    end
  rescue IO::Error
  end

  private def handle(sock : TCPSocket)
    line = sock.gets
    return if line.nil?
    req = JSON.parse(line.not_nil!)
    @lock.synchronize { @requests << req }
    reply = @reply_for.try(&.call(req)) || @reply
    sock.puts(reply)
    sock.close
  rescue
    sock.close rescue nil
  end
end

module RaftDriverSpecHelpers
  def with_fake_raft_driver(reply : String, &)
    server = RaftDriverFakeServer.new(reply)
    begin
      DB.open "trashpandaraft://127.0.0.1:#{server.port}" do |db|
        yield db, server
      end
    ensure
      server.close
    end
  end

  def with_fake_raft_driver(reply_for : Proc(JSON::Any, String), &)
    server = RaftDriverFakeServer.new(&reply_for)
    begin
      DB.open "trashpandaraft://127.0.0.1:#{server.port}" do |db|
        yield db, server
      end
    ensure
      server.close
    end
  end

end

class RaftDriverRegistrationTest < TPDBTest
  include RaftDriverSpecHelpers
  def test_should_register_trashpandaraft_name
    assert_equal TrashPandaDB::RaftDriver, DB.driver_class("trashpandaraft")
  end

  def test_should_build_connection_from_host_port_uri
    uri = URI.parse("trashpandaraft://127.0.0.1:19002")
    assert_equal "127.0.0.1", uri.host
    assert_equal 19002, uri.port
    builder = TrashPandaDB::RaftDriver.new.connection_builder(uri)
    assert builder.is_a?(TrashPandaDB::RaftDriver::ConnectionBuilder)
    conn = builder.build
    assert conn.is_a?(TrashPandaDB::RaftDriver::Connection)
  end

  def test_host_without_port_uses_client_default_in_send_request
    # send_request falls back to port 9002 when the URI carries none; a
    # connection to a closed local port must surface as DB::Error from the
    # exec path (ok:false synthetic reply), not a raw socket exception.
    assert_raises_matching DB::Error, /.*(9002|Connection|connect).*/ do
      DB.open "trashpandaraft://127.0.0.1:1" do |db|
        db.exec "INSERT INTO t VALUES (1)"
      end
    end
  end
end

class RaftDriverRoutingTest < TPDBTest
  include RaftDriverSpecHelpers
  QUERY_OK = %({"ok":true,"cols":["v"],"rows":[[1]]})

  def test_select_routes_to_query
    with_fake_raft_driver(QUERY_OK) do |db, server|
      db.query("SELECT v FROM t") { |rs| rs.move_next }
      db.query("  select v from t") { |rs| rs.move_next }
      assert_equal ["query", "query"], server.actions
    end
  end

  def test_cte_select_routes_to_query
    with_fake_raft_driver(QUERY_OK) do |db, server|
      db.query("WITH x(v) AS (SELECT 1 AS v) SELECT v FROM x") { |rs| rs.move_next }
      assert_equal ["query"], server.actions
    end
  end

  def test_explain_and_pragma_route_to_query
    with_fake_raft_driver(QUERY_OK) do |db, server|
      db.query("EXPLAIN SELECT v FROM t") { |rs| rs.move_next }
      db.query("PRAGMA table_info(t)") { |rs| rs.move_next }
      assert_equal ["query", "query"], server.actions
    end
  end

  def test_non_select_query_routes_to_propose
    with_fake_raft_driver(QUERY_OK) do |db, server|
      db.query("INSERT INTO t VALUES (1)") { |rs| rs.move_next }
      assert_equal ["propose"], server.actions
    end
  end

  def test_exec_always_proposes_even_for_select
    with_fake_raft_driver(%({"ok":true,"rows_affected":1,"last_id":9})) do |db, server|
      db.exec "SELECT v FROM t"
      db.exec "INSERT INTO t VALUES (1)"
      assert_equal ["propose", "propose"], server.actions
    end
  end

  def test_with_raft_node_select_and_insert_round_trip
    with_driver_raft do |node, port|
      assert driver_raft_wait_leader(node)
      DB.open "trashpandaraft://127.0.0.1:#{port}" do |db|
        db.exec "CREATE TABLE routed (id INTEGER PRIMARY KEY, v TEXT)"
        result = db.exec "INSERT INTO routed VALUES (?, ?)", 3, "three"
        assert_equal 1_i64, result.rows_affected
        assert_equal 3_i64, result.last_insert_id
        assert_equal "three", db.query_one("SELECT v FROM routed WHERE id = 3", as: String)
      end
    end
  end
end

class RaftDriverDecodingTest < TPDBTest
  include RaftDriverSpecHelpers
  def test_query_decodes_cols_rows_and_typed_values
    reply = %({"ok":true,"cols":["i","f","s","n","b"],"rows":[[42,2.5,"hi",null,true],[7,1.5,"bye",null,false]]})
    with_fake_raft_driver(reply) do |db, _|
      db.query("SELECT i, f, s, n, b FROM t") do |rs|
        assert_equal 5, rs.column_count
        assert_equal "i", rs.column_name(0)
        assert_equal "f", rs.column_name(1)
        assert_equal "s", rs.column_name(2)
        assert_equal "n", rs.column_name(3)
        assert_equal "b", rs.column_name(4)

        assert rs.move_next
        assert_equal 42_i64, rs.read(Int64)
        assert_in_delta 2.5, rs.read(Float64), 0.0001
        assert_equal "hi", rs.read(String)
        assert_nil rs.read(String?)
        assert_equal 1_i64, rs.read(Int64)

        assert rs.move_next
        assert_equal 7_i64, rs.read(Int64)
        assert_in_delta 1.5, rs.read(Float64), 0.0001
        assert_equal "bye", rs.read(String)
        assert_nil rs.read(String?)
        assert_equal 0_i64, rs.read(Int64)

        refute rs.move_next
      end
    end
  end

  def test_query_decodes_string_as_is_including_blob_hex_from_server
    # On the wire BLOBs are hex strings (value_to_json in trashpandadb.cr)
    # and the driver's json_to_value has no BLOB branch, so they decode as
    # TEXT. Pin that (lossy) behavior rather than silently changing it.
    reply = %({"ok":true,"cols":["b"],"rows":[["deadbeef"]]})
    with_fake_raft_driver(reply) do |db, _|
      db.query("SELECT b FROM t") do |rs|
        assert rs.move_next
        assert_equal "deadbeef", rs.read(String)
      end
    end
  end

  def test_query_handles_missing_cols_and_rows
    with_fake_raft_driver(%({"ok":true})) do |db, _|
      db.query("SELECT 1") do |rs|
        assert_equal 0, rs.column_count
        refute rs.move_next
      end
    end
  end

  def test_exec_decodes_rows_affected_and_last_id
    with_fake_raft_driver(%({"ok":true,"rows_affected":3,"last_id":12})) do |db, _|
      result = db.exec("INSERT INTO t VALUES (1), (2), (3)")
      assert_equal 3_i64, result.rows_affected
      assert_equal 12_i64, result.last_insert_id
    end
  end

  def test_exec_defaults_rows_affected_and_last_id_to_zero
    with_fake_raft_driver(%({"ok":true})) do |db, _|
      result = db.exec("CREATE TABLE t (id INTEGER)")
      assert_equal 0_i64, result.rows_affected
      assert_equal 0_i64, result.last_insert_id
    end
  end

  def test_with_raft_node_reads_each_sql_value_type_through_driver
    with_driver_raft do |node, port|
      assert driver_raft_wait_leader(node)
      DB.open "trashpandaraft://127.0.0.1:#{port}" do |db|
        db.exec "CREATE TABLE vals (id INTEGER PRIMARY KEY, b BLOB, f REAL, v TEXT)"
        db.exec "INSERT INTO vals VALUES (1, X'DEADBEEF', 1.5, 'x')"
        db.exec "INSERT INTO vals VALUES (2, NULL, NULL, NULL)"
        db.query("SELECT b, f, v FROM vals ORDER BY id") do |rs|
          assert rs.move_next
          # Real server hex-encodes BLOBs; driver decodes JSON strings as TEXT.
          assert_equal "deadbeef", rs.read(String).downcase
          assert_in_delta 1.5, rs.read(Float64), 0.0001
          assert_equal "x", rs.read(String)
          assert rs.move_next
          assert_nil rs.read(String?)
          assert_nil rs.read(Float64?)
          assert_nil rs.read(String?)
          refute rs.move_next
        end
      end
    end
  end
end

class RaftDriverErrorTest < TPDBTest
  include RaftDriverSpecHelpers
  def test_query_error_reply_raises_db_error_with_server_message
    with_fake_raft_driver(%({"ok":false,"error":"no such table: t"})) do |db, _|
      assert_raises_matching DB::Error, /no such table: t/ do
        db.query("SELECT * FROM t") { |rs| rs.move_next }
      end
    end
  end

  def test_exec_error_reply_raises_db_error_with_server_message
    with_fake_raft_driver(%({"ok":false,"error":"constraint failed"})) do |db, _|
      assert_raises_matching DB::Error, /constraint failed/ do
        db.exec("INSERT INTO t VALUES (1)")
      end
    end
  end

  def test_error_reply_without_message_uses_fallback
    with_fake_raft_driver(%({"ok":false})) do |db, _|
      ex = assert_raises(DB::Error) { db.exec("INSERT INTO t VALUES (1)") }
      assert_match /Raft propose failed/, ex.to_s
      ex2 = assert_raises(DB::Error) { db.query("SELECT 1") { |rs| rs.move_next } }
      assert_match /Raft query failed/, ex2.to_s
    end
  end

  def test_with_raft_node_sql_error_propagates_as_db_error
    with_driver_raft do |node, port|
      assert driver_raft_wait_leader(node)
      DB.open "trashpandaraft://127.0.0.1:#{port}" do |db|
        db.exec "CREATE TABLE errs (id INTEGER PRIMARY KEY)"
        db.exec "INSERT INTO errs VALUES (1)"
        assert_raises(DB::Error) { db.exec "INSERT INTO errs VALUES (1)" }
        assert_raises(DB::Error) { db.query_one("SELECT * FROM missing_table", as: Int32) }
      end
    end
  end

  def test_unreachable_node_raises_db_error_not_socket_error
    assert_raises(DB::Error) do
      DB.open "trashpandaraft://127.0.0.1:1" do |db|
        db.exec "INSERT INTO t VALUES (1)"
      end
    end
  end
end

class RaftDriverCoercionTest < TPDBTest
  include RaftDriverSpecHelpers
  def test_unsupported_param_type_raises_db_error_for_query_and_exec
    with_fake_raft_driver(%({"ok":true,"cols":[],"rows":[]})) do |db, server|
      assert_raises_matching DB::Error, /TrashPandaDB: unsupported parameter type Hash/ do
        db.query("SELECT ?", {"a" => 1}) { |rs| rs.move_next }
      end
      assert_raises_matching DB::Error, /TrashPandaDB: unsupported parameter type Hash/ do
        db.exec("INSERT INTO t VALUES (?)", {"a" => 1})
      end
      # Coercion happens before any request is sent.
      assert_empty server.recorded
    end
  end

  def test_supported_param_types_are_encoded_for_server
    with_fake_raft_driver(%({"ok":true,"cols":["v"],"rows":[[1]]})) do |db, server|
      ts = Time.utc(2024, 1, 2, 3, 4, 5)
      db.query("SELECT v FROM t WHERE a=? AND b=? AND c=? AND d=? AND e=? AND f=? AND g=? AND h=? AND i=? AND j=?",
        nil, true, 7_i32, 8_i16, 9_i8, 10_u64, 11_u32, 1.5_f32, ts, Bytes[0xDE_u8])
      params = server.recorded.first["params"].as_a
      assert_equal 10, params.size
      assert params[0].raw.nil?
      assert_equal 1_i64, params[1].as_i64
      assert_equal 7_i64, params[2].as_i64
      assert_equal 8_i64, params[3].as_i64
      assert_equal 9_i64, params[4].as_i64
      assert_equal 10_i64, params[5].as_i64
      assert_equal 11_i64, params[6].as_i64
      assert_in_delta 1.5, params[7].as_f, 0.0001
      assert_equal ts.to_s(TrashPandaDB::DATE_FORMAT_SUBSECOND_Z), params[8].as_s
      assert_equal "blob", params[9]["type"].as_s
      assert_equal "de", params[9]["hex"].as_s
    end
  end

  def test_embedded_driver_rejects_same_unsupported_type
    # Parity anchor for #4: the embedded driver raises identically, so the
    # RaftDriver test above is not pinning a Raft-only quirk.
    with_db do |db|
      assert_raises_matching DB::Error, /TrashPandaDB: unsupported parameter type Hash/ do
        db.exec("INSERT INTO t VALUES (?)", {"a" => 1})
      end
    end
  end

  def test_with_raft_node_round_trips_coerced_params
    with_driver_raft do |node, port|
      assert driver_raft_wait_leader(node)
      DB.open "trashpandaraft://127.0.0.1:#{port}" do |db|
        db.exec "CREATE TABLE coerced (id INTEGER PRIMARY KEY, v TEXT, f REAL)"
        time = Time.utc(2024, 1, 2, 3, 4, 5)
        db.exec "INSERT INTO coerced VALUES (?, ?, ?)", 1_i32, "one", 2.5_f32
        db.exec "INSERT INTO coerced VALUES (?, ?, ?)", 2_i64, time, 3.5_f64
        assert_equal "one", db.query_one("SELECT v FROM coerced WHERE id = ?", 1_i32, as: String)
        assert_in_delta 2.5, db.query_one("SELECT f FROM coerced WHERE id = 1", as: Float64), 0.0001
        assert_equal time.to_s(TrashPandaDB::DATE_FORMAT_SUBSECOND_Z), db.query_one("SELECT v FROM coerced WHERE id = 2", as: String)
        # Bool and Bytes coerce the same way the embedded driver does.
        db.exec "CREATE TABLE flags (id INTEGER PRIMARY KEY, b BLOB)"
        db.exec "INSERT INTO flags VALUES (?, ?)", true, Bytes[0xAB_u8, 0xCD_u8]
        db.query("SELECT id, b FROM flags") do |rs|
          assert rs.move_next
          assert_equal 1_i64, rs.read(Int64)
          assert_equal "abcd", rs.read(String).downcase
        end
      end
    end
  end
end

class RaftDriverJsonDecodingRobustnessTest < TPDBTest
  include RaftDriverSpecHelpers

  def test_null_error_and_null_or_wrong_shape_fields_do_not_raise_type_cast
    with_fake_raft_driver(%({"ok":true,"cols":null,"rows":null})) do |db, _|
      db.query("SELECT 1") do |rs|
        assert_equal 0, rs.column_count
        refute rs.move_next
      end
    end

    with_fake_raft_driver(%({"ok":true,"rows_affected":null,"last_id":null})) do |db, _|
      res = db.exec("INSERT INTO t VALUES (1)")
      assert_equal 0_i64, res.rows_affected
      assert_equal 0_i64, res.last_insert_id
    end

    with_fake_raft_driver(%({"ok":false,"error":null})) do |db, _|
      ex = assert_raises(DB::Error) { db.exec("INSERT INTO t VALUES (1)") }
      assert_match /Raft propose failed/, ex.to_s
    end

    with_fake_raft_driver(%([1, 2])) do |db, _|
      assert_raises(DB::Error) { db.query("SELECT 1") { |rs| rs.move_next } }
    end
    with_fake_raft_driver(%(null)) do |db, _|
      assert_raises(DB::Error) { db.exec("INSERT INTO t VALUES (1)") }
    end
  end

  def test_wrong_typed_response_fields_fallback_instead_of_raising
    with_fake_raft_driver(%({"ok":true,"cols":"oops","rows":"oops"})) do |db, _|
      db.query("SELECT 1") do |rs|
        assert_equal 0, rs.column_count
        refute rs.move_next
      end
    end

    with_fake_raft_driver(%({"ok":true,"cols":["a"],"rows":[[1],null,"bad",[2]]})) do |db, _|
      vals = [] of Int64
      db.query("SELECT a FROM t") do |rs|
        rs.each { vals << rs.read(Int64) }
      end
      assert_equal [1_i64, 2_i64], vals
    end
  end

  def test_invalid_blob_hex_in_reply_raises_db_error
    with_fake_raft_driver(%({"ok":true,"cols":["b"],"rows":[[{"type":"blob","hex":"zz"}]]})) do |db, _|
      assert_raises_matching DB::Error, /blob/ do
        db.query("SELECT b FROM t") { |rs| rs.move_next }
      end
    end
    with_fake_raft_driver(%({"ok":true,"cols":["b"],"rows":[[{"type":"blob","hex":null}]]})) do |db, _|
      assert_raises_matching DB::Error, /blob/ do
        db.query("SELECT b FROM t") { |rs| rs.move_next }
      end
    end
  end

  def test_valid_blob_reply_decodes_to_bytes
    with_fake_raft_driver(%({"ok":true,"cols":["b"],"rows":[[{"type":"blob","hex":"deadbeef"}]]})) do |db, _|
      db.query("SELECT b FROM t") do |rs|
        assert rs.move_next
        assert_equal Bytes[0xDE_u8, 0xAD_u8, 0xBE_u8, 0xEF_u8], rs.read(Bytes)
      end
    end
  end

  def test_token_is_read_from_uri_query_then_env
    with_fake_raft_driver(%({"ok":true,"cols":[],"rows":[]})) do |db, server|
      db.query("SELECT 1") { |rs| rs.move_next }
      assert_nil server.recorded.first["token"]?
    end

    server = RaftDriverFakeServer.new(%({"ok":true,"cols":[],"rows":[]}))
    begin
      DB.open "trashpandaraft://127.0.0.1:#{server.port}?token=uritok" do |db|
        db.query("SELECT 1") { |rs| rs.move_next }
      end
      assert_equal "uritok", server.recorded.first["token"].as_s
    ensure
      server.close
    end

    previous = ENV["TPDB_CLIENT_TOKEN"]?
    ENV["TPDB_CLIENT_TOKEN"] = "envtok"
    begin
      with_fake_raft_driver(%({"ok":true,"cols":[],"rows":[]})) do |db, env_server|
        db.query("SELECT 1") { |rs| rs.move_next }
        assert_equal "envtok", env_server.recorded.first["token"].as_s
      end
    ensure
      if previous
        ENV["TPDB_CLIENT_TOKEN"] = previous
      else
        ENV.delete("TPDB_CLIENT_TOKEN")
      end
    end
  end

  def test_env_token_takes_precedence_over_uri_token
    # S-02 (#228): TPDB_CLIENT_TOKEN now wins when both are set; the
    # ?token= query param remains only as a no-env fallback.
    previous = ENV["TPDB_CLIENT_TOKEN"]?
    ENV["TPDB_CLIENT_TOKEN"] = "envtok"
    server = RaftDriverFakeServer.new(%({"ok":true,"cols":[],"rows":[]}))
    begin
      DB.open "trashpandaraft://127.0.0.1:#{server.port}?token=uritok" do |db|
        db.query("SELECT 1") { |rs| rs.move_next }
      end
      assert_equal "envtok", server.recorded.first["token"].as_s
    ensure
      server.close
      if previous
        ENV["TPDB_CLIENT_TOKEN"] = previous
      else
        ENV.delete("TPDB_CLIENT_TOKEN")
      end
    end
  end
end

class RaftDriverTransactionTest < TPDBTest
  include RaftDriverSpecHelpers
  def test_transactions_are_rejected_instead_of_proposing_global_begin_commit
    with_fake_raft_driver(%({"ok":true})) do |db, server|
      ex = assert_raises(DB::Error) { db.transaction { |_| } }
      assert_match /not supported/, ex.to_s
      assert_empty server.recorded
    end
  end

  def test_with_raft_node_transaction_is_rejected
    with_driver_raft do |node, port|
      assert driver_raft_wait_leader(node)
      DB.open "trashpandaraft://127.0.0.1:#{port}" do |db|
        ex = assert_raises(DB::Error) { db.transaction { |_| } }
        assert_match /not supported/, ex.to_s
      end
    end
  end
end
