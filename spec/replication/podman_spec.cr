require "../spec_helper"
require "socket"
require "json"
require "random/secure"

# Podman integration test for Raft replication.
#
# Spins up 3 containers in a private Podman network, verifies writes
# to the leader propagate to all nodes, that a follower forwards
# writes to the leader, that the cluster re-elects after the leader
# is killed, and that data survives a container restart (per-node
# --data-dir volumes).
#
# Policy (documented in Testing.md, "Podman integration specs"): these
# specs are excluded from the default CI test matrix
# (TPDB_SKIP_PODMAN=1 there) and run in a dedicated CI job that sets
# TPDB_REQUIRE_PODMAN=1, which turns a skip here into a failure.
# Locally, `just test-podman` does the same. A skip is never silent:
# when the specs cannot run, the reason is printed to STDERR at load
# and repeated in every skipped example by `setup`.

private RAFT_IMAGE    = "trash-panda-raft-test"
private RAFT_PORT     = 9001  # inter-node RPC (internal)
private CLIENT_PORT   = 9002  # JSON client API (published)
private CLIENT_TOKEN  = Random::Secure.hex(32)

# ── Helpers ───────────────────────────────────────────────────────────────────

# Checked once at load: probing forks a shell per call, and
# `Minitest.after_run` cleanup must not shell out when podman is
# unusable. A bare `podman version` would pass with a broken daemon,
# so probe `podman info` instead; a per-test failure would look like
# a cluster bug rather than missing infrastructure.
PODMAN_SKIP_REASON = begin
  if ENV["TPDB_SKIP_PODMAN"]? == "1"
    "TPDB_SKIP_PODMAN=1 is set, so the Podman specs are excluded from this run " \
      "(they run in the dedicated podman CI job; use `just test-podman` to run them locally)"
  elsif !Process.find_executable("podman")
    "podman is not in PATH, so the 3-container Raft cluster specs cannot run; " \
      "install podman to run them, or set TPDB_REQUIRE_PODMAN=1 to fail loudly instead of skipping"
  elsif !system("podman info > /dev/null 2>&1")
    "podman is in PATH but `podman info` fails (daemon unreachable or broken " \
      "rootless setup), so the Podman specs cannot run; fix podman or set " \
      "TPDB_REQUIRE_PODMAN=1 to fail loudly instead of skipping"
  end
end

if reason = PODMAN_SKIP_REASON
  STDERR.puts "[podman_spec] SKIP: #{reason}"
end

PODMAN_AVAILABLE = PODMAN_SKIP_REASON.nil?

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
# start (a skipped run never binds), probing each port with a listening
# socket held open while the remaining ports are reserved. The probe
# socket for a container must be closed BEFORE `podman run`: a
# rootless/rootful podman (rootlessport or the host process) has to
# bind the published port itself, and holding the probe socket makes
# that bind fail with `rootlessport listen tcp ...: bind: address
# already in use`, leaving the container stuck in Created (the
# pre-existing full-suite failures). Closing the single probe socket
# just before starting its container shrinks the race to the `podman
# run` call itself, and a failed start is retried on a fresh reserved
# port. Probing still guards the batch allocation against ports other
# runners on a shared machine have already taken.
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
      j.field "token", CLIENT_TOKEN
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
    #
    # TPDB_REQUIRE_PODMAN=1 (CI dedicated job, `just test-podman`) makes
    # a missing podman a hard failure instead of a skip, so coverage
    # cannot silently disappear from a run that claimed to include it.
    if reason = PODMAN_SKIP_REASON
      if ENV["TPDB_REQUIRE_PODMAN"]? == "1"
        raise "Podman specs are required (TPDB_REQUIRE_PODMAN=1) but cannot run: #{reason}"
      end
      skip "Podman specs skipped: #{reason}"
    end
  end

  Minitest.after_run do
    if PODMAN_AVAILABLE
      @@reserved_sockets.each(&.close)
      CNAMES.each { |n| system("podman rm -f #{n} > /dev/null 2>&1") }
      system("podman rmi -f #{IMAGE_TAG} > /dev/null 2>&1")
      system("podman network rm -f #{NET_NAME} > /dev/null 2>&1")
      3.times { |i| system("rm -rf #{File.join(Dir.tempdir, "tpdb-podman-#{SUFFIX}-n#{i + 1}")} > /dev/null 2>&1") }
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

  # Each node's data lives in a per-run host directory bind-mounted at
  # /data, so `podman restart` (and kill+start) keeps the raft log and
  # DB file; without it containers run with in-memory state and a
  # restart silently loses everything (see test_restarts...).
  private def data_dir_for(i : Int32) : String
    dir = File.join(Dir.tempdir, "tpdb-podman-#{SUFFIX}-n#{i + 1}")
    Dir.mkdir_p(dir)
    # I-04 (#248): runtime image runs as 65534 (nobody).
    File.chmod(dir, 0o777)
    dir
  end

  private def release_reserved_ports : Nil
    @@reserved_sockets.each(&.close)
    @@reserved_sockets.clear
  end

  private def replace_host_port(i : Int32) : Nil
    # The closed probe socket must not be "replaced" by reusing its
    # (now free, but just contended) port: reserve a fresh one, held by
    # a new probe socket that start_container closes right before the
    # retry bind. (reserve_free_port returns a live bound socket.)
    if @@reserved_sockets.size > i
      @@reserved_sockets[i].close rescue nil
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
    # Follower->leader write forwarding dials the leader's *client*
    # port, which raft peer specs do not carry: each container also
    # needs --client-peer for every other node (same hostnames, client
    # port). Without these the follower knows the leader id but has
    # nowhere to forward to ("not the leader (leader=n2)" verbatim).
    client_peer_args = my_peers.map { |s|
      id, hostport = s.split("=", 2)
      host = hostport.split(":").first
      "--client-peer #{id}=#{host}:#{CLIENT_PORT}"
    }.join(" ")

    cmd = [
      "podman run -d",
      "--name #{cname}",
      "--hostname #{cname}",
      "--network #{NET_NAME}",
      "-p #{host_ports[i]}:#{CLIENT_PORT}",
      "-v #{data_dir_for(i)}:/data:Z",
      "-e TPDB_CLIENT_TOKEN=#{CLIENT_TOKEN}",
      IMAGE_TAG,
      "--node-id #{node_id}",
      "--raft 0.0.0.0:#{RAFT_PORT}",
      "--client 0.0.0.0:#{CLIENT_PORT}",
      "--data-dir /data",
      "--insecure-raft",
      peer_args,
      client_peer_args,
    ].join(" ")

    system("#{cmd} > /dev/null 2>&1")
  end

  private def start_container(cname : String, i : Int32, peer_specs : Array(String)) : Bool
    3.times do |attempt|
      # Close only this container's probe socket: podman itself must
      # bind the published port (see reserve_free_port note).
      if @@reserved_sockets.size > i
        @@reserved_sockets[i].close rescue nil
      end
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

  private def dump_cluster_diagnostics(context : String)
    STDERR.puts "[podman_spec] diagnostics: #{context}"
    CNAMES.each do |cname|
      STDERR.puts "[podman_spec] -- #{cname} --"
      system("podman inspect -f 'running={{.State.Running}} status={{.State.Status}} ip={{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' #{cname} 2>&1")
      system("podman logs --tail 120 #{cname} 2>&1")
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

    # A new leader should emerge among the survivors (allow 30s for
    # re-election under loaded CI runners; Raft timeout is 2-4s).
    new_leader_port = find_leader_port(remaining_ports, 30000)
    if new_leader_port.nil?
      remaining_ports.each do |p|
        STDERR.puts "[podman_spec] remaining status #{p}: #{rpc("127.0.0.1", p, "status")}"
      end
      dump_cluster_diagnostics("no leader after killing #{leader_cname}")
    end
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
    dump_cluster_diagnostics("no leader for accepts-writes test") if new_leader_result.nil?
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
      deadline = Time.instant + 6000.milliseconds
      seen = false
      while Time.instant < deadline && !seen
        result = rpc("127.0.0.1", port, "local_query",
          "SELECT v FROM kv WHERE k = 'after_re_election'")
        seen = result["ok"]?.try(&.as_bool) == true &&
          result["rows"]?.try(&.as_a.first?.try(&.as_a.first?.try(&.as_s))) == "yes"
        sleep 200.milliseconds unless seen
      end
      unless seen
        dump_cluster_diagnostics("row missing on port #{port} after re-election")
      end
      assert seen, "row must replicate to port #{port} after re-election"
    end
  end

  def test_forwards_writes_from_a_follower_to_the_leader
    assert ensure_cluster
    leader_port = find_leader_port(host_ports, 8000).not_nil!
    follower_port = host_ports.find! { |p| p != leader_port }

    r = rpc("127.0.0.1", follower_port, "propose",
      "CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT)")
    assert r["ok"].as_bool, "follower must forward propose to the leader: #{r.to_json}"

    r = rpc("127.0.0.1", follower_port, "propose",
      "INSERT INTO kv VALUES ('via_follower', 'forwarded')")
    assert r["ok"].as_bool, "follower must forward propose to the leader: #{r.to_json}"

    assert wait_until_fwd(leader_port)
  end

  private def wait_until_fwd(leader_port : Int32) : Bool
    deadline = Time.instant + 6000.milliseconds
    while Time.instant < deadline
      r = rpc("127.0.0.1", leader_port, "local_query", "SELECT v FROM kv WHERE k = 'via_follower'")
      return true if r["ok"]?.try(&.as_bool) && r["rows"]?.try(&.as_a.first?.try(&.as_a.first?.try(&.as_s))) == "forwarded"
      sleep 200.milliseconds
    end
    false
  end

  def test_restarts_a_container_and_keeps_committed_data
    assert ensure_cluster
    leader_port = find_leader_port(host_ports, 8000).not_nil!
    idx = host_ports.index(leader_port).not_nil!

    r = rpc("127.0.0.1", leader_port, "propose",
      "CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT)")
    assert r["ok"].as_bool
    r = rpc("127.0.0.1", leader_port, "propose",
      "INSERT INTO kv VALUES ('survives_restart', 'yes')")
    assert r["ok"].as_bool
    sleep 400.milliseconds

    # Restart the (former) leader container: /data is a bind-mounted
    # host dir, so the DB file and raft state must survive.
    assert system("podman restart #{CNAMES[idx]} > /dev/null 2>&1")
    refute_nil wait_leader(leader_port, 15000)

    # The restarted node rejoins and can read the committed row back
    # (possibly as follower via local_query).
    deadline = Time.instant + 6000.milliseconds
    seen = false
    while Time.instant < deadline && !seen
      begin
        res = rpc("127.0.0.1", leader_port, "local_query",
          "SELECT v FROM kv WHERE k = 'survives_restart'")
        seen = res["ok"]?.try(&.as_bool) == true &&
          res["rows"]?.try(&.as_a.first?.try(&.as_a.first?.try(&.as_s))) == "yes"
      rescue
      end
      sleep 200.milliseconds unless seen
    end
    assert seen, "committed row must survive a container restart"

    # A restarted container can come back on a new IP; every node must
    # refresh its peer address cache and receive new writes again.
    r = rpc("127.0.0.1", leader_port, "propose",
      "INSERT INTO kv VALUES ('after_restart', 'yes')")
    assert r["ok"].as_bool, "write after restart must commit: #{r.to_json}"
    host_ports.each do |port|
      deadline = Time.instant + 6000.milliseconds
      seen = false
      while Time.instant < deadline && !seen
        begin
          res = rpc("127.0.0.1", port, "local_query",
            "SELECT v FROM kv WHERE k = 'after_restart'")
          seen = res["ok"]?.try(&.as_bool) == true &&
            res["rows"]?.try(&.as_a.first?.try(&.as_a.first?.try(&.as_s))) == "yes"
        rescue
        end
        sleep 200.milliseconds unless seen
      end
      unless seen
        dump_cluster_diagnostics("row missing on port #{port} after container restart")
      end
      assert seen, "row must replicate to port #{port} after container restart"
    end
  end
end
