require "../spec_helper"
require "socket"
require "json"

# Podman integration test for Raft replication.
#
# Spins up 3 containers in a private Podman network, verifies writes
# to the leader propagate to all nodes, and confirms the cluster
# re-elects after the leader is killed.
#
# Skipped automatically when `podman` is not in PATH: `setup` skips
# every example (Minitest captures Skip from setup as a skip).

private RAFT_IMAGE    = "trash-panda-raft-test"
private RAFT_PORT     = 9001  # inter-node RPC (internal)
private CLIENT_PORT   = 9002  # JSON client API (published)

# ── Helpers ───────────────────────────────────────────────────────────────────

# Checked once at load: `podman version` forks a shell per call, and
# `Minitest.after_run` cleanup must not shell out when podman is absent.
private PODMAN_AVAILABLE = system("podman version > /dev/null 2>&1")

private def podman_available? : Bool
  PODMAN_AVAILABLE
end

private def find_free_port : Int32
  s = TCPServer.new("127.0.0.1", 0)
  p = s.local_address.port
  s.close
  p
end

# Host ports published by podman are reserved lazily on first cluster
# start (a skipped run never binds) and the probe sockets are kept
# open until podman has bound every port, so no other process can
# claim a port in between. Checking then closing (find_free_port
# above) leaves that window wide open. If a container still fails
# to start, e.g. the port was taken another way, it is retried on a
# fresh reserved port.
private def reserve_free_port : {Int32, TCPServer}
  server = TCPServer.new("127.0.0.1", 0)
  {server.local_address.port, server}
end

# Send one JSON request to the client port; return parsed response.
private def rpc(host : String, port : Int32, action : String, sql : String? = nil) : JSON::Any
  sock = TCPSocket.new(host, port, connect_timeout: 2.seconds)
  sock.read_timeout = 5.seconds
  req = JSON.build do |j|
    j.object do
      j.field "action", action
      j.field "sql", sql if sql
    end
  end
  sock.puts(req)
  reply = sock.gets.not_nil!
  sock.close
  JSON.parse(reply)
rescue ex
  JSON.parse(%({"ok":false,"error":#{(ex.message || "error").to_json}}))
end

# Poll until the node at +port+ reports it is Leader (or timeout).
private def wait_leader(port : Int32, timeout_ms : Int32 = 8000) : Bool
  deadline = Time.instant + timeout_ms.milliseconds
  while Time.instant < deadline
    begin
      r = rpc("127.0.0.1", port, "status")
      return true if r["role"]?.try(&.as_s) == "Leader"
    rescue
    end
    sleep 200.milliseconds
  end
  false
end

# Find which of the given ports is the leader; return it.
private def find_leader_port(ports : Array(Int32), timeout_ms : Int32 = 8000) : Int32?
  deadline = Time.instant + timeout_ms.milliseconds
  while Time.instant < deadline
    ports.each do |p|
      begin
        r = rpc("127.0.0.1", p, "status")
        return p if r["role"]?.try(&.as_s) == "Leader"
      rescue
      end
    end
    sleep 200.milliseconds
  end
  nil
end

# ── Spec ──────────────────────────────────────────────────────────────────────

class Podman3NodeRaftClusterTest < TPDBTest
  SUFFIX    = Process.pid.to_s
  NET_NAME  = "raft-net-#{SUFFIX}"
  IMAGE_TAG = "#{RAFT_IMAGE}-#{SUFFIX}"
  CNAMES    = (1..3).map { |i| "raft-n#{i}-#{SUFFIX}" }

  @@hports = Array(Int32).new
  @@reserved_sockets = Array(TCPServer).new
  @@cluster_up = false

  def setup
    # Minitest#run captures Skip raised in setup exactly as in a test
    # body, so every example in this class is skipped individually here.
    # The pre-Minitest stdlib Spec `pending ... unless` at class level
    # registered only one pending example and let the rest run.
    skip "podman not available" unless podman_available?
  end

  Minitest.after_run do
    if PODMAN_AVAILABLE
      @@reserved_sockets.each(&.close)
      CNAMES.each { |n| system("podman rm -f #{n} > /dev/null 2>&1") }
      system("podman rmi -f #{IMAGE_TAG} > /dev/null 2>&1")
      system("podman network rm -f #{NET_NAME} > /dev/null 2>&1")
    end
  end

  private def host_ports : Array(Int32)
    if @@hports.empty?
      3.times do
        port, server = reserve_free_port
        @@reserved_sockets << server
        @@hports << port
      end
    end
    @@hports
  end

  private def release_reserved_ports : Nil
    @@reserved_sockets.each(&.close)
    @@reserved_sockets.clear
  end

  private def replace_host_port(i : Int32) : Nil
    if @@reserved_sockets.size > i
      @@reserved_sockets[i].close
      port, server = reserve_free_port
      @@reserved_sockets[i] = server
      @@hports[i] = port
    else
      @@hports[i] = find_free_port
    end
  end

  private def container_running?(name : String) : Bool
    system("podman inspect -f '{{.State.Running}}' #{name} 2>/dev/null | grep -q true")
  end

  private def build_image : Bool
    return true if system("podman image exists #{IMAGE_TAG} > /dev/null 2>&1")
    Dir.mkdir_p("bin")
    return false unless system("crystal build src/trashpandadb.cr -o bin/trashpandadb 2>&1")
    system("podman build -t #{IMAGE_TAG} -f Containerfile . > /dev/null 2>&1")
  end

  private def start_container_once(cname : String, i : Int32, peer_specs : Array(String)) : Bool
    node_id   = "n#{i + 1}"
    my_peers  = peer_specs.reject { |s| s.starts_with?("#{node_id}=") }
    peer_args = my_peers.map { |s| "--peer #{s}" }.join(" ")

    cmd = [
      "podman run -d",
      "--name #{cname}",
      "--hostname #{cname}",
      "--network #{NET_NAME}",
      "-p #{host_ports[i]}:#{CLIENT_PORT}",
      IMAGE_TAG,
      "--node-id #{node_id}",
      "--raft 0.0.0.0:#{RAFT_PORT}",
      "--client 0.0.0.0:#{CLIENT_PORT}",
      peer_args,
    ].join(" ")

    system("#{cmd} > /dev/null 2>&1")
  end

  private def start_container(cname : String, i : Int32, peer_specs : Array(String)) : Bool
    3.times do |attempt|
      return true if start_container_once(cname, i, peer_specs)
      system("podman rm -f #{cname} > /dev/null 2>&1") if attempt < 2
      replace_host_port(i)
    end
    false
  end

  private def cluster_healthy? : Bool
    return false unless CNAMES.all? { |n| container_running?(n) }
    !find_leader_port(host_ports, 500).nil?
  end

  # Minitest shuffles examples, so each one establishes the state it needs:
  # the cluster is rebuilt whenever it is missing or has lost a node.
  private def ensure_cluster : Bool
    return true if @@cluster_up && cluster_healthy?

    @@cluster_up = false
    CNAMES.each { |n| system("podman rm -f #{n} > /dev/null 2>&1") }
    system("podman network rm -f #{NET_NAME} > /dev/null 2>&1")

    return false unless build_image
    return false unless system("podman network create #{NET_NAME} > /dev/null 2>&1")

    release_reserved_ports
    @@hports.clear
    host_ports
    peer_specs = (1..3).map { |i| "n#{i}=raft-n#{i}-#{SUFFIX}:#{RAFT_PORT}" }
    CNAMES.each_with_index do |cname, i|
      unless start_container(cname, i, peer_specs)
        release_reserved_ports
        return false
      end
    end
    release_reserved_ports

    @@cluster_up = !find_leader_port(host_ports, 8000).nil?
  end

  def test_builds_the_container_image
    assert build_image
  end

  def test_starts_a_3_node_cluster_and_elects_a_leader
    assert ensure_cluster
    assert_equal 3, CNAMES.count { |n| container_running?(n) }
    refute_nil find_leader_port(host_ports, 8000)
  end

  def test_replicates_writes_to_all_nodes
    assert ensure_cluster
    leader_port = find_leader_port(host_ports, 8000).not_nil!

    r = rpc("127.0.0.1", leader_port, "propose",
      "CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT)")
    assert r["ok"].as_bool

    r = rpc("127.0.0.1", leader_port, "propose",
      "INSERT INTO kv VALUES ('ping', 'pong')")
    assert r["ok"].as_bool

    # Give followers time to apply the committed entries
    sleep 400.milliseconds

    # All nodes should have the row (local_query bypasses leader check)
    host_ports.each do |port|
      result = rpc("127.0.0.1", port, "local_query",
        "SELECT v FROM kv WHERE k = 'ping'")
      assert result["ok"].as_bool
      assert_equal "pong", result["rows"].as_a.first.as_a.first.as_s
    end
  end

  def test_re_elects_after_the_leader_is_killed
    assert ensure_cluster
    leader_port = find_leader_port(host_ports, 8000)
    refute_nil leader_port

    # Find the container name for the current leader
    leader_status = rpc("127.0.0.1", leader_port.not_nil!, "status")
    leader_node_id = leader_status["node_id"].as_s  # e.g. "n2"
    leader_idx = leader_node_id.lstrip("n").to_i - 1
    leader_cname = CNAMES[leader_idx]

    # Kill the leader container immediately (no graceful shutdown wait)
    system("podman kill #{leader_cname} > /dev/null 2>&1")

    remaining_ports = host_ports.each_with_index.reject { |_, i| i == leader_idx }.map(&.first).to_a

    # A new leader should emerge among the survivors (allow 12s for re-election)
    new_leader_port = find_leader_port(remaining_ports, 12000)
    refute_nil new_leader_port

    # The new leader must be different from the old one
    new_status = rpc("127.0.0.1", new_leader_port.not_nil!, "status")
    refute_equal leader_node_id, new_status["node_id"].as_s
  end

  def test_accepts_writes_after_re_election
    assert ensure_cluster

    # Find the surviving (responsive) ports by polling status
    remaining_ports = host_ports.select do |p|
      begin
        rpc("127.0.0.1", p, "status")["ok"]?.try(&.as_bool) == true
      rescue
        false
      end
    end

    new_leader_result = find_leader_port(remaining_ports, 15000)
    refute_nil new_leader_result
    new_leader_port = new_leader_result.not_nil!

    r = rpc("127.0.0.1", new_leader_port, "propose",
      "CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT)")
    assert r["ok"].as_bool

    r = rpc("127.0.0.1", new_leader_port, "propose",
      "INSERT INTO kv VALUES ('after_re_election', 'yes')")
    assert r["ok"].as_bool

    sleep 400.milliseconds

    # Both surviving nodes should have the new row (local_query)
    remaining_ports.each do |port|
      result = rpc("127.0.0.1", port, "local_query",
        "SELECT v FROM kv WHERE k = 'after_re_election'")
      assert result["ok"].as_bool
      assert_equal "yes", result["rows"].as_a.first.as_a.first.as_s
    end
  end
end
