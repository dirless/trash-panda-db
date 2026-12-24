require "openssl"

# S-02 (#228) client-plane TLS: OPTIONAL one-way TLS for the client listener
# and for the crystal-db RaftDriver. Scope is deliberately narrower than
# full mTLS for the Raft PEER plane — peer identity/certs are #208 territory
# and are NOT implemented here. What this provides:
#
#   * Server: wrap the client-port TCPServer in an
#     OpenSSL::SSL::Server when --client-tls-cert/--client-tls-key (or the
#     TPDB_CLIENT_TLS_CERT / TPDB_CLIENT_TLS_KEY env vars) are configured.
#     The configured token is still required inside the encrypted channel
#     (TLS complements, never replaces, TPDB_CLIENT_TOKEN). Plaintext
#     clients on a TLS port simply never complete the handshake.
#   * Driver (RaftDriver): when the URI carries ?tls=1 (or TPDB_CLIENT_TLS=1
#     is set), dial over TLS. ?tls_ca=PATH pins the trust anchor; without it
#     the system default paths are used and the server cert is verified
#     against the dialed hostname. There is NO unverified/insecure mode:
#     a self-signed server cert is only usable by pointing ?tls_ca= at it
#     (or adding it to the system trust store).
#
# Forwarding note (verified, intentionally unchanged): a follower forwards
# the client's request line verbatim — token field included — to the
# leader's client port (RaftNodeServer.forward_to adds only an internal
# _forward_hops counter), and the leader re-authenticates it in
# handle_client before dispatch. So the token is re-checked per hop; it is
# not trusted on the follower's say-so. The corollary for TLS: follower ->
# leader forwarding is a server-to-server dial on a cluster-internal
# address and still uses plaintext TCPSocket (see RaftNodeServer.forward_to);
# protect that hop with the cluster network / a TLS terminator, exactly as
# the Raft peer plane is protected today. TLS-ing the forward hop belongs
# with the #208 peer-plane work, not this change (the S-01 agent owns the
# auth/forwarding flow meanwhile).
module TrashPandaDB
  module ClientTLS
    CERT_ENV     = "TPDB_CLIENT_TLS_CERT"
    KEY_ENV      = "TPDB_CLIENT_TLS_KEY"
    ENABLED_ENV  = "TPDB_CLIENT_TLS"
    CA_ENV       = "TPDB_CLIENT_TLS_CA"
    # Param names understood in a trashpandaraft:// URI.
    TLS_PARAM    = "tls"
    TLS_CA_PARAM = "tls_ca"

    # Server-side context from cert/key file paths. Raises (OpenSSL::Error
    # / File::Error) on unreadable or mismatched material — callers at
    # startup surface that as a fatal config error, mirroring how a bad
    # --data-dir surfaces today.
    def self.server_context(cert_path : String, key_path : String) : OpenSSL::SSL::Context::Server
      ctx = OpenSSL::SSL::Context::Server.new
      ctx.certificate_chain = cert_path
      ctx.private_key = key_path
      ctx
    end

    # Client-side context. With `ca_path` the server chain must anchor at
    # that file; without it, the system default verify paths are used.
    # Peer verification stays ON either way (VerifyMode::PEER is the
    # Context::Client default) and the caller passes the dialed hostname
    # to SSL::Socket::Client for hostname verification.
    def self.client_context(ca_path : String? = nil) : OpenSSL::SSL::Context::Client
      ctx = OpenSSL::SSL::Context::Client.new
      if ca_path && !ca_path.empty?
        ctx.ca_certificates = ca_path
      else
        ctx.set_default_verify_paths
      end
      ctx
    end

    # Wraps a plain TCPServer so accept? yields TLS server sockets whose
    # handshake runs in the handler fiber (start_immediately = false):
    # a plaintext or stalled peer then occupies only its own handler
    # fiber, never the accept loop. Each accepted socket is a plain IO
    # as far as handle_client is concerned.
    def self.wrap_server(server : TCPServer, cert_path : String, key_path : String) : OpenSSL::SSL::Server
      ssl_server = OpenSSL::SSL::Server.new(server, server_context(cert_path, key_path))
      ssl_server.start_immediately = false
      ssl_server
    end

    # Dials a TLS client connection to host:port. `hostname` (for SNI and
    # certificate hostname verification) defaults to the dialed host.
    def self.open_client(host : String, port : Int32, ca_path : String? = nil,
                         connect_timeout : Time::Span = 5.seconds,
                         dns_timeout : Time::Span = 2.seconds,
                         hostname : String? = nil) : OpenSSL::SSL::Socket::Client
      io = TCPSocket.new(host, port, connect_timeout: connect_timeout, dns_timeout: dns_timeout)
      begin
        OpenSSL::SSL::Socket::Client.new(io, client_context(ca_path),
          sync_close: true, hostname: hostname || host)
      rescue ex
        io.close rescue nil
        raise ex
      end
    end

    # True when a URI param / env value enables TLS ("1" or "true",
    # case-insensitive). Anything else (including unset) means plaintext,
    # preserving today's default behaviour.
    def self.enabled?(value : String?) : Bool
      return false if value.nil?
      v = value.not_nil!.strip.downcase
      v == "1" || v == "true"
    end

    def self.env_enabled? : Bool
      enabled?(ENV[ENABLED_ENV]?)
    end

    def self.env_ca : String?
      ca = ENV[CA_ENV]?
      ca.nil? || ca.empty? ? nil : ca
    end

    # Non-empty env value or nil — the env half of the server cert/key
    # config (CLI flags, when given, win over these in parse_config).
    def self.env_value(name : String) : String?
      value = ENV[name]?
      value.nil? || value.empty? ? nil : value
    end
  end
end
