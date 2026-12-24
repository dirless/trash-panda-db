ENV["CRYSTAL_SPEC_CONTEXT"] = "1"
require "./minitest_helper"
require "minitest/autorun"
require "../src/trashpandadb"

class SystemdUnitHardeningTest < TPDBTest
  UNIT_PATH = File.expand_path("../package/trashpandadb.service", __DIR__)

  @unit : String? = nil

  def unit
    @unit ||= File.read(UNIT_PATH)
  end

  def test_hardening_directives_present
    assert_includes unit, "ProtectSystem=strict"
    assert_includes unit, "ProtectHome=true"
    assert_includes unit, "PrivateTmp=true"
    assert_includes unit, "NoNewPrivileges=true"
    assert_includes unit, "StateDirectory=trashpandadb"
    # I-05 (#249): ReadWritePaths was redundant with StateDirectory.
    refute_includes unit, "ReadWritePaths="
    assert_includes unit, "RestrictNamespaces=true"
    assert_includes unit, "SystemCallFilter=@system-service"
    assert_includes unit, "RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX"
    assert_includes unit, "LimitNOFILE=65536"
  end

  def test_waits_for_network_online
    assert_includes unit, "Wants=network-online.target"
    assert_includes unit, "After=network-online.target"
    refute_includes unit, "After=network.target\n"
  end

  def test_no_shell_wrapper
    refute_includes unit, "/bin/sh"
    refute_includes unit, "sh -c"
  end

  def test_env_file_still_used
    assert_includes unit, "EnvironmentFile=/etc/trashpandadb/env"
    refute_includes unit, "EnvironmentFile=-/etc/trashpandadb/env"
  end

  def test_data_dir_has_default_so_missing_env_file_is_safe
    assert_includes unit, "Environment=DATA_DIR=/var/lib/trashpandadb"
    assert unit.index("Environment=DATA_DIR=").not_nil! < unit.index("EnvironmentFile=").not_nil!
  end

  def test_execstart_is_plain_binary_with_data_dir
    assert_includes unit, "ExecStart=/usr/bin/trashpandadb --data-dir ${DATA_DIR}"
  end
end

class RaftNodeServerEnvDefaultsTest < TPDBTest
  ENV_KEYS = %w[
    NODE_ID RAFT_PORT CLIENT_PORT RAFT_PEERS CLIENT_PEERS DATA_DIR
    DNS_PEERS DNS_MINIMUM_CLUSTER_SIZE DNS_RAFT_PORT DNS_CLIENT_PORT
  ]

  @saved = {} of String => String?

  def setup
    ENV_KEYS.each do |key|
      @saved[key] = ENV[key]?
      ENV.delete(key)
    end
  end

  def teardown
    ENV_KEYS.each do |key|
      value = @saved[key]
      if value
        ENV[key] = value
      else
        ENV.delete(key)
      end
    end
  end

  def test_env_int_falls_back_when_unset
    assert_equal 9001, RaftNodeServer.env_int("RAFT_PORT", 9001)
  end

  def test_env_int_reads_value
    ENV["RAFT_PORT"] = "9101"
    assert_equal 9101, RaftNodeServer.env_int("RAFT_PORT", 9001)
  end

  def test_env_int_non_numeric_falls_back
    ENV["RAFT_PORT"] = "not-a-port"
    assert_equal 9001, RaftNodeServer.env_int("RAFT_PORT", 9001)
  end

  def test_env_int_empty_falls_back
    ENV["RAFT_PORT"] = ""
    assert_equal 9001, RaftNodeServer.env_int("RAFT_PORT", 9001)
  end

  def test_env_list_splits_and_trims
    ENV["RAFT_PEERS"] = "n2=10.0.0.2:9001, n3=10.0.0.3:9001"
    assert_equal ["n2=10.0.0.2:9001", "n3=10.0.0.3:9001"], RaftNodeServer.env_list("RAFT_PEERS")
  end

  def test_env_list_empty_when_unset
    assert_equal [] of String, RaftNodeServer.env_list("RAFT_PEERS")
  end

  def test_env_present_nil_when_unset_or_empty
    assert_nil RaftNodeServer.env_present("DNS_PEERS")
    ENV["DNS_PEERS"] = ""
    assert_nil RaftNodeServer.env_present("DNS_PEERS")
    ENV["DNS_PEERS"] = "db.example.com"
    assert_equal "db.example.com", RaftNodeServer.env_present("DNS_PEERS")
  end

  def test_env_or
    assert_equal "", RaftNodeServer.env_or("NODE_ID", "")
    ENV["NODE_ID"] = "n1"
    assert_equal "n1", RaftNodeServer.env_or("NODE_ID", "")
  end
end
