require "json"
require "option_parser"
require "socket"
require "./trash_panda_db"
require "./trash_panda_db/storage/pager"
require "./trash_panda_db/storage/migration"
require "./trash_panda_db/replication"

# Standalone Raft node server.
#
# Each connection to the client port handles one JSON request and closes.
#
# Peer discovery — two mutually exclusive modes:
#   Explicit:  --peer n1=host:9001  --client-peer n1=host:9002  (repeat per peer)
#   DNS:       --dns-peers db.example.com  [--dns-raft-port 9001]  [--dns-client-port 9002]
#              Resolves all A records; each IP becomes a peer. Own IP is auto-excluded.
#
# Request types:
#   {"action":"status"}
#   {"action":"metrics"}
#   {"action":"propose","sql":"..."}   — forwarded to leader if received by a follower
#   {"action":"query","sql":"..."}     — forwarded to leader if received by a follower
#   {"action":"join",...}              — forwarded to leader if received by a follower
#   {"action":"local_query","sql":"..."} — never forwarded; reads local state (may lag)
#
# Optional client-plane auth: when TPDB_CLIENT_TOKEN is set, every request must
# carry a matching "token" field; otherwise the reply is
# {"ok":false,"error":"unauthorized"} and the connection is closed. Unset, the
# client port stays open, as it always was. TPDB_CLIENT_TOKEN_READONLY is a
# capability-split variant: its token may only use status/metrics/query/
# local_query, never propose/join. At standalone startup both configured
# tokens must be at least MIN_CLIENT_TOKEN_LENGTH chars, and repeated auth
# failures from one source IP are rate limited (all: issue #227 / S-01).
#
# Responses:
#   {"ok":true,"role":"Leader","node_id":"...","leader_id":"...","term":N}
#   {"ok":true,"rows_affected":N,"last_id":N}
#   {"ok":true,"cols":[...],"rows":[[...],...]}
#   {"ok":false,"error":"..."}

module RaftNodeServer
  def self.value_to_json(v : TrashPandaDB::SQL::Value) : JSON::Any
    case v
    when Nil     then JSON::Any.new(nil)
    when Bool    then JSON::Any.new(v)
    when Int64   then JSON::Any.new(v)
    when Float64 then JSON::Any.new(v)
    when String  then JSON::Any.new(v)
    when Bytes   then JSON.parse({"type" => "blob", "hex" => v.hexstring}.to_json)
    else              JSON::Any.new(nil)
    end
  end

  # Raises if any explicit --peer ID matches the node's own node_id.
  # Exposed for testing.
  def self.validate_explicit_peers!(node_id : String, peers : Array(String)) : Nil
    self_peers = peers.select { |p| TrashPandaDB::Replication::RaftNode.parse_peer_spec(p).first == node_id }
    unless self_peers.empty?
      raise ArgumentError.new(
        "--peer includes this node's own ID '#{node_id}': #{self_peers.join(", ")}. Remove it."
      )
    end
  end

  # Raised when a client request does not carry the configured token.
  class Unauthorized < Exception
    def initialize
      super("unauthorized")
    end
  end

  # Raised when a source IP is locked out after repeated auth failures
  # (S-01). The generic rescue in handle_client turns this into
  # {"ok":false,"error":"rate limited"}.
  class RateLimited < Exception
    def initialize
      super("rate limited")
    end
  end

  CLIENT_TOKEN_ENV = "TPDB_CLIENT_TOKEN"
  CLIENT_TOKEN_READONLY_ENV = "TPDB_CLIENT_TOKEN_READONLY"
  REPLICATION_KEY_ENV = "TPDB_REPLICATION_KEY"
  # Previous (rotating-out) key, accepted on decrypt only (R-12 / #231).
  REPLICATION_KEY_PREVIOUS_ENV = "TPDB_REPLICATION_KEY_PREVIOUS"
  # Routable addresses advertised to peers (what snapshots/raft_config.json
  # persist as this member). Wildcard binds cannot be dialed by peers, so
  # these can be set explicitly or derived from a local route at startup.
  ADVERTISE_RAFT_ENV = "RAFT_ADVERTISE_ADDR"
  ADVERTISE_CLIENT_ENV = "CLIENT_ADVERTISE_ADDR"

  # S-01 (#227): floor for a configured client token at standalone startup.
  # 16 characters is a deliberately low bar — `openssl rand -hex 32` (64
  # chars) is the documented source — but it stops the classic "test" /
  # "password" / "secret" brute-force. Enforced ONLY in `run` (the
  # standalone binary), mirroring validate_replication_key!: in-process
  # construction (RaftNode/driver/specs calling handle_client directly)
  # keeps accepting short test tokens, so fixtures need no churn.
  MIN_CLIENT_TOKEN_LENGTH = 16

  # S-01 auth-failure throttle, per source IP, in handle_client. After
  # AUTH_MAX_FAILURES failures inside AUTH_FAILURE_WINDOW the source is
  # locked out (all requests refused with "rate limited") until
  # AUTH_LOCKOUT after its last failure. A successful auth clears the
  # counter. State is a small mutex-guarded hash pruned on every update
  # (entries for unlocked sources idle past the window are evicted, and
  # the map is capped), so a guessing flood cannot grow memory without
  # bound. Constants are named so specs can reference the thresholds.
  AUTH_MAX_FAILURES = 5
  AUTH_FAILURE_WINDOW = 60.seconds
  AUTH_LOCKOUT = 60.seconds
  AUTH_TRACKER_MAX_ENTRIES = 1024

  # Per-source auth-failure state: consecutive-window failure count and
  # the instant of the most recent failure.
  record AuthFailureState, count : Int32, last_failure : Time::Instant

  @@auth_failures = Hash(String, AuthFailureState).new
  @@auth_failures_mu = Mutex.new

  # Test seam / lifecycle hook: forget every tracked auth failure.
  def self.reset_auth_failures : Nil
    @@auth_failures_mu.synchronize { @@auth_failures.clear }
  end

  # Actions a read-only token may use. Everything else (propose, join)
  # needs the full TPDB_CLIENT_TOKEN. `query` and `local_query` are
  # already restricted to read-only SQL downstream (RaftNode#query and
  # the local_query guard in handle_client), so admitting them here
  # cannot smuggle a write through the action name alone.
  READONLY_ACTIONS = {"status", "metrics", "query", "local_query"}

  def self.readonly_action?(action : String) : Bool
    READONLY_ACTIONS.includes?(action)
  end

  # Rate-limit key for a peer socket: its IP (port excluded, so reconnects
  # from the same host share one counter). Falls back to the full remote
  # address string when it is not an IPAddress.
  def self.remote_source_key(sock : IO) : String
    if sock.responds_to?(:remote_address)
      addr = sock.remote_address
      addr ? remote_source_key(addr.as(Socket::Address)) : "unknown"
    else
      "unknown"
    end
  rescue
    "unknown"
  end

  def self.remote_source_key(addr : Socket::Address) : String
    addr.is_a?(Socket::IPAddress) ? addr.address : addr.to_s
  rescue
    "unknown"
  end

  # S-02 (#228): remote address of a client socket, or nil when the IO
  # does not expose one (e.g. an in-process spec double). TCPSocket and
  # OpenSSL::SSL::Socket both answer remote_address (the SSL socket
  # delegates to its wrapped IO and may return nil).
  private def self.client_remote_address(sock : IO) : Socket::Address?
    sock.responds_to?(:remote_address) ? sock.remote_address.as(Socket::Address?) : nil
  rescue
    nil
  end

  # Destination for client-connection error logs; the supported seam for specs
  # (and embedders) to capture what a dropped connection reported. Production
  # code leaves this at STDERR, matching the operational logs elsewhere.
  @@log_io : IO = STDERR

  def self.log_io : IO
    @@log_io
  end

  def self.log_io=(io : IO)
    @@log_io = io
  end

  # A dropped client connection is otherwise invisible: malformed JSON, an
  # auth failure, or a handler bug would vanish with only a hangup as a
  # symptom. Log the peer, the action when it was parsed, and the error
  # class/message. Never log the request line: it may carry SQL payloads or
  # the client token.
  # S-06 (#244): client-supplied strings (the action field) reach log
  # lines verbatim, so an attacker-chosen action can forge log entries
  # with embedded newlines. Collapse control characters to spaces and
  # cap the length, mirroring the message sanitization below. Returns
  # "none" for a missing action, matching the historical log format.
  def self.sanitize_for_log(value : String?) : String
    return "none" if value.nil?
    cleaned = value.gsub(/[\x00-\x1f\x7f]+/, " ")[0, 64]
    cleaned.empty? ? "none" : cleaned
  end

  # S-07 (#245): per-statement wall-clock deadline armed on the
  # standalone server's Database (see run). 30 s sits inside the 45 s
  # CLIENT_HANDLING_BUDGET (5 s read + 30 s forward + 10 s reply write)
  # so a statement that trips it still gets a well-formed error reply
  # instead of a disconnected client, and a follower forwarding to the
  # leader still fits its FORWARD_TIMEOUT. The Q-02 materialization
  # budget (#216) bounds join/CTE memory; this bounds the residual
  # mutex hold time of long single-table scans (see query_timeout in
  # sql/database.cr).
  CLIENT_STATEMENT_TIMEOUT_MS = 30_000_i64

  def self.log_connection_error(peer : Socket::Address?, action : String?, ex : Exception)
    message = (ex.message || "unknown error").gsub(/[\r\n]+/, " ")[0, 512]
    @@log_io.puts "client connection error from #{peer} action=#{sanitize_for_log(action)}: #{ex.class}: #{message}"
  rescue
    nil
  end

  # Timeout chain for a request that arrives at a follower (longest budget
  # is the outermost caller):
  #
  #   caller read_timeout (45s in RaftDriver/hammer)
  #     >= CLIENT_HANDLING_BUDGET (45s): the follower's own initial read
  #        (CLIENT_READ_TIMEOUT) + its wait for the leader (FORWARD_TIMEOUT,
  #        the read timeout on the follower->leader socket, bounding the
  #        leader-side read, handling, and reply write end-to-end) + its
  #        reply write to the caller (CLIENT_REPLY_WRITE_TIMEOUT).
  #
  # CLIENT_READ_TIMEOUT (5s) only bounds the initial read of the one-line
  # request on a client socket (`sock.gets` in handle_client); it does not
  # bound handling, because no socket I/O happens on that socket while the
  # handler runs. The reply write is bounded separately and per-write by
  # CLIENT_REPLY_WRITE_TIMEOUT, so a client that never reads a large reply
  # cannot pin its handler fiber forever, while a slow-but-reading client
  # keeps making progress.
  CLIENT_READ_TIMEOUT = 5.seconds
  CLIENT_REPLY_WRITE_TIMEOUT = 10.seconds
  FORWARD_TIMEOUT = 30.seconds
  CLIENT_LINE_DEADLINE = 5.seconds
  MAX_CLIENT_HANDLERS = 512

  # A client request is one JSON line carrying SQL plus params; legitimate
  # statements and result rows fit comfortably in 1 MiB, and anything larger
  # is rejected instead of being buffered without bound (issue #90). The
  # same cap bounds replies read from a leader in forward_to and replies
  # read by the companion clients, so a hostile peer cannot exhaust memory
  # on either side of the client plane.
  MAX_CLIENT_LINE_SIZE = 1 * 1024 * 1024
  MAX_CLIENT_REPLY_SIZE = 16 * 1024 * 1024

  class LineTooLong < Exception
    def initialize(limit : Int32)
      super("line exceeds #{limit} byte limit")
    end
  end

  # Reads one line (terminated by \n or EOF) or raises LineTooLong once the
  # content exceeds limit bytes, counting bytes rather than UTF-8 characters.
  # A trailing \r before \n is stripped before the limit check, so a CRLF line
  # of exactly limit bytes is accepted. When deadline is given the remaining
  # wall-clock budget is applied before every socket read, so a slow client
  # trickling bytes cannot extend the read beyond the deadline.
  def self.read_bounded_line(io : IO, limit : Int32, deadline : Time::Instant? = nil) : String?
    buffer = IO::Memory.new
    saw_any = false
    loop do
      if deadline
        remaining = deadline - Time.instant
        raise IO::TimeoutError.new("line read deadline exceeded") if remaining <= 0.seconds
        io.read_timeout = remaining if io.is_a?(TCPSocket) || io.is_a?(OpenSSL::SSL::Socket)
      end
      byte = io.read_byte
      if byte.nil?
        return nil unless saw_any
        raise LineTooLong.new(limit) if buffer.size > limit
        return String.new(buffer.to_slice)
      end
      saw_any = true
      break if byte == '\n'.ord
      buffer.write_byte(byte)
      raise LineTooLong.new(limit) if buffer.size > limit + 1
      if buffer.size == limit + 1 && byte != '\r'.ord
        raise LineTooLong.new(limit)
      end
    end
    content = String.new(buffer.to_slice)
    content = content.byte_slice(0, content.bytesize - 1) if content.ends_with?('\r')
    raise LineTooLong.new(limit) if content.bytesize > limit
    content
  end

  # Client-port forwarding must terminate even during leadership churn; each
  # forwarded line carries an internal hop counter that bounds the chain.
  MAX_FORWARD_HOPS = 4

  def self.next_forward_wire(wire : String) : String?
    parsed = JSON.parse(wire)
    obj = parsed.as_h? || return wire
    hops = obj["_forward_hops"]?.try(&.as_i64?) || 0_i64
    hops = 0_i64 if hops < 0_i64
    return nil if hops >= MAX_FORWARD_HOPS
    forward = obj.dup
    forward["_forward_hops"] = JSON::Any.new(hops + 1_i64)
    forward.to_json
  rescue JSON::ParseException
    wire
  end

  # Full server-side handling budget for a forwarded request, from the
  # follower reading its line to writing the reply: the follower's own read
  # (CLIENT_READ_TIMEOUT), the follower->leader wait (FORWARD_TIMEOUT --
  # the read timeout on the forward socket, which bounds the leader's read
  # of the forwarded line, its handling, and its reply write end-to-end),
  # and the follower's reply write to the caller (CLIENT_REPLY_WRITE_TIMEOUT).
  CLIENT_HANDLING_BUDGET = CLIENT_READ_TIMEOUT + FORWARD_TIMEOUT + CLIENT_REPLY_WRITE_TIMEOUT

  # Addresses a peer could never be dialed at. Raft stores the announced string
  # verbatim and dials it for every heartbeat, so a wildcard host turns into a
  # member that can never ack a replicated entry.
  WILDCARD_HOSTS = {"0.0.0.0", "::", "0:0:0:0:0:0:0:0"}

  # The client plane owns the real authority (propose runs arbitrary SQL, join
  # rewrites membership), so it takes an optional shared token. Read per request
  # rather than cached so a restart is all it takes to rotate the token.
  def self.client_token : String?
    token = ENV[CLIENT_TOKEN_ENV]?
    token.nil? || token.empty? ? nil : token
  end

  # Read-only counterpart of client_token (S-01 capability split). When
  # set, a request carrying this token — and not the full token — may use
  # only READONLY_ACTIONS. Read per request like client_token. If it were
  # equal to the full token the full token wins (the caller is authorized
  # for everything anyway), so a misconfigured duplicate is not a
  # privilege *reduction* surprise.
  def self.client_token_readonly : String?
    token = ENV[CLIENT_TOKEN_READONLY_ENV]?
    token.nil? || token.empty? ? nil : token
  end

  # Validates configured client tokens before the standalone server
  # starts. Raises ArgumentError for a too-short full or read-only token.
  # Unset tokens are valid here (loopback-only unauthenticated binds are
  # decided by unauthenticated_client_bind? in run). Mirrors
  # validate_replication_key!; called only from run, never from
  # handle_client, so in-process specs with short tokens keep working.
  def self.validate_client_tokens!(token : String?, readonly_token : String? = client_token_readonly) : Nil
    validate_client_token!(token, CLIENT_TOKEN_ENV)
    validate_client_token!(readonly_token, CLIENT_TOKEN_READONLY_ENV) if readonly_token
    nil
  end

  private def self.validate_client_token!(token : String?, env_name : String) : Nil
    return if token.nil?
    if token.size < MIN_CLIENT_TOKEN_LENGTH
      raise ArgumentError.new(
        "#{env_name} is too short (#{token.size} chars, minimum #{MIN_CLIENT_TOKEN_LENGTH}); " \
        "generate a long random token, e.g. `openssl rand -hex 32`"
      )
    end
    nil
  end

  # --- Auth-failure rate limiting (S-01) -----------------------------------
  # All helpers key on the source IP string. `now` is injectable so specs
  # can drive the window/lockout deterministically without sleeping.

  # Evicts unlocked entries idle past the window and caps map size.
  # Caller must hold @@auth_failures_mu. On overflow the stalest entry goes.
  private def self.prune_auth_failures_locked(now : Time::Instant) : Nil
    @@auth_failures.reject! do |_src, st|
      !(now - st.last_failure < AUTH_FAILURE_WINDOW) && auth_locked_at?(st, now) == 0.seconds
    end
    while @@auth_failures.size >= AUTH_TRACKER_MAX_ENTRIES
      stalest_key, _ = @@auth_failures.min_by { |_k, st| st.last_failure }
      break unless stalest_key
      @@auth_failures.delete(stalest_key)
    end
    nil
  end

  # Remaining lockout for a tracked state at `now` (0 = not locked).
  private def self.auth_locked_at?(st : AuthFailureState, now : Time::Instant) : Time::Span
    return 0.seconds if st.count < AUTH_MAX_FAILURES
    remaining = AUTH_LOCKOUT - (now - st.last_failure)
    remaining > 0.seconds ? remaining : 0.seconds
  end

  # True (and remaining lockout) when `source` is currently locked out.
  def self.auth_rate_limited?(source : String, now : Time::Instant = Time.instant) : Bool
    auth_lockout_remaining(source, now) > 0.seconds
  end

  def self.auth_lockout_remaining(source : String, now : Time::Instant = Time.instant) : Time::Span
    @@auth_failures_mu.synchronize do
      st = @@auth_failures[source]?
      st ? auth_locked_at?(st, now) : 0.seconds
    end
  end

  # Records one auth failure for `source`; resets the count when the
  # previous failure fell outside the window. Returns remaining lockout.
  def self.record_auth_failure(source : String, now : Time::Instant = Time.instant) : Time::Span
    @@auth_failures_mu.synchronize do
      prune_auth_failures_locked(now)
      prev = @@auth_failures[source]?
      count = if prev && (now - prev.last_failure) < AUTH_FAILURE_WINDOW
                prev.count + 1
              else
                1
              end
      st = AuthFailureState.new(count, now)
      @@auth_failures[source] = st
      auth_locked_at?(st, now)
    end
  end

  # A successful auth clears the source's failure history.
  def self.record_auth_success(source : String) : Nil
    @@auth_failures_mu.synchronize { @@auth_failures.delete(source) }
    nil
  end

  # Compares the whole token every time: a wrong token must not be cheaper to
  # reject than a token that shares a prefix with the real one.
  def self.token_matches?(expected : String, supplied : String?) : Bool
    return false unless supplied
    a = expected.to_slice
    b = supplied.to_slice
    return false unless a.size == b.size
    diff = 0_u8
    a.size.times { |i| diff |= (a[i] ^ b[i]) }
    diff == 0
  end

  # S-03 (#241): a bind host is loopback only if it *is* a loopback address,
  # not merely a string that looks like one. The previous textual check
  # accepted any hostname starting with "127." (e.g. 127.attacker.example),
  # but TCPServer resolves hostnames at bind time, so such a name could bind
  # a public interface while passing the unauthenticated-exposure guard.
  #
  # Literal IPs take a fast path: parse with Socket::IPAddress (no DNS) and
  # test #loopback? — true only for 127.0.0.0/8 and ::1; 0.0.0.0/:: are
  # unspecified, not loopback. Anything else is a hostname: resolve it and
  # require *every* resolved address to be loopback (TCPServer may bind any
  # resolved address, so a mixed list must not slip through). Resolution
  # failure or an empty result fails closed: not loopback, i.e. exposed.
  #
  # `resolver` is injectable so specs can test the mapping without DNS.
  def self.loopback_host?(host : String,
                          resolver : String -> Array(Socket::IPAddress) = ->(h : String) { default_host_resolver(h) }) : Bool
    if literal = literal_ip_address(host)
      return literal.loopback?
    end
    resolved = resolver.call(host)
    return false if resolved.empty?
    resolved.all?(&.loopback?)
  rescue
    false
  end

  # Parses `host` as a literal IP (v4 or v6) without DNS. Returns nil for
  # hostnames and malformed literals (e.g. "999.1.2.3", "127.1"); callers
  # then go through resolution, which fails closed.
  private def self.literal_ip_address(host : String) : Socket::IPAddress?
    Socket::IPAddress.new(host, 0)
  rescue Socket::Error
    nil
  end

  # Default resolver backing loopback_host?: DNS via Socket::Addrinfo,
  # mirroring what TCPServer does at bind time. Failures propagate to
  # loopback_host?, which fails closed.
  private def self.default_host_resolver(host : String) : Array(Socket::IPAddress)
    Socket::Addrinfo.resolve(host, "0", type: Socket::Type::STREAM, protocol: Socket::Protocol::TCP)
      .map(&.ip_address)
  end

  def self.client_bind_is_exposed?(addr : String,
                                   resolver : String -> Array(Socket::IPAddress) = ->(h : String) { default_host_resolver(h) }) : Bool
    parsed = split_host_port(addr) || return true
    !loopback_host?(parsed[0], resolver)
  end

  # The client port can execute arbitrary SQL and alter membership, so an
  # unauthenticated listener may only bind loopback; exposing it on any other
  # address requires TPDB_CLIENT_TOKEN.
  def self.unauthenticated_client_bind?(addr : String, token : String?) : Bool
    token.nil? && client_bind_is_exposed?(addr)
  end

  # The Raft RPC port can execute replicated SQL and rewrite membership, so
  # plaintext Raft (no TPDB_REPLICATION_KEY) is only allowed on a loopback
  # bind or behind the explicit --insecure-raft opt-in (issue #209 / R-02,
  # mirroring the client-plane guard above). An unset key and a valid key are
  # both decided here; an empty key is never silently accepted as plaintext
  # (see validate_replication_key!).
  def self.raft_bind_requires_encryption?(raft_addr : String, replication_key : String?, insecure_raft : Bool) : Bool
    return false if insecure_raft
    # An empty key is not a configured key (validate_replication_key!
    # rejects it outright in run()); treat it like unset here.
    return client_bind_is_exposed?(raft_addr) if replication_key.nil? || replication_key.empty?
    false
  end

  # Validates a configured replication key before RaftNode is constructed.
  # Raises ArgumentError for an empty or malformed key. An unset key (nil)
  # is valid here; whether plaintext is then allowed depends on the bind
  # address and --insecure-raft (see raft_bind_requires_encryption?).
  def self.validate_replication_key!(replication_key : String?) : Nil
    validate_replication_key_hex!(replication_key, REPLICATION_KEY_ENV,
      "unset it to run plaintext (loopback or --insecure-raft only) or set a 64-char hex key")
  end

  # Validates the previous (rotating-out) key the same way: unset (nil) is
  # valid (no rotation), set-but-empty is an error, and anything else must
  # be 64-char hex. The previous key is never accepted on its own -- it
  # only widens decrypt for a node that already has a current key. When
  # both are given they must differ (a rotation to the same key is an
  # operator error; Cipher.from_hex enforces it too, but failing here
  # names the standalone env vars).
  def self.validate_replication_key_previous!(previous_key : String?, replication_key : String? = nil) : Nil
    validate_replication_key_hex!(previous_key, REPLICATION_KEY_PREVIOUS_ENV,
      "unset it to run without key rotation or set a 64-char hex key")
    if previous_key && replication_key && !previous_key.empty? && !replication_key.empty? &&
       previous_key.downcase == replication_key.downcase
      raise ArgumentError.new(
        "#{REPLICATION_KEY_PREVIOUS_ENV} must differ from #{REPLICATION_KEY_ENV}; " \
        "a rotation to the same key is a no-op (unset the previous key)"
      )
    end
    nil
  end

  private def self.validate_replication_key_hex!(value : String?, env_name : String, empty_hint : String) : Nil
    return if value.nil?
    if value.empty?
      raise ArgumentError.new("#{env_name} is set but empty; #{empty_hint}")
    end
    # Cipher.from_hex raises ArgumentError on wrong length / non-hex input.
    TrashPandaDB::Replication::Cipher.from_hex(value)
    nil
  end

  def self.replication_key : String?
    ENV[REPLICATION_KEY_ENV]?
  end

  def self.replication_key_previous : String?
    ENV[REPLICATION_KEY_PREVIOUS_ENV]?
  end

  # Parses HOST:PORT, accepting a bracketed IPv6 literal ([::1]:9001).
  # Returns nil for anything that is not exactly host:port.
  def self.split_host_port(addr : String) : {String, Int32}?
    if addr.starts_with?('[')
      close = addr.index(']') || return nil
      host = addr[1, close - 1]
      rest = addr[(close + 1)..]
      return nil unless rest.starts_with?(':') && rest.size > 1
      port_text = rest[1..]
    else
      parts = addr.split(':')
      return nil unless parts.size == 2
      host = parts[0]
      port_text = parts[1]
    end
    return nil if host.empty? || port_text.empty?
    return nil unless port_text.matches?(/\A[0-9]{1,5}\z/)
    port = port_text.to_i
    return nil unless port > 0 && port <= 65535
    {host, port}
  end

  def self.wildcard_host?(host : String) : Bool
    WILDCARD_HOSTS.includes?(host) || host == "::0" || host == "0:0:0:0:0:0:0:0"
  end

  # Validates the caller-supplied identity of a join request before it can
  # reach the Raft log: node_id keys every vote and replication cursor, and the
  # addresses are dialed verbatim, so a wildcard/malformed one would leave the
  # cluster with a member it can never reach.
  def self.validate_join_params(node_id : String, raft_addr : String, client_addr : String) : Nil
    unless node_id.matches?(/\A[A-Za-z0-9][A-Za-z0-9._:@-]{0,127}\z/)
      raise ArgumentError.new("node_id #{node_id.inspect} is not a valid node identifier")
    end
    validate_join_addr!("raft_addr", raft_addr)
    validate_join_addr!("client_addr", client_addr)
  end

  private def self.validate_join_addr!(label : String, addr : String) : Nil
    host, _ = split_host_port(addr) ||
              raise ArgumentError.new("#{label} #{addr.inspect} is not a HOST:PORT address")
    if wildcard_host?(host)
      raise ArgumentError.new(
        "#{label} #{addr.inspect} uses the wildcard host #{host.inspect}; " \
        "announce the address the cluster can reach this node on"
      )
    end
    host_valid = if host.includes?(':')
                   Socket::IPAddress.valid?(host)
                 else
                   host.matches?(/\A[A-Za-z0-9][A-Za-z0-9._%-]*\z/)
                 end
    unless host_valid
      raise ArgumentError.new("#{label} #{addr.inspect} has an invalid host #{host.inspect}")
    end
  end

  # A wildcard listen address (0.0.0.0 / [::]) is fine for binding but cannot be
  # announced, so a joining node substitutes the local end of its connection to
  # the cluster — the address the cluster reaches it on.
  def self.announce_addr(listen_addr : String, reachable_host : String?) : String
    return listen_addr unless reachable_host
    host, port = split_host_port(listen_addr) || return listen_addr
    return listen_addr unless wildcard_host?(host)
    tcp_host = reachable_host.includes?(':') ? "[#{reachable_host}]" : reachable_host
    "#{tcp_host}:#{port}"
  end

  # Explicit advertised addresses are persisted as a member's identity in
  # snapshots and raft_config.json, so they must be dialable HOST:PORT values
  # under the same rules as join announcements.
  def self.validate_advertise_addr!(label : String, addr : String) : Nil
    validate_join_addr!(label, addr)
  end

  # Returns the local source IP the OS would use to reach `host`, using a UDP
  # connect (no packets are sent). Unlike a TCP connect this works even when
  # the peer is not listening yet, which matters while the cluster starts.
  def self.route_host_via_udp(host : String, port : Int32 = 9) : String?
    addrs = Socket::Addrinfo.resolve(host, port.to_s,
      type: Socket::Type::DGRAM, protocol: Socket::Protocol::UDP, timeout: 2.seconds)
    addrs.each do |ai|
      next unless ai.family == Socket::Family::INET || ai.family == Socket::Family::INET6
      sock = UDPSocket.new(ai.family)
      begin
        sock.connect(ai.ip_address)
        local = sock.local_address
        if local.is_a?(Socket::IPAddress) && !local.address.empty?
          return local.address
        end
      ensure
        sock.close rescue nil
      end
    end
    nil
  rescue
    nil
  end

  # Local interface addresses, used when no cluster hint routes anywhere.
  # This Crystal stdlib has no Socket.ip_address_list, so resolve the host's
  # own name and probe the default route; both are filtered to non-loopback,
  # non-wildcard addresses by the caller.
  def self.local_interface_hosts : Array(String)
    ips = [] of String
    begin
      Socket::Addrinfo.resolve(System.hostname, "0",
        type: Socket::Type::STREAM, protocol: Socket::Protocol::TCP).each do |ai|
        next unless ai.family == Socket::Family::INET || ai.family == Socket::Family::INET6
        ips << ai.ip_address.address
      end
    rescue
    end
    if probe = route_host_via_udp("192.0.2.1")
      ips << probe
    end
    ips.uniq!
    ips.reject { |ip| ip.empty? || wildcard_host?(ip) || loopback_literal?(ip) }
  end

  private def self.loopback_literal?(host : String) : Bool
    if ip = literal_ip_address(host)
      ip.loopback?
    else
      false
    end
  end

  # Picks the local host to advertise for a wildcard bind: first a route
  # lookup toward a peer/join/DNS hint (peers need not be listening), then a
  # non-loopback local interface address. route_host / interface_hosts are
  # injectable so specs can exercise the mapping without networking.
  def self.resolve_advertise_host(
    hint_hosts : Array(String),
    route_host : String -> String? = ->(h : String) { route_host_via_udp(h) },
    interface_hosts : -> Array(String) = ->{ local_interface_hosts }
  ) : String?
    hint_hosts.each do |host|
      next if host.empty? || wildcard_host?(host)
      if found = route_host.call(host)
        return found unless found.empty? || wildcard_host?(found)
      end
    end
    interface_hosts.call.find do |ip|
      !ip.empty? && !wildcard_host?(ip) && !loopback_literal?(ip)
    end
  end

  # Derives the advertised address for one plane before RaftNode is built.
  # Explicit values win (and are validated); a non-wildcard bind is already
  # dialable and returned verbatim; a wildcard bind is replaced with a local
  # routable host while preserving the bind port. Never silently advertises
  # a wildcard: if no host can be derived, raises so startup fails with an
  # actionable error instead of poisoning snapshots/raft_config.json.
  def self.derive_advertise_addr(
    label : String,
    bind_addr : String,
    explicit : String?,
    hint_hosts : Array(String) = [] of String,
    route_host : String -> String? = ->(h : String) { route_host_via_udp(h) },
    interface_hosts : -> Array(String) = ->{ local_interface_hosts }
  ) : String
    if explicit
      validate_advertise_addr!(label, explicit)
      return explicit
    end
    parsed = split_host_port(bind_addr)
    return bind_addr unless parsed
    host, port = parsed
    return bind_addr unless wildcard_host?(host)
    reachable = resolve_advertise_host(hint_hosts, route_host, interface_hosts)
    unless reachable
      raise ArgumentError.new(
        "cannot derive #{label} for wildcard bind #{bind_addr.inspect}: no routable local address found; " \
        "pass --advertise-raft ADDR / --advertise-client ADDR " \
        "(or set #{ADVERTISE_RAFT_ENV} / #{ADVERTISE_CLIENT_ENV})"
      )
    end
    format_host_port(reachable, port)
  end

  # Leader-side counterpart of the joiner-side substitution in `run`: a joiner
  # built before announce_addr (or one whose source-host probe failed) still
  # sends its wildcard bind address verbatim. The receiving node substitutes
  # the connection's remote IP -- the address it actually sees the joiner at --
  # so the wildcard is never stored as a reachable member address. A routable
  # announced address is kept verbatim.
  def self.substituted_join_addrs(raft_addr : String, client_addr : String,
                                  remote_host : String?) : {String, String}
    {announce_addr(raft_addr, remote_host), announce_addr(client_addr, remote_host)}
  end

  # Classifies a join reply for the joining node's retry loop: :finish means
  # admission is committed (call finish_joining), :retry means transient
  # (not leader / config change in progress), :fatal means permanent.
  #
  # An idempotent retry -- admission already committed -- can still surface as
  # an "already a member" error when it raced the commit (propose_add_node's
  # membership check, or the leader's conflict reply echoing the stored
  # addresses). Same addresses: finish. Conflicting addresses, or a node_id
  # that belongs to the receiving node itself: fatal -- finishing there would
  # enable elections under an identity the cluster admitted differently (or
  # not at all).
  def self.join_reply_action(reply : JSON::Any, node_id : String,
                             raft_addr : String, client_addr : String) : Symbol
    return :finish if reply["ok"]?.try(&.as_bool?)
    err = reply["error"]?.try(&.as_s?) || ""
    if err.includes?("receiving this join")
      :fatal
    elsif err.includes?("retry in a moment") || err.includes?("not the leader") || err.includes?("forward failed")
      :retry
    elsif err.starts_with?("'#{node_id}' is already a member with")
      err == "'#{node_id}' is already a member with raft=#{raft_addr} client=#{client_addr}" ? :finish : :fatal
    elsif err.includes?("already a cluster member")
      :finish
    else
      :fatal
    end
  end

  private def self.join_reply(ok : Bool, error : String? = nil) : String
    JSON.build do |j|
      j.object do
        j.field "ok", ok
        j.field "error", error if error
      end
    end
  end

  # Applies a join: validate, reject identity conflicts, then ask Raft. A
  # follower forwards the request (with any wildcard addresses already
  # substituted from the observed joiner) so the leader re-runs the same
  # checks and token gate rather than trusting the proxy.
  private def self.handle_join(line : String, req : JSON::Any,
                               node : TrashPandaDB::Replication::RaftNode,
                               remote_host : String? = nil) : String
    new_id          = req["node_id"]?.try(&.as_s?) || ""
    raw_raft_addr   = req["raft_addr"]?.try(&.as_s?) || ""
    raw_client_addr = req["client_addr"]?.try(&.as_s?) || ""
    new_raft_addr, new_client_addr = substituted_join_addrs(raw_raft_addr, raw_client_addr, remote_host)
    validate_join_params(new_id, new_raft_addr, new_client_addr)

    if new_id == node.node_id
      return join_reply(false, "'#{new_id}' is already a member receiving this join")
    end
    if existing = node.members[new_id]?
      # Same identity, same addresses: a joining node retrying an admission that
      # already committed. A different address for a taken node_id is either a
      # misconfiguration or an attempt to hijack the member's replication target.
      return join_reply(true) if existing[:raft] == new_raft_addr && existing[:client] == new_client_addr
      return join_reply(false, "'#{new_id}' is already a member with raft=#{existing[:raft]} " \
                               "client=#{existing[:client]}")
    end

    begin
      node.propose_add_node(new_id, new_raft_addr, new_client_addr)
      join_reply(true)
    rescue ex : DB::Error
      leader = node.leader_id
      err = ex.message || "not the leader"
      # propose_add_node checks membership under the leader's lock; a retry of
      # an admission that committed just before this attempt lands here. Same
      # addresses is the idempotent success case, not a failure.
      if err.includes?("already a cluster member") && (existing = node.members[new_id]?)
        if existing[:raft] == new_raft_addr && existing[:client] == new_client_addr
          return join_reply(true)
        end
        return join_reply(false, "'#{new_id}' is already a member with raft=#{existing[:raft]} " \
                                 "client=#{existing[:client]}")
      end
      # Only a not-leader refusal is forwarded: the leader re-runs validation
      # on the forwarded line. Other errors (config change in progress, a
      # racing membership commit) are the joiner's to retry or interpret.
      if err.includes?("not the leader") && leader && leader != node.node_id &&
         (leader_addr = node.client_addr_for(leader))
        forwarded_line = line
        if (new_raft_addr != raw_raft_addr || new_client_addr != raw_client_addr) &&
           (obj = req.as_h?)
          payload = obj.dup
          payload["raft_addr"] = JSON::Any.new(new_raft_addr)
          payload["client_addr"] = JSON::Any.new(new_client_addr)
          forwarded_line = payload.to_json
        end
        forward_to(leader_addr, forwarded_line)
      else
        join_reply(false, err)
      end
    end
  end

  # Brackets IPv6 literals so peer specs keep host:port unambiguous.
  def self.format_host_port(host : String, port : Int32) : String
    host.includes?(':') ? "[#{host}]:#{port}" : "#{host}:#{port}"
  end

  # Pure peer-config builder — no DNS, no I/O, raises on bad input.
  # Exposed at module level so specs can exercise it directly.
  def self.build_peer_config(
    ips : Array(String),
    own_ip : String?,
    raft_port : Int32,
    client_port : Int32,
    min_cluster_size : Int32
  ) : {Array(String), Hash(String, String), String?}
    if ips.empty?
      raise ArgumentError.new("peer IP list is empty")
    end

    if ips.size < min_cluster_size
      raise ArgumentError.new(
        "--dns-minimum-cluster-size is #{min_cluster_size} but resolved to " \
        "only #{ips.size} address#{ips.size == 1 ? "" : "es"} (#{ips.join(", ")}). " \
        "Update the DNS record or lower --dns-minimum-cluster-size."
      )
    end

    peer_ips   = own_ip ? ips.reject { |ip| ip == own_ip } : ips
    raft_specs = peer_ips.map { |ip| "#{ip}=#{format_host_port(ip, raft_port)}" }
    client_map = peer_ips.each_with_object(Hash(String, String).new) do |ip, h|
      h[ip] = format_host_port(ip, client_port)
    end

    {raft_specs, client_map, own_ip}
  end

  # Resolve a DNS hostname to all A-record IPs, then delegate to build_peer_config.
  # Prints progress to STDERR and calls exit on failure.
  private def self.resolve_dns_peers(
    hostname : String,
    raft_host : String,
    raft_port : Int32,
    client_port : Int32,
    min_cluster_size : Int32
  ) : {Array(String), Hash(String, String), String?}
    addrs = Socket::Addrinfo.resolve(hostname, raft_port.to_s,
      type: Socket::Type::STREAM, protocol: Socket::Protocol::TCP)
    ips = addrs.map(&.ip_address.address).uniq!

    STDERR.puts "DNS #{hostname} → #{ips.join(", ")} (#{ips.size} address#{ips.size == 1 ? "" : "es"})"

    own_ip = if raft_host == "0.0.0.0" || raft_host == "::"
      my_addrs = Socket::Addrinfo.resolve(
        System.hostname, "0",
        type: Socket::Type::STREAM, protocol: Socket::Protocol::TCP
      ) rescue [] of Socket::Addrinfo
      my_ips = my_addrs.map(&.ip_address.address)
      ips.find { |ip| my_ips.includes?(ip) }
    else
      ips.find { |ip| ip == raft_host }
    end

    STDERR.puts "Own IP: #{own_ip || "(not detected — treating all resolved IPs as peers)"}"

    build_peer_config(ips, own_ip, raft_port, client_port, min_cluster_size)
  rescue ex : ArgumentError
    STDERR.puts "ERROR: #{ex.message}"
    exit 1
  end

  # Proxy a raw wire line to another node's client port; return the raw reply.
  private def self.forward_to(addr : String, wire : String) : String
    forwarded = next_forward_wire(wire)
    unless forwarded
      return JSON.build { |j| j.object { j.field "ok", false; j.field "error", "forwarding hop limit exceeded" } }
    end
    parsed = split_host_port(addr) || return %({"ok":false,"error":"forward failed: invalid address"})
    host, port = parsed
    fwd : TCPSocket? = nil
    begin
      fwd = TCPSocket.new(host, port, connect_timeout: 2.seconds, dns_timeout: 2.seconds)
      fwd.read_timeout  = FORWARD_TIMEOUT
      fwd.write_timeout = 2.seconds
      fwd.puts(forwarded)
      read_bounded_line(fwd, MAX_CLIENT_REPLY_SIZE, Time.instant + FORWARD_TIMEOUT) ||
        %({"ok":false,"error":"no reply from leader"})
    rescue ex
      # S-06 (#244): the exception detail stays server-side (logged);
      # the client only learns that forwarding failed — peer socket/DNS
      # error text must not leak internal addressing or stack detail.
      log_connection_error(client_remote_address(fwd.not_nil!), "forward", ex) rescue nil
      JSON.build { |j| j.object { j.field "ok", false; j.field "error", "forward failed" } }
    ensure
      fwd.try &.close rescue nil
    end
  end

  private def self.json_to_value(v : JSON::Any) : TrashPandaDB::SQL::Value
    if obj = v.as_h?
      if obj["type"]?.try(&.as_s?) == "blob"
        hex = obj["hex"]?.try(&.as_s?)
        raise DB::Error.new("invalid blob parameter") if hex.nil?
        begin
          return hex.hexbytes
        rescue
          raise DB::Error.new("invalid blob parameter")
        end
      end
      raise DB::Error.new("unsupported JSON parameter object")
    end
    raise DB::Error.new("unsupported JSON parameter array") if v.raw.is_a?(Array)
    case v.raw
    when Nil     then nil.as(TrashPandaDB::SQL::Value)
    when Bool    then (v.as_bool ? 1_i64 : 0_i64).as(TrashPandaDB::SQL::Value)
    when Int64   then v.as_i64.as(TrashPandaDB::SQL::Value)
    when Float64 then v.as_f.as(TrashPandaDB::SQL::Value)
    when String  then v.as_s.as(TrashPandaDB::SQL::Value)
    else              nil.as(TrashPandaDB::SQL::Value)
    end
  end

  private def self.parse_params(req : JSON::Any) : Array(TrashPandaDB::SQL::Value)
    raw = req["params"]?
    return [] of TrashPandaDB::SQL::Value if raw.nil?
    raise DB::Error.new("params must be an array") unless arr = raw.as_a?
    arr.map { |v| json_to_value(v) }
  end

  def self.read_only_statement?(sql : String) : Bool
    stmt = TrashPandaDB::SQL::Parser.new(TrashPandaDB::SQL::Lexer.new(sql).tokenize).parse
    case stmt
    when TrashPandaDB::SQL::AST::Select, TrashPandaDB::SQL::AST::CompoundSelect,
         TrashPandaDB::SQL::AST::WithSelect, TrashPandaDB::SQL::AST::Explain
      true
    when TrashPandaDB::SQL::AST::With
      stmt.stmt.is_a?(TrashPandaDB::SQL::AST::Select) ||
        stmt.stmt.is_a?(TrashPandaDB::SQL::AST::CompoundSelect) ||
        stmt.stmt.is_a?(TrashPandaDB::SQL::AST::WithSelect)
    when TrashPandaDB::SQL::AST::Pragma
      arg = stmt.arg
      arg.nil? || arg.empty? || stmt.name == "table_info" || stmt.name == "table_xinfo" ||
        stmt.name == "index_list" || stmt.name == "index_info" || stmt.name == "foreign_key_list" ||
        stmt.name == "database_list"
    else
      false
    end
  rescue
    false
  end

  # Clients cap reply lines at MAX_CLIENT_REPLY_SIZE; reject an oversized
  # response instead of writing a line the client will discard or refuse.
  def self.bounded_reply(response : String) : String
    return response if response.bytesize <= MAX_CLIENT_REPLY_SIZE
    JSON.build do |j|
      j.object do
        j.field "ok", false
        j.field "error", "reply exceeds #{MAX_CLIENT_REPLY_SIZE} byte limit"
      end
    end
  end

  def self.handle_client(sock : IO, node : TrashPandaDB::Replication::RaftNode,
                         db : TrashPandaDB::SQL::Database, token : String? = client_token,
                         readonly_token : String? = client_token_readonly,
                         write_timeout : Time::Span = CLIENT_REPLY_WRITE_TIMEOUT)
    action : String? = nil
    begin
    if sock.responds_to?(:read_timeout=)
      sock.read_timeout = CLIENT_READ_TIMEOUT
    end
    if sock.responds_to?(:write_timeout=)
      sock.write_timeout = write_timeout
    end
    line = begin
      read_bounded_line(sock, MAX_CLIENT_LINE_SIZE, Time.instant + CLIENT_LINE_DEADLINE)
    rescue ex : LineTooLong | IO::TimeoutError
      log_connection_error(client_remote_address(sock), nil, ex)
      return
    end
    unless line
      sock.close
      return
    end

    response = begin
      req    = JSON.parse(line.strip)
      action = req["action"]?.try(&.as_s) || "unknown"

      # S-01 capability split + throttling. No action is exempt from
      # authentication when a token is configured: status/metrics leak
      # topology, and the rest mutate data or membership. The full token
      # (TPDB_CLIENT_TOKEN) authorizes every action; the read-only token
      # (TPDB_CLIENT_TOKEN_READONLY) authorizes only READONLY_ACTIONS —
      # propose/join with it are a capability failure, reported like any
      # other unauthorized request so the wire does not reveal which
      # token class was presented. A locked-out source (too many recent
      # failures) is refused before the token is even compared.
      source = remote_source_key(sock)
      supplied = req["token"]?.try(&.as_s?)
      full_ok = !token.nil? && token_matches?(token.not_nil!, supplied)
      readonly_ok = !readonly_token.nil? && token_matches?(readonly_token.not_nil!, supplied)
      if token || readonly_token
        if auth_rate_limited?(source)
          raise RateLimited.new
        end
        authorized = full_ok || (readonly_ok && readonly_action?(action))
        unless authorized
          record_auth_failure(source)
          raise Unauthorized.new
        end
        record_auth_success(source) if full_ok || readonly_ok
      end

      case action
      when "status"
        hb_age = (Time.instant - node.last_heartbeat).total_milliseconds.to_i64
        JSON.build do |j|
          j.object do
            j.field "ok",               true
            j.field "role",             node.role.to_s
            j.field "node_id",          node.node_id
            j.field "leader_id",        node.leader_id || ""
            j.field "term",             node.current_term
            j.field "commit_index",     node.commit_index
            j.field "last_applied",     node.last_applied
            j.field "log_last_index",   node.log_last_index
            j.field "log_base_index",   node.log_base_index
            j.field "snapshot_last_index", node.snapshot_last_index
            j.field "has_snapshot_file",   node.has_snapshot_file
            j.field "heartbeat_ms",     hb_age
            # Only the leader has meaningful peer replication state
            j.field "peers" do
              j.object do
                node.peer_replication.each do |id, info|
                  j.field id do
                    j.object do
                      j.field "next",  info[:next]
                      j.field "match", info[:match]
                    end
                  end
                end
              end
            end
            j.field "members" do
              j.object do
                node.members.each do |id, addrs|
                  j.field id do
                    j.object do
                      j.field "raft",   addrs[:raft]
                      j.field "client", addrs[:client]
                    end
                  end
                end
              end
            end
          end
        end

      when "join"
        # A new node requests admission. node_id, raft_addr, client_addr are required.
        remote = client_remote_address(sock)
        remote_host = remote.try { |r| r.is_a?(Socket::IPAddress) ? r.address : nil }
        handle_join(line.strip, req, node, remote_host)

      when "propose"
        sql = req["sql"].as_s
        args = parse_params(req)
        begin
          result = node.propose(sql, args)
          case result
          when TrashPandaDB::SQL::ExecResult
            JSON.build do |j|
              j.object do
                j.field "ok",           true
                j.field "rows_affected", result.rows_affected
                j.field "last_id",       result.last_insert_id
              end
            end
          when TrashPandaDB::SQL::QueryResult
            rows_json = result.rows.map { |row| row.map { |v| value_to_json(v) } }
            JSON.build do |j|
              j.object do
                j.field "ok",   true
                j.field "cols", result.col_names
                j.field "rows", rows_json
              end
            end
          else
            JSON.build { |j| j.object { j.field "ok", true; j.field "rows_affected", 0; j.field "last_id", 0 } }
          end
        rescue ex : DB::Error
          err = ex.message || "db error"
          leader = node.leader_id
          # Only a not-leader refusal is forwarded, at most once: forwarding on
          # any DB::Error lets the leader's own SQL errors bounce back and
          # re-execute (or loop until the forward timeout) instead of
          # surfacing once. Require a known leader that is not this node, so a
          # follower can never be routed to itself, directly or via a
          # self-referential leader_id.
          if err.includes?("not the leader") && leader && leader != node.node_id &&
             (leader_addr = node.client_addr_for(leader))
            forward_to(leader_addr, line.strip)
          else
            JSON.build { |j| j.object { j.field "ok", false; j.field "error", err } }
          end
        end

      when "query"
        sql = req["sql"].as_s
        args = parse_params(req)
        begin
          result = node.query(sql, args)
          rows_json = result.rows.map { |row| row.map { |v| value_to_json(v) } }
          JSON.build do |j|
            j.object do
              j.field "ok",   true
              j.field "cols", result.col_names
              j.field "rows", rows_json
            end
          end
        rescue ex : DB::Error
          # Not the leader — same forwarding as propose/join, once and only
          # to a known other node. local_query is the action that deliberately
          # stays local (stale reads allowed); query is documented as
          # leader-only, so a follower that knows the leader's client address
          # proxies the verbatim line instead of failing the client.
          err = ex.message || "db error"
          leader = node.leader_id
          if err.includes?("not the leader") && leader && leader != node.node_id &&
             (leader_addr = node.client_addr_for(leader))
            forward_to(leader_addr, line.strip)
          else
            JSON.build { |j| j.object { j.field "ok", false; j.field "error", err } }
          end
        end

      when "local_query"
        sql = req["sql"].as_s
        raise DB::Error.new("local_query requires a read-only statement") unless read_only_statement?(sql)
        raw = db.execute(sql, parse_params(req))
        qr  = raw.as(TrashPandaDB::SQL::QueryResult)
        rows_json = qr.rows.map { |row| row.map { |v| value_to_json(v) } }
        JSON.build do |j|
          j.object do
            j.field "ok",   true
            j.field "cols", qr.col_names
            j.field "rows", rows_json
          end
        end

      when "metrics"
        JSON.build do |j|
          j.object do
            j.field "queries_total",      db.queries_total
            j.field "writes_total",       db.writes_total
            j.field "slow_queries_total", db.slow_queries_total
            j.field "commit_index",       node.commit_index
            j.field "last_applied",       node.last_applied
            j.field "role",               node.role.to_s
            j.field "term",               node.current_term
            j.field "peers" do
              j.object do
                node.peer_replication.each do |id, info|
                  j.field id do
                    j.object { j.field "match", info[:match] }
                  end
                end
              end
            end
          end
        end

      else
        JSON.build { |j| j.object { j.field "ok", false; j.field "error", "unknown action: #{action.to_s[0, 64]}" } }
      end
    rescue ex : DB::Error
      JSON.build { |j| j.object { j.field "ok", false; j.field "error", ex.message || "db error" } }
    rescue ex : Unauthorized | RateLimited
      # S-06 (#244): these two carry fixed, client-safe messages
      # ("unauthorized" / "rate limited") by construction — the only
      # exceptions whose text may reach the wire from this rescue.
      log_connection_error(client_remote_address(sock), action, ex)
      JSON.build { |j| j.object { j.field "ok", false; j.field "error", ex.message.not_nil! } }
    rescue ex
      # S-06 (#244): raw exception text (file paths, peer addresses,
      # internal class detail) must not reach clients. Log it
      # server-side and answer with a generic error; DB::Error above
      # keeps its specific message (SQL errors are the client's own
      # input echoed back, and specs rely on them).
      log_connection_error(client_remote_address(sock), action, ex)
      JSON.build { |j| j.object { j.field "ok", false; j.field "error", "internal error" } }
    end

    sock.puts(bounded_reply(response))
    # S-02 (#228): OpenSSL::SSL::Socket buffers writes (IO::Buffered),
    # so flush before the ensure-close below tears the connection down;
    # on a plain TCPSocket this is a no-op in practice. Without it a
    # TLS client would wait for a reply that sits in the server buffer.
    sock.flush
    rescue ex
      log_connection_error(client_remote_address(sock), action, ex)
    ensure
      sock.close rescue nil
    end
  end

  def self.start_node_or_exit(node : TrashPandaDB::Replication::RaftNode, raft_addr : String) : Nil
    node.start
  rescue ex : Socket::BindError
    STDERR.puts "Error: could not bind Raft address #{raft_addr}: #{ex.message}"
    exit 1
  end

  def self.bind_client_server(addr : String) : TCPServer
    parsed = split_host_port(addr)
    unless parsed
      STDERR.puts "Error: invalid client address #{addr}"
      exit 1
    end
    host, port = parsed
    TCPServer.new(host, port)
  rescue ex : Socket::BindError
    STDERR.puts "Error: could not bind client address #{addr}: #{ex.message}"
    exit 1
  end

  # S-02 (#228): returns the plain TCPServer when no TLS cert/key pair is
  # configured, or the same server wrapped in an OpenSSL::SSL::Server.
  # Kept as its own method (rather than inlined in `run`) so the listener
  # construction does not disturb typer inference for the rest of `run`.
  # Bad cert/key material is a fatal startup error, like a bind failure.
  def self.wrap_client_listener(server : TCPServer, cert : String?, key : String?) : Socket::Server
    return server unless cert && key
    begin
      ctx = TrashPandaDB::ClientTLS.server_context(cert, key)
    rescue ex
      STDERR.puts "ERROR: could not load client TLS cert/key (#{cert} / #{key}): #{ex.message}"
      exit 1
    end
    ssl_server = OpenSSL::SSL::Server.new(server, ctx)
    # Handshake in the handler fiber, not the accept loop: a plaintext
    # or stalled peer must not block accepting other clients.
    ssl_server.start_immediately = false
    ssl_server
  end

  def self.env_or(name : String, fallback : String) : String
    value = ENV[name]?
    value.nil? || value.empty? ? fallback : value
  end

  def self.env_present(name : String) : String?
    value = ENV[name]?
    value.nil? || value.empty? ? nil : value
  end

  def self.env_int(name : String, fallback : Int32) : Int32
    value = ENV[name]?
    return fallback if value.nil? || value.empty?
    parsed = value.to_i?
    parsed.nil? ? fallback : parsed
  end

  def self.env_list(name : String) : Array(String)
    value = ENV[name]?
    return [] of String if value.nil? || value.empty?
    value.split(',').map(&.strip).reject(&.empty?)
  end

  record Config,
    node_id : String,
    raft_addr : String,
    client_addr : String,
    peers : Array(String),
    client_peers : Hash(String, String),
    data_dir : String?,
    join_addr : String?,
    insecure_raft : Bool = false,
    client_tls_cert : String? = nil,
    client_tls_key : String? = nil,
    own_ip : String? = nil,
    advertise_raft_addr : String? = nil,
    advertise_client_addr : String? = nil do
    def joining? : Bool
      !join_addr.nil?
    end
  end

  def self.parse_config_banner : String
    "Usage: trashpandadb --node-id ID --raft HOST:PORT --client HOST:PORT " \
    "[--advertise-raft HOST:PORT] [--advertise-client HOST:PORT] " \
    "[--peer ID=HOST:PORT]... [--client-peer ID=HOST:PORT]... " \
    "[--dns-peers HOSTNAME [--dns-raft-port PORT] [--dns-client-port PORT]] " \
    "[--join HOST:PORT] [--data-dir DIR] [--insecure-raft] " \
    "[--client-tls-cert PATH --client-tls-key PATH]\n" \
    "       trashpandadb migrate <path>     Migrate a v1 (JSON) database file to the current format"
  end

  # Runs the `migrate` subcommand: rewrites a v1 JSON-format database file
  # at `path` in the current format, in place. Returns the process exit
  # status instead of exiting so specs can drive it directly. Exposed for
  # testing (the CLI_E2E specs spawn the binary for exit-code coverage).
  def self.run_migrate(args : Array(String), out_io : IO = STDOUT, err_io : IO = STDERR) : Int32
    if args.size != 1
      err_io.puts "Usage: trashpandadb migrate <path>"
      return 1
    end
    path = args[0]
    begin
      result = TrashPandaDB::Storage::Migration.migrate_v1_file(path)
    rescue ex : DB::Error | File::Error | IO::Error
      err_io.puts "ERROR: cannot migrate #{path}: #{ex.message}"
      return 1
    end
    out_io.puts "Migrated #{path}: #{result.tables} table(s), #{result.rows} row(s) to the current format"
    0
  end

  def self.parse_int_option(flag : String, value : String, min : Int32? = nil, max : Int32? = nil) : Int32
    parsed = value.to_i?
    if parsed.nil? || (min && parsed < min) || (max && parsed > max)
      range = min && max ? " between #{min} and #{max}" : ""
      raise OptionParser::InvalidOption.new("#{flag} expects an integer#{range}, got #{value.inspect}")
    end
    parsed
  end

  def self.parse_config(argv : Array(String), resolve_dns : (String, String, Int32, Int32, Int32) -> {Array(String), Hash(String, String), String?} = ->(h : String, rh : String, rp : Int32, cp : Int32, m : Int32) { resolve_dns_peers(h, rh, rp, cp, m) }) : Config
    node_id         = env_or("NODE_ID", "")
    raft_addr       = "0.0.0.0:#{env_int("RAFT_PORT", 9001)}"
    client_addr     = "0.0.0.0:#{env_int("CLIENT_PORT", 9002)}"
    peers           = env_list("RAFT_PEERS")
    client_peer_specs = env_list("CLIENT_PEERS")
    client_peers    = Hash(String, String).new
    data_dir        = env_present("DATA_DIR")
    dns_peers_host  = env_present("DNS_PEERS")
    dns_raft_port   = env_int("DNS_RAFT_PORT", 9001)
    dns_client_port = env_int("DNS_CLIENT_PORT", 9002)
    dns_min_cluster_size = env_int("DNS_MINIMUM_CLUSTER_SIZE", 3)
    join_addr       = nil.as(String?)
    insecure_raft   = false
    # S-02 (#228): optional client-plane TLS. Flags win over the
    # TPDB_CLIENT_TLS_CERT/KEY env vars; see ClientTLS for scope.
    client_tls_cert = TrashPandaDB::ClientTLS.env_value(TrashPandaDB::ClientTLS::CERT_ENV)
    client_tls_key  = TrashPandaDB::ClientTLS.env_value(TrashPandaDB::ClientTLS::KEY_ENV)
    advertise_raft_addr = env_present(ADVERTISE_RAFT_ENV)
    advertise_client_addr = env_present(ADVERTISE_CLIENT_ENV)
    own_ip = nil.as(String?)

    OptionParser.parse(argv) do |opts|
      opts.banner = parse_config_banner
      opts.on("--node-id ID",          "Node identifier")                                    { |v| node_id    = v }
      opts.on("--raft ADDR",           "Raft RPC listen address (default 0.0.0.0:9001)")     { |v| raft_addr  = v }
      opts.on("--client ADDR",         "Client API listen address (default 0.0.0.0:9002)")   { |v| client_addr = v }
      opts.on("--advertise-raft ADDR", "Routable Raft address advertised to peers " \
                                      "(env #{ADVERTISE_RAFT_ENV}; default derived from bind/hints)") { |v| advertise_raft_addr = v }
      opts.on("--advertise-client ADDR", "Routable client address advertised to peers " \
                                      "(env #{ADVERTISE_CLIENT_ENV}; default derived from bind/hints)") { |v| advertise_client_addr = v }
      opts.on("--peer SPEC",           "Explicit Raft peer: ID=HOST:PORT (repeatable)")       { |v| peers << v }
      opts.on("--client-peer SPEC",    "Explicit client peer: ID=HOST:PORT (repeatable)") { |v| client_peer_specs << v }
      opts.on("--dns-peers HOSTNAME",  "DNS hostname whose A records are the peer IPs")      { |v| dns_peers_host  = v }
      opts.on("--dns-raft-port PORT",  "Raft port for DNS-discovered peers (default 9001)")  { |v| dns_raft_port   = parse_int_option("--dns-raft-port", v, 1, 65535) }
      opts.on("--dns-client-port PORT","Client port for DNS-discovered peers (default 9002)") { |v| dns_client_port = parse_int_option("--dns-client-port", v, 1, 65535) }
      opts.on("--dns-minimum-cluster-size N",
              "Minimum node count required from DNS (default 3); refuses to start if the " \
              "A record resolves to fewer IPs")                                               { |v| dns_min_cluster_size = parse_int_option("--dns-minimum-cluster-size", v, 1) }
      opts.on("--join ADDR",           "Join an existing cluster via its client API address") { |v| join_addr = v }
      opts.on("--data-dir DIR",        "Persistent data directory")                           { |v| data_dir = v }
      opts.on("--insecure-raft",       "Allow plaintext Raft RPC on a non-loopback bind " \
                                      "(requires no #{REPLICATION_KEY_ENV}; loopback plaintext is always allowed)") { insecure_raft = true }
      opts.on("--client-tls-cert PATH", "TLS certificate chain for the client port " \
                                      "(env #{TrashPandaDB::ClientTLS::CERT_ENV}; needs --client-tls-key)") { |v| client_tls_cert = v }
      opts.on("--client-tls-key PATH",  "TLS private key for the client port " \
                                      "(env #{TrashPandaDB::ClientTLS::KEY_ENV}; needs --client-tls-cert)") { |v| client_tls_key = v }
      opts.on("-h", "--help",          "Show help")                                           { puts opts; exit }
    end

    # DNS peer discovery — resolve once at startup.
    if dns_host = dns_peers_host
      raft_host = split_host_port(raft_addr).try(&.[0]) || raft_addr.split(":").first
      dns_peers, dns_client_map, resolved_own_ip = resolve_dns.call(dns_host, raft_host, dns_raft_port, dns_client_port, dns_min_cluster_size)
      own_ip = resolved_own_ip
      peers.concat(dns_peers)
      dns_client_map.each { |k, v| client_peers[k] = v }
      # Auto-assign node_id from detected own IP if not explicitly set.
      node_id = own_ip if node_id.empty? && own_ip
    end

    if node_id.empty?
      STDERR.puts "ERROR: --node-id is required (or use --dns-peers so it can be auto-detected)"
      exit 1
    end

    # Validate explicit peer specs so malformed --peer/RAFT_PEERS and
    # --client-peer/CLIENT_PEERS values fail with a named, actionable error
    # instead of an IndexError from inside RaftNode.
    begin
      peers.each do |p|
        _id, addr = TrashPandaDB::Replication::RaftNode.parse_peer_spec(p)
        validate_join_addr!("--peer #{p}", addr)
      end
      client_peer_specs.each do |spec|
        id, addr = TrashPandaDB::Replication::RaftNode.parse_peer_spec(spec)
        validate_join_addr!("--client-peer #{spec}", addr)
        client_peers[id] = addr
      end
    rescue ex : ArgumentError
      STDERR.puts "ERROR: #{ex.message}"
      exit 1
    end

    # Detect self-peer: a node listing itself in --peer causes split-vote thrashing.
    begin
      validate_explicit_peers!(node_id, peers)
    rescue ex : ArgumentError
      STDERR.puts "ERROR: #{ex.message}"
      exit 1
    end

    # Explicit advertised addresses become this member's stored identity in
    # snapshots and raft_config.json, so reject malformed/wildcard values at
    # startup rather than letting peers persist an unreachable address.
    begin
      if adv = advertise_raft_addr
        validate_advertise_addr!("--advertise-raft", adv)
      end
      if adv = advertise_client_addr
        validate_advertise_addr!("--advertise-client", adv)
      end
    rescue ex : ArgumentError
      STDERR.puts "ERROR: #{ex.message}"
      exit 1
    end

    # S-02 (#228): exactly one of cert/key is a startup error here rather than
    # than a confusing OpenSSL failure later; both or neither.
    if client_tls_cert.nil? != client_tls_key.nil?
      STDERR.puts "ERROR: --client-tls-cert and --client-tls-key must be given together " \
                  "(or set both #{TrashPandaDB::ClientTLS::CERT_ENV} and #{TrashPandaDB::ClientTLS::KEY_ENV})"
      exit 1
    end

    Config.new(node_id, raft_addr, client_addr, peers, client_peers, data_dir, join_addr,
      insecure_raft, client_tls_cert, client_tls_key, own_ip, advertise_raft_addr,
      advertise_client_addr)
  end

  def self.run(argv : Array(String))
    config = begin
      parse_config(argv)
    rescue e : OptionParser::Exception
      STDERR.puts "ERROR: #{e.message}"
      exit 1
    end
    node_id = config.node_id
    raft_addr = config.raft_addr
    client_addr = config.client_addr
    peers = config.peers
    client_peers = config.client_peers
    data_dir = config.data_dir
    join_addr = config.join_addr
    joining = config.joining?
    insecure_raft = config.insecure_raft
    # R-02 (issue #209): refuse a plaintext Raft listener on a non-loopback
    # bind. The gate lives at server startup, not in RaftNode.new, so
    # in-process/embedded construction on loopback (specs, drivers) keeps
    # working with no key; only the standalone binary's exposed bind is
    # refused. An empty TPDB_REPLICATION_KEY is an error here even on
    # loopback unless --insecure-raft was given explicitly.
    if insecure_raft
      # --insecure-raft is the explicit opt-in to plaintext; an empty key
      # left in the environment must not then crash RaftNode.new.
      ENV.delete(REPLICATION_KEY_ENV) if replication_key.try(&.empty?)
      ENV.delete(REPLICATION_KEY_PREVIOUS_ENV) if replication_key_previous.try(&.empty?)
    else
      begin
        validate_replication_key!(replication_key)
        # R-12 (#231): the previous (rotating-out) key is validated the
        # same way -- unset is fine, set-but-empty/malformed is a startup
        # error, and it must differ from the current key.
        validate_replication_key_previous!(replication_key_previous, replication_key)
      rescue error : ArgumentError
        STDERR.puts "ERROR: #{error.message}"
        exit 1
      end
    end
    if raft_bind_requires_encryption?(raft_addr, replication_key, insecure_raft)
      STDERR.puts "ERROR: refusing to expose unencrypted Raft RPC on #{raft_addr}; " \
                  "set #{REPLICATION_KEY_ENV} (64 hex chars) or bind a loopback --raft address " \
                  "or pass --insecure-raft"
      exit 1
    end
    # S-01 (#227): entropy floor for configured client tokens, enforced
    # only here at standalone startup (like validate_replication_key!
    # above) — in-process handle_client/spec paths keep accepting short
    # test tokens. Applies on loopback binds too: a configured token is
    # the credential, whatever the bind.
    begin
      validate_client_tokens!(client_token, client_token_readonly)
    rescue error : ArgumentError
      STDERR.puts "ERROR: #{error.message}"
      exit 1
    end
    if unauthenticated_client_bind?(client_addr, client_token) && client_token_readonly.nil?
      STDERR.puts "ERROR: refusing to expose the unauthenticated client API on #{client_addr}; " \
                  "set #{CLIENT_TOKEN_ENV} or bind a loopback --client address"
      exit 1
    end
    # Wildcard bind addresses are fine for listening but a peer cannot dial
    # them, so Raft must advertise a routable address or snapshots/raft_config
    # poison followers. Derive one from peer/join/DNS hints or local
    # interfaces unless the operator supplied an explicit advertise address.
    hint_hosts = [] of String
    if own = config.own_ip
      hint_hosts << own
    end
    peers.each do |spec|
      _, addr = TrashPandaDB::Replication::RaftNode.parse_peer_spec(spec)
      split_host_port(addr).try { |hp| hint_hosts << hp[0] }
    end
    client_peers.each_value do |addr|
      split_host_port(addr).try { |hp| hint_hosts << hp[0] }
    end
    if addr = join_addr
      split_host_port(addr).try { |hp| hint_hosts << hp[0] }
    end
    hint_hosts.uniq!
    advertised_raft_addr = begin
      derive_advertise_addr("--advertise-raft", raft_addr, config.advertise_raft_addr, hint_hosts)
    rescue error : ArgumentError
      STDERR.puts "ERROR: #{error.message}"
      exit 1
    end
    advertised_client_addr = begin
      derive_advertise_addr("--advertise-client", client_addr, config.advertise_client_addr, hint_hosts)
    rescue error : ArgumentError
      STDERR.puts "ERROR: #{error.message}"
      exit 1
    end
    STDERR.puts "[#{node_id}] raft=#{raft_addr} client=#{client_addr} " \
                "advertise=#{advertised_raft_addr}/#{advertised_client_addr} peers=#{peers} " \
                "join=#{join_addr || "none"} data=#{data_dir || "memory"}"

    Dir.mkdir_p(data_dir.not_nil!) if data_dir
    db = if d = data_dir
      TrashPandaDB::SQL::Database.new(
        TrashPandaDB::Storage::Pager.new(File.join(d, "data.db"))
      )
    else
      TrashPandaDB::SQL::Database.new
    end
    # S-07 (#245): bound how long one network statement may hold the
    # execution mutex (see CLIENT_STATEMENT_TIMEOUT_MS).
    db.statement_timeout_ms = CLIENT_STATEMENT_TIMEOUT_MS
    node = TrashPandaDB::Replication::RaftNode.new(
      node_id:     node_id,
      listen_addr: raft_addr,
      peers:       peers,
      client_peers: client_peers,
      sql_db:      db,
      data_dir:    data_dir,
      joining:     joining,
      advertise_raft_addr: advertised_raft_addr,
      advertise_client_addr: advertised_client_addr
    )
    start_node_or_exit(node, raft_addr)

    # Client API server. S-02 (#228): with --client-tls-cert/--client-tls-key
    # (or TPDB_CLIENT_TLS_CERT/KEY) the listener is wrapped in TLS; the
    # token checks above and in handle_client are unchanged, so TLS is
    # available on non-loopback binds only WITH a configured token, never
    # instead of one.
    client_server = wrap_client_listener(bind_client_server(client_addr), config.client_tls_cert, config.client_tls_key)

    active_handlers = 0
    handlers_mu = Mutex.new
    spawn do
      loop do
        sock = client_server.accept?
        unless sock
          break if client_server.closed?
          sleep 50.milliseconds
          next
        end
        should_spawn = handlers_mu.synchronize do
          if active_handlers < MAX_CLIENT_HANDLERS
            active_handlers += 1
            true
          else
            false
          end
        end
        unless should_spawn
          sock.close rescue nil
          next
        end
        spawn do
          sock_io : IO = sock
          # S-02 (#228): on a TLS listener the handshake runs here, in the
          # handler fiber (start_immediately = false above). A plaintext
          # or broken handshake raises OpenSSL::SSL::Error, is logged, and
          # the connection is dropped — no request reaches handle_client.
          # `next` cannot be used from inside this nested spawn (it targets
          # the outer accept loop), so a flag gates handle_client instead.
          handshake_failed = false
          if ssl_sock = sock_io.as?(OpenSSL::SSL::Socket::Server)
            begin
              ssl_sock.accept
            rescue ex
              handshake_failed = true
              log_connection_error(client_remote_address(ssl_sock), nil, ex)
              ssl_sock.close rescue nil
            end
          end
          handle_client(sock_io, node, db) unless handshake_failed
        ensure
          handlers_mu.synchronize { active_handlers -= 1 if active_handlers > 0 }
        end
      rescue ex
        break if client_server.closed?
        log_connection_error(client_server.local_address, "accept", ex)
        sleep 50.milliseconds
      end
    end

    # If --join was given, send a join request to the existing cluster and wait
    # for it to be committed before enabling elections on this node.
    if addr = join_addr
      spawn do
        loop do
          # Announce the same routable addresses Raft uses for self membership;
          # otherwise the join payload and local consent/config disagree.
          announced_raft = advertised_raft_addr
          announced_client = advertised_client_addr
          begin
            validate_join_params(node_id, announced_raft, announced_client)
          rescue ex : ArgumentError
            STDERR.puts "[#{node_id}] join pending (#{ex.message}), retrying…"
            sleep 2.seconds
            next
          end
          payload = JSON.build do |j|
            j.object do
              j.field "action",      "join"
              j.field "node_id",     node_id
              j.field "raft_addr",   announced_raft
              j.field "client_addr", announced_client
              if tok = client_token
                j.field "token", tok
              end
            end
          end
          begin
            reply_raw = forward_to(addr, payload)
            reply = JSON.parse(reply_raw)
            case join_reply_action(reply, node_id, announced_raft, announced_client)
            when :finish
              STDERR.puts "[#{node_id}] joined cluster successfully"
              node.finish_joining
              break
            when :retry
              err = reply["error"]?.try(&.as_s) || "unknown error"
              STDERR.puts "[#{node_id}] join pending (#{err}), retrying…"
              sleep 1.second
            else
              err = reply["error"]?.try(&.as_s) || "unknown error"
              if err.includes?("forward failed")
                STDERR.puts "[#{node_id}] join pending (#{err}), retrying…"
                sleep 2.seconds
                next
              end
              STDERR.puts "[#{node_id}] join failed permanently: #{err}; shutting down"
              node.stop rescue nil
              exit 1
            end
        rescue exception
          STDERR.puts "[#{node_id}] join error: #{exception.message}, retrying…"
          sleep 2.seconds
        end
      end
    end
    end

    STDERR.puts "[#{node_id}] ready"

    shutdown_requested = Atomic(Int32).new(0)
    Signal::TERM.trap { shutdown_requested.set(1) }
    Signal::INT.trap  { shutdown_requested.set(1) }

    until shutdown_requested.get != 0
      sleep 50.milliseconds
    end

    STDERR.puts "[#{node_id}] shutting down"
    client_server.close rescue nil
    drain_deadline = Time.instant + CLIENT_HANDLING_BUDGET
    while Time.instant < drain_deadline
      break if handlers_mu.synchronize { active_handlers == 0 }
      sleep 20.milliseconds
    end
    begin
      node.stop
    rescue
    end
    begin
      db.flush_and_checkpoint
      db.pager.close
    rescue ex
      STDERR.puts "[#{node_id}] shutdown flush failed: #{ex.message}"
    end
    exit 0
  end
end

RaftNodeServer.run_migrate(ARGV[1..]) == 0 ? exit(0) : exit(1) if ARGV.first? == "migrate"
RaftNodeServer.run(ARGV) unless ENV["CRYSTAL_SPEC_CONTEXT"]?
