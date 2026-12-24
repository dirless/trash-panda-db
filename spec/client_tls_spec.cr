ENV["CRYSTAL_SPEC_CONTEXT"] = "1"
require "./spec_helper"
require "../src/trashpandadb"

# S-02 (#228): optional TLS on the client listener. Certs are generated
# with the system openssl CLI into a per-test /tmp dir (SANs cover
# 127.0.0.1 and localhost so default hostname verification passes); the
# suite skips when no openssl binary is available rather than
# constraining CI. All traffic is localhost on ephemeral ports.

private def client_tls_tmp_dir : String
  dir = File.join(Dir.tempdir, "tpdb_client_tls_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
  Dir.mkdir_p(dir)
  dir
end

private def client_tls_free_port : Int32
  server = TCPServer.new("127.0.0.1", 0)
  port = server.local_address.port
  server.close
  port
end

private def generate_test_cert(dir : String) : {String, String}?
  openssl = Process.find_executable("openssl")
  return nil unless openssl
  cert = File.join(dir, "cert.pem")
  key = File.join(dir, "key.pem")
  status = Process.run(openssl, [
    "req", "-x509", "-newkey", "rsa:2048", "-nodes",
    "-keyout", key, "-out", cert, "-days", "1",
    "-subj", "/CN=localhost",
    "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1",
  ], output: Process::Redirect::Close, error: Process::Redirect::Close)
  return nil unless status.success? && File.exists?(cert) && File.exists?(key)
  {cert, key}
end

# Runs a 1-node RaftNode behind a TLS-wrapped client listener and yields
# the listener port. `token` is installed as TPDB_CLIENT_TOKEN for the
# duration (nil = unset). Returns the block's value.
private def with_client_tls_server(cert : String, key : String, token : String? = nil, &)
  previous = ENV["TPDB_CLIENT_TOKEN"]?
  if token
    ENV["TPDB_CLIENT_TOKEN"] = token
  else
    ENV.delete("TPDB_CLIENT_TOKEN")
  end
  RaftNodeServer.reset_auth_failures

  data_dir = client_tls_tmp_dir
  db = TrashPandaDB::SQL::Database.new(
    TrashPandaDB::Storage::Pager.new(File.join(data_dir, "data.db"))
  )
  node = TrashPandaDB::Replication::RaftNode.new(
    node_id: "n1",
    listen_addr: "127.0.0.1:#{client_tls_free_port}",
    peers: [] of String,
    client_peers: Hash(String, String).new,
    sql_db: db,
    data_dir: data_dir
  )
  plain = TCPServer.new("127.0.0.1", 0)
  server = RaftNodeServer.wrap_client_listener(plain, cert, key)
  begin
    spawn do
      loop do
        sock = server.accept? || break
        spawn do
          sock_io : IO = sock
          failed = false
          if ssl_sock = sock_io.as?(OpenSSL::SSL::Socket::Server)
            begin
              ssl_sock.accept
            rescue
              failed = true
              ssl_sock.close rescue nil
            end
          end
          RaftNodeServer.handle_client(sock_io, node, db) unless failed
        end
      end
    end
    node.start
    begin
      deadline = Time.instant + 6.seconds
      until node.role == TrashPandaDB::Replication::Role::Leader || Time.instant > deadline
        sleep 50.milliseconds
      end
      yield server.local_address.as(Socket::IPAddress).port
    ensure
      server.close rescue nil
    end
  ensure
    node.stop rescue nil
    Dir.glob("#{data_dir}/*").each { |f| File.delete(f) rescue nil }
    Dir.delete(data_dir) rescue nil
    if previous
      ENV["TPDB_CLIENT_TOKEN"] = previous
    else
      ENV.delete("TPDB_CLIENT_TOKEN")
    end
    RaftNodeServer.reset_auth_failures
  end
end

private def tls_client_request(port : Int32, ca : String, payload : String) : String
  sock = TrashPandaDB::ClientTLS.open_client("127.0.0.1", port, ca)
  begin
    sock.read_timeout = 10.seconds
    sock.write_timeout = 5.seconds
    sock.puts(payload)
    sock.flush # SSL sockets buffer writes (S-02 probe finding)
    sock.gets || ""
  ensure
    sock.close rescue nil
  end
end

class ClientTLSTest < TPDBTest
  def test_tls_client_can_query_and_token_still_required
    dir = client_tls_tmp_dir
    pair = generate_test_cert(dir)
    skip "openssl binary unavailable or cert generation failed" unless pair
    cert, key = pair
    begin
      with_client_tls_server(cert, key, token: "tlstesttoken") do |port|
        reply = JSON.parse(tls_client_request(port, cert,
          %({"action":"status","token":"tlstesttoken"})))
        assert_equal true, reply["ok"]?.try(&.as_bool?)

        reply = JSON.parse(tls_client_request(port, cert,
          %({"action":"status"})))
        assert_equal false, reply["ok"]?.try(&.as_bool?)
        assert_equal "unauthorized", reply["error"]?.try(&.as_s?)
      end
    ensure
      File.delete(cert) rescue nil
      File.delete(key) rescue nil
      Dir.delete(dir) rescue nil
    end
  end

  def test_plaintext_client_fails_on_tls_port
    dir = client_tls_tmp_dir
    pair = generate_test_cert(dir)
    skip "openssl binary unavailable or cert generation failed" unless pair
    cert, key = pair
    begin
      with_client_tls_server(cert, key) do |port|
        # A plaintext request must never be served: the handshake fails
        # server-side, so this either gets EOF or a TLS error, but never
        # the status JSON.
        reply = ""
        begin
          sock = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
          sock.read_timeout = 5.seconds
          sock.write_timeout = 5.seconds
          sock.puts(%({"action":"status"}))
          reply = sock.gets || ""
          sock.close rescue nil
        rescue IO::Error
          reply = ""
        end
        refute_includes reply, %("ok":true)
      end
    ensure
      File.delete(cert) rescue nil
      File.delete(key) rescue nil
      Dir.delete(dir) rescue nil
    end
  end

  def test_tls_config_validation
    # Exactly one of cert/key configured is rejected by parse_config.
    # parse_config exits the process on this path, so this is asserted
    # via the binary-level spec instead; here we cover the pure helpers.
    assert TrashPandaDB::ClientTLS.enabled?("1")
    assert TrashPandaDB::ClientTLS.enabled?("true")
    assert TrashPandaDB::ClientTLS.enabled?(" TRUE ")
    refute TrashPandaDB::ClientTLS.enabled?("0")
    refute TrashPandaDB::ClientTLS.enabled?("")
    refute TrashPandaDB::ClientTLS.enabled?(nil)

    previous = ENV[TrashPandaDB::ClientTLS::CERT_ENV]?
    ENV[TrashPandaDB::ClientTLS::CERT_ENV] = ""
    assert_nil TrashPandaDB::ClientTLS.env_value(TrashPandaDB::ClientTLS::CERT_ENV)
    ENV[TrashPandaDB::ClientTLS::CERT_ENV] = "x.pem"
    assert_equal "x.pem", TrashPandaDB::ClientTLS.env_value(TrashPandaDB::ClientTLS::CERT_ENV)
    if previous
      ENV[TrashPandaDB::ClientTLS::CERT_ENV] = previous
    else
      ENV.delete(TrashPandaDB::ClientTLS::CERT_ENV)
    end
  end

  def test_driver_dials_tls_and_verifies_cert
    # S-02: the RaftDriver honours ?tls=1 + ?tls_ca= end to end (not just the
    # ClientTLS helpers), and the server cert is verified — the same query
    # without a pinned CA must fail against the self-signed cert.
    dir = client_tls_tmp_dir
    pair = generate_test_cert(dir)
    skip "openssl binary unavailable or cert generation failed" unless pair
    cert, key = pair
    previous = ENV["TPDB_CLIENT_TOKEN"]?
    ENV["TPDB_CLIENT_TOKEN"] = "driver-tls-token"
    begin
      with_client_tls_server(cert, key, token: "driver-tls-token") do |port|
        DB.open "trashpandaraft://127.0.0.1:#{port}?tls=1&tls_ca=#{cert}" do |db|
          db.query("SELECT 1") { |rs| rs.move_next }
        end
        assert_raises(DB::Error) do
          DB.open "trashpandaraft://127.0.0.1:#{port}?tls=1" do |db|
            db.query("SELECT 1") { |rs| rs.move_next }
          end
        end
      end
    ensure
      if previous
        ENV["TPDB_CLIENT_TOKEN"] = previous
      else
        ENV.delete("TPDB_CLIENT_TOKEN")
      end
      File.delete(cert) rescue nil
      File.delete(key) rescue nil
      Dir.delete(dir) rescue nil
    end
  end

  def test_server_context_rejects_missing_files
    assert_raises(Exception) do
      TrashPandaDB::ClientTLS.server_context("/nonexistent/cert.pem", "/nonexistent/key.pem")
    end
  end
end
