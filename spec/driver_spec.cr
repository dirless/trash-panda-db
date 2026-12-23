ENV["CRYSTAL_SPEC_CONTEXT"] = "1"
require "./spec_helper"
require "../src/trashpandadb"

private def driver_raft_free_port : Int32
  server = TCPServer.new("127.0.0.1", 0)
  port = server.local_address.port
  server.close
  port
end

private def driver_raft_wait_leader(node : TrashPandaDB::Replication::RaftNode, timeout_ms : Int32 = 6000) : Bool
  deadline = Time.instant + timeout_ms.milliseconds
  while Time.instant < deadline
    return true if node.role == TrashPandaDB::Replication::Role::Leader
    sleep 50.milliseconds
  end
  false
end

private def with_driver_raft(& : TrashPandaDB::Replication::RaftNode, Int32 ->)
  previous = ENV["TPDB_CLIENT_TOKEN"]?
  ENV.delete("TPDB_CLIENT_TOKEN")
  data_dir = File.join(Dir.tempdir, "tpdb_driver_raft_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
  Dir.mkdir_p(data_dir)
  db = TrashPandaDB::SQL::Database.new(
    TrashPandaDB::Storage::Pager.new(File.join(data_dir, "data.db"))
  )
  node = TrashPandaDB::Replication::RaftNode.new(
    node_id: "n1",
    listen_addr: "127.0.0.1:#{driver_raft_free_port}",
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

class DriverTest < TPDBTest
  def test_should_register_trashpanda_name
    assert_equal TrashPandaDB::Driver, DB.driver_class("trashpanda")
  end

  def test_should_get_filename_from_uri
    skip "should get filename from uri"
  end

  def test_should_use_database_option_as_file_to_open
    with_db do |db|
      assert db.checkout.is_a?(TrashPandaDB::Connection)
      assert File.exists?(DB_FILENAME)
    end
  end

  def test_unprepared_exec_and_query_embedded
    with_db do |db|
      db.unprepared.exec "create table unprepared_test (id integer, name text)"
      db.unprepared.exec "insert into unprepared_test values (?, ?)", 1, "panda"
      assert_equal 1, db.unprepared.query_one("select id from unprepared_test where name = ?", "panda", as: Int32)
      assert_equal "panda", db.unprepared.query_one("select name from unprepared_test where id = ?", 1, as: String)
    end
  end

  def test_unprepared_exec_and_query_raft_driver
    with_driver_raft do |node, port|
      assert driver_raft_wait_leader(node)
      DB.open "trashpandaraft://127.0.0.1:#{port}" do |db|
        db.unprepared.exec "create table raft_unprepared (id integer, name text)"
        db.unprepared.exec "insert into raft_unprepared values (?, ?)", 1, "panda"
        assert_equal 1, db.unprepared.query_one("select id from raft_unprepared where name = ?", "panda", as: Int32)
        assert_equal "panda", db.unprepared.query_one("select name from raft_unprepared where id = ?", 1, as: String)
      end
    end
  end
end
