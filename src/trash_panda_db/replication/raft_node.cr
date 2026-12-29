require "json"
require "socket"
require "file_utils"
require "base64"
require "digest/sha256"
require "random/secure"
require "./log_entry"
require "./raft_log"
require "./messages"
require "./cipher"

module TrashPandaDB::Replication
  private ELECTION_TIMEOUT_MIN  = 2000
  private ELECTION_TIMEOUT_MAX  = 4000
  private HEARTBEAT_INTERVAL    =  50
  private MAX_ENTRIES_PER_RPC   = 200
  private SNAPSHOT_CHUNK_SIZE   = 256 * 1024
  # A snapshot is the leader's whole DB file, so transferred bytes are bounded
  # only by that file's size. 1 GiB is far above any snapshot this embedded
  # engine is expected to produce, yet finite: without a bound a faulty or
  # hostile leader could fill the follower's disk with endless chunks that
  # are never applied. Both sender and receiver enforce the same cap.
  private MAX_SNAPSHOT_TRANSFER_SIZE = 1_i64 << 30
  # R-05 (#212) sanity ceiling for InstallSnapshot.last_included_index.
  # A legitimate leader snapshot's index is bounded by entries it actually
  # appended and committed, so it cannot plausibly approach the Int64
  # ceiling: at MAX_ENTRIES_PER_RPC (200) entries per 50 ms heartbeat the
  # cluster would need >70_000 years of continuous appends to reach
  # 2^62. Values above this ceiling are only reachable by forgery/corruption,
  # and even "merely huge" ones brick the follower: base_index is pinned
  # past the real leader's log (every legitimate probe then fails), and
  # index+1 / next_index / log append arithmetic overflows at Int64::MAX.
  # The slack below 2^62-1 keeps every +1 in the install path safely inside
  # Int64 while leaving ~4.6e18 entries of legitimate headroom.
  #
  # Why an absolute ceiling rather than "index <= my last_index + slack":
  # the NORMAL InstallSnapshot case is an empty or far-behind follower
  # whose log is *shorter* than the snapshot index by an arbitrary amount
  # (it was offline, or its log was compacted away) -- a log-relative bound
  # would reject exactly the catch-up installs snapshots exist to serve
  # and wedge laggards permanently. A follower that already has commits at
  # or past the snapshot index is covered by the existing
  # `<= @commit_index && <= @log.last_index` stale check. The remaining
  # exposure -- an (authenticated, per R-01/R-02) leader claiming a huge
  # but sub-ceiling index -- is inherent to Raft snapshot install: the
  # follower cannot distinguish "leader has 10^12 entries I never saw"
  # from a lie without faking a log it does not have.
  private MAX_SNAPSHOT_INDEX = (Int64::MAX >> 2) - 1
  # Peer RPC timeouts must expire well before ELECTION_TIMEOUT_MIN (2s):
  # a stalled peer otherwise pins its @replicating fiber (replicate_to,
  # InstallSnapshot) or blocks request_pre_votes' done.receive for the
  # whole timeout. 500ms connect + 1s read/write still leaves ample
  # headroom over normal LAN RTTs (heartbeats fire every 50ms, so a
  # timed-out RPC is simply retried on the next tick).
  private RPC_CONNECT_TIMEOUT_MS = 500
  private RPC_DNS_TIMEOUT_MS     = 250
  private RPC_READ_TIMEOUT_MS    = 1000
  private RPC_WRITE_TIMEOUT_MS   = 1000
  # Reply side of handle_connection: send_rpc already bounds its own writes,
  # but the peer replying here had no bound, so a caller that never reads
  # (e.g. a dead follower mid-snapshot-ack) would pin the handler fiber.
  # Reuse the RPC write budget: replies are at most one AppendEntries ack or
  # one snapshot chunk, and send_rpc on the other side times its read out at
  # the same 1s, so a longer budget here only delays cleanup.
  private RAFT_REPLY_WRITE_TIMEOUT_MS = 1000
  # Length-prefixed framing for persistent AppendEntries connections (issue
  # #96): [4-byte BE length][payload]. Payload is the wire bytes as today
  # (JSON, or raw AEAD ciphertext when a cipher is configured -- no base64
  # layer, unlike the legacy line protocol). The first length byte doubles
  # as the mode discriminator on a fresh connection: it is 0x00 for any
  # frame under 16 MiB, a byte JSON ('{') and base64 ciphertext never
  # start with, so one accept loop can serve framed persistent clients
  # and legacy one-request-per-connection clients on the same port.
  # R-07 (#217): frame cap sized from sender-side maxima rather than the
  # 3-byte length space. The largest legitimate framed payload is an
  # AppendEntries batch, which replicate_to_inner bounds sender-side to
  # MAX_BATCH_BYTES (3 MiB) of entry JSON plus envelope/cipher overhead;
  # InstallSnapshot chunks are ~350 KiB (SNAPSHOT_CHUNK_SIZE base64'd);
  # votes and all replies are tiny acks. No legitimate sender emits more
  # than this cap (framed_rpc refuses larger payloads and falls back to
  # the legacy line protocol), so 4 MiB keeps generous headroom over the
  # 3 MiB sender bound while cutting worst-case per-connection buffering
  # 4x versus the old 16 MiB. The first length byte is still 0x00 for
  # every legal frame (4 MiB < 16 MiB), preserving the discriminator.
  private MAX_FRAME_SIZE         = 4 * 1024 * 1024
  private MAX_BATCH_BYTES        = 3 * 1024 * 1024
  # Legacy line protocol cap (issue #90): the largest legitimate line is an
  # InstallSnapshot request, a 256 KiB chunk base64-encoded to ~350 KiB plus
  # JSON overhead, or an AppendEntries batch of MAX_ENTRIES_PER_RPC entries
  # whose SQL payloads are themselves bounded by the client-plane cap; 4 MiB
  # leaves generous headroom over both while bounding memory a hostile peer
  # can force before a newline. Encrypted lines are base64 ciphertext, at
  # most ~4/3 of the framed cap, well under this bound. Replies are small
  # acks, but use MAX_FRAME_SIZE to mirror read_frame_from_socket.
  private MAX_LINE_SIZE          = 4 * 1024 * 1024
  private MAX_REPLY_LINE_SIZE    = 16_777_215
  private TRANSACTION_CONTROL_RE = /\A(?:\s|--[^\n]*(?:\n|\z)|\/\*.*?\*\/)*(?:begin(?:\s+transaction)?|commit(?:\s+transaction)?|rollback(?:\s+transaction|\s+to\s+(?:savepoint\s+)?\w+)?|savepoint\s+\w+|release\s+(?:savepoint\s+)?\w+)\b/im
  # R-04 (#211) defense in depth: upper bound for a replicated SQL payload
  # accepted at apply time. A legitimate leader never replicates more than
  # MAX_BATCH_BYTES in one RPC (sender-side cap at raft_node.cr
  # replicate_to_inner), and the client propose path builds entries from a
  # single statement (+ inlined args), so 3 MiB is generous headroom over
  # any legitimate entry while bounding the token/lex work apply does on
  # an attacker-shaped entry. Mirrors MAX_BATCH_BYTES deliberately.
  private MAX_REPLICATED_SQL_BYTES = 3 * 1024 * 1024
  # Bind-all hosts that are valid for a listener but can never be announced as
  # a cluster-reachable member address. Mirrors WILDCARD_HOSTS / wildcard_host?
  # in trashpandadb.cr so a wildcard cannot enter snapshots or raft_config.json
  # via a wildcard bind and break follower -> leader forwarding (#254).
  private ADVERTISE_WILDCARD_HOSTS = {"0.0.0.0", "::", "::0", "0:0:0:0:0:0:0:0"}

  class LineTooLong < Exception
    def initialize(limit : Int32)
      super("line exceeds #{limit} byte limit")
    end
  end
  # Bound on how long propose / propose_add_node park awaiting apply
  # (issue #93). Step-down and log truncation fail waiters promptly, so
  # this only fires when an entry neither commits nor is displaced --
  # e.g. a quorum that stays unreachable without an election. 30s spans
  # roughly seven election-timeout cycles (2-4s) plus snapshot/catch-up
  # lag, far beyond normal commit latency (heartbeats every 50ms), yet
  # stays under the 45s client read budgets (hammer / RaftDriver /
  # forwarding in trashpandadb.cr) so the leader reports the timeout
  # instead of the client socket dying first with an ambiguous error.
  private PROPOSE_TIMEOUT_MS = 30000
  private FRAME_PROBE_TIMEOUT_MS =        500
  private FRAME_IDLE_TIMEOUT     = 30.seconds
  # R-07 (#217): bounds on accepted Raft connections, mirroring the
  # client plane's MAX_CLIENT_HANDLERS cap in trashpandadb.cr. Legitimate
  # Raft connections are few: one persistent framed connection per peer
  # plus short-lived legacy/vote/snapshot RPCs, so 256 is orders of
  # magnitude above any real cluster yet bounds fibers and socket-buffer
  # memory an unauthenticated peer can pin. Specs open at most a handful
  # of concurrent sockets (the malformed-burst spec is sequential), so
  # the cap does not make tests flaky. Beyond the cap the accept loop
  # closes the socket immediately instead of spawning a handler.
  private MAX_RAFT_CONNECTIONS        = 256
  # Total lifetime of one accepted connection, measured from accept to
  # close regardless of how slowly its bytes arrive. FRAME_IDLE_TIMEOUT
  # alone is per-read, so a slowloris peer dripping a byte per read
  # window could hold a connection (and its frame buffer) forever; the
  # deadline is checked between chunk reads, between frames, and while
  # accumulating a legacy line, so partial progress never extends it.
  # Legitimate traffic is unaffected: AppendEntries heartbeats arrive
  # every 50 ms and snapshot chunks are short-lived RPCs (each framed
  # chunk completes in well under this budget, and a connection the
  # deadline does close mid-transfer is simply re-dialed for the next
  # chunk by the existing drop-and-retry sender path). A persistent
  # connection closed at the deadline likewise reconnects on the next
  # heartbeat. Overridable per node (connection_total_timeout=) so
  # specs can use sub-second budgets instead of slow tests.
  private CONNECTION_TOTAL_TIMEOUT   = 60.seconds
  # Incremental frame reads never pre-allocate the claimed length: the
  # payload buffer grows only with bytes actually received, in chunks
  # of this size, still bounded by MAX_FRAME_SIZE.
  private FRAME_READ_CHUNK_BYTES     = 16 * 1024
  # How long a peer that failed framing and answered the legacy line
  # protocol stays on that fallback before framing is probed again, so a
  # transient error or idle TCP close cannot permanently downgrade it.
  private LEGACY_PROBE_INTERVAL  = 5.seconds
  # Budget for collecting one round of PreVote/RequestVote replies.
  # send_rpc is bounded per peer (500ms connect + 1s read), and all peers are
  # contacted concurrently, so a reply round can legitimately take up to
  # CONNECT+READ (1.5s) worst case. The collection wait adds a small margin
  # over that (1.6s) and stays strictly below ELECTION_TIMEOUT_MIN (2s): an
  # election stuck waiting on already-timed-out RPCs must still return and
  # retry on a fresh timeout instead of freezing the election fiber.
  private VOTE_COLLECT_TIMEOUT_MS       = 1600
  # R-03 (#210) term-ratchet bound: a peer term may be adopted only if it is
  # within this far ahead of our own. Legit terms advance one per election
  # round; at the 2s minimum election timeout a cluster that suffers a
  # maximally pathological split-brain (a fresh term every timeout around
  # the clock) still needs ~23 days to accumulate a 1_000_000-term lead, so
  # a legitimate term cannot plausibly jump by more than this between
  # contacts — a node down for under a day sees at most ~43k new terms even
  # if every timeout everywhere forces an election every 2s. Terms beyond
  # the bound are implausible (forged, corrupt, or from a foreign cluster)
  # and are rejected *before* adoption/persistence, without R-01 auth.
  # Saturating election increments (§start_election) are the backstop for
  # a term already at the Int64 ceiling, so election can never raise.
  private MAX_TERM_ADOPTION_GAP = 1_000_000_i64

  # After a node takes a snapshot at index N, the Raft log is truncated to N
  # and all subsequent restarts load state from the snapshot file.  Entries
  # committed BEFORE the first snapshot (indices 1 … SNAPSHOT_INTERVAL-1)
  # are vulnerable: if every node in a quorum loses both its Raft log and its
  # data directory simultaneously (disk failure, volume wipe), those entries
  # are unrecoverable.
  #
  # Smaller values shrink the vulnerable window at the cost of more frequent
  # disk I/O during the snapshot (flush + checkpoint + file copy).
  # 256 is a good trade-off for development and small production clusters;
  # raise it (e.g. 2048) on high-throughput clusters where snapshot overhead
  # becomes significant.
  private SNAPSHOT_INTERVAL = 256

  enum Role
    Follower
    Candidate
    Leader
  end

  # Persistent state — saved atomically on every mutation.
  private struct PersistentState
    include JSON::Serializable

    property current_term : Int64
    property voted_for : String?
    property commit_index : Int64
    property last_applied : Int64

    def initialize(@current_term = 0_i64, @voted_for = nil, @commit_index = 0_i64, @last_applied = 0_i64); end
  end

  private struct ClusterConfig
    include JSON::Serializable

    property members : Array(LogEntry::Member)

    def initialize(@members = [] of LogEntry::Member); end
  end

  # Snapshot metadata — written alongside the snapshot DB file.
  struct SnapshotMetadata
    include JSON::Serializable

    getter last_included_index : Int64
    getter last_included_term : Int64
    getter generation : Int64?
    getter db_file : String?
    getter db_bytes : Int64?
    getter db_sha256 : String?
    getter members : Array(LogEntry::Member)?

    def initialize(@last_included_index : Int64, @last_included_term : Int64, @generation : Int64? = nil, @db_file : String? = nil, @db_bytes : Int64? = nil, @db_sha256 : String? = nil, @members : Array(LogEntry::Member)? = nil); end
  end

  # Immutable pointer to one fully written snapshot generation.
  private struct SnapshotPointer
    include JSON::Serializable

    getter generation : Int64
    getter last_included_index : Int64
    getter last_included_term : Int64
    getter db_file : String
    getter db_bytes : Int64
    getter db_sha256 : String

    def initialize(@generation : Int64, @last_included_index : Int64, @last_included_term : Int64, @db_file : String, @db_bytes : Int64, @db_sha256 : String); end
  end

  # One persistent framed connection to a peer, carrying sequential
  # AppendEntries RPCs. `mu` serializes the single in-flight request, so
  # request/response correlation needs no ids: a reply always belongs to
  # the request the lock holder just wrote. R-10 (#220): the pairing is
  # strict -- framed_rpc reads exactly one frame under the lock and raises
  # (dropping the connection) if a second reply frame is already queued,
  # and each call site asserts the reply's type via expect_reply_type, so
  # premature/extra/wrong-shaped frames cannot be applied to a later
  # request. `legacy` is set once this connection falls back to one-shot
  # line mode (see send_append_entries).
  class PeerConnection
    getter sock : TCPSocket
    getter mu : Mutex
    property legacy : Bool

    def initialize(@sock : TCPSocket, @legacy : Bool = false)
      @mu = Mutex.new
    end
  end

  class RaftNode
    # Parse a `id=host:port` peer spec, raising ArgumentError naming the
    # offending spec when the separator or either part is missing.
    def self.parse_peer_spec(spec : String) : Tuple(String, String)
      parts = spec.split("=", 2)
      if parts.size != 2
        raise ArgumentError.new("invalid peer spec '#{spec}': expected format id=host:port")
      end
      id = parts[0].strip
      addr = parts[1].strip
      if id.empty? || addr.empty?
        raise ArgumentError.new("invalid peer spec '#{spec}': expected format id=host:port")
      end
      idx = addr.rindex(':')
      if idx.nil? || idx == 0 || idx == addr.size - 1
        raise ArgumentError.new("invalid peer spec '#{spec}': expected format id=host:port")
      end
      {id, addr}
    end

    # Same bounded-read contract as the client plane: buffers at most
    # limit+2 bytes, raises LineTooLong past the cap, and returns a line
    # without its trailing newline (and CR) otherwise.
    private def read_bounded_line(io : IO, limit : Int32, deadline : Time::Instant? = nil) : String?
      buffer = IO::Memory.new
      saw_any = false
      loop do
        # R-07 (#217): when a deadline is supplied (server-side legacy
        # path), slow byte-by-byte progress cannot extend past it.
        raise "connection total timeout exceeded" if deadline && connection_expired?(deadline)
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

    getter node_id : String

    # Public state accessors take @mu: connection and election fibers
    # mutate role/term/commit/applied state under it, and a bare ivar read
    # can observe a torn pair (e.g. new term with old role).
    def role : Role
      @mu.synchronize { @role }
    end

    def current_term : Int64
      @mu.synchronize { @current_term }
    end

    def leader_id : String?
      @mu.synchronize { @leader_id }
    end

    def commit_index : Int64
      @mu.synchronize { @commit_index }
    end

    def last_applied : Int64
      @mu.synchronize { @last_applied }
    end

    def last_heartbeat : Time::Instant
      @mu.synchronize { @last_heartbeat }
    end

    @peers : Hash(String, String)         # node_id => raft_addr
    @client_peers : Hash(String, String)  # node_id => client_addr
    # The addresses this node announces for itself in membership metadata.
    # @listen_addr may be a wildcard bind (0.0.0.0 / [::]) and the self client
    # entry in @client_peers is usually absent (--peer/--client-peer only
    # describe other nodes), so emitting those raw values in snapshots or
    # raft_config.json poisons followers with an unroutable leader (#254).
    # Explicit advertise_* arguments are authoritative; otherwise a valid
    # non-wildcard bind / learned self member supplies the address.
    @explicit_self_raft_addr : String?
    @explicit_self_client_addr : String?
    @self_raft_addr : String
    @self_client_addr : String
    @cipher : Cipher?
    # Cipher ownership for #stop's key zeroing (R-12 / #231): true only
    # when this node created its Cipher from the environment. An
    # externally injected Cipher is forked per node (see #initialize)
    # and closing the fork on stop is this node's business -- but #stop
    # must never close a Cipher that another owner still holds (e.g. a
    # spec's shared instance handed to nodes that outlive a sibling).
    @owns_cipher : Bool = false
    @last_heartbeat : Time::Instant
    @election_start_not_before : Time::Instant
    @tcp_server : TCPServer?
    @pending_config_change : Bool
    @joining : Bool
    # True for a --join node that has not yet received any cluster
    # configuration (its @peers is still empty). Kept separate from
    # @joining, which finish_joining clears as soon as the admission RPC
    # returns -- possibly before this node has installed a snapshot or
    # applied the add_node entry that carries its peer list.
    @awaiting_config : Bool
    @snapshot_last_index : Int64
    @snapshot_path : String?
    @snapshot_generation : Int64
    # Follower in-progress chunked snapshot transfer state (protected by @mu).
    # @xfer_leader_id is nil when no transfer is active; while one is active
    # it, @xfer_term (the leader's term), @xfer_index and @xfer_inc_term
    # (last_included_index/-term) identify the only transfer whose chunks
    # will be accepted. @xfer_mu serializes whole chunk handling (validation
    # through write and final apply) so concurrent chunks from two leaders
    # cannot interleave writes to the shared .transfer file; it is always
    # acquired before @mu, never the other way round.
    @xfer_index : Int64
    @xfer_inc_term : Int64
    @xfer_leader_id : String?
    @xfer_term : Int64
    @xfer_offset : Int64
    @transfer_tmp_path : String?
    @xfer_mu : Mutex
    @snapshot_mu : Mutex
    @apply_gate_mu : Mutex
    @apply_gate_busy : Bool
    @apply_gate_owner : Fiber?
    # Set to true when the apply fiber must wipe the SQL DB and replay from
    # scratch. Set under @mu when a log truncation puts @last_applied above
    # the new log end (spurious leader entries that were never truly committed).
    @apply_reset : Bool
    # Set of peer IDs that currently have a replicate_to fiber in flight.
    @replicating    : Set(String)
    @replicating_mu : Mutex
    # Fibers blocked in wait_applied, each with its own buffered (cap 1)
    # channel, signalled when @last_applied reaches their target. Guarded
    # by @applied_waiters_mu, always acquired before @mu (the same order
    # notify_applied_progress uses), so a waiter can check the applied
    # condition and register atomically against a concurrent advance:
    # no wakeup can slip between the check and the registration.
    @applied_waiters    : Array(Tuple(Int64, Channel(Nil)))
    @applied_waiters_mu : Mutex
    # Set by stop (under @applied_waiters_mu) so parked waiters wake and
    # return false instead of blocking until their deadline on a node
    # whose apply loop will never signal again.
    @applied_stopped : Bool
    # Persistent framed connections for the AppendEntries hot path, keyed by
    # peer address. One RPC in flight per connection (guarded by the
    # connection's own mutex); replicate_to already serializes per peer via
    # @replicating, so the lock is uncontended in practice.
    @peer_conns : Hash(String, PeerConnection)
    @peer_conns_mu : Mutex
    @resolved_peer_ips : Hash(String, String)
    @resolved_peer_ips_mu : Mutex
    # Per-host throttle for background DNS refreshes after a cached peer IP
    # fails to connect (a restarted container can come back with a new IP).
    @peer_resolve_retry_at : Hash(String, Time::Instant)
    # Accepted sockets, closed by stop() so a restarted node (same process
    # or not) cannot keep answering on a zombie connection from its
    # previous incarnation: peer senders see EOF and reconnect.
    @accepted_socks : Set(TCPSocket)
    @accepted_mu : Mutex
    # R-07 (#217): number of accepted sockets currently being handled,
    # guarded by @accepted_mu alongside @accepted_socks. Incremented by
    # the accept loop before spawning (excess sockets are closed instead
    # of tracked), decremented by handle_connection's ensure block.
    @active_connections : Int32
    # R-07 (#217): total per-connection lifetime bound (see
    # CONNECTION_TOTAL_TIMEOUT). Settable so specs can inject a short
    # deadline; production nodes keep the default.
    property connection_total_timeout : Time::Span
    # Addresses that failed a framed attempt and answered legacy line RPCs
    # (old builds, test fakes): stay on per-RPC legacy until the recorded
    # probe-after instant instead of paying a probe timeout every heartbeat.
    @legacy_peers : Hash(String, Time::Instant)

    # peers:        Array of "node_id=host:raft_port"
    # client_peers: Hash of node_id => "host:client_port" (for write forwarding)
    # joining:      When true, suppress elections until finish_joining is called.
    # previous_replication_key: explicit previous (rotating-out) hex key
    #   for decrypt fallback (R-12 / #231); empty string is an error, nil
    #   (the default) reads TPDB_REPLICATION_KEY_PREVIOUS from the
    #   environment. Ignored when an explicit `cipher:` is passed (the
    #   Cipher already carries whatever previous key it was built with)
    #   and when no current key is configured (plaintext has nothing to
    #   rotate).
    def initialize(
      @node_id : String,
      @listen_addr : String,
      peers : Array(String),
      client_peers : Hash(String, String) = Hash(String, String).new,
      @sql_db : SQL::Database = SQL::Database.new,
      data_dir : String? = nil,
      joining : Bool = false,
      cipher : Cipher? = nil,
      connection_total_timeout : Time::Span = CONNECTION_TOTAL_TIMEOUT,
      previous_replication_key : String? = nil,
      previous_replication_key_set : Bool = false,
      advertise_raft_addr : String? = nil,
      advertise_client_addr : String? = nil
    )
      # An injected Cipher is forked per node (Cipher#fork): the node gets
      # its own salt/sequence/replay windows over the same keys. Sharing
      # one Cipher object across nodes collapses every sender into ONE
      # (salt, direction) replay window on that shared receiver, so a
      # reply encrypted by node A is rejected as a replay by node B once
      # B has seen any frame from A's salt -- and the first node's #stop
      # (close) would zero keys the others still need. Forking makes the
      # injected form behave exactly like the env form, where every
      # process builds its own Cipher. The caller keeps ownership of the
      # injected instance (#stop closes only the fork -- see @owns_cipher).
      @owns_cipher = cipher.nil?
      @cipher = if c = cipher
        c.fork
      elsif key = ENV["TPDB_REPLICATION_KEY"]?
        if key.empty?
          # R-02 (issue #209): an empty key must not silently mean plaintext.
          # Previously this crashed the old (pre-R-13) build and was relaxed
          # to a silent plaintext fallback; now it is a clear error. The
          # standalone server accepts an empty key only behind its explicit
          # --insecure-raft opt-in, which unsets the variable before
          # constructing the node. Loopback-only embedded use should unset
          # the variable instead of setting it empty.
          raise ArgumentError.new(
            "TPDB_REPLICATION_KEY is set but empty; unset it to run plaintext " \
            "or set a 64-char hex key"
          )
        end
        # Rotation (R-12 / #231): resolve the previous key the same way
        # the current key is resolved -- explicit argument (with the
        # _set flag distinguishing "explicitly none" from "not given")
        # wins, otherwise TPDB_REPLICATION_KEY_PREVIOUS from the
        # environment. Unset/none means no fallback; empty is an error
        # (mirrors the current key: a set-but-empty variable must not
        # silently mean "no previous key" during a rotation).
        previous_hex = if previous_replication_key_set
                         previous_replication_key
                       else
                         ENV[Cipher::PREVIOUS_KEY_ENV]?
                       end
        if !previous_hex.nil? && previous_hex.empty?
          raise ArgumentError.new(
            "#{Cipher::PREVIOUS_KEY_ENV} is set but empty; unset it to run " \
            "without key rotation or set a 64-char hex key"
          )
        end
        Cipher.from_hex(key, previous_hex: previous_hex)
      end
      @peers = parse_peers(peers)
      @client_peers = client_peers.dup
      # Validate explicit advertise addresses before they can be persisted in
      # membership metadata: a wildcard or malformed address would leave every
      # follower unable to reach this node (same invariants as the join RPC
      # validation in trashpandadb.cr).
      if advertise_raft_addr
        validate_announce_addr!("advertise_raft_addr", advertise_raft_addr)
      end
      if advertise_client_addr
        validate_announce_addr!("advertise_client_addr", advertise_client_addr)
      end
      @explicit_self_raft_addr = advertise_raft_addr
      @explicit_self_client_addr = advertise_client_addr
      # Backward-compatible fallbacks for callers that pass loopback/embedded
      # addresses with no explicit advertise arguments: a non-wildcard listen
      # address is already dialable, while a wildcard listen must stay as-is
      # only until a valid self member / explicit advertise is learned.
      known_client = @client_peers[@node_id]?
      @self_raft_addr = advertise_raft_addr || @listen_addr
      @self_client_addr = advertise_client_addr ||
                          (known_client && valid_announce_addr?(known_client) ? known_client : "")
      @data_dir = data_dir
      @role = Role::Follower
      @current_term = 0_i64
      @voted_for = nil
      @leader_id = nil
      @joining = joining
      @awaiting_config = joining && @peers.empty?
      @pending_config_change = false

      @log = RaftLog.new(data_dir)
      @commit_index = 0_i64
      @last_applied = 0_i64

      @next_index  = Hash(String, Int64).new
      @match_index = Hash(String, Int64).new
      # Per-peer consecutive-rejection step for the hintless fallback in
      # replicate_to (issue #101): doubles on each rejection without a
      # usable conflict hint, reset on success or when next_index moves
      # for another reason. Keyed by peer so one lagging follower does
      # not widen another's step.
      @reject_step = Hash(String, Int64).new
      @peer_compacted_base = Hash(String, Tuple(Int64, Int64)).new

      @pending    = Hash(Int64, Tuple(Int64, Channel(SQL::ExecuteResult | Exception))).new
      @pending_mu = Mutex.new

      @pending_config    = Hash(Int64, Tuple(Channel(Exception?), String, String, String)).new
      @pending_config_mu = Mutex.new

      @last_heartbeat = Time.instant
      # If we start with peers, give a 1-second grace before holding elections.
      # This lets the leader's heartbeats reach us before our timer fires, so a
      # freshly restarted node with an empty log can't force the leader to step
      # down. With no peers we're bootstrapping a fresh cluster — no delay needed.
      @election_start_not_before = peers.empty? ? Time.instant : Time.instant + 1.second
      @tcp_server = nil

      @mu = Mutex.new
      @stop_channel  = Channel(Nil).new
      @apply_channel = Channel(Nil).new(64)

      @state_path = data_dir ? File.join(data_dir.not_nil!, "raft_state.json") : nil
      @snapshot_path = data_dir ? File.join(data_dir.not_nil!, "raft_snapshot.db") : nil
      @snapshot_last_index = 0_i64
      @snapshot_generation = 0_i64
      @xfer_index = 0_i64
      @xfer_inc_term = 0_i64
      @xfer_leader_id = nil
      @xfer_term = 0_i64
      @xfer_offset = 0_i64
      @xfer_mu = Mutex.new
      @transfer_tmp_path = nil.as(String?)
      @snapshot_mu = Mutex.new
      @apply_gate_mu = Mutex.new
      @apply_gate_busy = false
      @apply_gate_owner = nil
      # A leftover .transfer is never resumed (in-memory state starts empty),
      # so remove it rather than leaving it to be mistaken for a live one.
      # S-08 (#246): transfer files are now random tempfiles next to the
      # snapshot (see new_transfer_tmp_path), so sweep any stale
      # assemblages this node left behind instead of one predictable name.
      cleanup_stale_transfer_files if @snapshot_path
      @apply_reset = false
      @replicating    = Set(String).new
      @replicating_mu = Mutex.new
      @applied_waiters    = [] of Tuple(Int64, Channel(Nil))
      @applied_waiters_mu = Mutex.new
      @applied_stopped    = false
      @peer_conns = Hash(String, PeerConnection).new
      @peer_conns_mu = Mutex.new
      @resolved_peer_ips = Hash(String, String).new
      @resolved_peer_ips_mu = Mutex.new
      @peer_resolve_retry_at = Hash(String, Time::Instant).new
      @accepted_socks = Set(TCPSocket).new
      @accepted_mu = Mutex.new
      @active_connections = 0
      @connection_total_timeout = connection_total_timeout
      @legacy_peers = Hash(String, Time::Instant).new
      load_persistent_state
      load_persistent_config
      persisted_commit_index = @commit_index
      snapshot_applied = apply_snapshot_if_present
      if !valid_announce_addr?(@self_raft_addr)
        raise ArgumentError.new(
          "listen address #{@listen_addr.inspect} cannot be announced as the self raft address " \
          "(wildcard or invalid host:port); pass advertise_raft_addr or bind a routable address"
        )
      end
      if @log.base_index > 0 && !snapshot_applied
        raise RaftLog::CorruptError.new("cannot start: Raft log is compacted to index #{@log.base_index} but no valid snapshot is available")
      end
      if persisted_commit_index > Math.max(Math.max(@commit_index, @snapshot_last_index), @log.last_index)
        raise RaftLog::CorruptError.new("cannot start: persisted commit_index #{persisted_commit_index} exceeds durable log/snapshot coverage #{Math.max(@log.last_index, @snapshot_last_index)}")
      end
      unless snapshot_applied
        # Recreate pager from scratch regardless of log truncation.
        # When the pager has stale state from a crash, replay_committed
        # re-applies entries whose keys may already exist — the btree
        # does NOT enforce key uniqueness at the storage layer, and
        # bt.search() can miss stale entries, allowing duplicate rows.
        # Recreating the pager and replaying from base_index guarantees
        # clean state and no duplicates.
        @sql_db.recreate_pager!
        @last_applied = @log.base_index
        @commit_index = {@commit_index, @log.last_index}.min
      end
      replay_committed
      resolve_configured_peers
    end

    # Resolve every configured hostname peer in the background (C-01
    # residual): each lookup runs in its own spawned fiber via
    # resolve_peer_async, so a dead peer's hostname can never block node
    # construction, membership changes, or -- previously -- the inline
    # resolution this method used to perform synchronously. Peers with a
    # cached IP are skipped (resolve_peer_async is a no-op for numeric
    # hosts, and dial_peer only kicks it for uncached ones).
    private def resolve_configured_peers(addrs : Array(String)? = nil) : Nil
      addrs ||= @mu.synchronize { @peers.values }
      addrs.each do |addr|
        host, port_text = split_addr(addr)
        next if numeric_host?(host)
        next if @resolved_peer_ips_mu.synchronize { @resolved_peer_ips.has_key?(host) }
        begin
          infos = Socket::Addrinfo.resolve(host, port_text, type: Socket::Type::STREAM, protocol: Socket::Protocol::TCP)
          info = infos.find { |i| !i.ip_address.address.includes?(':') } || infos.first?
          if info
            @resolved_peer_ips_mu.synchronize { @resolved_peer_ips[host] = info.ip_address.address }
          end
        rescue
        end
      end
    end

    # ── Public API ────────────────────────────────────────────────────────────

    def log_last_index : Int64
      @log.last_index
    end

    def log_base_index : Int64
      @log.base_index
    end

    def snapshot_last_index : Int64
      @mu.synchronize { @snapshot_last_index }
    end

    def log_term_at(index : Int64) : Int64
      @log.term_at(index)
    end

    def has_snapshot_file : Bool
      p = @snapshot_path
      p ? File.exists?(p) : false
    end

    # Returns peer replication state: peer_id => {next_index, match_index}.
    def peer_replication : Hash(String, NamedTuple(next: Int64, match: Int64))
      result = Hash(String, NamedTuple(next: Int64, match: Int64)).new
      @mu.synchronize do
        @peers.each_key do |id|
          result[id] = {
            next:  @next_index[id]? || 0_i64,
            match: @match_index[id]? || 0_i64,
          }
        end
      end
      result
    end

    def start : Nil
      spawn_server
      spawn_apply_loop
      spawn_election_timeout
    end

    def stop : Nil
      # Take @xfer_mu so no in-flight chunk write can recreate the file after
      # the delete; a handler blocked on it then owns a clean slate.
      @xfer_mu.synchronize { delete_transfer_file_locked }
      @stop_channel.close rescue nil
      @tcp_server.try &.close rescue nil
      close_peer_connections
      close_accepted_sockets
      @log.close
      @mu.synchronize { fail_all_pending_locked("node stopped") }
      # Release read-index waiters: no apply loop will ever signal them.
      # Setting @applied_stopped under @applied_waiters_mu (the same mutex
      # wait_applied holds while checking/registering) means a waiter
      # either registered before this and gets woken here, or registers
      # after and sees the flag and returns immediately. Waiters wake,
      # re-check under @mu, and return false.
      @applied_waiters_mu.synchronize do
        @applied_stopped = true
        @applied_waiters.each { |_, ch| ch.send(nil) rescue nil }
        @applied_waiters.clear
      end
      # R-12 (#231): zero the cipher's key copies on the stop path --
      # only when this node owns the Cipher (created it from the env, or
      # forked it from an injected instance in #initialize; either way
      # @cipher is this node's private copy). The node is stopped: its
      # accept loop only just closed above and any in-flight handler
      # fiber will fail its next encrypt/decrypt (raise/nil) and drop
      # the connection rather than use a zeroed key. Best-effort only --
      # the env copy and any heap survivors are the operator's/GC's
      # business (see Cipher class docs).
      @cipher.try(&.close) if @owns_cipher
    end

    # Submit a write command. Blocks until committed (or raises if not leader).
    def propose(sql : String, args : Array(SQL::Value) = [] of SQL::Value, deadline_ms : Int32 = PROPOSE_TIMEOUT_MS) : SQL::ExecuteResult
      raise DB::Error.new("empty SQL statements cannot be proposed") if sql.strip.empty?
      if TRANSACTION_CONTROL_RE =~ sql
        raise DB::Error.new("transaction control statements are not supported through Raft replication")
      end
      inlined = inline_args(sql, args)
      reply_ch = Channel(SQL::ExecuteResult | Exception).new(1)
      entry_index = 0_i64
      @mu.synchronize do
        raise DB::Error.new("not the leader (leader=#{@leader_id})") unless @role == Role::Leader
        entry = @log.append(@current_term, inlined)
        entry_index = entry.index
        @pending_mu.synchronize { @pending[entry.index] = {entry.term, reply_ch} }
      end

      replicate_to_all

      result = receive_pending(reply_ch, entry_index, deadline_ms)
      raise result if result.is_a?(Exception)
      result.as(SQL::ExecuteResult)
    end

    # Bounded wait for a pending proposal's reply (issue #93). On timeout
    # the @pending registration is removed so a later commit/step-down
    # cannot send on the abandoned channel later; if removal loses the
    # race to a sender that deleted the entry first, honour that reply
    # instead of reporting a spurious timeout. The late commit itself
    # is unaffected -- only this caller stops waiting.
    private def receive_pending(reply_ch : Channel(SQL::ExecuteResult | Exception), entry_index : Int64, deadline_ms : Int32) : SQL::ExecuteResult | Exception
      result = select
               when value = reply_ch.receive
                 value
               when timeout(deadline_ms.milliseconds)
                 nil
               end
      return result if result
      removed = @pending_mu.synchronize { @pending.delete(entry_index) }
      return DB::Error.new("propose timed out after #{deadline_ms}ms awaiting commit of index #{entry_index}") if removed
      # A sender deleted and is about to send on the buffered channel.
      reply_ch.receive
    end

    private def receive_pending_config(reply_ch : Channel(Exception?), entry_index : Int64, deadline_ms : Int32) : Exception?
      received = false
      result : Exception? = nil
      select
      when value = reply_ch.receive
        received = true
        result = value
      when timeout(deadline_ms.milliseconds)
      end
      return result if received
      removed = @pending_config_mu.synchronize { @pending_config.delete(entry_index) }
      if removed
        @mu.synchronize do
          rollback_pending_config_locked([removed])
          # The add_node entry is still in the log and could commit and
          # re-admit the rolled-back peer if quorum returns later. Append a
          # config entry matching the rolled-back membership so committing
          # the abandoned entry cannot change the final cluster config.
          if @role == Role::Leader && @log.term_at(entry_index) == @current_term
            @log.append_config(@current_term, current_members_locked)
          end
        end
        return DB::Error.new("membership change timed out after #{deadline_ms}ms awaiting commit of index #{entry_index}")
      end
      # A sender deleted and is about to send on the buffered channel.
      reply_ch.receive
    end

    private def config_path : String?
    dir = @data_dir
    dir ? File.join(dir, "raft_config.json") : nil
  end
  # (helpers below are called with @mu held where names end in _locked)

  private def current_members_locked : Array(LogEntry::Member)
    members = [] of LogEntry::Member
    members << LogEntry::Member.new(@node_id, @self_raft_addr, @self_client_addr)
    @peers.each do |id, raft_addr|
      members << LogEntry::Member.new(id, raft_addr, @client_peers[id]? || "")
    end
    members
  end

  # A self entry in config/snapshot metadata carries the addresses this node
  # announced when it joined. A joining node (which never sees its own
  # --peer/--client-peer flags) learns those routable addresses here; an
  # explicit advertise_* argument always wins, and an invalid entry can never
  # overwrite an explicit or already-known-good self address (#254).
  private def adopt_self_member_locked(member : LogEntry::Member) : Nil
    if @explicit_self_raft_addr.nil? && valid_announce_addr?(member.raft_addr)
      @self_raft_addr = member.raft_addr
    end
    if @explicit_self_client_addr.nil? && valid_announce_addr?(member.client_addr)
      @self_client_addr = member.client_addr
    end
  end

  # Resolves one member entry against the current local addresses. Metadata is
  # validated like a join announcement: raft_addr must be a routable HOST:PORT,
  # and client_addr must be routable when present (empty stays allowed for
  # embedded/raft-only nodes with no client API, preserving existing behavior).
  # When metadata is missing/wildcard/malformed for a member we already know
  # under a good address (explicit CLI peers/client_peers, previously applied
  # config), that known-good address is preserved -- this is also the v0.9.0
  # poisoned-config upgrade path. Returns nil only when no good address exists
  # anywhere for a non-self member, so callers can reject/skip it rather than
  # storing an unroutable member (#254).
  private def resolve_member_locked(member : LogEntry::Member) : LogEntry::Member?
    id = member.node_id
    raft = if valid_announce_addr?(member.raft_addr)
             member.raft_addr
           elsif id == @node_id && valid_announce_addr?(@self_raft_addr)
             @self_raft_addr
           else
             known = @peers[id]?
             known && valid_announce_addr?(known) ? known : nil
           end
    return nil unless raft
    client = if valid_announce_addr?(member.client_addr)
               member.client_addr
             elsif id == @node_id && valid_announce_addr?(@self_client_addr)
               @self_client_addr
             else
               known = @client_peers[id]?
               if known && valid_announce_addr?(known)
                 known
               elsif member.client_addr.empty?
                 "" # no client plane in embedded/raft-only members
               else
                 nil # wildcard/malformed client with no known-good replacement
               end
             end
    return nil unless client
    LogEntry::Member.new(id, raft, client)
  end

  # Sanitizes a full membership list before it replaces @peers/@client_peers.
  # reject_unresolvable is used for network InstallSnapshot: a snapshot with a
  # non-self member that has no valid address anywhere is rejected outright.
  # Invalid non-self entries resolve to a known-good @peers/@client_peers
  # address when available and are otherwise dropped, so members absent from
  # the supplied list stay removed even when it came from a v0.9.0 poisoned
  # config/snapshot.
  private def sanitize_members_locked(
    members : Array(LogEntry::Member),
    reject_unresolvable : Bool = false,
    adopt_self : Bool = true
  ) : Array(LogEntry::Member)?
    sanitized = [] of LogEntry::Member
    members.each do |member|
      id = member.node_id
      if id == @node_id
        if adopt_self
          adopt_self_member_locked(member)
          sanitized << LogEntry::Member.new(id, @self_raft_addr, @self_client_addr)
        else
          raft = valid_announce_addr?(member.raft_addr) ? member.raft_addr : @self_raft_addr
          client = valid_announce_addr?(member.client_addr) || member.client_addr.empty? ? member.client_addr : @self_client_addr
          sanitized << LogEntry::Member.new(id, raft, client)
        end
        next
      end
      resolved = resolve_member_locked(member)
      if resolved
        sanitized << resolved
      else
        return nil if reject_unresolvable
        # Unrecoverable invalid non-self entry: drop it rather than storing an
        # unroutable member. Preserve any other valid/known-good members.
      end
    end
    sanitized
  end

  # Returns false only when reject_unresolvable is set and the list contained a
  # non-self member with no valid address anywhere. On success @peers and
  # @client_peers exactly reflect the sanitized membership (members absent from
  # a valid new config are removed).
  private def install_config_locked(
    members : Array(LogEntry::Member),
    persist : Bool = true,
    reject_unresolvable : Bool = false
  ) : Bool
    sanitized = sanitize_members_locked(members,
      reject_unresolvable: reject_unresolvable)
    return false unless sanitized
    @peers.clear
    @client_peers.clear
    @awaiting_config = false
    sanitized.each do |member|
      next if member.node_id == @node_id
      @peers[member.node_id] = member.raft_addr
      @client_peers[member.node_id] = member.client_addr
      @next_index[member.node_id] ||= @log.last_index + 1
      @match_index[member.node_id] ||= 0_i64
    end
    if @self_client_addr.empty?
      @client_peers.delete(@node_id)
    else
      @client_peers[@node_id] = @self_client_addr
    end
    save_persistent_config if persist
    current_addrs = @peers.values
    spawn { resolve_configured_peers(current_addrs) }
    true
  end

  private def save_persistent_config : Nil
    path = config_path || return
    config = ClusterConfig.new(current_members_locked)
    write_json_atomic(path, config.to_json)
  rescue ex
    STDERR.puts "[#{@node_id}] FATAL: could not persist Raft config: #{ex.class}: #{ex.message}"
    raise ex
  end

  private def load_persistent_config : Nil
    path = config_path || return
    return unless File.exists?(path)
    config = ClusterConfig.from_json(File.read(path))
    members = config.members
    return if members.empty?
    install_config_locked(members, persist: false)
  rescue ex
    raise RaftLog::CorruptError.new("cannot load persistent Raft config from #{path}: #{ex.message || ex.class.name}")
  end

  # Roll back a pre-committed peer admission after its config change failed
    # (timeout, step-down, truncation). The peer was added to @peers eagerly so
    # replication could start; leaving it would keep it a permanent member and
    # wedge election/commit majorities. Only removes the peer if it still has
    # exactly the addresses the failed change installed, and the flag is cleared
    # unconditionally so a failed change never blocks later membership changes.
    # MUST be called under @mu with the failed pending_config entries in hand.
    private def rollback_pending_config_locked(failed : Array(Tuple(Channel(Exception?), String, String, String)))
      failed.each do |_, peer_id, peer_raft_addr, peer_client_addr|
        if @node_id != peer_id && @peers[peer_id]? == peer_raft_addr && @client_peers[peer_id]? == peer_client_addr
          @peers.delete(peer_id)
          @client_peers.delete(peer_id)
          @next_index.delete(peer_id)
          @match_index.delete(peer_id)
        end
      end
      @pending_config_change = false unless failed.empty?
      close_peer_connections_for(failed.map { |_, _, peer_raft_addr, _| peer_raft_addr })
    end

    private def close_peer_connections_for(addrs : Array(String))
      return if addrs.empty?
      conns = @peer_conns_mu.synchronize do
        addrs.compact_map { |addr| @peer_conns.delete(addr) }
      end
      conns.each { |c| c.sock.close rescue nil }
    end

    # Request that a new node be added to the cluster. Blocks until committed.
    # Raises if not leader, already a member, or a config change is in progress.
    def propose_add_node(new_node_id : String, new_raft_addr : String, new_client_addr : String, deadline_ms : Int32 = PROPOSE_TIMEOUT_MS) : Nil
      # Defense in depth (#254): never replicate a membership entry carrying a
      # wildcard/malformed address that would poison every follower's routing.
      validate_announce_addr!("raft_addr", new_raft_addr)
      validate_announce_addr!("client_addr", new_client_addr)
      reply_ch = Channel(Exception?).new(1)
      entry_index = 0_i64

      @mu.synchronize do
        raise DB::Error.new("not the leader (leader=#{@leader_id})") unless @role == Role::Leader
        if new_node_id == @node_id || @peers.has_key?(new_node_id)
          raise DB::Error.new("'#{new_node_id}' is already a cluster member")
        end
        raise DB::Error.new("membership change in progress, retry in a moment") if @pending_config_change

        members = current_members_locked
        members << LogEntry::Member.new(new_node_id, new_raft_addr, new_client_addr)
        entry = @log.append_add_node(@current_term, new_node_id, new_raft_addr, new_client_addr, members)
        @pending_config_change = true

        @peers[new_node_id] = new_raft_addr
        @client_peers[new_node_id] = new_client_addr
        @next_index[new_node_id]  = 1_i64
        @match_index[new_node_id] = 0_i64

        entry_index = entry.index
        @pending_config_mu.synchronize { @pending_config[entry.index] = {reply_ch, new_node_id, new_raft_addr, new_client_addr} }
      end

      replicate_to_all

      if ex = receive_pending_config(reply_ch, entry_index, deadline_ms)
        raise ex
      end
    end

    def joining? : Bool
      @mu.synchronize { @joining }
    end

    # Called after a successful join to re-enable elections. A node that
    # has not yet received a peer configuration keeps elections suppressed
    # via @awaiting_config until the snapshot or add_node entry arrives.
    def finish_joining : Nil
      @mu.synchronize { @joining = false }
    end

    # Execute a linearisable read (Raft §8 read-index protocol).
    #
    # Steps:
    #  1. Record read_index = commit_index under @mu.
    #  2. Send an empty AppendEntries heartbeat to all peers and wait for a
    #     majority ack (confirms we still hold the leadership lease).
    #     Single-node clusters skip this step.
    #  3. Wait for last_applied >= read_index.
    #  4. Execute the query.
    def query(sql : String, args : Array(SQL::Value) = [] of SQL::Value) : SQL::QueryResult
      read_index, term, single_node = @mu.synchronize do
        raise DB::Error.new("not the leader (leader=#{@leader_id})") unless @role == Role::Leader
        {@commit_index, @current_term, @peers.empty?}
      end

      unless single_node
        raise DB::Error.new("not the leader: could not confirm quorum") unless send_read_heartbeat(term)
        @mu.synchronize do
          raise DB::Error.new("not the leader (leader=#{@leader_id})") unless @role == Role::Leader && @current_term == term
        end
      end

      raise DB::Error.new("read-index wait timed out") unless wait_applied(read_index)

      unless read_only_sql?(sql)
        raise DB::Error.new("query action requires a read-only statement")
      end
      result = @sql_db.execute(sql, args)
      result.as(SQL::QueryResult)
    end

    private def read_only_sql?(sql : String) : Bool
      stmt = SQL::Parser.new(SQL::Lexer.new(sql).tokenize).parse
      case stmt
      when SQL::AST::Select, SQL::AST::CompoundSelect, SQL::AST::WithSelect, SQL::AST::Explain
        true
      when SQL::AST::With
        stmt.stmt.is_a?(SQL::AST::Select) || stmt.stmt.is_a?(SQL::AST::CompoundSelect) || stmt.stmt.is_a?(SQL::AST::WithSelect)
      when SQL::AST::Pragma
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

    # Returns the client address for write forwarding, or nil if unknown or
    # if it would point back at this node (which must never forward to itself).
    def client_addr_for(id : String) : String?
      return nil if id == @node_id
      addr = @mu.synchronize { @client_peers[id]? }
      addr.nil? || addr.empty? ? nil : addr
    end

    # Returns current cluster members: node_id => {raft, client}.
    def members : Hash(String, NamedTuple(raft: String, client: String))
      result = Hash(String, NamedTuple(raft: String, client: String)).new
      @mu.synchronize do
        @peers.each do |id, raft|
          result[id] = {raft: raft, client: @client_peers[id]? || ""}
        end
      end
      result
    end

    # ── TCP server ────────────────────────────────────────────────────────────

    private def spawn_server
      host, port = split_addr(@listen_addr)
      server = TCPServer.new(host, port.to_i)
      @tcp_server = server
      spawn do
        loop do
          # A transient accept failure (for example EMFILE under a connect
          # burst) must not kill the RPC server: the node would keep
          # ticking on election timers but stop answering votes and
          # AppendEntries forever, with nothing in the log saying why.
          # Log it like a connection error, back off briefly so a
          # persistent failure does not spin, and keep accepting. The
          # only deliberate exit is stop(), which closes @stop_channel
          # and then the listening socket; accept? then returns nil (or
          # raises a closed-socket error racing that close), and both
          # are checked against @stop_channel before deciding.
          sock = server.accept?
          break unless sock
          if @stop_channel.closed?
            sock.close rescue nil
            break
          end
          # R-07 (#217): cap concurrent accepted connections (mirrors the
          # client plane's MAX_CLIENT_HANDLERS pattern). Excess sockets
          # are closed immediately without spawning a handler fiber or
          # tracking them; legitimate peers reconnect on their next RPC.
          admitted = @accepted_mu.synchronize do
            if @active_connections < MAX_RAFT_CONNECTIONS
              @active_connections += 1
              @accepted_socks.add(sock)
              true
            else
              false
            end
          end
          unless admitted
            sock.close rescue nil
            next
          end
          spawn handle_connection(sock)
        rescue ex
          break if @stop_channel.closed?
          log_connection_error(nil, "accept", ex)
          sleep 50.milliseconds
        end
      end
    end

    # Destination for connection error logs; the raw socket is the supported
    # seam for specs (and embedders) to capture what a dropped connection
    # reported. Production code leaves this at STDERR, matching the other
    # operational logs in this file.
    getter log_io : IO = STDERR

    def log_io=(@log_io : IO)
    end

    # Currently admitted accepted connections. Exposed for specs (and
    # operators diagnosing the R-07 cap) to observe the counter the
    # accept loop enforces.
    def active_connection_count : Int32
      @accepted_mu.synchronize { @active_connections }
    end

    # R-07 (#217): true once `deadline` (accept instant +
    # connection_total_timeout) has passed. Checked between chunk reads,
    # between frames, and while accumulating a legacy line, so a peer
    # dripping bytes slowly cannot extend its connection past the total
    # budget the way the per-read idle timeout alone allowed.
    private def connection_expired?(deadline : Time::Instant) : Bool
      Time.instant >= deadline
    end

    private def connection_deadline : Time::Instant
      Time.instant + @connection_total_timeout
    end

    # One accepted connection. Its first byte selects the protocol: 0x00
    # starts a length-prefixed frame on a persistent connection (loop until
    # the peer hangs up); anything else is a legacy line request, answered
    # once and closed exactly as before this pass. Reading the discriminator
    # byte-wise routes around BufferedIO's byte buffer: `gets` after a raw
    # `read` there would lose buffered bytes, so framed mode never mixes
    # the two, and the legacy path keeps its original single `gets`.
    private def handle_connection(sock : TCPSocket)
      peer_addr : Socket::Address? = nil
      # R-07 (#217): absolute deadline for this connection, stamped at
      # handler start (immediately after accept). Every read loop below
      # checks it so slow progress cannot extend the connection's life.
      deadline = connection_deadline
      begin
        peer_addr = sock.remote_address rescue nil
        sock.write_timeout = RAFT_REPLY_WRITE_TIMEOUT_MS.milliseconds
        sock.read_timeout = FRAME_PROBE_TIMEOUT_MS.milliseconds
        first = Bytes.new(1)
        n = sock.read(first)
        if n == 1 && first[0] == 0_u8
          sock.read_timeout = FRAME_IDLE_TIMEOUT
          handle_framed_connection(sock, first[0], peer_addr, deadline)
        elsif n == 1
          sock.read_timeout = 2.seconds
          # Legacy peer: the first byte is already consumed, so restore it
          # in front of the rest of the line.
          rest = read_bounded_line(sock, MAX_LINE_SIZE - 1, deadline)
          return unless rest
          return if connection_expired?(deadline)
          handle_line_request(sock, String.new(first) + rest, peer_addr)
        end
        # n == 0: peer connected and hung up without sending (e.g. a health
        # probe); nothing to log, matching the old `return unless line`.
      rescue ex
        log_connection_error(peer_addr, nil, ex)
      ensure
        @accepted_mu.synchronize do
          @accepted_socks.delete(sock)
          @active_connections -= 1 if @active_connections > 0
        end
        sock.close rescue nil
      end
    end

    # Persistent framed loop: read one frame, dispatch, write one reply
    # frame, repeat. A malformed frame closes the connection (logged);
    # the sender drops its cached connection, retries the RPC over a
    # fresh one, and the heartbeat schedule supplies the next attempt if
    # that fails too.
    private def handle_framed_connection(sock : TCPSocket, first_byte : UInt8, peer_addr : Socket::Address?, deadline : Time::Instant)
      msg_type : String? = nil
      loop do
        # R-07 (#217): total-lifetime check between frames as well as
        # inside the frame read, so an idle-but-alive persistent
        # connection is also retired at the deadline (the sender simply
        # reconnects on its next heartbeat).
        return if connection_expired?(deadline)
        raw_frame = read_frame(sock, first_byte, deadline)
        first_byte = nil
        return unless raw_frame
        wire = decrypt_frame_bytes(raw_frame, Cipher::DIRECTION_REQUEST, expect_sender: true)
        return unless wire
        msg = Replication.parse_message(wire)
        msg_type = msg.class.to_s
        reply_wire = dispatch_rpc(msg)
        return unless reply_wire
        write_framed(sock, encrypt_frame_bytes(reply_wire, Cipher::DIRECTION_REPLY))
      rescue ex
        log_connection_error(peer_addr, msg_type, ex)
        return
      end
    end

    # Legacy one-request-per-connection path, unchanged semantics: decrypt
    # the line, dispatch, reply with one line. Kept for votes, snapshots,
    # and peers on older builds.
    private def handle_line_request(sock : TCPSocket, line : String, peer_addr : Socket::Address?)
      msg_type : String? = nil
      begin
        decrypted = decrypt_wire(line.strip, Cipher::DIRECTION_REQUEST, expect_sender: true)
        return unless decrypted
        msg = Replication.parse_message(decrypted)
        msg_type = msg.class.to_s
        reply_wire = dispatch_rpc(msg)
        sock.puts(encrypt_wire(reply_wire, Cipher::DIRECTION_REPLY)) if reply_wire
      rescue ex
        log_connection_error(peer_addr, msg_type, ex)
      end
    end

    private def dispatch_rpc(msg) : String?
      case msg
                     when RequestVote     then handle_request_vote(msg).to_wire
                     when PreVoteRequest  then handle_pre_vote_request(msg).to_wire
                     when AppendEntries   then handle_append_entries(msg).to_wire
                     when InstallSnapshot then handle_install_snapshot(msg).to_wire
      else                      nil
      end
    end

    # A dropped peer connection is otherwise invisible: malformed JSON, a
    # cipher failure, or a handler bug would vanish with only a hangup as a
    # symptom, which reads like a peer or network fault. Log the peer, the
    # message type when it was parsed, and the error class/message. Never log
    # the wire line itself: it may carry SQL payloads or, when encrypted,
    # ciphertext that must not leak into logs.
    private def log_connection_error(peer : Socket::Address?, msg_type : String?, ex : Exception)
      message = (ex.message || "unknown error").gsub(/[\r\n]+/, " ")
      @log_io.puts "[#{@node_id}] connection error from #{peer} msg=#{msg_type || "none"}: #{ex.class}: #{message}"
    rescue
      nil
    end

    # ── Election timeout fiber ────────────────────────────────────────────────

    private def spawn_election_timeout
      spawn do
        loop do
          select
          when @stop_channel.receive
            break
          when timeout(rand_election_timeout)
            begin
              timed_out = false
              @mu.synchronize do
                next if @role == Role::Leader || @joining || @awaiting_config
                next if Time.instant < @election_start_not_before
                elapsed = (Time.instant - @last_heartbeat).total_milliseconds
                timed_out = elapsed >= ELECTION_TIMEOUT_MIN
              end
              start_election if timed_out
            rescue Channel::ClosedError
              break
            rescue ex
              # A failed election round (e.g. a disk error persisting state)
              # must not kill this fiber: it is the node's only election
              # driver, so the node would never campaign again.
              @log_io.puts "[#{@node_id}] election error: #{ex.class}: #{ex.message}"
            end
          end
        rescue Channel::ClosedError
          break
        end
      end
    end

    private def rand_election_timeout : Time::Span
      ms = ELECTION_TIMEOUT_MIN + rand(ELECTION_TIMEOUT_MAX - ELECTION_TIMEOUT_MIN)
      ms.milliseconds
    end

    # ── Leader heartbeat fiber ─────────────────────────────────────────────────

    private def spawn_heartbeat_loop
      spawn do
        loop do
          select
          when @stop_channel.receive
            break
          when timeout(HEARTBEAT_INTERVAL.milliseconds)
            break unless @mu.synchronize { @role == Role::Leader }
            replicate_to_all
          end
        rescue Channel::ClosedError
          break
        end
      end
    end

    # ── Election ──────────────────────────────────────────────────────────────

    # R-10 (#220): parse a peer reply through Replication.parse_message and
    # assert the expected reply type before ANY field is trusted. Wire
    # replies have carried the `type` discriminator since the earliest
    # builds (every reply is emitted via to_wire on both the framed and
    # legacy-line paths), so a legacy peer still passes while a
    # wrong-shape/unparseable reply returns nil and the caller takes its
    # existing no-reply/error path — its term is never adopted (no
    # step-down), its vote is never counted, and its success/match/commit
    # or conflict hints are never applied. A mismatch is logged once at the
    # point of rejection (never the raw wire: it may carry SQL payloads).
    # This is deliberately NOT queued behind @mu by callers that parse
    # before locking; logging here is lock-free (single puts to @log_io).
    private def expect_reply_type(raw : String, expected : String, klass : T.class) : T? forall T
      parsed = Replication.parse_message(raw)
      reply = parsed.as?(T)
      @log_io.puts "[#{@node_id}] R-10: rejecting #{parsed.class} reply (expected #{expected})" unless reply
      reply
    rescue ex
      message = (ex.message || "unknown error").gsub(/[\r\n]+/, " ")
      @log_io.puts "[#{@node_id}] R-10: rejecting unparseable #{expected} reply: #{ex.class}: #{message}"
      nil
    end

    private def start_election
      heartbeat_before = @mu.synchronize { @last_heartbeat }
      return unless request_pre_votes
      election_state = @mu.synchronize do
        if @joining || @awaiting_config || @role == Role::Leader || @last_heartbeat != heartbeat_before
          nil
        else
          @role = Role::Candidate
          # R-03 (#210): saturating increment. At Int64::MAX the term stays
          # pinned instead of raising OverflowError, so the election fiber
          # never wedges (its rescue would otherwise swallow the raise every
          # round and the node could never campaign again). A node can only
          # reach the ceiling via a corrupt/forged persisted state — term
          # adoption below refuses to let a peer ratchet it there — but
          # campaigning at the ceiling must still not crash the fiber.
          if @current_term == Int64::MAX
            @log_io.puts "[#{@node_id}] term at Int64::MAX; saturating election increment (cannot advance)"
          else
            @current_term += 1
          end
          @voted_for = @node_id
          @last_heartbeat = Time.instant
          save_persistent_state

          if @peers.empty?
            become_leader_locked
            nil
          else
            # Peer snapshot for this vote round, captured under the same lock
            # hold as the term bump: solicitation, majority, and collection all
            # derive from this list, so a concurrent apply_add_node growing
            # @peers mid-round cannot shift the majority of a round the new
            # peer was never solicited in.
            {@current_term, @log.last_index, @log.last_term, @peers.values}
          end
        end
      end
      return unless election_state
      term, last_idx, last_term, peer_addrs = election_state

      votes  = Atomic(Int32).new(1)
      needed = (peer_addrs.size + 1) // 2 + 1
      # Buffered to the captured peer count: if the collection wait below
      # times out, a late sender must still complete its send and exit
      # instead of blocking on an unbuffered channel forever.
      done = Channel(Nil).new(peer_addrs.size)

      peer_addrs.each do |addr|
        spawn do
          msg   = RequestVote.new(term, @node_id, last_idx, last_term)
            reply = send_rpc(addr, msg.to_wire)
            if reply && (rv = expect_reply_type(reply, "RequestVoteReply", RequestVoteReply))
              @mu.synchronize do
                # R-03 (#210): never adopt an implausible reply term.
                if rv.term > @current_term && !implausible_term_locked?(rv.term)
                  step_down_locked(rv.term)
                elsif rv.vote_granted && @role == Role::Candidate && @current_term == term
                  new_count = votes.add(1) + 1
                  become_leader_locked if new_count >= needed
                end
              end
            end
        rescue
        ensure
          done.send(nil) rescue nil
        end
      end

      # Bounded collection: every sender signals `done` on every path, and
      # the wait expires at VOTE_COLLECT_TIMEOUT_MS, so start_election
      # returns to the election fiber even if a peer stalls (send_rpc
      # itself already bounds each peer, but the wait must not depend on
      # that).
      collect_peer_replies(done, peer_addrs.size)
    end

    private def become_leader_locked
      return if @role == Role::Leader
      @role = Role::Leader
      @leader_id = @node_id
      @peers.each_key do |peer_id|
        @next_index[peer_id]  = @log.last_index + 1
        @match_index[peer_id] = 0_i64
      end
      @log.append(@current_term, "") unless @peers.empty?
      if @peers.empty? && @log.last_index > @commit_index
        @commit_index = @log.last_index
        save_persistent_state
        notify_apply
      end
      spawn_heartbeat_loop
      spawn { replicate_to_all }
    end

    # R-03 (#210): is `peer_term` too far ahead of ours to adopt? Legit
    # terms advance by one per election round, so a jump beyond
    # MAX_TERM_ADOPTION_GAP implies a forged/corrupt/foreign term; adopting
    # and persisting it would permanently wedge this node (every peer
    # rejects its lower term, and its own election increment would overflow
    # at the ceiling — see start_election). Computed without subtraction,
    # so Int64::MAX - current_term cannot itself overflow; true whenever
    # current_term is negative (corrupt persisted state) and peer_term is
    # ahead of it by any amount. MUST be called under @mu.
    private def implausible_term_locked?(peer_term : Int64) : Bool
      peer_term > @current_term &&
        (@current_term < 0 || peer_term - @current_term > MAX_TERM_ADOPTION_GAP)
    end

    private def step_down_locked(new_term : Int64)
      # Defence in depth: every caller should gate on
      # implausible_term_locked? first (handlers reject the RPC/reply,
      # reply paths ignore it), but the single adoption+persistence choke
      # point refuses an implausible jump here too, so no future call site
      # can persist a ratcheted term even if it forgets to check.
      if implausible_term_locked?(new_term)
        @log_io.puts "[#{@node_id}] rejecting implausible term jump: current=#{@current_term} peer=#{new_term} (max gap #{MAX_TERM_ADOPTION_GAP})"
        return
      end
      was_leader = @role == Role::Leader
      @current_term = new_term
      @voted_for = nil
      @role = Role::Follower
      @leader_id = nil  # cleared so forwarding doesn't attempt to route to self
      # R-06 (#213): deliberately NOT resetting @last_heartbeat here. Term
      # adoption is not a heartbeat: callers that then validate the RPC
      # (AppendEntries prev_log, InstallSnapshot chunk acceptance, a
      # granted RequestVote) reset the timer once validation passes, and
      # reply-handler callers (higher term in a peer reply) must not gain
      # an election-timer reset from a bare term sighting either.
      save_persistent_state
      # This node will never commit entries from its old term -- a new
      # leader may overwrite them, and if the same node later re-wins it
      # does so under a new term, which the apply loop detects as a
      # mismatch. Fail every outstanding waiter now (issue #93) instead
      # of leaving clients parked when the index is never rewritten at
      # the same term; the bounded propose timeout is the backstop.
      fail_all_pending_locked if was_leader
    end

    # Fail and drop every outstanding @pending / @pending_config entry
    # (issue #93). Callers hold @mu (step_down_locked and the
    # AppendEntries handler) except stop, which drains directly.
    # Channels are buffered (cap 1) and each entry is deleted exactly
    # once here, so sends cannot block.
    private def fail_all_pending_locked(message : String = "not the leader: stepped down before commit")
      err = DB::Error.new(message)
      drained = @pending_mu.synchronize do
        values = @pending.values
        @pending.clear
        values
      end
      drained.each { |_, ch| ch.send(err) rescue nil }
      drained_config = @pending_config_mu.synchronize do
        values = @pending_config.values
        @pending_config.clear
        values
      end
      drained_config.each { |ch, _, _, _| ch.send(err) rescue nil }
      rollback_pending_config_locked(drained_config)
    end

    # Fail and drop @pending / @pending_config entries at indices
    # >= `from_index` (issue #93): their log entries were truncated away
    # or superseded before commit, so no apply will ever reach them.
    # Callers hold @mu and pass the first discarded index.
    private def fail_pending_from_locked(from_index : Int64, message : String)
      err = DB::Error.new(message)
      drained = @pending_mu.synchronize do
        keys = @pending.keys.select { |idx| idx >= from_index }
        keys.compact_map { |idx| @pending.delete(idx) }
      end
      drained.each { |_, ch| ch.send(err) rescue nil }
      drained_config = @pending_config_mu.synchronize do
        keys = @pending_config.keys.select { |idx| idx >= from_index }
        keys.compact_map { |idx| @pending_config.delete(idx) }
      end
      drained_config.each { |ch, _, _, _| ch.send(err) rescue nil }
      rollback_pending_config_locked(drained_config)
    end

    # First incoming index whose term differs from the entry currently
    # in our log at that index (i.e. where append_entries truncates),
    # or nil when the incoming entries agree with / extend our log.
    # MUST be called under @mu, before append_entries mutates the log.
    private def first_conflict_index(prev_log_index : Int64, new_entries : Array(LogEntry)) : Int64?
      new_entries.each do |entry|
        return entry.index if @log.term_at(entry.index) != entry.term && entry.index <= @log.last_index
      end
      nil
    end

    # ── Pre-vote ─────────────────────────────────────────────────────────────

    private def request_pre_votes : Bool
      # Capture the peer list, the log position, and the majority once,
      # atomically under @mu (peer_snapshot). The solicit loop and the
      # collection count both derive from this snapshot: a concurrent
      # apply_add_node growing @peers mid-round must not make the wait
      # expect a reply from a peer that was never solicited, which
      # blocked the election fiber forever on an extra done.receive.
      term, last_idx, last_term, peer_addrs = peer_snapshot
      return true if peer_addrs.empty?
      needed = (peer_addrs.size + 1) // 2 + 1

      votes = Atomic(Int32).new(1)  # self-vote
      # Buffered to the captured peer count: if the collection wait below
      # times out, a late sender must still complete its send and exit
      # instead of blocking on an unbuffered channel forever.
      done = Channel(Nil).new(peer_addrs.size)

      ordered_peer_addrs = @resolved_peer_ips_mu.synchronize do
        peer_addrs.sort_by do |addr|
          host = split_addr(addr)[0]
          @resolved_peer_ips.has_key?(host) ? 0 : 1
        end
      end
      ordered_peer_addrs.each do |addr|
        spawn do
          msg   = PreVoteRequest.new(term, @node_id, last_idx, last_term)
            reply = send_rpc(addr, msg.to_wire)
            if reply && (pv = expect_reply_type(reply, "PreVoteReply", PreVoteReply))
              if pv.term > term
                # R-03 (#210): never adopt an implausible reply term.
                @mu.synchronize { step_down_locked(pv.term) if pv.term > @current_term && !implausible_term_locked?(pv.term) }
              elsif pv.vote_granted
                votes.add(1)
              end
            end
        rescue
        ensure
          done.send(nil) rescue nil
        end
      end

      # Bounded collection (see VOTE_COLLECT_TIMEOUT_MS): each sender
      # signals exactly once, and the overall wait expires so a stalled
      # peer cannot pin the election fiber past the minimum election
      # timeout — the next timeout simply retries the round.
      collect_peer_replies(done, peer_addrs.size, -> { votes.get >= needed })
      votes.get >= needed
    end

    # Atomic (term, last index, last term, peer addresses) snapshot under
    # @mu. Vote rounds solicit exactly `peer_addrs` and derive their
    # majority from its size, so a membership change applied concurrently
    # (apply_add_node / propose_add_node grow @peers under @mu) can neither
    # shrink the solicited set under the loop nor inflate the expected
    # reply count past the number of senders spawned.
    private def peer_snapshot : {Int64, Int64, Int64, Array(String)}
      @mu.synchronize { {@current_term, @log.last_index, @log.last_term, @peers.values} }
    end

    # Wait for up to `count` reply signals, but never longer than
    # VOTE_COLLECT_TIMEOUT_MS overall. Callers spawn exactly `count`
    # senders on a channel buffered to `count`, so the wait normally ends
    # when every sender has signalled; the deadline only fires when peers
    # stall past send_rpc's own bounds, and late senders still drain into
    # the buffer and exit.
    private def collect_peer_replies(done : Channel(Nil), count : Int32, succeeded : Proc(Bool)? = nil) : Nil
      deadline = Time.instant + VOTE_COLLECT_TIMEOUT_MS.milliseconds
      count.times do
        break if succeeded && succeeded.call
        remaining = deadline - Time.instant
        break if remaining <= 0.seconds
        select
        when done.receive
        when timeout(remaining)
          break
        end
      end
    end

    # ── RPC handlers ──────────────────────────────────────────────────────────

    # Must be called under @mu. A candidate is a member if it is this node or
    # a current peer. A node admitted via --join is added to the leader's
    # @peers immediately in propose_add_node (before the config entry
    # commits) and then to followers' @peers when they apply that entry, so
    # by the time finish_joining re-enables its elections every current
    # member already lists it as a peer. A joining node that has not been
    # admitted yet never campaigns (joining:true suppresses elections), so
    # rejecting non-members here cannot block a legitimate join.
    private def member_locked?(candidate_id : String) : Bool
      candidate_id == @node_id || @peers.has_key?(candidate_id)
    end

    private def joining_config_locked?(leader_id : String, members : Array(LogEntry::Member)?) : Bool
      return false unless (@joining || @awaiting_config) && @peers.empty?
      config = members || return false
      # A snapshot taken before this node's admission carries the existing
      # members only; the leader is in it, this node is not yet.
      config.any? { |m| m.node_id == leader_id }
    end

    private def handle_request_vote(msg : RequestVote) : RequestVoteReply
      @mu.synchronize do
        # Reject non-member candidates before touching term/role: stepping
        # down on msg.term here would let any host that can reach the Raft
        # port force endless leader changes with ever-higher terms, without
        # ever being able to win an election. Reply with the unchanged term
        # and no vote so the sender gets no signal to ratchet against.
        return RequestVoteReply.new(@current_term, false) unless member_locked?(msg.candidate_id)
        # R-03 (#210): an implausibly high term is rejected before adoption,
        # vote, or persistence (reply carries our unchanged term).
        return RequestVoteReply.new(@current_term, false) if implausible_term_locked?(msg.term)

        step_down_locked(msg.term) if msg.term > @current_term

        grant = false
        if msg.term >= @current_term
          can_vote = @voted_for.nil? || @voted_for == msg.candidate_id
          log_ok   = msg.last_log_term > @log.last_term ||
                     (msg.last_log_term == @log.last_term && msg.last_log_index >= @log.last_index)
          if can_vote && log_ok
            @voted_for = msg.candidate_id
            @last_heartbeat = Time.instant
            save_persistent_state
            grant = true
          end
        end

        RequestVoteReply.new(@current_term, grant)
      end
    end

    private def handle_pre_vote_request(msg : PreVoteRequest) : PreVoteReply
      # Same log up-to-date check as handle_request_vote, but NO state mutation.
      # Pre-votes are advisory — the peer does not update term, voted_for, or
      # reset its election timer. This prevents stale candidates (e.g. restarted
      # chaos nodes with empty logs) from disrupting the cluster.
      # @mu is held to get a consistent snapshot of current_term and log state
      # (consistent with every other RPC handler).
      @mu.synchronize do
        # Same membership gate as handle_request_vote: a non-member must not
        # learn our term/log state or be granted a pre-vote it could use to
        # time a disruptive real RequestVote. Pre-vote never mutates state,
        # so this is defence in depth rather than term protection.
        return PreVoteReply.new(@current_term, false) unless member_locked?(msg.candidate_id)
        return PreVoteReply.new(@current_term, false) if msg.term < @current_term

        grant = msg.last_log_term > @log.last_term ||
                (msg.last_log_term == @log.last_term && msg.last_log_index >= @log.last_index)
        PreVoteReply.new(@current_term, grant)
      end
    end

    private def handle_append_entries(msg : AppendEntries) : AppendEntriesReply
      @mu.synchronize do
        return AppendEntriesReply.new(@current_term, false, @log.last_index) unless member_locked?(msg.leader_id) || joining_config_locked?(msg.leader_id, msg.entries.compact_map { |e| e.members }.first?)
        # R-03 (#210): reject implausibly high terms before adoption,
        # heartbeat/leader recognition, log mutation, or persistence.
        return AppendEntriesReply.new(@current_term, false, @log.last_index) if implausible_term_locked?(msg.term)
        # R-06 (#213): a higher term is adopted (and persisted) here, but
        # adoption alone must NOT reset @last_heartbeat — step_down_locked
        # no longer touches it. The election timer resets only below,
        # after append_entries confirms prev_log consistency, so forged
        # heartbeats with term >= current (or failing prev_log) cannot
        # suppress elections cluster-wide. Legitimate leader heartbeats
        # (empty entries, matching prev_log) still succeed in
        # append_entries and reset the timer there.
        step_down_locked(msg.term) if msg.term > @current_term

        if msg.term < @current_term
          return AppendEntriesReply.new(@current_term, false, @log.last_index)
        end

        was_leader = @role == Role::Leader
        @role = Role::Follower
        @leader_id = msg.leader_id
        # A same-term AppendEntries from another leader also ends this
        # node's leadership even when step_down_locked was not taken
        # above (equal term); outstanding proposals can never commit
        # under this node now (issue #93).
        fail_all_pending_locked if was_leader

        prev_last_index = @log.last_index
        conflict_from = first_conflict_index(msg.prev_log_index, msg.entries)
        base_index, base_term = @log.base_state
        unless @log.append_entries(msg.prev_log_index, msg.prev_log_term, msg.entries, msg.term)
          # A probe below a compacted prefix can never succeed no matter how
          # far the leader backs up (RaftLog#append_entries rejects
          # prev_index < base_index). Report that boundary so the leader can
          # resume at base_index+1 when it still holds those entries, instead
          # of flooring next_index at 1 and looping forever (issue #85).
          if base_index > 0 && msg.prev_log_index < base_index
            return AppendEntriesReply.new(@current_term, false, @log.last_index, nil, nil, base_index, base_term)
          end
          # Conflict hint (issue #101): tell the leader where to resume so
          # a far-behind or divergent follower converges in a handful of
          # RPCs instead of one MAX_ENTRIES_PER_RPC step per retry. When
          # the log is too short for prev_log_index, resume at
          # last_index + 1 in the follower's last term; when the term at
          # prev_log_index merely disagrees, resume at the first index of
          # that term. Requires the @mu -> log @mu lock order already used
          # by every other call under @mu here.
          conflict_term = @log.term_at({msg.prev_log_index, @log.last_index}.min)
          conflict_index = if msg.prev_log_index > @log.last_index
                               @log.last_index + 1
                             else
                               @log.first_index_of_term(conflict_term)
                             end
          return AppendEntriesReply.new(@current_term, false, @log.last_index, conflict_index, conflict_term)
        end

        # R-06 (#213): prev_log consistency passed (append_entries
        # succeeded) — only now is this a genuine leader heartbeat/entry
        # batch, so reset the election timer. A forged AppendEntries
        # failing prev_log returned above without touching the timer.
        @last_heartbeat = Time.instant

        # Entries at or beyond the first conflicting incoming index were
        # truncated away by append_entries. Any waiter left for them
        # (possible when this node was a candidate/follower holding a
        # stale pending registration from an earlier leadership stint)
        # can never be satisfied by apply at its original term; fail it
        # now instead of parking until the propose timeout (issue #93).
        if conflict_from && conflict_from <= prev_last_index
          fail_pending_from_locked(conflict_from, "log overwritten by new leader at index #{conflict_from}")
        end

        # If the log was truncated behind @last_applied we have phantom SQL rows
        # from entries that were never truly committed by the cluster (e.g. from
        # a brief, isolated leadership stint). Schedule a full DB wipe + replay so
        # the apply fiber converges to the real cluster history.
        new_last = @log.last_index
        notify = false
        if @last_applied > new_last
          @apply_reset = true
          @last_applied = @log.base_index
          @commit_index = @log.base_index
          save_persistent_state
          notify = true
        end

        # Raft Figure 2: commitIndex is min(leaderCommit, index of last
        # new entry). new_last may include an unverified divergent suffix
        # beyond this RPC's entries, which must never be committed.
        verified_index = msg.prev_log_index + msg.entries.size.to_i64
        if msg.leader_commit > @commit_index
          new_commit = {msg.leader_commit, verified_index}.min
          if new_commit > @commit_index
            @commit_index = new_commit
            save_persistent_state
            notify = true
          end
        end
        notify_apply if notify

        # Report only the prefix this RPC verified (prev + sent entries):
        # @log.last_index may carry a longer divergent suffix beyond it,
        # which the leader must never count as agreement (issue #84).
        AppendEntriesReply.new(@current_term, true, msg.prev_log_index + msg.entries.size.to_i64)
      end
    end

    # ── Replication ───────────────────────────────────────────────────────────

    private def replicate_to_all
      leader, peer_ids = @mu.synchronize { {@role == Role::Leader, @peers.keys} }
      return unless leader
      peer_ids.each do |peer_id|
        already_running = @replicating_mu.synchronize do
          next true if @replicating.includes?(peer_id)
          @replicating.add(peer_id)
          false
        end
        next if already_running
        spawn do
          replicate_to(peer_id)
        ensure
          @replicating_mu.synchronize { @replicating.delete(peer_id) }
        end
      end
      if peer_ids.empty?
        @mu.synchronize do
          if @log.last_index > @commit_index
            @commit_index = @log.last_index
            save_persistent_state
            notify_apply
          end
        end
      end
    end

    private def replicate_to(peer_id : String)
      replicate_to_inner(peer_id)
    rescue ex
      # R-11 (#221): a hostile/corrupt index reaching this fiber every
      # heartbeat (50 ms) must not crash it silently forever — log once
      # per failed attempt and return; the next heartbeat retries with
      # the (now bounds-checked) log arithmetic instead of raising.
      @log_io.puts "[#{@node_id}] replicate_to(#{peer_id}) failed: #{ex.class}: #{ex.message}"
    end

    private def replicate_to_inner(peer_id : String)
      addr = @mu.synchronize { @peers[peer_id]? } || return

      # Check if follower needs a snapshot (its next_index is at or behind
      # the snapshot boundary). If so, send InstallSnapshot instead.
      needs_snapshot = @mu.synchronize do
        ni = @next_index[peer_id]? || @log.last_index + 1
        ni <= @log.base_index && @log.base_index > 0
      end
      if needs_snapshot
        take_snapshot if @mu.synchronize { @snapshot_last_index == 0 }
        if @mu.synchronize { @snapshot_last_index > 0 }
          send_install_snapshot(peer_id)
          return
        end
      end

      # A previous rejection may have recorded this follower's compacted
      # boundary. Entry replication can resume at base+1 only when this
      # leader's log agrees there; otherwise (this leader compacted beyond
      # it, or the boundary terms diverge) only a snapshot can reconcile
      # the follower. Checking here, not just in the rejection handler,
      # makes recovery immune to an RPC lost between recording and acting.
      if hint = @mu.synchronize { @peer_compacted_base[peer_id]? }
        follower_base, follower_base_term = hint
        leader_base = @log.base_index
        # R-11 (#221): a stored hint must name a slot in this leader's log
        # before term_at is trusted — term_at answers 0 out of range, so
        # `hinted_base` beyond last_index with term 0 would false-match.
        # A hint outside [base_index, last_index] (poisoned before this
        # fix, or from a stale leadership) is dropped and replication
        # proceeds on the normal next_index path instead of wedging.
        if follower_base < leader_base || follower_base > @log.last_index
          @mu.synchronize { @peer_compacted_base.delete(peer_id) }
        elsif leader_base > follower_base || @log.term_at(follower_base) != follower_base_term
          if @mu.synchronize { @snapshot_last_index == 0 }
            # Leader has no snapshot file to send (e.g. it restarted and
            # never snapshotted, yet its log was compacted on disk). Force
            # one from its current applied state, then send it below.
            take_snapshot
          end
          if @mu.synchronize { @snapshot_last_index > 0 }
            send_install_snapshot(peer_id)
            return
          end
          # No snapshot could be taken (nothing applied yet); fall through
          # to AppendEntries, which will re-elicit the hint and retry the
          # snapshot once the leader has applied entries.
        else
          @mu.synchronize do
            current = @next_index[peer_id]? || @log.last_index + 1
            @next_index[peer_id] = follower_base + 1 if current < follower_base + 1
          end
        end
      end

      next_idx, prev_term, entries, term, commit = @mu.synchronize do
        ni = @next_index[peer_id]? || @log.last_index + 1
        pt = @log.term_at(ni - 1)
        en = [] of LogEntry
        bytes = 0
        @log.entries_from(ni - 1, MAX_ENTRIES_PER_RPC).each do |entry|
          size = entry.to_json.bytesize + 64
          break if !en.empty? && bytes + size > MAX_BATCH_BYTES
          break if en.empty? && size > MAX_BATCH_BYTES
          en << entry
          bytes += size
        end
        {ni, pt, en, @current_term, @commit_index}
      end
      return if entries.empty? && next_idx <= @log.last_index
      return if entries.empty? && next_idx <= @log.base_index

      msg = AppendEntries.new(term, @node_id, next_idx - 1, prev_term, entries, commit)
      raw = send_append_entries(addr, msg.to_wire)
      return unless raw

      begin
        reply = expect_reply_type(raw, "AppendEntriesReply", AppendEntriesReply)
        return unless reply
        @mu.synchronize do
          # R-03 (#210): an implausible reply term is ignored entirely —
          # no step-down, no adoption, no persistence, and the (forged)
          # reply does not advance match/commit state either.
          if implausible_term_locked?(reply.term)
            return
          elsif reply.term > @current_term
            step_down_locked(reply.term)
            return
          end
          return unless @role == Role::Leader && term == @current_term

          if reply.success
            # Never trust match_index beyond what this RPC sent: a follower
            # with a longer divergent suffix (or a buggy peer) must not let
            # us count unverified entries toward a majority (issue #84).
            verified = next_idx - 1 + entries.size.to_i64
            new_match = {reply.match_index, verified}.min
            @match_index[peer_id] = new_match if new_match > (@match_index[peer_id]? || 0_i64)
            @next_index[peer_id]  = new_match + 1
            @reject_step.delete(peer_id)
            # Verified agreement at/after the compacted boundary supersedes
            # any remembered hint for this peer.
            if hint = @peer_compacted_base[peer_id]?
              @peer_compacted_base.delete(peer_id) if new_match >= hint[0] + 1
            end
            advance_commit_index_locked
          else
            # reply.match_index is not a verified prefix on rejection (no
            # agreement was established), so it must never raise match_index.
            #
            # Fast resumption (issue #101): a follower that reports a
            # conflict hint jumps next_index straight to the first index
            # of its conflicting term; if the leader never held that term
            # it skips to just after its own last entry of any earlier
            # term, so each rejection discards at least one whole term
            # (or, when the follower is merely short, lands within one
            # RPC of its log end) instead of re-serializing up to
            # MAX_ENTRIES_PER_RPC entries per retry over O(n/200) rounds.
            # Hints are clamped to [base_index + 1, current): never below
            # the snapshot boundary (replicate_to switches that peer to
            # InstallSnapshot) and never at or above the next_index that
            # was just rejected, so a buggy peer cannot pin next_index or
            # make it oscillate upward. Old followers send no hint; there
            # the step doubles per consecutive rejection (200, 400, 800,
            # ...) so convergence is O(log n) rounds, reset on success.
            # Entries are sliced once per attempt in replicate_to above.
            current = @next_index[peer_id]? || next_idx
            floor = @log.base_index + 1
            hinted_base = reply.compacted_base_index
            hinted_term = reply.compacted_base_term
            leader_base = @log.base_index
            # A rejection proves the follower cannot match our retained log
            # prefix when it names a compacted base before (or with a different
            # term than) ours, probes at/below our base, or reports its conflict
            # at/below our base. Clamping to base+1 would never send the snapshot
            # the follower needs, so rewind to base and let replicate_to transfer
            # it (taking one first if we have no snapshot file yet).
            snapshot_needed = false
            if leader_base > 0
              if hinted_base && hinted_term && hinted_base > 0 && hinted_base <= @log.last_index
                snapshot_needed = hinted_base < leader_base || @log.term_at(hinted_base) != hinted_term
              elsif next_idx - 1 <= leader_base
                snapshot_needed = true
              else
                conflict_index = reply.conflict_index
                snapshot_needed = conflict_index ? conflict_index <= leader_base : false
              end
            end
            if snapshot_needed
              @next_index[peer_id] = leader_base
              @peer_compacted_base.delete(peer_id)
              @reject_step.delete(peer_id)
            elsif hinted_base && hinted_term && hinted_base > 0 && next_idx - 1 < hinted_base
              # Compacted-prefix hint takes precedence (issue #85): probes
              # below the follower's base_index are unconditionally rejected,
              # so backing up toward 1 loops forever. Jump straight to just
              # after that base when this leader still holds the following
              # entry and its term matches the follower's sentinel term.
              # Validate before storing (R-11, issue #221): a poison hint
              # must never be remembered. `@log.term_at` answers 0 for any
              # out-of-range index, so a hint beyond this leader's log
              # matches only when hinted_term is 0 *and* the base really is
              # in range — require the range explicitly so a huge hint
              # with term 0 cannot slip through as a false sentinel match.
              # An unusable hint (leader compacted beyond it, or terms
              # diverge) falls through to the snapshot path at the top of
              # replicate_to, which needs no stored hint.
              if @log.base_index <= hinted_base && hinted_base <= @log.last_index && @log.term_at(hinted_base) == hinted_term
                @peer_compacted_base[peer_id] = {hinted_base, hinted_term}
                @next_index[peer_id] = hinted_base + 1
                # The follower's sentinel now anchors our view of its prefix:
                # cap match at the base (this rejection verified nothing, so
                # any prior higher match was from a stale term's view) but
                # never raise it, which would credit unverified entries.
                @match_index[peer_id] = [@match_index[peer_id]? || 0_i64, hinted_base].min
              end
              # When the leader cannot resume from the follower's base, the
              # top of replicate_to sends (or takes, then sends) a snapshot
              # on the next heartbeat; no next_index floor at 1 is set.
            elsif (hinted = resume_from_conflict(reply, current)) && hinted >= floor && hinted < current
              @next_index[peer_id] = hinted
              @reject_step.delete(peer_id)
            else
              if hinted_base && hinted_base > 0
                # Never sweep below a compacted follower base: that probe was
                # necessarily rejected by RaftLog's base check.
                floor = {floor, hinted_base + 1}.max
              end
              step = @reject_step[peer_id]? || MAX_ENTRIES_PER_RPC.to_i64
              stepped = {current - step, floor}.max
              # A hint that failed the clamp (buggy peer) still rewinds;
              # fall through to the stepped value rather than stalling.
              stepped = {stepped, @log.base_index + 1}.max
              @next_index[peer_id] = stepped
              @reject_step[peer_id] = {step * 2, current}.min if stepped > floor
              @reject_step.delete(peer_id) if stepped <= floor
            end
          end
        end
      rescue
      end
    end

    # Leader side of the conflict hint (issue #101), called under @mu.
    # Returns the next_index to resume from, or nil when the reply carries
    # no usable hint (old follower, or both hint fields missing).
    #
    # When the leader holds the follower's conflicting term, resume at the
    # follower's first index of that term: every entry before it agrees by
    # the Log Matching Property, so the next probe lands on common ground
    # in one round trip. When the leader never held that term, resume just
    # after the leader's last entry of an earlier term; the follower's
    # conflicting term is skipped wholesale. A hint naming only a term
    # (no index) degrades to the leader's first index of that term, and a
    # hint naming only an index is trusted verbatim; the caller clamps
    # either way.
    private def resume_from_conflict(reply : AppendEntriesReply, current : Int64) : Int64?
      if ct = reply.conflict_term
        first = @log.first_index_of_term(ct)
        if first <= @log.last_index
          first
        else
          @log.last_index_at_least(ct - 1) + 1
        end
      else
        reply.conflict_index
      end
    end

    private def advance_commit_index_locked
      # The majority-replicated prefix ends at the (majority-1)-th largest
      # peer match_index (index majority-2 in a descending sort of the
      # values, peers with no ack yet counting as 0). Reading that one order
      # statistic replaces rescanning every index from commit_index+1 on
      # each ack: O(P log P) per ack instead of O((last-commit) * P), and
      # the old scan's break-at-first-non-majority makes no difference here
      # because the count of peers with match >= n is non-increasing in n,
      # so the set of majority-replicated indexes is a prefix whose end is
      # exactly this statistic (capped at last_index: verified match never
      # exceeds it, but clamp anyway against stale/duplicated state).
      #
      # Raft restricts leader commit advancement to entries from the
      # leader's own term, so walk down from that candidate to the highest
      # current-term index at or below it. match_index only grows during a
      # leadership (reset in become_leader_locked), so the candidate is
      # monotonic within a term and that walk is amortised across acks: an
      # index above the candidate was already passed with a smaller or
      # equal match, and an index passed over once for being off-term is
      # strictly below the terms that can still commit.
      # Leader counts toward the majority itself, so it needs
      # (majority - 1) peers at >= n; the (majority - 1)-th largest peer
      # match is the end of the majority-replicated prefix.
      matches = @peers.keys.map { |id| @match_index[id]? || 0_i64 }
      matches.sort! { |a, b| b <=> a }
      majority = (@peers.size + 1) // 2 + 1
      candidate = matches[majority - 2]? || 0_i64
      candidate = {[@log.last_index, candidate].min, @commit_index}.max
      highest_current = @commit_index
      n = candidate
      while n > @commit_index
        if @log.term_at(n) == @current_term
          highest_current = n
          break
        end
        n -= 1
      end
      if highest_current > @commit_index
        @commit_index = highest_current
        save_persistent_state
        notify_apply
      end
    end

    # ── Read-index protocol (Raft §8) ─────────────────────────────────────────

    # Send an empty AppendEntries heartbeat to all peers and wait for majority
    # acknowledgement. Returns true if the leader confirmed it still holds the
    # majority; false on timeout or on discovering a higher-term reply.
    private def send_read_heartbeat(term : Int64) : Bool
      # Build per-peer heartbeat messages under @mu so we read consistent state.
      peer_msgs = @mu.synchronize do
        return false unless @role == Role::Leader && @current_term == term
        commit = @commit_index
        @peers.map do |peer_id, addr|
          ni   = @next_index[peer_id]? || @log.last_index + 1
          pt   = @log.term_at(ni - 1)
          {addr, AppendEntries.new(term, @node_id, ni - 1, pt, [] of LogEntry, commit)}
        end
      end
      return true if peer_msgs.empty?

      # Quorum from peers alone: (total_nodes // 2 + 1) - 1 self-vote
      needed = (peer_msgs.size + 1) // 2
      return true if needed == 0

      acks = Atomic(Int32).new(0)
      # Buffer one slot per peer: a sender can still be in send_rpc (up to
      # connect+read timeouts — well past the 300ms wait below) when the
      # wait has already returned, and it must never block on this send.
      # A capacity-1 channel leaks one fiber per late sender per read,
      # forever (nothing ever receives again). With == peer_msgs.size
      # every sender completes its send without a receiver, so its fiber
      # exits as soon as its RPC returns or times out.
      done = Channel(Bool).new(peer_msgs.size)

      peer_msgs.each do |addr, msg|
        spawn do
          raw = send_rpc(addr, msg.to_wire)
          next unless raw
          begin
            reply = expect_reply_type(raw, "AppendEntriesReply", AppendEntriesReply)
            next unless reply
            # R-03 (#210): an implausible reply term must not step us down
            # (step_down_locked also refuses) nor count as an ack.
            if reply.term > term
              @mu.synchronize { step_down_locked(reply.term) if reply.term > @current_term && !implausible_term_locked?(reply.term) }
              done.send(false)
            elsif reply.success
              if acks.add(1) + 1 >= needed
                done.send(true)
              end
            end
          rescue
          end
        end
      end

      select
      when result = done.receive
        result
      when timeout(300.milliseconds)
        false
      end
    end

    # Default budget for a read-index wait. The previous 500ms was tied to
    # the Fiber.yield spin: on a busy apply loop, 500ms of wall time could
    # pass with very little applied progress, producing spurious
    # "read-index wait timed out" errors for reads that were about to
    # succeed. With real signalling the waiter sleeps until the apply
    # loop wakes it, so the budget only needs to cover worst-case apply
    # lag (a full uncheckpointed batch plus fsyncs); 30s is generous
    # without masking a genuinely wedged apply loop forever.
    private WAIT_APPLIED_TIMEOUT_MS = 30000

    # Block until last_applied reaches target_index. Returns false on
    # timeout (or node stop).
    #
    # Missed-wakeup safety: the condition is checked under @mu while
    # holding @applied_waiters_mu, and notify_applied_progress advances
    # @last_applied under @mu while holding @applied_waiters_mu in the
    # same order. An advance therefore either completes before the
    # check (seen directly) or after registration (its signal reaches
    # this waiter's channel); it can never slip in between. Spurious
    # wakeups are impossible by construction (only notify_applied_progress
    # and stop send on these channels, and only once per registration),
    # but the loop re-checks the condition after every wakeup anyway, so
    # correctness does not depend on that.
    #
    # The waiter is unregistered in an ensure so a timeout/stop exit
    # never leaves a stale entry that a later notify would signal.
    # Public only so specs can exercise the timeout/wakeup contract
    # directly; production callers go through query's read-index path.
    def wait_applied(target_index : Int64, deadline_ms : Int32 = WAIT_APPLIED_TIMEOUT_MS) : Bool
      signal = Channel(Nil).new(1)
      registered = false
      begin
        @applied_waiters_mu.synchronize do
          return false if @applied_stopped
          return true if @mu.synchronize { @last_applied } >= target_index
          @applied_waiters << {target_index, signal}
          registered = true
        end
        deadline = Time.instant + deadline_ms.milliseconds
        loop do
          remaining = deadline - Time.instant
          break false if remaining <= 0.seconds
          select
          when signal.receive
            return true if @mu.synchronize { @last_applied } >= target_index
            # Spurious or early wakeup (e.g. stop, or a notify for a lower
            # target): loop and re-block on the remaining budget. If the
            # node was stopped, the flag check makes this return at once.
            return false if @applied_waiters_mu.synchronize { @applied_stopped }
          when timeout(remaining)
            break false
          end
        end
      ensure
        if registered
          @applied_waiters_mu.synchronize do
            @applied_waiters.delete({target_index, signal})
          end
        end
      end
    end

    # Wake every waiter whose target @last_applied has now reached.
    # MUST be called after every advance of @last_applied, and must hold
    # @applied_waiters_mu while re-reading @last_applied under @mu (see
    # wait_applied), so no registration/check can interleave with the
    # advance it needs to observe. Sends are non-blocking: each waiter's
    # channel has capacity 1 and it is signalled at most once here (it is
    # removed from the list), so send cannot block under the mutex.
    private def notify_applied_progress
      @applied_waiters_mu.synchronize do
        applied = @mu.synchronize { @last_applied }
        ready, @applied_waiters = @applied_waiters.partition { |target, _| target <= applied }
        ready.each { |_, ch| ch.send(nil) rescue nil }
      end
    end

    # Non-blocking apply signal. If the channel is already full there are at
    # least 64 pending signals — the apply loop will process all committed
    # entries on its next wake-up, so dropping the signal is safe.
    # MUST NOT be called while holding @mu: the apply loop acquires @mu inside
    # apply_committed, so a blocking send under @mu would deadlock.
    private def notify_apply
      select
      when @apply_channel.send(nil)
      else
      end
    end

    # ── Apply loop ────────────────────────────────────────────────────────────

    private def spawn_apply_loop
      spawn do
        loop do
          select
          when @stop_channel.receive
            break
          when @apply_channel.receive
            begin
              apply_committed
            rescue ex
              STDERR.puts "FATAL apply_committed: #{ex.class}: #{ex.message}"
            end
          end
        rescue Channel::ClosedError
          break
        end
      end
    end

    # How many entries to process before flushing state to disk during the
    # apply loop.  Larger batches are faster (fewer fsyncs) but risk losing more
    # un-applied entries on crash — the pager WAL isn't flushed until the batch
    # boundary.  200 is a safe trade-off: at most 200 entries are lost on
    # unplanned shutdown, which the replay path on restart can always recover
    # from the log (since snapshots truncate the log at multiples of SNAPSHOT_INTERVAL).
    private APPLY_FLUSH_INTERVAL = 200

    private def try_acquire_apply_gate : Bool
      @apply_gate_mu.synchronize do
        return true if @apply_gate_owner == Fiber.current
        return false if @apply_gate_busy
        @apply_gate_busy = true
        @apply_gate_owner = Fiber.current
        true
      end
    end

    private def apply_gate_held_by_current? : Bool
      @apply_gate_mu.synchronize { @apply_gate_owner == Fiber.current }
    end

    private def acquire_apply_gate : Nil
      until try_acquire_apply_gate
        sleep 1.millisecond
      end
    end

    private def release_apply_gate : Nil
      @apply_gate_mu.synchronize do
        if @apply_gate_owner == Fiber.current
          @apply_gate_busy = false
          @apply_gate_owner = nil
        end
      end
    end

    private def with_apply_gate(&)
      held = apply_gate_held_by_current?
      return unless held || try_acquire_apply_gate
      begin
        yield
      ensure
        release_apply_gate unless held
      end
    end

    private def apply_committed
      held = apply_gate_held_by_current?
      if held
        apply_committed_unlocked
      else
        acquire_apply_gate
        begin
          apply_committed_unlocked
        ensure
          release_apply_gate
        end
      end
    end

    # R-04 (#211) defense in depth: validate a committed entry before the
    # apply path executes it. This is the choke point every replicated
    # entry crosses — via apply_committed_unlocked (live replication) and
    # via replay_committed (startup replay of a possibly poisoned
    # historical log) — so a forged/foreign entry that slipped past the
    # client propose path (the TRANSACTION_CONTROL_RE filter at propose,
    # raft_node.cr) is rejected and skipped here instead of executing.
    # Full sender authentication is R-01 (#208); this only bounds what an
    # unauthenticated/forged entry can do once committed.
    #
    # Returns nil when the entry may be applied, or a reason string when
    # it must be skipped (logged by the caller; @last_applied has already
    # advanced past the entry, and any pending waiter is failed with the
    # reason, so a poisoned entry neither executes nor wedges apply or
    # startup replay). Empty/whitespace SQL is NOT rejected here: the
    # leader's legitimate no-op entry (become_leader appends "") and
    # empty "sql" entries are valid no-ops handled by the callers.
    #
    # MUST NOT be called under @mu (it only reads the entry and logs).
    private def apply_reject_reason(entry : LogEntry) : String?
      case entry.entry_type
      when "sql"
        return "entry #{entry.index} sql exceeds #{MAX_REPLICATED_SQL_BYTES} bytes (#{entry.sql.bytesize})" if entry.sql.bytesize > MAX_REPLICATED_SQL_BYTES
        return "entry #{entry.index} sql is transaction control (rejected on apply)" if TRANSACTION_CONTROL_RE =~ entry.sql
        nil
      when "add"
        nil
      else
        "entry #{entry.index} has unknown type #{entry.entry_type.inspect}"
      end
    end

    private def log_apply_rejected(entry : LogEntry, reason : String) : Nil
      @log_io.puts "[#{@node_id}] R-04: skipping committed #{entry.entry_type.inspect} entry from apply: #{reason}"
    end

    private def apply_committed_unlocked
      # Loop until no more committed entries remain. This handles the case where
      # commit_index advances while we are mid-batch and notify_apply's
      # non-blocking send dropped the resulting signal.
      loop do
        commit, needs_reset = @mu.synchronize { {@commit_index, @apply_reset.tap { @apply_reset = false }} }
        if needs_reset
          # A log truncation behind @last_applied means we have phantom SQL rows
          # from an isolated leader stint. Restore to the last known-good state so
          # we can replay the true committed history cleanly:
          #   • Persistent mode: the snapshot file always covers log.base_index
          #     (it is written before install_snapshot advances base_index), so
          #     restore from it and replay entries from base_index+1.
          #   • In-memory mode (no snapshot_path / base_index == 0): wipe and
          #     replay the whole log from the start.
          base      = @log.base_index
          snap_path = @snapshot_path
          resolved  = snap_path ? resolve_snapshot(snap_path) : nil
          if resolved && base > 0
            @sql_db.replace_pager_from_file(resolved[0])
            @last_applied = base
          else
            @sql_db.recreate_pager!
            @last_applied = base
          end
          # The reset may itself satisfy a waiter (base can be >= target);
          # a waiter must never be left parked past a state where its
          # condition already holds.
          notify_applied_progress
        end
        break if @last_applied >= commit
        # Restrict this iteration to what the log can actually provide, so we
        # never iterate past nil entries into a potentially huge commit gap.
        batch_end = {commit, @log.last_index}.min
        batch_start = @last_applied
        while @last_applied < batch_end
          candidate = @last_applied + 1
          # A concurrent snapshot install (handle_install_snapshot Phase 4) may
          # truncate the log below candidate mid-batch.  Advancing @last_applied
          # past log.last_index would cause all subsequent entry_at calls to
          # return nil, incrementing @last_applied to batch_end with no SQL
          # applied — permanently losing every entry in that range.
          # Break here instead; the outer loop re-derives commit and log bounds
          # from current state, picking up at the correct position.
          break if candidate > @log.last_index
          @last_applied = candidate
          entry = @log.entry_at(@last_applied)
          next unless entry

          # R-04 (#211): validate before executing. A rejected entry is
          # skipped (never executed / never installs membership) after
          # failing its pending waiter with the reason, so the client
          # that proposed it (if any) fails fast instead of seeing a
          # false success, and @last_applied stays past it.
          if reason = apply_reject_reason(entry)
            log_apply_rejected(entry, reason)
            err = DB::Error.new(reason)
            case entry.entry_type
            when "sql"
              @pending_mu.synchronize do
                if pair = @pending.delete(@last_applied)
                  pair[1].send(err) rescue nil
                end
              end
            when "add"
              @pending_config_mu.synchronize do
                if removed = @pending_config.delete(@last_applied)
                  removed[0].send(err) rescue nil
                end
              end
            end
            next
          end

          case entry.entry_type
          when "sql"
            if entry.sql.empty?
              result = SQL::ExecResult.new(0_i64, 0_i64)
            else
              result = begin
                @sql_db.execute(entry.sql, [] of SQL::Value)
              rescue ex
                ex
              end
            end
            if result.is_a?(Exception)
              STDERR.puts "[#{@node_id}] SQL error at index #{@last_applied}: " \
                          "#{result.class}: #{result.message}" if result.is_a?(Exception)
            end
            @pending_mu.synchronize do
              if pair = @pending.delete(@last_applied)
                expected_term, ch = pair
                if entry.term == expected_term
                  ch.send(result) rescue nil
                else
                  # A different leader overwrote the entry at this index; the
                  # original propose was for an uncommitted entry that got
                  # truncated.  Fail it so the client doesn't see a false "ok".
                  ch.send(DB::Error.new("overwritten by new leader at index #{@last_applied}")) rescue nil
                end
              end
            end
          when "add"
            apply_add_node(entry)
            @pending_config_mu.synchronize do
              if removed = @pending_config.delete(@last_applied)
                removed[0].send(nil) rescue nil
              end
            end
          end

          # Periodically flush progress to disk so a crash between snapshots
          # only loses at most APPLY_FLUSH_INTERVAL entries worth of SQL state.
          # This is critical for persistent mode: without periodic flushing, a
          # crash mid-batch discards ALL dirty WAL pages, and if snapshots have
          # truncated the log, those entries are permanently unrecoverable.
          if (@last_applied - batch_start) % APPLY_FLUSH_INTERVAL == 0
            @sql_db.commit_pager
          end
        end
        # Final flush at the end of the batch.
        @sql_db.commit_pager
        # Wake read-index waiters now that this batch's entries are applied
        # and flushed. A waiter must not observe @last_applied >= target
        # before the flushed state backs it, so signalling goes here,
        # after commit_pager, rather than per entry.
        notify_applied_progress
        should_snapshot = @mu.synchronize do
          save_persistent_state
          @role == Role::Leader && @last_applied - @snapshot_last_index >= SNAPSHOT_INTERVAL
        end
        take_snapshot if should_snapshot
      end
    end

    private def replay_committed
      # Cap commit_index to what the log can actually provide, so we never
      # iterate past nil entries.  This matters when the state file's
      # commit_index was persisted before a snapshot truncated the log, or
      # when the node was killed before the log file had a chance to flush.
      replay_target = {@commit_index, @log.last_index}.min
      while @last_applied < replay_target
        @last_applied += 1
        entry = @log.entry_at(@last_applied)
        next unless entry
        # R-04 (#211): same validation as the live apply path. A poisoned
        # historical entry (e.g. a transaction-control statement forged
        # into the log before this fix) is skipped and logged — replay
        # must not execute it, and must not crash startup: @last_applied
        # has already advanced past it and replay continues below.
        if reason = apply_reject_reason(entry)
          log_apply_rejected(entry, reason)
          next
        end
        case entry.entry_type
        when "sql"
          next if entry.sql.empty?
          @sql_db.execute(entry.sql, [] of SQL::Value) rescue nil
        when "add"
          apply_add_node(entry)
        end
      end
      # Flush replayed entries and force-checkpoint into the main data file so a
      # second crash or replace_pager_from_file doesn't lose B-tree pages that
      # exist only in the WAL: pager commits below the auto-checkpoint
      # threshold leave them there, and a short replay may never reach it.
      @sql_db.flush_and_checkpoint
      save_persistent_state
    end

    # Apply a committed "add" entry. Idempotent — safe to call on leader
    # (which already added the peer before proposing) and on followers.
    private def apply_add_node(entry : LogEntry)
      if members = entry.members
        @mu.synchronize do
          install_config_locked(members)
          @pending_config_change = false
        end
        return
      end
      id          = entry.node_id    || return
      raft_addr   = entry.raft_addr  || return
      client_addr = entry.client_addr || ""
      if id == @node_id
        @mu.synchronize do
          adopt_self_member_locked(LogEntry::Member.new(id, raft_addr, client_addr))
          @awaiting_config = false
        end
        return
      end

      @mu.synchronize do
        # Defense in depth (#254): a replicated add entry with an
        # invalid/wildcard address is skipped unless a known-good local
        # address already exists for that member (upgrade from old logs).
        resolved = resolve_member_locked(LogEntry::Member.new(id, raft_addr, client_addr))
        return unless resolved
        unless @peers.has_key?(id)
          @peers[id] = resolved.raft_addr
          @client_peers[id] = resolved.client_addr
          if @role == Role::Leader
            @next_index[id]  = 1_i64
            @match_index[id] = 0_i64
          end
        end
        @awaiting_config = false
        @pending_config_change = false
        save_persistent_config
      end
    end

    # ── Snapshot support ─────────────────────────────────────────────────────

    # On restart, restore the SQL database from the snapshot file and advance
    # last_applied.  A valid snapshot is always applied — even when @last_applied
    # from the persisted state has advanced past the snapshot boundary — because
    # the snapshot is the only complete SQL state we have.  The alternative
    # (recreate_pager! + replay) would lose every table created before the log's
    # base_index.  replay_committed immediately catches the pager up to
    # @commit_index, so applying a slightly stale snapshot is always safe.
    private def apply_snapshot_if_present : Bool
      snap_path = @snapshot_path || return false
      resolved = resolve_snapshot(snap_path)
      return false unless resolved
      db_path, meta, generation = resolved
      if meta.last_included_index < @log.base_index
        raise RaftLog::CorruptError.new("cannot start: snapshot index #{meta.last_included_index} is older than compacted log base #{@log.base_index}")
      end
      _base_index, base_term = @log.base_state
      if meta.generation && meta.last_included_index == @log.base_index && base_term != meta.last_included_term
        raise RaftLog::CorruptError.new("cannot start: snapshot term #{meta.last_included_term} does not match compacted log base term #{base_term}")
      end

      # Copy the snapshot DB file over the pager's main DB file and reload.
      @sql_db.replace_pager_from_file(db_path)
      if (snapshot_members = meta.members) && !snapshot_members.empty?
        # Sanitize snapshot membership through the same validation as a live
        # install: a poisoned v0.9.0 snapshot (wildcard leader / empty client)
        # must not overwrite good explicit/existing addresses on startup (#254).
        install_config_locked(snapshot_members, persist: false)
      end
      @last_applied = meta.last_included_index
      @commit_index = {meta.last_included_index, @commit_index}.max
      @snapshot_last_index = meta.last_included_index
      @snapshot_generation = generation
      true
    end

    # Capture a snapshot of the current SQL state at @last_applied.
    # Called periodically by the leader from apply_committed.
    #
    # Lock scope is the hard part. The snapshot file copy is large and must not
    # run under @mu: heartbeats, AppendEntries and votes all need @mu, so a
    # multi-megabyte copy under the lock would stall them past the 2–4 s
    # election timeout. So the boundary is captured under @mu, all the slow file
    # I/O runs unlocked, and the log compaction is committed under @mu again.
    #
    # Between those two locked sections a connection fiber can append to or
    # truncate the log, so the boundary captured first may no longer describe
    # the same entry. The commit re-validates it (compact_to returns false when
    # the entry at snapshot_index is gone or has a different term) rather than
    # compacting a log that moved under us.
    private def take_snapshot
      snap_path = @snapshot_path || return

      # Capture the index and its term atomically with the snapshot marker.
      # @last_applied is written by this apply fiber, but handle_append_entries
      # and handle_install_snapshot reset it under @mu when the log is
      # truncated, so the read and the comparison must take @mu too.
      @mu.synchronize do
        index = @last_applied
        return if index <= @snapshot_last_index || index == 0
        t = @log.term_at(index)
        return if t == 0
      end
      gate_held = apply_gate_held_by_current?
      return unless gate_held || try_acquire_apply_gate
      begin
      @snapshot_mu.synchronize do
      # 1. Flush all dirty pages to the WAL, then checkpoint into the main file.
      @sql_db.flush_and_checkpoint
      snapshot_index, term = @mu.synchronize do
        index = @last_applied
        return if index <= @snapshot_last_index || index == 0
        t = @log.term_at(index)
        return if t == 0
        {index, t}
      end

      # 2. Stage the DB and its metadata as one new generation. Neither file
      #    is the canonical snapshot yet, so a crash here leaves the previous
      #    generation (if any) fully usable.
      db_path = @sql_db.pager.path
      return unless db_path && File.exists?(db_path)
      generation = @mu.synchronize do
        @snapshot_generation += 1
        @snapshot_generation
      end
      members_for_snapshot = @mu.synchronize { current_members_locked }
      gen_db_path, gen_meta_path, db_bytes, db_sha256 = stage_snapshot_generation(snap_path, generation, snapshot_index, term, members_for_snapshot) do |tmp_path|
        @sql_db.copy_db_file(tmp_path)
      end
      pointer = SnapshotPointer.new(generation, snapshot_index, term, File.basename(gen_db_path), db_bytes, db_sha256)

      # 3. Validate the boundary, publish the pointer (the single commit
      #    point for DB+metadata), and compact the log under one @mu hold.
      #    A connection fiber can have appended, truncated, or replaced the
      #    log while the copy ran; re-checking and committing atomically
      #    means a stale generation is never published nor older generations
      #    deleted before the boundary is known good. Canonical names and old
      #    generation cleanup happen after the lock, once committed.
      committed = @mu.synchronize do
        if @apply_reset || @last_applied < snapshot_index || @log.term_at(snapshot_index) != term
          false
        else
          write_json_atomic(snapshot_pointer_path(snap_path), pointer.to_json)
          if @log.compact_to(snapshot_index, term)
            # 4. Persist state with @last_applied capped to snapshot_index so that
            #    apply_snapshot_if_present on restart finds
            #    meta.last_included_index >= @last_applied and applies the snapshot.
            #    Without this the persisted @last_applied (advanced by the apply loop)
            #    would exceed the snapshot boundary, causing the node to skip the
            #    snapshot and run with stale pager state.
            #
            #    The cap/restore and the state write stay under @mu: another fiber
            #    resets @last_applied, and persisting a half-updated marker would
            #    let a restart resume from the wrong index.
            @snapshot_last_index = snapshot_index
            @snapshot_generation = generation
            actual_applied = @last_applied
            @last_applied = snapshot_index
            save_persistent_state
            @last_applied = actual_applied
            true
          else
            false
          end
        end
      end
      return unless committed
      export_canonical_snapshot(snap_path, gen_db_path, gen_meta_path)
      cleanup_old_snapshot_generations(snap_path, generation)
      end
      ensure
        release_apply_gate unless gate_held
      end
    end

    # Send a snapshot to a follower that is behind the snapshot boundary.
    # The file is split into SNAPSHOT_CHUNK_SIZE-byte chunks; each chunk is a
    # separate InstallSnapshot RPC.  The follower reassembles to a temp file and
    # applies it only when done=true arrives.
    private def send_install_snapshot(peer_id : String)
      addr = @mu.synchronize { @peers[peer_id]? } || return
      snap_path = @snapshot_path || return

      # Capture metadata and make a stable local copy of the snapshot file while
      # holding @mu, so a concurrent take_snapshot cannot replace snap_path between
      # the metadata read and the file open (TOCTOU fix).
      local_copy = snap_path + ".send_#{peer_id}"
      term, last_inc_idx, last_inc_term, members_for_send = @mu.synchronize do
        idx = @snapshot_last_index
        return if idx == 0
        resolved = resolve_snapshot(snap_path)
        return unless resolved
        resolved_path, resolved_meta, _resolved_generation = resolved
        return if resolved_meta.last_included_index != idx
        db_bytes = resolved_meta.db_bytes
        return if db_bytes && db_bytes > MAX_SNAPSHOT_TRANSFER_SIZE
        File.copy(resolved_path, local_copy) rescue return
        {@current_term, idx, resolved_meta.last_included_term, resolved_meta.members || current_members_locked}
      end

      buf = Bytes.new(SNAPSHOT_CHUNK_SIZE)

      File.open(local_copy, "rb") do |f|
        file_size = f.size
        return if file_size > MAX_SNAPSHOT_TRANSFER_SIZE
        loop do
          n = f.read(buf)
          break if n == 0

          chunk_offset = f.pos.to_i64 - n
          done = f.pos >= file_size

          encoded = Base64.strict_encode(buf[0, n])
          msg = InstallSnapshot.new(term, @node_id, last_inc_idx, last_inc_term,
                                    encoded, chunk_offset, done, members_for_send)
          raw = send_append_entries(addr, msg.to_wire)
          return unless raw

          reply = expect_reply_type(raw, "InstallSnapshotReply", InstallSnapshotReply)
          return unless reply
          @mu.synchronize do
            # R-03 (#210): an implausible reply term is ignored entirely —
            # no step-down/adoption/persistence, and no match advance.
            if implausible_term_locked?(reply.term)
              return
            elsif reply.term > @current_term
              step_down_locked(reply.term)
              return
            end
            return unless @role == Role::Leader && @current_term == term
            return unless reply.success

            if done
              @match_index[peer_id] = last_inc_idx if last_inc_idx > (@match_index[peer_id]? || 0_i64)
              @next_index[peer_id]  = last_inc_idx + 1
              @peer_compacted_base.delete(peer_id)
              advance_commit_index_locked
            end
          end

          break if done
        end
      end
    rescue
    ensure
      File.delete(local_copy.not_nil!) rescue nil if local_copy
    end

    # S-08 (#246): the assembled-snapshot scratch file used to be the
    # predictable `<snapshot>.transfer` — or, with no data dir, the
    # world-writable /tmp/raft_snapshot_transfer.db.transfer — which a
    # local attacker could pre-plant (symlink/hardlink) to redirect the
    # follower's writes or feed it a forged snapshot body. Transfers now
    # assemble into a File.tempfile (O_EXCL, random suffix, 0600) created
    # in the snapshot's own directory when there is one (same filesystem
    # for the later generation copy; the 0700 data dir / 0600 file keep
    # other local users out), else in the system tempdir. The path is
    # remembered on the instance (@transfer_tmp_path) because the whole
    # transfer is serialized by @xfer_mu, and is deleted on completion,
    # rejection, stop, and supersede. File.tempfile creates the empty
    # file; the offset-0 chunk write truncates it (same owner-only file
    # in our own directory, never a symlink target we did not create).
    private def new_transfer_tmp_path : String
      if snap = @snapshot_path
        dir = File.dirname(snap)
        File.tempfile(".raft_snapshot.", ".transfer", dir: dir).tap { |f| f.close }.path
      else
        File.tempfile("raft_snapshot_transfer-", ".transfer").tap { |f| f.close }.path
      end
    end

    # Delete the live transfer file, if any. Caller holds @xfer_mu (the
    # init-time sweep runs before the node is shared). Clears the stored
    # path only when it still names the file being deleted.
    private def delete_transfer_file_locked : Nil
      if path = @transfer_tmp_path
        @transfer_tmp_path = nil
        File.delete(path) rescue nil
      end
      nil
    end

    # Init-time sweep for transfer assemblages from a previous life of
    # this node: the current random tempfile name plus the legacy
    # predictable `<snapshot>.transfer` name.
    private def cleanup_stale_transfer_files : Nil
      if snap = @snapshot_path
        dir = File.dirname(snap)
        Dir.glob(File.join(dir, ".raft_snapshot.*.transfer")).each do |path|
          File.delete(path) rescue nil
        end
        File.delete(snap + ".transfer") rescue nil
      end
      nil
    end

    # Structural pre-validation of an assembled snapshot transfer, run
    # before Phase 3 touches any live state (see handle_install_snapshot).
    # This is deliberately a *decode precheck*, not a full open: full
    # validation (catalog/btree walk) still happens in
    # replace_pager_from_file, but the cheap rejects below -- a missing/
    # too-short file, wrong magic, an unknown (newer or JSON-v1) format
    # version, a non-page-aligned size -- catch garbage, truncated, and
    # not-even-a-database transfers without ever closing the live pager.
    # The version ceiling mirrors Pager#load_header; keep it in sync with
    # Storage::DB_VERSION/DB_VERSION_JSON there.
    private def valid_snapshot_file?(path : String) : Bool
      return false unless File.exists?(path)
      size = File.size(path)
      header_size = Storage::DB_HEADER_SIZE.to_i64
      page_size = Storage::PAGE_SIZE.to_i64
      return false if size < header_size
      return false unless (size - header_size) % page_size == 0

      File.open(path, "r") do |f|
        buf = Bytes.new(header_size.to_i32)
        return false unless f.read_fully?(buf)
        return false unless String.new(buf[Storage::DB_MAGIC_OFFSET, 8]) == Storage::DB_MAGIC
        version = IO::ByteFormat::LittleEndian.decode(UInt32, buf[Storage::DB_VER_OFFSET, 4])
        return false if version == Storage::DB_VERSION_JSON
        return false if version > Storage::DB_VERSION
        true
      end
    rescue
      false
    end

    # Prefix check for the first chunk of a transfer: the assembled file
    # must at least start with the DB header minimum (magic + version
    # fields within the first bytes). Rejecting here avoids writing a
    # multi-chunk garbage transfer to disk at all. A first chunk smaller
    # than the magic cannot be judged yet and is left to the full
    # precheck at completion; a first chunk that already contradicts the
    # magic is rejected immediately.
    private def valid_snapshot_prefix?(path : String) : Bool
      return true unless File.exists?(path)
      File.open(path, "r") do |f|
        probe = Bytes.new(8)
        read = f.read(probe)
        return true if read < 8
        String.new(probe) == Storage::DB_MAGIC
      end
    rescue
      true # unreadable right now: let the completion precheck decide
    end

    # Caller must hold @mu (and, for deletion, @xfer_mu).
    private def reset_xfer_locked : Nil
      @xfer_index = 0_i64
      @xfer_inc_term = 0_i64
      @xfer_leader_id = nil
      @xfer_term = 0_i64
      @xfer_offset = 0_i64
    end

    # Handle one InstallSnapshot chunk from a leader.
    # Non-final chunks (done=false) are appended to a .transfer temp file.
    # The final chunk (done=true) fsyncs the assembled file and applies it.
    #
    # The whole handler runs under @xfer_mu, acquired before @mu. Previously
    # @mu covered only validation and the file write ran unlocked, so two
    # leaders' chunks could interleave on the shared .transfer file (each
    # validated against state the other had already advanced) and corrupt
    # it. Serializing on @xfer_mu keeps @mu hold times unchanged except for
    # brief validation/commit sections; the slow writes and final apply run
    # under @xfer_mu alone, so heartbeats and votes are not stalled, and a
    # second leader's chunks simply wait, then fail the identity check
    # against the now-current @current_term / active transfer.
    private def handle_install_snapshot(msg : InstallSnapshot) : InstallSnapshotReply
      @xfer_mu.synchronize { handle_install_snapshot_locked(msg) }
    end

    private def handle_install_snapshot_locked(msg : InstallSnapshot) : InstallSnapshotReply
      # S-08 (#246): adopt the per-transfer tempfile allocated by the
      # offset-0 chunk that started (or restarted) this transfer. A
      # continuation chunk with no live transfer was rejected above
      # without allocating one; fall back to a fresh tempfile so the
      # file ops below stay total (the reject returns first anyway).
      # NOTE: allocated lazily inside Phase 1 (only when a chunk actually
      # starts/restarts a transfer) so rejected pre-validation chunks
      # never create a tempfile at all.
      tmp_path = @transfer_tmp_path

      # ── Phase 1: validate and update in-memory transfer state (under @mu) ──
      chunk, current_term, reject, discard_partial = @mu.synchronize do
        if msg.term < @current_term || implausible_term_locked?(msg.term)
          # R-03 (#210): stale terms, and implausibly high terms, are both
          # rejected before any adoption, transfer-state, or persistence.
          {Bytes.empty, @current_term, true, false}
        elsif !member_locked?(msg.leader_id) && !joining_config_locked?(msg.leader_id, msg.members)
          {Bytes.empty, @current_term, true, false}
        elsif msg.last_included_index < 0 || msg.last_included_term < 0 || msg.offset < 0
          {Bytes.empty, @current_term, true, true}
        elsif msg.last_included_index > MAX_SNAPSHOT_INDEX ||
              msg.last_included_term > msg.term ||
              msg.offset > MAX_SNAPSHOT_TRANSFER_SIZE
          # R-05 (#212): sanity-bound the snapshot boundary *before* any
          # adoption, transfer state, heartbeat, or persistence. The
          # index ceiling (see MAX_SNAPSHOT_INDEX) rejects the
          # overflow-class values that bricked followers: index+1 at
          # Int64::MAX overflowed in Phase 3 *after* replace_pager_from_file
          # and the generation pointer were already committed, pinning
          # @last_applied/@commit_index at MAX across restarts so nothing
          # ever applied again. A last_included_term ahead of the sending
          # term is likewise impossible for a legitimate leader (the
          # included entry was written at a term <= the leader's current
          # term). The offset ceiling rejects chunks that can never be
          # accepted up front, instead of after base64 decode. All three
          # discard any partial transfer file, like the negative checks.
          {Bytes.empty, @current_term, true, true}
        elsif msg.last_included_index <= @commit_index && msg.last_included_index <= @log.last_index
          # Already covered by committed state (including an exact-duplicate
          # snapshot): reject before touching the transfer file so a delayed
          # snapshot cannot roll the node back or needlessly replace the pager.
          {Bytes.empty, @current_term, true, false}
        else
          was_leader = @role == Role::Leader
          higher_term = msg.term > @current_term
          step_down_locked(msg.term) if higher_term

          # R-06 (#213): no @last_heartbeat reset here — pre-validation the
          # chunk may still be rejected atomically below (identity/offset/
          # size), and a rejected transfer must not suppress elections.
          # The timer resets only when the chunk is accepted (below), and
          # again when the assembled snapshot installs (Phase 3).
          @role = Role::Follower
          @leader_id = msg.leader_id
          # Same-term InstallSnapshot from another leader ends this node's
          # leadership just like AppendEntries (issue #93); higher-term
          # step_down_locked already failed pending waiters.
          fail_all_pending_locked if was_leader && !higher_term

          # A transfer is identified by (leader, term, last_included_index,
          # last_included_term). Only the first chunk (offset 0) of a new
          # identity starts a fresh .transfer, and only once no transfer is
          # in progress or it supersedes the active one (newer index, or
          # same index at a newer term from a newer leader term). A stale or
          # competing first chunk is rejected without touching the file, so
          # the legitimate leader resends and completes; the old behaviour
          # of restarting on any offset-0 chunk let two leaders clobber
          # each other's assembly mid-flight.
          active = !@xfer_leader_id.nil?
          same_identity = active &&
                          @xfer_leader_id == msg.leader_id &&
                          @xfer_term == msg.term &&
                          @xfer_index == msg.last_included_index &&
                          @xfer_inc_term == msg.last_included_term
          supersedes = !active ||
                       (!same_identity &&
                        (msg.last_included_index > @xfer_index ||
                         (msg.last_included_index == @xfer_index && msg.term > @xfer_term)))

          # An offset-0 chunk for the same identity is a legitimate restart
          # (the leader lost a chunk reply and retried from the start), so it
          # resets progress instead of failing the offset check once.
          if msg.offset == 0 && (supersedes || same_identity)
            # S-08 (#246): every fresh transfer assembles into its own
            # unpredictable, O_EXCL-created tempfile (see
            # new_transfer_tmp_path); the previous transfer's file (if
            # any) is dropped first, still under @xfer_mu + @mu here.
            delete_transfer_file_locked
            @transfer_tmp_path = new_transfer_tmp_path
            tmp_path = @transfer_tmp_path
            reset_xfer_locked
            @xfer_leader_id      = msg.leader_id
            @xfer_term           = msg.term
            @xfer_index          = msg.last_included_index
            @xfer_inc_term       = msg.last_included_term
          end

          identified = @xfer_leader_id == msg.leader_id &&
                       @xfer_term == msg.term &&
                       @xfer_index == msg.last_included_index &&
                       @xfer_inc_term == msg.last_included_term

          decoded = Bytes.empty
          accepted = identified && msg.offset == @xfer_offset && msg.offset >= 0
          if accepted
            begin
              decoded = Base64.decode(msg.data)
            rescue
              accepted = false
            end
            # Checked form: msg.offset is sender-controlled, so compute
            # the remaining budget instead of offset + size, which could
            # overflow before the comparison (R-05, #212). The Phase 1
            # ceiling already bounds offset <= MAX_SNAPSHOT_TRANSFER_SIZE,
            # but the subtraction form stays correct on its own. (The
            # accepted-branch `@xfer_offset = msg.offset + decoded.size`
            # below is likewise safe: it is only reached when this check
            # passed, so the sum is <= MAX_SNAPSHOT_TRANSFER_SIZE.)
            if accepted && decoded.size.to_i64 > MAX_SNAPSHOT_TRANSFER_SIZE - msg.offset
              accepted = false
            end
          end

          if accepted
            @xfer_offset = msg.offset + decoded.size.to_i64
            # R-06 (#213): the chunk passed identity/offset/size validation
            # and transfer progress was recorded — a genuine leader is
            # driving this transfer, so reset the election timer.
            @last_heartbeat = Time.instant
            {decoded, @current_term, false, false}
          else
            # Reject atomically with the validation: clear identity and drop
            # the partial file (still under @xfer_mu, so no writer races it)
            # so a rejected transfer leaves nothing behind to be applied.
            reset_xfer_locked
            {Bytes.empty, @current_term, true, true}
          end
        end
      end
      if reject
        delete_transfer_file_locked if discard_partial
        return InstallSnapshotReply.new(current_term, false)
      end

      # ── Phase 2: write chunk to disk (serialized by @xfer_mu) ───────────────
      tmp_path = tmp_path || new_transfer_tmp_path
      @transfer_tmp_path = tmp_path
      begin
        if msg.offset == 0
          File.open(tmp_path, "wb") { |f| f.write(chunk) }
        else
          File.open(tmp_path, "r+b") do |f|
            f.seek(msg.offset)
            f.write(chunk)
          end
        end
      rescue ex
        @mu.synchronize { reset_xfer_locked }
        delete_transfer_file_locked
        STDERR.puts "[#{@node_id}] snapshot chunk write failed: #{ex.class}: #{ex.message}"
        return InstallSnapshotReply.new(current_term, false)
      end

      # Non-final chunk: acknowledge and wait for the next one.
      unless msg.done
        # Cheap precheck on the first chunk (see valid_snapshot_prefix?):
        # a transfer whose head is not a TrashPandaDB file can never
        # install, so reject it now instead of assembling up to 1 GiB of
        # garbage on disk first.
        if msg.offset == 0 && !valid_snapshot_prefix?(tmp_path)
          @mu.synchronize { reset_xfer_locked }
          delete_transfer_file_locked
          return InstallSnapshotReply.new(current_term, false)
        end
        return InstallSnapshotReply.new(current_term, true)
      end

      # ── Phase 3: stage and publish before touching live state ─────────────
      # Defense in depth (#254): validate snapshot membership before any live
      # state (pager, log, config) is touched. A non-self member with no valid
      # raft/client address anywhere makes the snapshot permanently unusable,
      # so reject it instead of letting an unroutable member poison routing.
      membership = nil.as(Array(LogEntry::Member)?)
      if members = msg.members
        membership = @mu.synchronize do
          sanitize_members_locked(members, reject_unresolvable: true, adopt_self: false)
        end
        unless membership
          @mu.synchronize { reset_xfer_locked }
          delete_transfer_file_locked
          return InstallSnapshotReply.new(current_term, false)
        end
      end
      gate_held = apply_gate_held_by_current?
      unless gate_held || try_acquire_apply_gate
        @mu.synchronize { reset_xfer_locked }
        delete_transfer_file_locked
        return InstallSnapshotReply.new(current_term, false)
      end
      begin
        # R-05 (#212): every overflow-prone computation on the
        # sender-supplied boundary happens *before* any side effect.
        # The Phase 1 ceiling (MAX_SNAPSHOT_INDEX) already guarantees
        # this +1 cannot overflow; computing it once, up front, means no
        # failure below can surface as a mid-commit OverflowError after
        # the pager/pointer are swapped (the old Int64::MAX brick).
        next_index = msg.last_included_index + 1
        # Full pre-validation before anything live is touched: the
        # assembled transfer must be a structurally plausible DB file
        # (magic, known version, page-aligned size). Without this, the
        # first failure surfaced inside replace_pager_from_file -- after
        # the live pager had already been closed and its file copied over
        # (H-01) -- leaving the node serving a replaced/garbage database
        # while its log markers still described the old entries.
        unless valid_snapshot_file?(tmp_path)
          @mu.synchronize { reset_xfer_locked }
          delete_transfer_file_locked
          return InstallSnapshotReply.new(current_term, false)
        end
        File.open(tmp_path, "r") { |f| f.fsync }
        # Commit ordering (R-05, #212), mirroring take_snapshot's commit
        # block so a crash or exception at any step leaves a restartable
        # node instead of pointer/meta describing uncommitted state:
        #   1. stage the new generation's files (unreachable: no pointer
        #      names them yet) and swap the live pager. A failure here
        #      leaves the published pointer, the Raft log, and the
        #      persisted markers describing the *old* snapshot, and
        #      apply_snapshot_if_present restores that old generation
        #      over the pager file on restart.
        #   2. under one @mu hold: publish the pointer (the durable
        #      commit point naming the staged generation), install the
        #      log boundary, then persist the advanced markers. A crash
        #      between publish and install restarts from the new
        #      snapshot with the old log (meta index >= log base);
        #      between install and persist it restarts from the new
        #      snapshot with the new log base and the old markers,
        #      which apply_snapshot_if_present reconciles. There is no
        #      window where the log base has advanced past a stale
        #      pointer (which boot would reject as corrupt).
        #   3. export canonical names / clean old generations after the
        #      lock (best-effort; resolve_snapshot uses the pointer).
        generation = 0_i64
        gen_db_path : String? = nil
        gen_meta_path : String? = nil
        pointer : SnapshotPointer? = nil
        if snap_path = @snapshot_path
          generation = @mu.synchronize do
            # Checked +1: a generation counter at the ceiling must fail
            # here, before staging, not wrap mid-commit (R-05).
            raise "snapshot generation counter exhausted" if @snapshot_generation == Int64::MAX
            @snapshot_generation += 1
            @snapshot_generation
          end
          staged_db_path, staged_meta_path, db_bytes, db_sha256 = stage_snapshot_generation(snap_path, generation, msg.last_included_index, msg.last_included_term, membership) do |staged_tmp_path|
            File.copy(tmp_path, staged_tmp_path)
            File.open(staged_tmp_path, "r") { |f| f.fsync }
          end
          gen_db_path = staged_db_path
          gen_meta_path = staged_meta_path
          pointer = SnapshotPointer.new(generation, msg.last_included_index, msg.last_included_term, File.basename(staged_db_path), db_bytes, db_sha256)
        end
        @sql_db.replace_pager_from_file(tmp_path)
        @mu.synchronize do
          reset_xfer_locked
          fail_pending_from_locked(next_index, "log overwritten by installed snapshot at index #{next_index}")
          # Pointer publish precedes the log install inside this hold
          # (see ordering note above); the staged generation is already
          # durable, so publishing only renames the pointer file.
          if (snap = @snapshot_path) && (ptr = pointer)
            publish_snapshot_generation(snap, ptr)
          end
          preserved = if msg.last_included_index >= @log.base_index &&
                         msg.last_included_index <= @log.last_index &&
                         @log.term_at(msg.last_included_index) == msg.last_included_term
                        @log.entries_after(msg.last_included_index)
                      else
                        [] of LogEntry
                      end
          @log.install_snapshot(msg.last_included_index, msg.last_included_term, preserved)
          if members = membership
            install_config_locked(members, persist: true, reject_unresolvable: true)
          end
          @commit_index        = Math.max(@commit_index, msg.last_included_index)
          @last_applied        = msg.last_included_index
          @snapshot_last_index = msg.last_included_index
          @snapshot_generation = generation if generation > 0
          @apply_reset = true if @last_applied > @log.last_index
          save_persistent_state
        end
        # Step 3 (ordering note above): refresh the canonical
        # raft_snapshot.db/.json names and drop superseded generations
        # now that the install is committed. Both helpers are
        # best-effort/rescue-internal, so a failure here cannot fail the
        # install; resolve_snapshot reads through the pointer either way.
        if (snap = @snapshot_path) && generation > 0 && (gdb = gen_db_path) && (gmeta = gen_meta_path)
          export_canonical_snapshot(snap, gdb, gmeta)
          cleanup_old_snapshot_generations(snap, generation)
        end
        notify_applied_progress
        InstallSnapshotReply.new(current_term, true)
      rescue ex
        @mu.synchronize { reset_xfer_locked }
        delete_transfer_file_locked
        STDERR.puts "[#{@node_id}] installing snapshot failed: #{ex.class}: #{ex.message}"
        InstallSnapshotReply.new(current_term, false)
      ensure
        delete_transfer_file_locked
        release_apply_gate unless gate_held
      end
    end

    # ── Persistent state ──────────────────────────────────────────────────────

    private def save_persistent_state
      path = @state_path || return
      state = PersistentState.new(@current_term, @voted_for, @commit_index, @last_applied)
      write_json_atomic(path, state.to_json)
    rescue ex
      STDERR.puts "[#{@node_id}] FATAL: could not persist Raft state: #{ex.class}: #{ex.message}"
      raise ex
    end

    # An absent file is legitimate (fresh node, never persisted). But an
    # existing file we cannot parse must fail loudly: silently resetting
    # current_term to 0 and voted_for to nil would let this node vote again
    # in a term it already voted in and rejoin at term 0, breaking Raft's
    # election safety. write_json_atomic writes via tmp+rename+dir fsync, so
    # a torn file here is genuine corruption, not a crash remnant.
    private def load_persistent_state
      path = @state_path || return
      return unless File.exists?(path)
      state = PersistentState.from_json(File.read(path))
      @current_term = state.current_term
      @voted_for    = state.voted_for
      @commit_index = state.commit_index
      @last_applied = state.last_applied
    rescue ex
      raise RaftLog::CorruptError.new(
        "cannot load persistent Raft state from #{path}: #{ex.message || ex.class.name}." \
        "Refusing to start with a reset term/vote; fix or remove the corrupt file explicitly."
      )
    end

    # ── Networking ────────────────────────────────────────────────────────────

    # AppendEntries over a persistent length-prefixed connection (issue #96,
    # the 50ms heartbeat hot path): one connection per peer address, one RPC
    # in flight, request/response paired by the connection itself. Falls
    # back to the legacy per-RPC line protocol when the peer does not speak
    # frames: a framed attempt that fails is retried once as a legacy line
    # RPC (the request may never have reached the peer). Only a framed
    # timeout followed by a successful legacy reply marks the address
    # legacy-only -- and only until LEGACY_PROBE_INTERVAL elapses -- so an
    # idle close, peer restart, or transient error cannot permanently
    # downgrade a framed peer. Any failure drops the framed connection (half-
    # read reply bytes could desync the stream, and AppendEntries is
    # idempotent, so the next heartbeat tick re-sends). Votes and snapshots
    # stay on send_rpc for now; the server loops framed connections, so
    # migrating them later needs no protocol change.
    private def send_append_entries(addr : String, wire : String) : String?
      return send_rpc(addr, wire) if legacy_peer?(addr)

      conn = peer_connection(addr)
      return send_rpc(addr, wire) unless conn # oversized frame; legacy path

      timed_out = false
      result = conn.mu.synchronize do
        reply = framed_rpc(conn.sock, wire)
        reply.nil? ? nil : reply
      rescue IO::TimeoutError
        timed_out = true
        nil
      rescue
        nil
      end
      return result if result.is_a?(String)

      drop_peer_connection(addr, conn)
      conn.legacy = true
      reply = send_rpc(addr, wire)
      mark_legacy_peer(addr) if reply && timed_out
      reply
    end

    # Dial a peer by IP literal only (C-01 residual). This method must
    # never resolve a hostname synchronously:
    #
    # * Crystal's `TCPSocket.new(host, ..., dns_timeout:)` DOES bound the
    #   resolver, but on the musl/static build the C-01 report reproduced
    #   against, resolution ran on the calling fiber and a dead hostname
    #   peer still consumed the whole RPC budget before every election
    #   round. A numeric connect, by contrast, has exactly one bounded
    #   syscall (connect_timeout) and no resolver involvement at all.
    # * So hostname peers are resolved ONLY by resolve_configured_peers,
    #   which now runs each lookup in its own spawned fiber (see below):
    #   a stuck resolver parks one throwaway fiber, never an election,
    #   replication, or peer-connection fiber, and never under
    #   @peer_conns_mu (peer_connection already dials outside that lock).
    #
    # Callers therefore see a plain "cannot dial yet" nil for an
    # uncached hostname peer -- exactly like a refused connection -- and
    # the next heartbeat/election round retries once the background
    # resolution lands in @resolved_peer_ips. Only the first sighting of
    # a hostname triggers a lookup; `allow_hostname` is retained for
    # call-site compatibility (peer_connection passes false because the
    # persistent-connection path must not pay a resolution attempt per
    # heartbeat for a peer that has no cached IP yet).
    private def dial_peer(addr : String, allow_hostname : Bool = true) : TCPSocket?
      host = ""
      port = ""
      cached_ip = nil.as(String?)
      begin
        host, port = split_addr(addr)
        cached_ip = @resolved_peer_ips_mu.synchronize { @resolved_peer_ips[host]? }
        # Numeric-literal hosts need no cache and no resolution: dial them
        # directly (this is also what keeps the 127.0.0.1 in-process specs
        # free of any resolver involvement).
        target = cached_ip || (numeric_host?(host) ? host : nil)
        unless target
          resolve_peer_async(host, port) if allow_hostname
          return nil
        end

        sock = TCPSocket.new(target, port.to_i, connect_timeout: RPC_CONNECT_TIMEOUT_MS.milliseconds)
        sock.read_timeout = RPC_READ_TIMEOUT_MS.milliseconds
        sock.write_timeout = RPC_WRITE_TIMEOUT_MS.milliseconds
        sock
      rescue
        # A failed connect may mean a restarted peer now has a different IP.
        # Refresh in the background (throttled) instead of deferring to a
        # manual restart or evicting on every dial (which would hammer DNS).
        schedule_peer_resolution_refresh(host, port) if cached_ip
        nil
      end
    end

    # True for dotted-quad IPv4 literals (and bracketed/colon IPv6 forms,
    # which split_addr leaves intact only for the bracketed spelling).
    # Hostnames never match: labels contain letters/hyphens.
    private def numeric_host?(host : String) : Bool
      return true if host.includes?(':')
      parts = host.split('.')
      return false unless parts.size == 4
      parts.all? do |part|
        !part.empty? && part.size <= 3 && part.bytes.all? { |b| b >= '0'.ord && b <= '9'.ord } &&
          (part == "0" || !part.starts_with?('0')) && part.to_i <= 255
      end
    rescue
      false
    end

    # Hostname currently being resolved in the background (one fiber per
    # host; guarded by @resolving_peers_mu). A stuck resolver parks its
    # fiber here -- bounded by the resolver itself inside
    # Socket::Addrinfo.resolve -- and no other fiber ever waits on it.
    @resolving_peers = Set(String).new
    @resolving_peers_mu = Mutex.new

    # Kick off (once per host) a background resolution of `host` whose
    # result lands in @resolved_peer_ips. Never blocks the caller.
    private def resolve_peer_async(host : String, port : String) : Nil
      return if numeric_host?(host)
      already = @resolving_peers_mu.synchronize do
        if @resolving_peers.includes?(host)
          true
        else
          @resolving_peers.add(host)
          false
        end
      end
      return if already
      spawn do
        infos = Socket::Addrinfo.resolve(host, port, type: Socket::Type::STREAM, protocol: Socket::Protocol::TCP)
        info = infos.find { |i| !i.ip_address.address.includes?(':') } || infos.first?
        if info
          @resolved_peer_ips_mu.synchronize { @resolved_peer_ips[host] = info.ip_address.address }
        end
      rescue
        # Unresolvable right now (dead peer's DNS name, NXDOMAIN during
        # rollout, ...). The host leaves @resolving_peers below, so the
        # next dial retries; elections meanwhile proceed on cached
        # peers / majority without this one.
      ensure
        @resolving_peers_mu.synchronize { @resolving_peers.delete(host) }
      end
    end

    # Schedule a throttled background re-resolution after a cached peer IP
    # fails to connect. Keeps using the stale IP for fast failure until the
    # lookup lands a new address, and bounds lookups to once per host per
    # second so a dead peer cannot trigger one on every heartbeat/RPC.
    private def schedule_peer_resolution_refresh(host : String, port : String) : Nil
      return if numeric_host?(host)
      now = Time.instant
      due = @resolved_peer_ips_mu.synchronize do
        if (retry_at = @peer_resolve_retry_at[host]?) && now < retry_at
          false
        else
          @peer_resolve_retry_at[host] = now + 1.second
          true
        end
      end
      resolve_peer_async(host, port) if due
    end

    private def peer_connection(addr : String) : PeerConnection?
      existing = @peer_conns_mu.synchronize { @peer_conns[addr]? }
      return existing if existing
      sock = dial_peer(addr, allow_hostname: false) || return nil
      conn = PeerConnection.new(sock)
      @peer_conns_mu.synchronize do
        if current = @peer_conns[addr]?
          sock.close rescue nil
          return current
        end
        @peer_conns[addr] = conn
      end
      conn
    rescue
      nil
    end

    private def drop_peer_connection(addr : String, conn : PeerConnection)
      @peer_conns_mu.synchronize do
        @peer_conns.delete(addr) if @peer_conns[addr]?.same?(conn)
      end
      conn.sock.close rescue nil
    end

    private def legacy_peer?(addr : String) : Bool
      @peer_conns_mu.synchronize do
        if until_time = @legacy_peers[addr]?
          return true if Time.instant < until_time
          @legacy_peers.delete(addr)
        end
        false
      end
    end

    private def mark_legacy_peer(addr : String)
      @peer_conns_mu.synchronize { @legacy_peers[addr] = Time.instant + LEGACY_PROBE_INTERVAL }
    end

    private def close_accepted_sockets
      socks = @accepted_mu.synchronize do
        drained = @accepted_socks.to_a
        @accepted_socks.clear
        drained
      end
      socks.each { |s| s.close rescue nil }
    end

    private def close_peer_connections
      conns = @peer_conns_mu.synchronize do
        drained = @peer_conns.values
        @peer_conns.clear
        drained
      end
      conns.each { |c| c.sock.close rescue nil }
    end

    # One framed request/response on an established connection. The caller
    # holds the connection lock, so the reply read below can only belong to
    # this request. Returns nil on EOF before any reply byte; raises on
    # timeout or a mid-reply drop, either of which desyncs the stream, so
    # the caller must drop the connection rather than reuse it.
    #
    # R-10 (#220) strict one-reply-per-request: request ids would only be
    # cheap if every reply schema carried one — they do not — so instead
    # the typed reply check at each call site (expect_reply_type) covers
    # the "wrong reply to this request" case, and here a second frame
    # already queued when the first reply is read means the peer wrote
    # more than one reply per request: those bytes would otherwise be
    # read as the NEXT request's reply and silently desync correlation.
    # Raise (protocol error) so send_append_entries drops the connection
    # and re-dials; the just-read first reply is discarded with it rather
    # than applied to a possibly-mispaired request, mirroring the
    # mid-reply-drop path above and costing only one heartbeat retry.
    private EXTRA_FRAME_PEEK_TIMEOUT = 25.milliseconds

    # Crystal sockets expose no ready?/peek, so framed_rpc probes with a
    # short-timeout 1-byte read (extra_frame_queued?): a timeout means the
    # peer sent exactly one reply (verified), while any byte read means a
    # second frame was already queued. The probed byte belongs to that
    # extra frame, which is a protocol error -- the caller drops the
    # connection, so the byte never needs to be pushed back.
    private def framed_rpc(sock : TCPSocket, wire : String) : String?
      payload = encrypt_frame_bytes(wire, Cipher::DIRECTION_REQUEST)
      return nil if payload.size > MAX_FRAME_SIZE
      write_framed(sock, payload)
      raw = read_frame_from_socket(sock, nil)
      return nil unless raw
      return decrypt_frame_bytes(raw, Cipher::DIRECTION_REPLY, expect_sender: false) unless extra_frame_queued?(sock)
      @log_io.puts "[#{@node_id}] R-10: peer sent extra framed reply (strict one-reply-per-request); dropping connection"
      raise "peer sent extra framed reply (protocol error)"
    end

    # True when bytes are already queued/buffered on `sock` (a second
    # reply frame was written for the request just answered). Uses a
    # short read timeout so a clean single reply costs ~25 ms on the
    # heartbeat path only when the peer is silent; any byte read here is
    # a protocol error and the connection is dropped by the caller, so
    # the consumed byte never needs to be pushed back.
    private def extra_frame_queued?(sock : TCPSocket) : Bool
      # Locally closed (teardown/stop raced the heartbeat): nothing is
      # queued; the caller's drop-and-redial path handles the dead
      # connection, and logging an R-10 protocol error here would be
      # spurious noise for a clean shutdown.
      return false if sock.closed?
      previous = sock.read_timeout
      sock.read_timeout = EXTRA_FRAME_PEEK_TIMEOUT
      begin
        buf = Bytes.new(1)
        n = sock.read(buf)
        n > 0
      rescue IO::TimeoutError
        false
      rescue
        # Local close raced the peek: not a protocol error either.
        return false if sock.closed?
        # EOF/reset while peeking: treat as queued so the caller drops
        # and re-dials rather than trusting a half-dead stream.
        true
      ensure
        sock.read_timeout = previous rescue nil
      end
    end

    private def write_framed(sock : TCPSocket, payload : Bytes)
      header = Bytes.new(4)
      len = payload.size.to_u32
      header[0] = (len >> 24).to_u8
      header[1] = (len >> 16).to_u8
      header[2] = (len >> 8).to_u8
      header[3] = len.to_u8
      sock.write(header)
      sock.write(payload) if payload.size > 0
      sock.flush
    end

    # Read one frame. `first_byte` carries an already-consumed length byte
    # on the server's first frame; nil means read the length fresh (client
    # side, and every server frame after the first). Returns nil only on a
    # clean EOF before the first length byte; a truncated frame raises so
    # the caller tears the connection down instead of interpreting garbage.
    private def read_frame_from_socket(sock : TCPSocket, first_byte : UInt8?, deadline : Time::Instant? = nil) : Bytes?
      header = Bytes.new(4)
      if fb = first_byte
        header[0] = fb
        read_exactly(sock, header[1, 3], deadline)
      else
        return nil if read_exactly(sock, header, deadline) == 0
      end
      len = (header[0].to_u32 << 24) | (header[1].to_u32 << 16) |
            (header[2].to_u32 << 8) | header[3].to_u32
      raise "frame too large: #{len}" if len > MAX_FRAME_SIZE
      # R-07 (#217): read the payload incrementally instead of allocating
      # the full claimed length up front. The buffer grows only with
      # bytes actually received (bounded by MAX_FRAME_SIZE), and the
      # connection deadline is re-checked between chunks so a slowloris
      # drip cannot hold the partially-filled buffer past the total
      # lifetime. Sender-side reads (deadline nil) keep the per-read
      # socket timeout as their only bound, as before.
      payload = IO::Memory.new
      remaining = len
      chunk = Bytes.new(FRAME_READ_CHUNK_BYTES)
      while remaining > 0
        raise "connection total timeout exceeded" if deadline && connection_expired?(deadline)
        take = remaining < chunk.size ? remaining : chunk.size
        n = sock.read(chunk[0, take])
        raise "connection closed mid-frame" if n == 0
        payload.write(chunk[0, n])
        remaining -= n
      end
      payload.to_slice
    end

    private def read_frame(sock : TCPSocket, first_byte : UInt8?, deadline : Time::Instant? = nil) : Bytes?
      read_frame_from_socket(sock, first_byte, deadline)
    end

    # Fill `buf` completely. Returns the byte count only when the peer
    # closes before the first byte (clean EOF, distinguishable from a
    # truncated frame, which raises).
    private def read_exactly(sock : TCPSocket, buf : Bytes, deadline : Time::Instant? = nil) : Int32
      total = 0
      while total < buf.size
        raise "connection total timeout exceeded" if deadline && connection_expired?(deadline)
        n = sock.read(buf[total, buf.size - total])
        if n == 0
          return total if total == 0
          raise "connection closed mid-frame"
        end
        total += n
      end
      total
    end

    # ── R-01 (#208) sender-identity envelope ───────────────────────────────
    #
    # Design (smallest correct mechanism above Cipher, no cipher wire
    # change and no signing lib): when a cluster key is configured, every
    # OUTBOUND Raft message is sealed as
    #   {"__tpdb_env":1,"sender":<own node_id>,"proof":<hex>,"p":<wire>}
    # BEFORE encryption, where proof = HMAC(identity_key(own),
    # domain||sender||direction||wire) -- see Cipher#identity_key_for.
    # Inbound REQUESTS are opened the same way: the claimed sender's key
    # is re-derived, the MAC recomputed over the exact payload bytes and
    # constant-time compared, and the envelope sender must additionally
    # equal the message's own identity field (leader_id/candidate_id) --
    # checked in open_wire before parse_message/dispatch_rpc, so
    # member_locked? only ever sees a cryptographically bound sender.
    # Replies carry no identity field, so they are sealed with the same
    # own-sender proof (binding them to this node and to the reply
    # direction) but opened without the sender==field equality check:
    # a reply's proof still stops a captured request being reflected as
    # a reply and stops a foreign node inventing a vote/ack "from" this
    # peer. AEAD replay windows already stop byte-replays.
    #
    # Joining flow: proof verification needs only the cluster key, NOT
    # membership, so a not-yet-member joiner's config/snapshot messages
    # verify cryptographically first and membership (joining_config_locked?)
    # is checked afterwards inside the handlers -- key possession is the
    # cluster trust boundary here (see Cipher's honest-limit note: a
    # cluster-key holder can derive any node's key; this binds identity
    # into the authenticated payload and removes re-attribution/no-proof
    # forgery, it does not authenticate against a compromised node).
    #
    # Plaintext mode (no cipher): no key material exists to derive from,
    # so identity is unavailable -- the wire stays bare JSON and the
    # self-asserted gate applies exactly as before. R-02 (#209) already
    # refuses non-loopback plaintext binds (trashpandadb.cr
    # raft_bind_requires_encryption?); loopback plaintext remains
    # operator-trusted by design. Specs that inject a Cipher directly
    # get the same binding (derivation reads the Cipher's own key).
    private ENVELOPE_KEY   = "__tpdb_env"
    private ENVELOPE_ALLOW_PLAIN_REQUESTS = false

    # Seals `wire` for `direction`: stamps our node_id + proof, or passes
    # bare JSON through in plaintext mode. Raises (RPC retried) if the
    # cipher is closed -- mirroring Cipher#encrypt's failure mode.
    private def seal_wire(s : String, direction : UInt8) : String
      c = @cipher
      return s unless c
      proof = c.identity_proof_for(c.identity_key_for(@node_id), @node_id, direction, s.to_slice)
      JSON.build do |json|
        json.object do
          json.field ENVELOPE_KEY, 1
          json.field "sender", @node_id
          json.field "proof", proof
          json.field "p", s
        end
      end
    end

    # Opens a decrypted wire string. Returns the inner payload only when
    # the proof verifies (and, for requests, the envelope sender equals
    # the identity field inside the payload). nil = drop the frame, the
    # sender's existing retry/heartbeat path supplies the next attempt.
    # Plaintext mode (no cipher) passes bare JSON through unchanged.
    private def open_wire(s : String, direction : UInt8, expect_sender : Bool) : String?
      c = @cipher
      return s unless c
      parsed = JSON.parse(s)
      return nil unless parsed[ENVELOPE_KEY]?.try(&.raw) == 1
      sender = parsed["sender"].as_s?
      proof  = parsed["proof"].as_s?
      payload = parsed["p"].as_s?
      return nil unless sender && proof && payload
      return nil if sender.empty? || proof.empty?
      key = c.identity_key_for_any(sender, direction, payload.to_slice, proof)
      return nil unless key
      if expect_sender
        inner = JSON.parse(payload)
        # NOTE: `inner["leader_id"]` (non-nullable) raises KeyError for
        # vote payloads, which carry candidate_id and NO leader_id -- the
        # rescue below would then silently drop every PreVote/RequestVote
        # in encrypted mode (the R-01 election hang). Both lookups must
        # use the nullable `[]?` form.
        claimed = inner["leader_id"]?.try(&.as_s?) || inner["candidate_id"]?.try(&.as_s?)
        return nil unless claimed == sender
      end
      payload
    rescue
      nil
    end

    # Framed payloads are raw ciphertext when encrypted (no base64), raw
    # JSON otherwise. The legacy line protocol keeps its base64 form.
    # Both paths seal BEFORE encrypting, so the proof sits inside the
    # AEAD tag -- an attacker without the key cannot strip or swap it.
    private def encrypt_frame_bytes(s : String, direction : UInt8) : Bytes
      sealed = seal_wire(s, direction)
      if c = @cipher
        c.encrypt(sealed.to_slice, direction)
      else
        sealed.to_slice
      end
    end

    private def decrypt_frame_bytes(data : Bytes, direction : UInt8, expect_sender : Bool = true) : String?
      if c = @cipher
        plain = c.decrypt(data, direction)
        return nil unless plain
        open_wire(String.new(plain), direction, expect_sender)
      else
        String.new(data)
      end
    rescue
      nil
    end

    private def send_rpc(addr : String, wire : String) : String?
      sock = dial_peer(addr) || return nil
      sock.puts(encrypt_wire(wire, Cipher::DIRECTION_REQUEST))
      raw = read_bounded_line(sock, MAX_REPLY_LINE_SIZE)
      return nil unless raw
      decrypt_wire(raw.chomp, Cipher::DIRECTION_REPLY, expect_sender: false)
    rescue
      nil
    ensure
      sock.try &.close
    end

    private def encrypt_wire(s : String, direction : UInt8) : String
      sealed = seal_wire(s, direction)
      if c = @cipher
        Base64.strict_encode(c.encrypt(sealed.to_slice, direction))
      else
        sealed
      end
    end

    private def decrypt_wire(s : String, direction : UInt8, expect_sender : Bool = true) : String?
      if c = @cipher
        plain = c.decrypt(Base64.decode(s), direction)
        return nil unless plain
        open_wire(String.new(plain), direction, expect_sender)
      else
        s
      end
    rescue
      nil
    end

    # ── Helpers ───────────────────────────────────────────────────────────────

    # Parses HOST:PORT, accepting a bracketed IPv6 literal ([::1]:9001), and
    # rejecting port 0 / out-of-range ports / extra colons. Mirrors
    # TrashPandaDB.split_host_port so advertise/member validation matches the
    # join RPC's contract.
    private def parse_announce_addr(addr : String) : Tuple(String, Int32)?
      return nil if addr.empty?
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

    private def advertise_wildcard_host?(host : String) : Bool
      ADVERTISE_WILDCARD_HOSTS.includes?(host)
    end

    private def valid_advertise_host?(host : String) : Bool
      return false if host.empty?
      if host.includes?(':')
        # Bracketed IPv6 literal (zones allowed with %).
        Socket::IPAddress.valid?(host)
      else
        host.matches?(/\A[A-Za-z0-9][A-Za-z0-9._%-]*\z/)
      end
    end

    # True only for a routable HOST:PORT that can be stored as a member address:
    # not wildcard, valid host syntax, port 1..65535.
    private def valid_announce_addr?(addr : String) : Bool
      parsed = parse_announce_addr(addr) || return false
      host, _port = parsed
      return false if advertise_wildcard_host?(host)
      valid_advertise_host?(host)
    end

    private def validate_announce_addr!(label : String, addr : String) : Nil
      host, _port = parse_announce_addr(addr) ||
                    raise ArgumentError.new("#{label} #{addr.inspect} is not a HOST:PORT address")
      if advertise_wildcard_host?(host)
        raise ArgumentError.new(
          "#{label} #{addr.inspect} uses the wildcard host #{host.inspect}; " \
          "announce the address the cluster can reach this node on"
        )
      end
      unless valid_advertise_host?(host)
        raise ArgumentError.new("#{label} #{addr.inspect} has an invalid host #{host.inspect}")
      end
    end

    private def parse_peers(peers : Array(String)) : Hash(String, String)
      result = Hash(String, String).new
      peers.each do |spec|
        id, addr = self.class.parse_peer_spec(spec)
        result[id] = addr
      end
      result
    end

    private def write_json_atomic(path : String, json : String) : Nil
      tmp = path + ".tmp"
      File.open(tmp, "w") { |f| f.print(json); f.fsync }
      File.rename(tmp, path)
      fsync_dir(path)
    end

    private def snapshot_meta_path(snap_path : String) : String
      snap_path.sub(/\.db\z/, ".json")
    end

    private def snapshot_pointer_path(snap_path : String) : String
      snap_path.sub(/\.db\z/, ".pointer.json")
    end

    private def snapshot_generation_db_path(snap_path : String, generation : Int64) : String
      snap_path.sub(/\.db\z/, ".gen#{generation}.db")
    end

    private def snapshot_generation_meta_path(snap_path : String, generation : Int64) : String
      snap_path.sub(/\.db\z/, ".gen#{generation}.json")
    end

    # Resolve the committed generation through the pointer. Legacy canonical
    # pairs (pre-pointer builds and seeded test fixtures) are accepted only
    # together, preserving the old load contract for existing data dirs.
    private def resolve_snapshot(snap_path : String) : Tuple(String, SnapshotMetadata, Int64)?
      pointer_path = snapshot_pointer_path(snap_path)
      if File.exists?(pointer_path)
        begin
          pointer = SnapshotPointer.from_json(File.read(pointer_path))
        rescue
          return nil
        end
        return nil unless pointer.generation > 0
        return nil unless File.basename(pointer.db_file) == pointer.db_file
        return nil unless pointer.db_file == File.basename(snapshot_generation_db_path(snap_path, pointer.generation))

        db_path = File.join(File.dirname(snap_path), pointer.db_file)
        meta_path = snapshot_generation_meta_path(snap_path, pointer.generation)
        return nil unless File.exists?(db_path) && File.exists?(meta_path)
        return nil unless verified_snapshot_file?(db_path, pointer.db_bytes, pointer.db_sha256)

        meta = begin
          SnapshotMetadata.from_json(File.read(meta_path))
        rescue
          return nil
        end
        return nil unless meta.last_included_index == pointer.last_included_index
        return nil unless meta.last_included_term == pointer.last_included_term
        return nil if meta.generation && meta.generation != pointer.generation
        return nil if meta.db_file && meta.db_file != pointer.db_file
        return nil if meta.db_bytes && meta.db_bytes != pointer.db_bytes
        return nil if meta.db_sha256 && meta.db_sha256 != pointer.db_sha256
        return {db_path, meta, pointer.generation}
      end

      meta_path = snapshot_meta_path(snap_path)
      return nil unless File.exists?(snap_path) && File.exists?(meta_path)
      meta = begin
        SnapshotMetadata.from_json(File.read(meta_path))
      rescue
        return nil
      end
      if meta.db_sha256 || meta.db_bytes || meta.db_file
        legacy_db_file = meta.db_file
        return nil unless legacy_db_file && File.basename(legacy_db_file) == legacy_db_file
        legacy_db_path = File.join(File.dirname(snap_path), legacy_db_file)
        return nil unless File.exists?(legacy_db_path)
        return nil unless verified_snapshot_file?(legacy_db_path, meta.db_bytes, meta.db_sha256)
        return {legacy_db_path, meta, meta.generation || 0_i64}
      end
      {snap_path, meta, meta.generation || 0_i64}
    end

    private def verified_snapshot_file?(path : String, expected_bytes : Int64?, expected_sha256 : String?) : Bool
      return false unless File.exists?(path)
      return false if expected_bytes && File.size(path) != expected_bytes
      return true unless expected_sha256
      digest = Digest::SHA256.new
      File.open(path, "rb") do |f|
        buffer = Bytes.new(64 * 1024)
        loop do
          n = f.read(buffer)
          break if n == 0
          digest.update(buffer[0, n])
        end
      end
      digest.final.hexstring == expected_sha256.downcase
    rescue
      false
    end

    private def snapshot_digest(path : String) : Tuple(Int64, String)
      digest = Digest::SHA256.new
      File.open(path, "rb") do |f|
        buffer = Bytes.new(64 * 1024)
        loop do
          n = f.read(buffer)
          break if n == 0
          digest.update(buffer[0, n])
        end
      end
      {File.size(path), digest.final.hexstring}
    end

    # Stage one immutable generation: DB tmp+fsync+rename, then its metadata
    # tmp+fsync+rename. Nothing staged here is reachable until the pointer in
    # publish_snapshot_generation is renamed over the old pointer.
    private def stage_snapshot_generation(snap_path : String, generation : Int64, last_included_index : Int64, last_included_term : Int64, members : Array(LogEntry::Member)? = nil, &)
      gen_db_path = snapshot_generation_db_path(snap_path, generation)
      gen_meta_path = snapshot_generation_meta_path(snap_path, generation)
      tmp_db_path = gen_db_path + ".tmp"
      yield tmp_db_path
      File.open(tmp_db_path, "r") { |f| f.fsync }
      File.rename(tmp_db_path, gen_db_path)
      fsync_dir(gen_db_path)

      db_bytes, db_sha256 = snapshot_digest(gen_db_path)
      meta = SnapshotMetadata.new(last_included_index, last_included_term, generation, File.basename(gen_db_path), db_bytes, db_sha256, members)
      write_json_atomic(gen_meta_path, meta.to_json)
      {gen_db_path, gen_meta_path, db_bytes, db_sha256}
    end

    # Pointer rename is the atomic commit point for DB+metadata. Canonical
    # raft_snapshot.db/.json are refreshed only afterwards as exports for
    # tools and backups that read the legacy names directly; if a crash
    # interrupts that best-effort refresh, resolve_snapshot still finds the
    # committed generation through the pointer.
    #
    # R-05 (#212): publishing the pointer is now separate from the
    # export/cleanup, so InstallSnapshot can place the pointer rename at
    # its durable commit point (inside the @mu hold, before the log
    # boundary moves) and defer the best-effort canonical refresh until
    # after the install is committed. The generation's DB/meta paths are
    # derived from the pointer, which stage_snapshot_generation created
    # under exactly these names.
    private def publish_snapshot_generation(snap_path : String, pointer : SnapshotPointer) : Nil
      write_json_atomic(snapshot_pointer_path(snap_path), pointer.to_json)
    end

    private def publish_snapshot_generation(snap_path : String, gen_db_path : String, gen_meta_path : String, generation : Int64, pointer : SnapshotPointer) : Nil
      publish_snapshot_generation(snap_path, pointer)
      export_canonical_snapshot(snap_path, gen_db_path, gen_meta_path)
      cleanup_old_snapshot_generations(snap_path, generation)
    end

    private def export_canonical_snapshot(snap_path : String, gen_db_path : String, gen_meta_path : String) : Nil
      meta_path = snapshot_meta_path(snap_path)
      db_tmp = snap_path + ".tmp"
      File.copy(gen_db_path, db_tmp)
      File.open(db_tmp, "r") { |f| f.fsync }
      File.rename(db_tmp, snap_path)
      fsync_dir(snap_path)
      # Canonical metadata names the canonical DB, so a pre-pointer reader
      # (or a backup restored without the pointer) still verifies the pair.
      gen_meta = SnapshotMetadata.from_json(File.read(gen_meta_path))
      canonical_meta = SnapshotMetadata.new(gen_meta.last_included_index, gen_meta.last_included_term, gen_meta.generation, File.basename(snap_path), gen_meta.db_bytes, gen_meta.db_sha256)
      write_json_atomic(meta_path, canonical_meta.to_json)
    rescue
      File.delete(snap_path + ".tmp") rescue nil
      File.delete(snapshot_meta_path(snap_path) + ".tmp") rescue nil
    end

    private def cleanup_old_snapshot_generations(snap_path : String, current_generation : Int64) : Nil
      dir = File.dirname(snap_path)
      prefix = File.basename(snap_path).sub(/\.db\z/, "")
      Dir.glob(File.join(dir, "#{prefix}.gen*.db")).each do |path|
        name = File.basename(path)
        generation = name[/\.gen(\d+)\.db\z/, 1]?
        next unless generation
        next if generation.to_i64 == current_generation
        File.delete(path) rescue nil
        File.delete(snapshot_generation_meta_path(snap_path, generation.to_i64)) rescue nil
      end
      fsync_dir(snap_path)
    rescue
    end

    private def fsync_dir(path : String) : Nil
      File.open(File.dirname(path), "r") { |f| f.fsync }
    end

    private def split_addr(addr : String) : Tuple(String, String)
      idx = addr.rindex(':') || raise "bad addr: #{addr}"
      {addr[0...idx], addr[(idx + 1)..]}
    end

    private def inline_args(sql : String, args : Array(SQL::Value)) : String
      chars = sql.chars
      idx = 0
      state = :normal
      result = String.build do |buf|
        i = 0
        while i < chars.size
          ch = chars[i]
          nxt = i + 1 < chars.size ? chars[i + 1] : nil
          case state
          when :normal
            if ch == '?'
              if idx >= args.size
                raise ArgumentError.new("inline_args: not enough arguments for ? placeholders in SQL (got #{args.size})")
              end
              val = args[idx]
              idx += 1
              case val
              when Nil     then buf << "NULL"
              when Bool    then buf << (val ? "1" : "0")
              when Int64
                text = val.to_s
                buf << (text.starts_with?('-') ? "(#{text})" : text)
              when Float64
                unless val.finite?
                  raise ArgumentError.new("inline_args: non-finite float #{val} cannot be inlined as a SQL literal")
                end
                text = val.to_s
                buf << (text.starts_with?('-') ? "(#{text})" : text)
              when String  then buf << "'"; buf << val.gsub("'", "''"); buf << "'"
              when Bytes
                buf << "X'"
                val.each { |b| buf << b.to_s(16).rjust(2, '0') }
                buf << "'"
              end
            elsif ch == '\''
              state = :single_quote
              buf << ch
            elsif ch == '"'
              state = :double_quote
              buf << ch
            elsif (ch == 'X' || ch == 'x') && nxt == '\'' &&
                  (i == 0 || !(chars[i - 1].ascii_alphanumeric? || chars[i - 1] == '_'))
              state = :hex_blob
              buf << ch << nxt
              i += 1
            elsif ch == '-' && nxt == '-'
              state = :line_comment
              buf << ch
            elsif ch == '/' && nxt == '*'
              state = :block_comment
              buf << ch
            else
              buf << ch
            end
          when :single_quote
            buf << ch
            if ch == '\''
              if nxt == '\''
                buf << nxt
                i += 1
              else
                state = :normal
              end
            end
          when :hex_blob
            buf << ch
            state = :normal if ch == '\''
          when :double_quote
            buf << ch
            state = :normal if ch == '"'
          when :line_comment
            buf << ch
            state = :normal if ch == '\n'
          when :block_comment
            buf << ch
            if ch == '*' && nxt == '/'
              buf << nxt
              i += 1
              state = :normal
            end
          end
          i += 1
        end
      end
      if idx < args.size
        raise ArgumentError.new("inline_args: too many arguments for ? placeholders in SQL (expected #{idx}, got #{args.size})")
      end
      result
    end
  end
end
