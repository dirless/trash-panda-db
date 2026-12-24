require "./spec_helper"

# Subprocess specs for hammer.cr and check_snapshot.cr error paths that the
# in-process specs cannot reach: hammer flag parsing (--help, bad flags,
# --connect to a dead cluster, chaos-without-Podman no-op) and check_snapshot
# malformed-input handling. Each run compiles the entrypoint once via
# `crystal run`; no Podman or live cluster is required except the connect
# test, which uses a fake TCP peer.

module CliE2eHelpers
  def cli_e2e_run(script : String, args : Array(String), timeout : Time::Span = 120.seconds) : {Bool, String, Int32}
    output = IO::Memory.new
    # S-02 (#228): the server entrypoint no-ops under CRYSTAL_SPEC_CONTEXT
    # (set by spec files that require it in-process); clear it so the
    # subprocess actually runs. Other scripts ignore the var.
    saved_ctx = ENV["CRYSTAL_SPEC_CONTEXT"]?
    ENV.delete("CRYSTAL_SPEC_CONTEXT")
    begin
      status = Process.run("crystal", ["run", script, "--no-color", "--"] + args,
        output: output, error: output)
    ensure
      ENV["CRYSTAL_SPEC_CONTEXT"] = saved_ctx if saved_ctx
    end
    code = status.success? ? 0 : 1
    {status.success?, output.to_s, code}
  end

  def cli_e2e_hammer : String
    File.expand_path("../src/hammer.cr", __DIR__)
  end

  def cli_e2e_check_snapshot : String
    File.expand_path("../src/check_snapshot.cr", __DIR__)
  end

  def cli_e2e_free_port : Int32
    s = TCPServer.new("127.0.0.1", 0)
    p = s.local_address.port
    s.close
    p
  end

  def cli_e2e_tmp_dir(prefix : String) : String
    dir = File.join(Dir.tempdir, "#{prefix}_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    Dir.mkdir_p(dir)
    dir
  end

  def cli_e2e_cleanup(dir : String) : Nil
    Dir.glob(File.join(dir, "*")).each { |f| File.delete(f) rescue nil }
    Dir.delete(dir) rescue nil
  end
end

class HammerCliTest < TPDBTest
  include CliE2eHelpers

  def test_help_lists_all_flags_and_exits_zero
    ok, output_text, _ = cli_e2e_run(cli_e2e_hammer, ["--help"])
    assert ok, "hammer --help failed: #{output_text}"
    assert_includes output_text, "--nodes"
    assert_includes output_text, "--writers"
    assert_includes output_text, "--duration"
    assert_includes output_text, "--connect"
    assert_includes output_text, "--chaos"
    assert_includes output_text, "--chaos-interval"
    assert_includes output_text, "--chaos-recover"
    assert_includes output_text, "--chaos-min-alive"
    assert_includes output_text, "--persistent"
    assert_includes output_text, "--encrypt"
    assert_includes output_text, "--key"
    assert_includes output_text, "--image"
    assert_includes output_text, "--build"
    assert_includes output_text, "--keep"
  end

  def test_unknown_flag_is_an_error
    _ok, output_text, _ = cli_e2e_run(cli_e2e_hammer, ["--no-such-flag"])
    assert_includes output_text, "Invalid option"
  end

  def test_connect_to_dead_cluster_aborts_with_no_leader
    port = cli_e2e_free_port
    ok, output_text, _ = cli_e2e_run(cli_e2e_hammer,
      ["--connect", "127.0.0.1:#{port}", "--chaos", "--writers", "1", "--duration", "1"])
    refute ok
    assert_includes output_text, "No leader elected"
  end

  def test_connect_with_bad_address_aborts_before_hammering
    ok, output_text, _ = cli_e2e_run(cli_e2e_hammer, ["--connect", "not-an-address"])
    refute ok
    assert_includes output_text, "No leader elected"
  end
end

class HammerFakeClusterTest < TPDBTest
  include CliE2eHelpers

  # A minimal fake client-API peer: answers "status" with Leader role and
  # "propose" ok, everything else ok=false. Enough for hammer to pass
  # leader-election + schema and enter the write phase, then fail verify
  # (counts missing) and exit 1 — proving --connect request generation and
  # round-robin addressing without a real Raft cluster or Podman.
  def test_connect_mode_hammers_fake_peer_and_reports_verification_failure
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    seen_sql = [] of String
    seen_actions = [] of String
    mutex = Mutex.new
    spawn do
      loop do
        sock = server.accept? || break
        spawn do
          line = sock.gets
          if line
            begin
              req = JSON.parse(line)
              action = req["action"]?.try(&.as_s?) || ""
              mutex.synchronize do
                seen_actions << action
                seen_sql << (req["sql"]?.try(&.as_s?) || "")
              end
              reply = case action
                      when "status"
                        %({"ok":true,"role":"Leader","commit_index":0,"last_applied":0,"log_last_index":0,"log_base_index":0,"snapshot_last_index":0,"has_snapshot_file":false,"heartbeat_ms":0,"peers":{},"members":{}})
                      when "propose"
                        %({"ok":true,"rows_affected":1,"last_id":1})
                      when "local_query"
                        %({"ok":true,"cols":["count(*)"],"rows":[[0]]})
                      else
                        %({"ok":false,"error":"fake"})
                      end
            rescue
              reply = %({"ok":false,"error":"fake parse"})
            end
            sock.puts(reply) rescue nil
          end
          sock.close rescue nil
        end
      end
    end

    begin
      ok, output_text, _ = cli_e2e_run(cli_e2e_hammer,
        ["--connect", "127.0.0.1:#{port}", "--writers", "2", "--duration", "1"])
      # Fake peer never stores rows, so verify must fail (exit 1).
      refute ok, "expected hammer verify to fail against stateless fake: #{output_text}"
      assert_includes output_text, "Connecting to existing cluster"
      assert_includes output_text, "leader:"
      assert_includes output_text, "Hammering"
      assert_includes output_text, "Write phase complete"
      mutex.synchronize do
        assert_includes seen_actions, "status"
        assert seen_actions.includes?("propose"), "expected propose, saw #{seen_actions.inspect}"
        assert seen_sql.any? { |s| s.includes?("CREATE TABLE hammer") }, "schema sql: #{seen_sql.inspect}"
        assert seen_sql.any? { |s| s.includes?("INSERT INTO hammer") }, "insert sql: #{seen_sql.inspect}"
      end
    ensure
      server.close rescue nil
    end
  end
end

class MigrateCliE2eTest < TPDBTest
  include CliE2eHelpers

  private def migrate_binary : String
    File.expand_path("../src/trashpandadb.cr", __DIR__)
  end

  private def write_v1_fixture(path : String) : Nil
    json = %({"version":1,"tables":[{"name":"t","col_names":["a"],"col_types":["INTEGER"],"col_not_nulls":[true],"pk_idx":-1,"auto_pk":false,"rows":[[1]]}]})
    header = Bytes.new(64)
    "TPANDADB".to_slice.copy_to(header[0, 8])
    IO::ByteFormat::LittleEndian.encode(1_u32, header[8, 4])
    IO::ByteFormat::LittleEndian.encode(1_u32, header[12, 4])
    File.open(path, "wb") do |f|
      f.write(header)
      page = Bytes.new(4096)
      json.to_slice.copy_to(page[0, json.bytesize])
      f.write(page)
    end
  end

  def test_migrate_subcommand_succeeds_and_rewrites_header
    dir = cli_e2e_tmp_dir("tpdb_migrate_e2e")
    begin
      path = File.join(dir, "v1.tpdb")
      write_v1_fixture(path)
      ok, output_text, _ = cli_e2e_run(migrate_binary, ["migrate", path])
      assert ok, "trashpandadb migrate failed: #{output_text}"
      assert_includes output_text, "Migrated"
      version = IO::ByteFormat::LittleEndian.decode(UInt32, File.read(path).to_slice[8, 4])
      assert_equal TrashPandaDB::Storage::DB_VERSION, version
    ensure
      cli_e2e_cleanup(dir)
    end
  end

  def test_migrate_subcommand_without_path_fails_with_usage
    ok, output_text, _ = cli_e2e_run(migrate_binary, ["migrate"])
    refute ok
    assert_includes output_text, "Usage: trashpandadb migrate <path>"
  end
end

class ClientTlsCliE2eTest < TPDBTest
  include CliE2eHelpers

  # S-02 (#228): exactly one of --client-tls-cert/--client-tls-key is a fatal
  # startup error, per the both-or-neither rule in parse_config. Options are
  # given on an otherwise valid loopback command line (127.0.0.1 client, no
  # token needed) so the mismatch check is what fires; parse_config exits
  # before any listener is bound, so this is a fast subprocess run.
  def test_only_one_of_client_tls_cert_key_is_a_startup_error
    binary = File.expand_path("../src/trashpandadb.cr", __DIR__)
    [%w[--client-tls-cert /nonexistent/cert.pem],
     %w[--client-tls-key /nonexistent/key.pem]].each do |extra|
      ok, output_text, _ = cli_e2e_run(binary,
        ["--node-id", "n1", "--raft", "127.0.0.1:#{cli_e2e_free_port}",
         "--client", "127.0.0.1:#{cli_e2e_free_port}"] + extra)
      refute ok, "expected exit failure for #{extra.join(' ')}: #{output_text}"
      assert_includes output_text, "--client-tls-cert and --client-tls-key must be given together"
    end
  end
end

class CheckSnapshotEdgeTest < TPDBTest
  include CliE2eHelpers
  @dirs = [] of String

  def setup
    @dirs = [] of String
  end

  def teardown
    @dirs.each { |d| cli_e2e_cleanup(d) }
  end

  private def fixture_dir : String
    dir = cli_e2e_tmp_dir("tpdb_checksnp_edge")
    @dirs << dir
    dir
  end

  def run_check(dir : String) : {Bool, String}
    ok, output_text, _ = cli_e2e_run(cli_e2e_check_snapshot, [dir])
    {ok, output_text}
  end

  def test_malformed_state_json_raises_parse_error
    dir = fixture_dir
    File.write(File.join(dir, "raft_state.json"), "this is not json")
    ok, output_text = run_check(dir)
    refute ok
    assert_includes output_text, "JSON::ParseException"
  end

  def test_malformed_log_line_raises_parse_error
    dir = fixture_dir
    File.write(File.join(dir, "raft_log.jsonl"), "not json\n")
    ok, output_text = run_check(dir)
    refute ok
    assert_includes output_text, "JSON::ParseException"
  end

  def test_log_with_single_entry_prints_it_without_ellipsis_tail
    dir = fixture_dir
    File.write(File.join(dir, "raft_log.jsonl"),
      %({"index":5,"term":2,"entry_type":"command","sql":"SELECT 1"}\n))
    ok, output_text = run_check(dir)
    assert ok, "check_snapshot failed: #{output_text}"
    assert_includes output_text, "entries: 1"
    assert_includes output_text, "idx=5"
    refute_includes output_text, "[-1]"
  end

  def test_log_sql_is_truncated_to_80_chars
    dir = fixture_dir
    long_sql = "x" * 120
    File.write(File.join(dir, "raft_log.jsonl"),
      %({"index":1,"term":1,"sql":#{long_sql.to_json}}\n))
    ok, output_text = run_check(dir)
    assert ok, "check_snapshot failed: #{output_text}"
    assert_includes output_text, "x" * 80
    refute_includes output_text, "x" * 81
  end

  def test_corrupt_snapshot_db_is_reported_not_fatal
    dir = fixture_dir
    File.write(File.join(dir, "raft_snapshot.db"), "not a database at all")
    ok, output_text = run_check(dir)
    assert ok, "check_snapshot should survive corrupt db: #{output_text}"
    assert_includes output_text, "=== Opening snapshot DB ==="
    assert_includes output_text, "Error opening snapshot"
  end

  def test_nonexistent_dir_reports_missing_files_and_errors_on_open
    dir = File.join(Dir.tempdir, "tpdb_checksnp_missing_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
    ok, output_text = run_check(dir)
    assert ok, "check_snapshot failed: #{output_text}"
    assert_includes output_text, "=== Snapshot ==="
    assert_includes output_text, "=== Opening snapshot DB ==="
    assert_includes output_text, "Error opening snapshot"
  end
end
