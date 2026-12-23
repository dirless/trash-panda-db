require "./spec_helper"
require "../src/trashpandadb"

PEER_RAFT_PORT   = 9001
PEER_CLIENT_PORT = 9002

class RaftNodeServerValidateExplicitPeersTest < TPDBTest
  def test_raises_when_a_peer_id_matches_the_node
    assert_raises_matching(ArgumentError, /own ID/) do
      RaftNodeServer.validate_explicit_peers!("n1", ["n1=10.0.0.1:9001", "n2=10.0.0.2:9001"])
    end
  end

  def test_raises_only_for_the_matching_id_not_all_peers
    ex = assert_raises(ArgumentError) do
      RaftNodeServer.validate_explicit_peers!("n2", ["n1=10.0.0.1:9001", "n2=10.0.0.2:9001"])
    end
    assert_includes ex.message.to_s, "n2=10.0.0.2:9001"
    refute_includes ex.message.to_s, "n1="
  end

  def test_passes_when_no_peer_id_matches_the_node
    RaftNodeServer.validate_explicit_peers!("n1", ["n2=10.0.0.2:9001", "n3=10.0.0.3:9001"])
  end

  def test_passes_with_an_empty_peer_list
    RaftNodeServer.validate_explicit_peers!("n1", [] of String)
  end
end

class RaftNodeParsePeerSpecTest < TPDBTest
  def test_missing_equals_raises_argument_error_naming_the_bad_spec
    ["n2", "10.0.0.2:9001", ""].each do |bad|
      ex = assert_raises(ArgumentError) do
        TrashPandaDB::Replication::RaftNode.parse_peer_spec(bad)
      end
      assert_includes ex.message.to_s, bad unless bad.empty?
      assert_includes ex.message.to_s, "id=host:port"
    end
  end

  def test_empty_id_raises_argument_error
    ex = assert_raises(ArgumentError) do
      TrashPandaDB::Replication::RaftNode.parse_peer_spec("=10.0.0.2:9001")
    end
    assert_includes ex.message.to_s, "=10.0.0.2:9001"
    assert_includes ex.message.to_s, "id=host:port"
  end

  def test_empty_addr_raises_argument_error
    ex = assert_raises(ArgumentError) do
      TrashPandaDB::Replication::RaftNode.parse_peer_spec("n2=")
    end
    assert_includes ex.message.to_s, "n2="
    assert_includes ex.message.to_s, "id=host:port"
  end

  def test_addr_without_port_raises_argument_error
    ex = assert_raises(ArgumentError) do
      TrashPandaDB::Replication::RaftNode.parse_peer_spec("n2=10.0.0.2")
    end
    assert_includes ex.message.to_s, "n2=10.0.0.2"
    assert_includes ex.message.to_s, "id=host:port"
  end

  def test_addr_with_empty_host_raises_argument_error
    assert_raises_matching(ArgumentError, /n2=:9001/) do
      TrashPandaDB::Replication::RaftNode.parse_peer_spec("n2=:9001")
    end
  end

  def test_addr_with_empty_port_raises_argument_error
    assert_raises_matching(ArgumentError, /n2=10\.0\.0\.2:/) do
      TrashPandaDB::Replication::RaftNode.parse_peer_spec("n2=10.0.0.2:")
    end
  end

  def test_valid_spec_parses
    assert_equal({"n2", "10.0.0.2:9001"}, TrashPandaDB::Replication::RaftNode.parse_peer_spec("n2=10.0.0.2:9001"))
  end

  def test_raft_node_constructor_rejects_malformed_peer
    assert_raises_matching(ArgumentError, /id=host:port/) do
      TrashPandaDB::Replication::RaftNode.new("n1", "127.0.0.1:9001", ["n2"])
    end
  end

  def test_validate_explicit_peers_rejects_malformed_peer
    assert_raises_matching(ArgumentError, /id=host:port/) do
      RaftNodeServer.validate_explicit_peers!("n1", ["n2"])
    end
  end
end

class RaftNodeServerBuildPeerConfigMinimumClusterSizeGuardTest < TPDBTest
  def test_accepts_exactly_the_minimum_number_of_ips
    ips = ["10.0.0.1", "10.0.0.2", "10.0.0.3"]
    specs, _, _ = RaftNodeServer.build_peer_config(ips, nil, PEER_RAFT_PORT, PEER_CLIENT_PORT, 3)
    assert_equal 3, specs.size
  end

  def test_accepts_more_ips_than_the_minimum
    ips = ["10.0.0.1", "10.0.0.2", "10.0.0.3", "10.0.0.4", "10.0.0.5"]
    specs, _, _ = RaftNodeServer.build_peer_config(ips, nil, PEER_RAFT_PORT, PEER_CLIENT_PORT, 3)
    assert_equal 5, specs.size
  end

  def test_rejects_fewer_ips_than_the_minimum
    ips = ["10.0.0.1", "10.0.0.2"]
    assert_raises_matching(ArgumentError, /dns-minimum-cluster-size/) do
      RaftNodeServer.build_peer_config(ips, nil, PEER_RAFT_PORT, PEER_CLIENT_PORT, 3)
    end
  end

  def test_rejects_a_single_ip_when_minimum_is_3
    assert_raises(ArgumentError) do
      RaftNodeServer.build_peer_config(["10.0.0.1"], nil, PEER_RAFT_PORT, PEER_CLIENT_PORT, 3)
    end
  end

  def test_rejects_an_empty_ip_list
    assert_raises_matching(ArgumentError, /empty/) do
      RaftNodeServer.build_peer_config([] of String, nil, PEER_RAFT_PORT, PEER_CLIENT_PORT, 1)
    end
  end

  def test_accepts_a_single_ip_when_minimum_is_1
    specs, _, _ = RaftNodeServer.build_peer_config(["10.0.0.1"], nil, PEER_RAFT_PORT, PEER_CLIENT_PORT, 1)
    assert_equal 1, specs.size
  end
end

class RaftNodeServerBuildPeerConfigOwnIpExclusionTest < TPDBTest
  def test_excludes_own_ip_from_peers
    ips = ["10.0.0.1", "10.0.0.2", "10.0.0.3"]
    specs, client_map, own = RaftNodeServer.build_peer_config(ips, "10.0.0.1", PEER_RAFT_PORT, PEER_CLIENT_PORT, 3)
    assert_equal "10.0.0.1", own
    refute_includes specs, "10.0.0.1=10.0.0.1:9001"
    assert_equal 2, specs.size
    refute client_map.has_key?("10.0.0.1")
  end

  def test_treats_all_ips_as_peers_when_own_ip_is_nil
    ips = ["10.0.0.1", "10.0.0.2", "10.0.0.3"]
    specs, client_map, own = RaftNodeServer.build_peer_config(ips, nil, PEER_RAFT_PORT, PEER_CLIENT_PORT, 3)
    assert_nil own
    assert_equal 3, specs.size
    assert_equal 3, client_map.size
  end

  def test_handles_own_ip_not_present_in_the_ip_list
    ips = ["10.0.0.1", "10.0.0.2", "10.0.0.3"]
    specs, _, own = RaftNodeServer.build_peer_config(ips, "10.0.0.99", PEER_RAFT_PORT, PEER_CLIENT_PORT, 3)
    assert_equal "10.0.0.99", own
    assert_equal 3, specs.size
  end
end

class RaftNodeServerBuildPeerConfigPeerSpecFormatTest < TPDBTest
  def test_builds_raft_specs_as_id_ip_port
    ips = ["10.0.0.2", "10.0.0.3"]
    specs, _, _ = RaftNodeServer.build_peer_config(ips, nil, PEER_RAFT_PORT, PEER_CLIENT_PORT, 2)
    assert_includes specs, "10.0.0.2=10.0.0.2:9001"
    assert_includes specs, "10.0.0.3=10.0.0.3:9001"
  end

  def test_builds_client_map_as_ip_ip_port
    ips = ["10.0.0.2", "10.0.0.3"]
    _, client_map, _ = RaftNodeServer.build_peer_config(ips, nil, PEER_RAFT_PORT, PEER_CLIENT_PORT, 2)
    assert_equal "10.0.0.2:9002", client_map["10.0.0.2"]
    assert_equal "10.0.0.3:9002", client_map["10.0.0.3"]
  end

  def test_respects_custom_ports
    ips = ["192.168.1.10"]
    specs, client_map, _ = RaftNodeServer.build_peer_config(ips, nil, 7001, 7002, 1)
    assert_equal "192.168.1.10=192.168.1.10:7001", specs.first
    assert_equal "192.168.1.10:7002", client_map["192.168.1.10"]
  end

  def test_brackets_ipv6_addresses_in_specs_and_client_map
    ips = ["2001:db8::2", "2001:db8::3"]
    specs, client_map, _ = RaftNodeServer.build_peer_config(ips, nil, 9001, 9002, 2)
    assert_includes specs, "2001:db8::2=[2001:db8::2]:9001"
    assert_includes specs, "2001:db8::3=[2001:db8::3]:9001"
    assert_equal "[2001:db8::2]:9002", client_map["2001:db8::2"]
    assert_equal "[2001:db8::3]:9002", client_map["2001:db8::3"]
  end
end

class RaftNodeServerBuildPeerConfigSingleNodeClusterTest < TPDBTest
  def test_results_in_no_peers_when_own_ip_is_the_only_node
    ips = ["10.0.0.1"]
    specs, client_map, own = RaftNodeServer.build_peer_config(ips, "10.0.0.1", PEER_RAFT_PORT, PEER_CLIENT_PORT, 1)
    assert_equal "10.0.0.1", own
    assert_empty specs
    assert_empty client_map
  end
end
