ENV["CRYSTAL_SPEC_CONTEXT"] = "1"
require "./spec_helper"
require "../src/trashpandadb"

# Covers trashpandadb.cr startup validation that peer_config_spec /
# client_api_*_spec do not: argument/env parsing (RaftNodeServer.parse_config),
# env helpers, host:port splitting, join address announcement, bounded line
# reading, and the replication-key env path. check_snapshot and hammer
# subprocess coverage lives in cli_e2e_spec.cr. No Podman needed.

module CliSpecsHelpers
  CLI_ENV_KEYS = %w[
    NODE_ID RAFT_PORT CLIENT_PORT RAFT_PEERS CLIENT_PEERS DATA_DIR
    DNS_PEERS DNS_RAFT_PORT DNS_CLIENT_PORT DNS_MINIMUM_CLUSTER_SIZE
    TPDB_CLIENT_TOKEN TPDB_REPLICATION_KEY
    RAFT_ADVERTISE_ADDR CLIENT_ADVERTISE_ADDR
  ]

  def with_cli_env(saved : Hash(String, String?)) : Nil
    saved.each do |k, v|
      if v
        ENV[k] = v
      else
        ENV.delete(k)
      end
    end
  end

  def capture_cli_env : Hash(String, String?)
    CLI_ENV_KEYS.each_with_object(Hash(String, String?).new) do |k, h|
      h[k] = ENV[k]?
    end
  end

  def run_with_clean_env(argv : Array(String), env : Hash(String, String),
                         resolver : ((String, String, Int32, Int32, Int32) -> {Array(String), Hash(String, String), String?})? = nil) : RaftNodeServer::Config
    saved = capture_cli_env
    CLI_ENV_KEYS.each { |k| ENV.delete(k) }
    env.each { |k, v| ENV[k] = v }
    begin
      if resolver
        RaftNodeServer.parse_config(argv, resolver)
      else
        RaftNodeServer.parse_config(argv)
      end
    ensure
    with_cli_env(saved)
    end
  end

  def cli_free_port : Int32
    s = TCPServer.new("127.0.0.1", 0)
    p = s.local_address.port
    s.close
    p
  end
end

class TrashPandaDbParseConfigTest < TPDBTest
  include CliSpecsHelpers

  def test_defaults_from_env_and_flags
    cfg = run_with_clean_env(
      ["--peer", "n2=10.0.0.2:9001", "--peer", "n3=10.0.0.3:9001",
       "--client-peer", "n2=10.0.0.2:9002", "--client-peer", "n3=10.0.0.3:9002"],
      {"NODE_ID" => "n1", "RAFT_PORT" => "9101", "CLIENT_PORT" => "9102"})
    assert_equal "n1", cfg.node_id
    assert_equal "0.0.0.0:9101", cfg.raft_addr
    assert_equal "0.0.0.0:9102", cfg.client_addr
    assert_equal ["n2=10.0.0.2:9001", "n3=10.0.0.3:9001"], cfg.peers
    assert_equal({"n2" => "10.0.0.2:9002", "n3" => "10.0.0.3:9002"}, cfg.client_peers)
    assert_nil cfg.data_dir
    assert_nil cfg.join_addr
    assert_nil cfg.advertise_raft_addr
    assert_nil cfg.advertise_client_addr
    refute cfg.joining?
    refute cfg.insecure_raft
  end

  def test_advertise_flags_parse_and_override_env
    cfg = run_with_clean_env(
      ["--node-id", "n1",
       "--advertise-raft", "10.0.0.5:9001",
       "--advertise-client", "10.0.0.5:9002"],
      {"RAFT_ADVERTISE_ADDR" => "10.0.0.6:9001",
       "CLIENT_ADVERTISE_ADDR" => "10.0.0.6:9002"})
    assert_equal "10.0.0.5:9001", cfg.advertise_raft_addr
    assert_equal "10.0.0.5:9002", cfg.advertise_client_addr
  end

  def test_advertise_env_is_used_when_flags_absent
    cfg = run_with_clean_env([] of String,
      {"NODE_ID" => "n1",
       "RAFT_ADVERTISE_ADDR" => "db1.internal:9001",
       "CLIENT_ADVERTISE_ADDR" => "db1.internal:9002"})
    assert_equal "db1.internal:9001", cfg.advertise_raft_addr
    assert_equal "db1.internal:9002", cfg.advertise_client_addr
  end

  def test_advertise_ipv6_flags_parse
    cfg = run_with_clean_env(
      ["--node-id", "n1",
       "--advertise-raft", "[2001:db8::5]:9001",
       "--advertise-client", "[2001:db8::5]:9002"],
      {} of String => String)
    assert_equal "[2001:db8::5]:9001", cfg.advertise_raft_addr
    assert_equal "[2001:db8::5]:9002", cfg.advertise_client_addr
  end

  def test_insecure_raft_flag_parses
    cfg = run_with_clean_env(
      ["--node-id", "n9", "--raft", "0.0.0.0:9001", "--client", "127.0.0.1:9002", "--insecure-raft"],
      {} of String => String)
    assert cfg.insecure_raft
  end

  def test_flags_override_env
    cfg = run_with_clean_env(
      ["--node-id", "n9", "--raft", "127.0.0.1:7001", "--client", "127.0.0.1:7002",
       "--data-dir", "/tmp/tpdb-cli-data", "--join", "127.0.0.1:9002"],
      {"NODE_ID" => "n1", "DATA_DIR" => "/tmp/from-env"})
    assert_equal "n9", cfg.node_id
    assert_equal "127.0.0.1:7001", cfg.raft_addr
    assert_equal "127.0.0.1:7002", cfg.client_addr
    assert_equal "/tmp/tpdb-cli-data", cfg.data_dir
    assert_equal "127.0.0.1:9002", cfg.join_addr
    assert cfg.joining?
  end

  def test_env_peer_lists_are_merged_and_validated
    cfg = run_with_clean_env([] of String,
      {"NODE_ID" => "n1",
       "RAFT_PEERS" => "n2=10.0.0.2:9001, n3=10.0.0.3:9001",
       "CLIENT_PEERS" => "n2=10.0.0.2:9002"})
    assert_equal ["n2=10.0.0.2:9001", "n3=10.0.0.3:9001"], cfg.peers
    assert_equal "10.0.0.2:9002", cfg.client_peers["n2"]
  end

  def test_dns_peers_inject_resolver_peers_and_auto_assign_node_id
    seen_host = nil.as(String?)
    seen_min = nil.as(Int32?)
    resolver = ->(host : String, raft_host : String, rp : Int32, cp : Int32, m : Int32) {
      seen_host = host
      seen_min = m
      {["10.0.0.2=10.0.0.2:#{rp}", "10.0.0.3=10.0.0.3:#{rp}"],
       {"10.0.0.2" => "10.0.0.2:#{cp}", "10.0.0.3" => "10.0.0.3:#{cp}"},
       "10.0.0.1".as(String?)}
    }
    cfg = run_with_clean_env(
      ["--dns-peers", "db.example.com", "--dns-minimum-cluster-size", "3"],
      {"RAFT_PORT" => "9001"}, resolver)
    assert_equal "10.0.0.1", cfg.node_id
    assert_equal "10.0.0.1", cfg.own_ip
    assert_equal ["10.0.0.2=10.0.0.2:9001", "10.0.0.3=10.0.0.3:9001"], cfg.peers
    assert_equal "10.0.0.2:9002", cfg.client_peers["10.0.0.2"]
    assert_equal "db.example.com", seen_host
    assert_equal 3, seen_min
  end

  def test_dns_explicit_node_id_wins_over_auto_detected
    resolver = ->(host : String, raft_host : String, rp : Int32, cp : Int32, m : Int32) {
      empty = [] of String
      map = Hash(String, String).new
      {empty, map, "10.0.0.9".as(String?)}
    }
    cfg = run_with_clean_env(["--node-id", "mine", "--dns-peers", "db.example.com"],
      {} of String => String, resolver)
    assert_equal "mine", cfg.node_id
  end

  def test_dns_peers_passes_ipv6_wildcard_bind_host_to_resolver
    seen_raft_host = nil.as(String?)
    resolver = ->(host : String, raft_host : String, rp : Int32, cp : Int32, m : Int32) {
      seen_raft_host = raft_host
      {Array(String).new, Hash(String, String).new, "10.0.0.1".as(String?)}
    }
    cfg = run_with_clean_env(["--dns-peers", "db.example.com", "--raft", "[::]:9001"], {} of String => String, resolver)
    assert_equal "::", seen_raft_host
    assert_equal "10.0.0.1", cfg.node_id
  end

  def test_dns_peers_passes_plain_ipv6_bind_host_to_resolver
    seen_raft_host = nil.as(String?)
    resolver = ->(host : String, raft_host : String, rp : Int32, cp : Int32, m : Int32) {
      seen_raft_host = raft_host
      {Array(String).new, Hash(String, String).new, "2001:db8::1".as(String?)}
    }
    run_with_clean_env(["--dns-peers", "db.example.com", "--raft", "[2001:db8::1]:9001"], {} of String => String, resolver)
    assert_equal "2001:db8::1", seen_raft_host
  end

  def test_invalid_numeric_flags_raise_clean_option_errors
    ["--dns-raft-port", "--dns-client-port", "--dns-minimum-cluster-size"].each do |flag|
      ex = assert_raises(OptionParser::InvalidOption) do
        run_with_clean_env([flag, "abc"], {} of String => String)
      end
      assert_includes ex.message.to_s, flag
    end
    assert_raises(OptionParser::InvalidOption) do
      run_with_clean_env(["--dns-raft-port", "70000"], {} of String => String)
    end
    assert_raises(OptionParser::InvalidOption) do
      run_with_clean_env(["--dns-minimum-cluster-size", "0"], {} of String => String)
    end
  end

  def test_unknown_flag_raises_invalid_option
    assert_raises(OptionParser::InvalidOption) do
      run_with_clean_env(["--bogus-flag"], {"NODE_ID" => "n1"})
    end
  end

  def test_missing_flag_value_raises
    assert_raises(OptionParser::MissingOption) do
      run_with_clean_env(["--node-id"], {"NODE_ID" => "n1"})
    end
  end

  def test_help_banner_names_every_flag
    banner = RaftNodeServer.parse_config_banner
    assert_includes banner, "--node-id"
    assert_includes banner, "--peer"
    assert_includes banner, "--client-peer"
    assert_includes banner, "--dns-peers"
    assert_includes banner, "--join"
    assert_includes banner, "--data-dir"
    assert_includes banner, "--insecure-raft"
    assert_includes banner, "--advertise-raft"
    assert_includes banner, "--advertise-client"
  end
end

class TrashPandaDbMigrateCliTest < TPDBTest
  include CliSpecsHelpers

  private def v1_fixture(path : String) : Nil
    json = %({"version":1,"tables":[{"name":"t","col_names":["a"],"col_types":["INTEGER"],"col_not_nulls":[true],"pk_idx":-1,"auto_pk":false,"rows":[[1],[2]]}]})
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

  def test_run_migrate_success_reports_counts_and_returns_zero
    Dir.tempdir.tap do |base|
      path = File.join(base, "tpdb_migrate_ok_#{Process.pid}.tpdb")
      begin
        v1_fixture(path)
        out_io = IO::Memory.new
        err_io = IO::Memory.new
        status = RaftNodeServer.run_migrate([path], out_io, err_io)
        assert_equal 0, status
        assert_includes out_io.to_s, "1 table(s), 2 row(s)"
        assert err_io.to_s.empty?, "unexpected stderr: #{err_io}"
        # The file is now a current-format database.
        version = IO::ByteFormat::LittleEndian.decode(UInt32, File.read(path).to_slice[8, 4])
        assert_equal TrashPandaDB::Storage::DB_VERSION, version
      ensure
        File.delete(path) rescue nil
        File.delete("#{path}-wal") rescue nil
      end
    end
  end

  def test_run_migrate_usage_errors_return_one
    err_io = IO::Memory.new
    assert_equal 1, RaftNodeServer.run_migrate([] of String, IO::Memory.new, err_io)
    assert_includes err_io.to_s, "Usage: trashpandadb migrate <path>"
    err_io2 = IO::Memory.new
    assert_equal 1, RaftNodeServer.run_migrate(["a", "b"], IO::Memory.new, err_io2)
    assert_includes err_io2.to_s, "Usage: trashpandadb migrate <path>"
  end

  def test_run_migrate_missing_file_returns_one
    err_io = IO::Memory.new
    status = RaftNodeServer.run_migrate(["/nonexistent/tpdb_migrate_missing.tpdb"], IO::Memory.new, err_io)
    assert_equal 1, status
    assert_includes err_io.to_s, "ERROR: cannot migrate"
  end

  def test_run_migrate_refuses_current_format_file
    path = File.join(Dir.tempdir, "tpdb_migrate_cur_#{Process.pid}.tpdb")
    begin
      pager = TrashPandaDB::Storage::Pager.new(path)
      pager.checkpoint
      pager.close
      before = File.read(path)
      err_io = IO::Memory.new
      status = RaftNodeServer.run_migrate([path], IO::Memory.new, err_io)
      assert_equal 1, status
      assert_includes err_io.to_s, "only v1 files can be migrated"
      assert_equal before, File.read(path)
    ensure
      File.delete(path) rescue nil
      File.delete("#{path}-wal") rescue nil
    end
  end

  def test_banner_mentions_the_migrate_subcommand
    assert_includes RaftNodeServer.parse_config_banner, "trashpandadb migrate <path>"
  end
end

class TrashPandaDbEnvHelpersTest < TPDBTest
  include CliSpecsHelpers
  @saved : Hash(String, String?)?

  def setup
    @saved = capture_cli_env
    CLI_ENV_KEYS.each { |k| ENV.delete(k) }
  end

  def teardown
    with_cli_env(@saved.not_nil!)
  end

  def test_env_int_parses_negative_and_clamps_to_fallback_only_when_bad
    ENV["RAFT_PORT"] = "-5"
    assert_equal(-5, RaftNodeServer.env_int("RAFT_PORT", 9001))
    ENV["RAFT_PORT"] = "12x"
    assert_equal 9001, RaftNodeServer.env_int("RAFT_PORT", 9001)
  end

  def test_env_list_drops_empty_entries
    ENV["RAFT_PEERS"] = " a , ,b,, "
    assert_equal ["a", "b"], RaftNodeServer.env_list("RAFT_PEERS")
  end

  def test_env_or_and_present_treat_empty_as_unset
    assert_equal "fb", RaftNodeServer.env_or("NODE_ID", "fb")
    ENV["NODE_ID"] = ""
    assert_equal "fb", RaftNodeServer.env_or("NODE_ID", "fb")
    assert_nil RaftNodeServer.env_present("NODE_ID")
    ENV["NODE_ID"] = "n1"
    assert_equal "n1", RaftNodeServer.env_present("NODE_ID")
  end
end

class RaftNodeServerSplitHostPortTest < TPDBTest
  def test_plain_host_port
    assert_equal({"example.com", 9001}, RaftNodeServer.split_host_port("example.com:9001"))
    assert_equal({"127.0.0.1", 65535}, RaftNodeServer.split_host_port("127.0.0.1:65535"))
  end

  def test_bracketed_ipv6
    assert_equal({"::1", 9001}, RaftNodeServer.split_host_port("[::1]:9001"))
    assert_equal({"2001:db8::1", 9002}, RaftNodeServer.split_host_port("[2001:db8::1]:9002"))
  end

  def test_rejects_malformed_addresses
    ["", "host", "host:", ":9001", "host:0", "host:65536", "host:99999",
     "host:abc", "host:90x1", "a:b:c", "[::1]", "[::1]x:9001", "[::1]:0",
     "[]:9001", "host:-1"].each do |bad|
      assert_nil RaftNodeServer.split_host_port(bad), "expected nil for #{bad.inspect}"
    end
  end

  def test_wildcard_host_detection
    assert RaftNodeServer.wildcard_host?("0.0.0.0")
    assert RaftNodeServer.wildcard_host?("::")
    assert RaftNodeServer.wildcard_host?("::0")
    refute RaftNodeServer.wildcard_host?("127.0.0.1")
    refute RaftNodeServer.wildcard_host?("::1")
    refute RaftNodeServer.wildcard_host?("example.com")
  end

  def test_announce_addr_ipv6_reachable_host_is_bracketed
    assert_equal "[2001:db8::5]:9001", RaftNodeServer.announce_addr("0.0.0.0:9001", "2001:db8::5")
  end

  def test_announce_addr_keeps_unparsable_listen_addr
    assert_equal "garbage", RaftNodeServer.announce_addr("garbage", "10.0.0.9")
  end

  def test_substituted_join_addrs_substitutes_both_wildcards
    raft, client = RaftNodeServer.substituted_join_addrs("0.0.0.0:9001", "[::]:9002", "10.0.0.9")
    assert_equal "10.0.0.9:9001", raft
    assert_equal "10.0.0.9:9002", client
  end
end

class RaftNodeServerAdvertiseAddressTest < TPDBTest
  def test_explicit_advertise_wins_and_is_validated
    assert_equal "10.0.0.9:9001", RaftNodeServer.derive_advertise_addr(
      "--advertise-raft", "0.0.0.0:9001", "10.0.0.9:9001")
  end

  def test_non_wildcard_bind_is_used_verbatim
    called = false
    route = ->(h : String) { called = true; nil.as(String?) }
    interfaces = -> { called = true; ["10.0.0.7"] }
    assert_equal "10.1.2.3:9001", RaftNodeServer.derive_advertise_addr(
      "--advertise-raft", "10.1.2.3:9001", nil, [] of String, route, interfaces)
    assert_equal "db1.internal:9002", RaftNodeServer.derive_advertise_addr(
      "--advertise-client", "db1.internal:9002", nil, [] of String, route, interfaces)
    assert_equal "[2001:db8::3]:9001", RaftNodeServer.derive_advertise_addr(
      "--advertise-raft", "[2001:db8::3]:9001", nil, [] of String, route, interfaces)
    refute called, "non-wildcard bind must not consult route/interface resolvers"
  end

  def test_wildcard_bind_derives_from_first_routable_hint
    seen = [] of String
    route = ->(h : String) do
      seen << h
      h == "10.0.0.2" ? "10.0.0.9".as(String?) : nil.as(String?)
    end
    interfaces = -> { raise "interface fallback should not run" }
    assert_equal "10.0.0.9:9001", RaftNodeServer.derive_advertise_addr(
      "--advertise-raft", "0.0.0.0:9001", nil, ["10.0.0.2", "10.0.0.3"], route, interfaces)
    assert_equal ["10.0.0.2"], seen
  end

  def test_wildcard_bind_brackets_ipv6_derived_host
    route = ->(h : String) { "2001:db8::9".as(String?) }
    interfaces = -> { [] of String }
    assert_equal "[2001:db8::9]:9002", RaftNodeServer.derive_advertise_addr(
      "--advertise-client", "[::]:9002", nil, ["10.0.0.2"], route, interfaces)
  end

  def test_wildcard_falls_back_to_non_loopback_interface
    route = ->(h : String) { nil.as(String?) }
    interfaces = -> { ["127.0.0.1", "0.0.0.0", "10.0.0.7"] }
    assert_equal "10.0.0.7:9001", RaftNodeServer.derive_advertise_addr(
      "--advertise-raft", "0.0.0.0:9001", nil, ["10.0.0.2"], route, interfaces)
  end

  def test_wildcard_with_no_derivable_host_raises_actionable_error
    route = ->(h : String) { nil.as(String?) }
    interfaces = -> { ["127.0.0.1", "::1", "0.0.0.0"] }
    ex = assert_raises(ArgumentError) do
      RaftNodeServer.derive_advertise_addr(
        "--advertise-raft", "0.0.0.0:9001", nil, ["10.0.0.2"], route, interfaces)
    end
    assert_includes ex.message.to_s, "--advertise-raft"
    assert_includes ex.message.to_s, "--advertise-client"
  end

  def test_validate_advertise_addr_accepts_valid_addresses
    RaftNodeServer.validate_advertise_addr!("--advertise-raft", "10.0.0.2:9001")
    RaftNodeServer.validate_advertise_addr!("--advertise-client", "node-1.example_2:9002")
    RaftNodeServer.validate_advertise_addr!("--advertise-raft", "[2001:db8::1]:9001")
  end

  def test_validate_advertise_addr_rejects_malformed_and_wildcard
    ["", "not-an-addr", "host:", ":9001", "host:0", "host:65536",
     "host:abc", "bad host:9001", "0.0.0.0:9001", "[::]:9001"].each do |bad|
      assert_raises_matching(ArgumentError, /--advertise-raft/) do
        RaftNodeServer.validate_advertise_addr!("--advertise-raft", bad)
      end
    end
    ex = assert_raises(ArgumentError) do
      RaftNodeServer.validate_advertise_addr!("--advertise-client", "0.0.0.0:9002")
    end
    assert_includes ex.message.to_s, "wildcard"
  end

  def test_derive_rejects_invalid_explicit_advertise
    assert_raises_matching(ArgumentError, /--advertise-client/) do
      RaftNodeServer.derive_advertise_addr(
        "--advertise-client", "0.0.0.0:9002", "0.0.0.0:9002")
    end
  end

  def test_config_carries_advertise_fields
    cfg = RaftNodeServer::Config.new(
      "n1", "0.0.0.0:9001", "0.0.0.0:9002",
      [] of String, {} of String => String, nil, nil,
      advertise_raft_addr: "10.0.0.2:9001",
      advertise_client_addr: "10.0.0.2:9002")
    assert_equal "10.0.0.2:9001", cfg.advertise_raft_addr
    assert_equal "10.0.0.2:9002", cfg.advertise_client_addr
    legacy = RaftNodeServer::Config.new(
      "n1", "127.0.0.1:9001", "127.0.0.1:9002",
      [] of String, {} of String => String, nil, nil)
    assert_nil legacy.advertise_raft_addr
    assert_nil legacy.advertise_client_addr
  end
end

class RaftNodeServerReadBoundedLineTest < TPDBTest
  private def io_with(text : String) : IO::Memory
    IO::Memory.new(text)
  end

  def test_reads_normal_line_and_strips_cr
    assert_equal "hello", RaftNodeServer.read_bounded_line(io_with("hello\n"), 1024)
    assert_equal "hello", RaftNodeServer.read_bounded_line(io_with("hello\r\n"), 1024)
  end

  def test_line_at_exact_limit_is_accepted
    assert_equal "x" * 16, RaftNodeServer.read_bounded_line(io_with(("x" * 16) + "\n"), 16)
  end

  def test_line_over_limit_with_newline_raises_line_too_long
    assert_raises_matching(RaftNodeServer::LineTooLong, /16 byte limit/) do
      RaftNodeServer.read_bounded_line(io_with(("x" * 17) + "\n"), 16)
    end
  end

  def test_line_over_limit_without_newline_raises_line_too_long
    assert_raises_matching(RaftNodeServer::LineTooLong, /16 byte limit/) do
      RaftNodeServer.read_bounded_line(io_with("x" * 17), 16)
    end
  end

  def test_exact_limit_crlf_line_is_accepted
    assert_equal "x" * 16, RaftNodeServer.read_bounded_line(io_with(("x" * 16) + "\r\n"), 16)
  end

  def test_limit_counts_bytes_not_characters
    assert_equal "é" * 8, RaftNodeServer.read_bounded_line(io_with(("é" * 8) + "\n"), 16)
    assert_raises_matching(RaftNodeServer::LineTooLong, /16 byte limit/) do
      RaftNodeServer.read_bounded_line(io_with(("é" * 9) + "\n"), 16)
    end
  end

  def test_deadline_bounds_a_slow_trickling_reader
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    writer = TCPSocket.new("127.0.0.1", port, connect_timeout: 2.seconds)
    reader = server.accept.not_nil!
    begin
      spawn do
        10.times do
          writer.write_byte('x'.ord.to_u8)
          writer.flush
          sleep 40.milliseconds
        end
      rescue
      end
      assert_raises(IO::TimeoutError) do
        RaftNodeServer.read_bounded_line(reader, 1024, Time.instant + 120.milliseconds)
      end
    ensure
      writer.close rescue nil
      reader.close rescue nil
      server.close rescue nil
    end
  end

  def test_eof_without_newline_returns_partial_line
    assert_equal "partial", RaftNodeServer.read_bounded_line(io_with("partial"), 1024)
  end

  def test_empty_input_returns_nil
    assert_nil RaftNodeServer.read_bounded_line(io_with(""), 1024)
  end

  def test_empty_line_returns_empty_string
    assert_equal "", RaftNodeServer.read_bounded_line(io_with("\n"), 1024)
  end
end

class RaftNodeServerForwardingAndReplyBoundTest < TPDBTest
  def test_next_forward_wire_increments_hops_and_enforces_limit
    wire = %({"action":"propose","sql":"SELECT 1"})
    RaftNodeServer::MAX_FORWARD_HOPS.times do |i|
      nxt = RaftNodeServer.next_forward_wire(wire)
      refute_nil nxt
      assert_equal (i + 1).to_i64, JSON.parse(nxt.not_nil!)["_forward_hops"].as_i64
      wire = nxt.not_nil!
    end
    assert_nil RaftNodeServer.next_forward_wire(wire)
  end

  def test_bounded_reply_caps_oversized_responses
    ok = %({"ok":true,"rows":[]})
    assert_equal ok, RaftNodeServer.bounded_reply(ok)
    huge = "x" * (RaftNodeServer::MAX_CLIENT_REPLY_SIZE + 1)
    capped = JSON.parse(RaftNodeServer.bounded_reply(huge))
    assert_equal false, capped["ok"].as_bool
    assert_match /exceeds/, capped["error"].as_s
  end
end

class RaftNodeServerValidateJoinParamsTest < TPDBTest
  def test_accepts_valid_params
    RaftNodeServer.validate_join_params("n2", "10.0.0.2:9001", "10.0.0.2:9002")
    RaftNodeServer.validate_join_params("node-1.example_2", "h:9001", "h:9002")
  end

  def test_rejects_bad_node_ids
    ["", "-leading", ".leading", "has space", "semi;colon", "a" * 129].each do |bad|
      assert_raises_matching(ArgumentError, /node_id/) do
        RaftNodeServer.validate_join_params(bad, "10.0.0.2:9001", "10.0.0.2:9002")
      end
    end
  end

  def test_rejects_bad_raft_and_client_addrs
    assert_raises_matching(ArgumentError, /raft_addr/) do
      RaftNodeServer.validate_join_params("n2", "not-an-addr", "10.0.0.2:9002")
    end
    assert_raises_matching(ArgumentError, /client_addr/) do
      RaftNodeServer.validate_join_params("n2", "10.0.0.2:9001", "10.0.0.2:99999")
    end
    assert_raises_matching(ArgumentError, /wildcard/) do
      RaftNodeServer.validate_join_params("n2", "0.0.0.0:9001", "10.0.0.2:9002")
    end
  end
end

class RaftNodeServerValueToJsonEdgeTest < TPDBTest
  def test_bool_and_empty_blob_and_unicode
    assert_equal true, RaftNodeServer.value_to_json(true.as(TrashPandaDB::SQL::Value)).as_bool
    assert_equal false, RaftNodeServer.value_to_json(false.as(TrashPandaDB::SQL::Value)).as_bool
    assert_equal "blob", RaftNodeServer.value_to_json(Bytes.empty.as(TrashPandaDB::SQL::Value))["type"].as_s
    assert_equal "", RaftNodeServer.value_to_json(Bytes.empty.as(TrashPandaDB::SQL::Value))["hex"].as_s
    assert_equal "héllo", RaftNodeServer.value_to_json("héllo".as(TrashPandaDB::SQL::Value)).as_s
  end

  def test_blob_hex_is_lowercase_and_round_trips
    blob = Bytes[0x00_u8, 0xFF_u8, 0x10_u8]
    encoded = RaftNodeServer.value_to_json(blob.as(TrashPandaDB::SQL::Value))
    assert_equal "blob", encoded["type"].as_s
    hex = encoded["hex"].as_s
    assert_equal "00ff10", hex
    assert_equal blob, hex.hexbytes
  end

  def test_negative_int_and_zero_float
    assert_equal(-42_i64, RaftNodeServer.value_to_json((-42_i64).as(TrashPandaDB::SQL::Value)).as_i64)
    assert_in_delta 0.0, RaftNodeServer.value_to_json(0.0.as(TrashPandaDB::SQL::Value)).as_f, 0.0001
  end
end

class ReplicationKeyEnvTest < TPDBTest
  include CliSpecsHelpers

  def test_valid_hex_key_builds_cipher_via_from_hex
    cipher = TrashPandaDB::Replication::Cipher.from_hex("ab" * 32)
    refute_nil cipher
    assert_equal TrashPandaDB::Replication::Cipher::SALT_SIZE, cipher.salt.size
  end

  def test_from_hex_rejects_non_hex_64_char_key
    assert_raises(ArgumentError) { TrashPandaDB::Replication::Cipher.from_hex("zz" * 32) }
  end

  def test_raft_node_constructor_rejects_bad_replication_key_env
    saved = ENV["TPDB_REPLICATION_KEY"]?
    ENV["TPDB_REPLICATION_KEY"] = "short"
    begin
      assert_raises(ArgumentError) do
        TrashPandaDB::Replication::RaftNode.new(node_id: "n1", listen_addr: "127.0.0.1:#{cli_free_port}", peers: [] of String)
      end
    ensure
      if saved
        ENV["TPDB_REPLICATION_KEY"] = saved
      else
        ENV.delete("TPDB_REPLICATION_KEY")
      end
    end
  end

  def test_raft_node_constructor_accepts_valid_replication_key_env
    saved = ENV["TPDB_REPLICATION_KEY"]?
    ENV["TPDB_REPLICATION_KEY"] = "cd" * 32
    node = nil.as(TrashPandaDB::Replication::RaftNode?)
    begin
      node = TrashPandaDB::Replication::RaftNode.new(node_id: "n1", listen_addr: "127.0.0.1:#{cli_free_port}", peers: [] of String)
      refute_nil node
    ensure
      node.try(&.stop)
      if saved
        ENV["TPDB_REPLICATION_KEY"] = saved
      else
        ENV.delete("TPDB_REPLICATION_KEY")
      end
    end
  end
end
