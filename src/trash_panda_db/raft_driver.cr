require "uri"
require "json"
require "socket"
require "http/params"

# crystal-db driver that connects to a running trashpandadb Raft node via TCP.
#
# URL format: trashpandaraft://host:port
#
# Optional query parameters:
#   ?token=...   client token. DEPRECATED (S-02/#228): a token in a URI
#                query parameter leaks wherever the connection string is
#                logged or stored, so prefer the TPDB_CLIENT_TOKEN env var.
#                The query param is still honoured when no env token is
#                set, but only for compatibility with existing
#                deployments; new deployments should set
#                TPDB_CLIENT_TOKEN and keep secrets out of URIs. Env wins
#                when both are set.
#   ?tls=1       dial the client port over TLS (see TrashPandaDB::ClientTLS;
#                TPDB_CLIENT_TLS=1 is the env equivalent and ?tls= wins
#                over it). The server certificate is always verified.
#   ?tls_ca=PATH trust anchor for TLS verification (TPDB_CLIENT_TLS_CA env
#                fallback); without it the system trust store is used.
#
# Each statement creates a fresh TCP connection (the Raft server is
# request-per-connection). The DB::Database connection pool holds lightweight
# connection objects that carry only the URI; there is no persistent socket.
#
# Routing:
#   SELECT / EXPLAIN / PRAGMA / WITH ... SELECT  → "query" (linearisable read)
#   Everything else            → "propose" (write, forwarded to leader)
#
# Transactions are rejected: Raft proposals have no session identity, so
# BEGIN/COMMIT/ROLLBACK cannot be isolated between clients.

class TrashPandaDB::RaftDriver < DB::Driver
  MAX_REPLY_LINE_SIZE = 16 * 1024 * 1024

  class Connection < DB::Connection
    def initialize(options : ::DB::Connection::Options, @uri : URI)
      super(options)
    end

    def build_prepared_statement(query) : ::DB::Statement
      Statement.new(self, query)
    end

    def build_unprepared_statement(query) : ::DB::Statement
      Statement.new(self, query)
    end

    def perform_begin_transaction
      raise ::DB::Error.new("transactions are not supported through the Raft driver")
    end

    def perform_commit_transaction
      raise ::DB::Error.new("transactions are not supported through the Raft driver")
    end

    def perform_rollback_transaction
      raise ::DB::Error.new("transactions are not supported through the Raft driver")
    end

    def perform_create_savepoint(name)
      raise ::DB::Error.new("savepoints are not supported through the Raft driver")
    end

    def perform_release_savepoint(name)
      raise ::DB::Error.new("savepoints are not supported through the Raft driver")
    end

    def perform_rollback_savepoint(name)
      raise ::DB::Error.new("savepoints are not supported through the Raft driver")
    end

    def do_close
      super
    end

    def send_request(action : String, sql : String, args : Array(TrashPandaDB::SQL::Value)) : JSON::Any
      host = @uri.host || "localhost"
      port = @uri.port || 9002

      params = HTTP::Params.parse(@uri.query || "")
      # S-02 (#228): env token now takes precedence over the deprecated
      # ?token= URI query parameter (which commonly leaks via
      # connection-string logging). The query param still works when no
      # env token is set, for compatibility.
      token = ENV["TPDB_CLIENT_TOKEN"]?
      if token.nil? || token.empty?
        token = params["token"]?
        token = nil if token && token.empty?
      end
      payload = JSON.build do |j|
        j.object do
          j.field "action", action
          j.field "sql", sql
          if tok = token
            j.field "token", tok unless tok.empty?
          end
          unless args.empty?
            j.field "params" do
              j.array { args.each { |v| encode_value(j, v) } }
            end
          end
        end
      end

      # S-02 (#228): optional TLS dial (?tls=1, or TPDB_CLIENT_TLS=1 env;
      # the URI param wins when present). ?tls_ca=PATH / TPDB_CLIENT_TLS_CA
      # pin the trust anchor; the server cert is always verified (see
      # ClientTLS.client_context) — there is no unverified mode.
      use_tls = params.has_key?(TrashPandaDB::ClientTLS::TLS_PARAM) ?
        TrashPandaDB::ClientTLS.enabled?(params[TrashPandaDB::ClientTLS::TLS_PARAM]?) :
        TrashPandaDB::ClientTLS.env_enabled?
      tls_ca = params[TrashPandaDB::ClientTLS::TLS_CA_PARAM]?
      tls_ca = TrashPandaDB::ClientTLS.env_ca if tls_ca.nil? || tls_ca.empty?

      sock = use_tls ?
        TrashPandaDB::ClientTLS.open_client(host, port, tls_ca) :
        TCPSocket.new(host, port, connect_timeout: 5.seconds, dns_timeout: 2.seconds)
      # Must outlast the server-side forwarding chain: a request landing on
      # a follower waits for the leader (FORWARD_TIMEOUT, 30s) before its
      # reply comes back. See RaftNodeServer::CLIENT_HANDLING_BUDGET in
      # trashpandadb.cr (CLIENT_READ_TIMEOUT + FORWARD_TIMEOUT +
      # CLIENT_REPLY_WRITE_TIMEOUT = 45s). Keep >= that budget.
      sock.read_timeout = 45.seconds if sock.responds_to?(:read_timeout=)
      sock.write_timeout = 5.seconds if sock.responds_to?(:write_timeout=)
      sock.puts(payload)
      # S-02 (#228): an SSL socket buffers writes; flush before reading
      # the reply or the request never leaves the client buffer.
      sock.flush
      raw = read_bounded_line(sock, MAX_REPLY_LINE_SIZE, Time.instant + 45.seconds) || %({"ok":false,"error":"no response from Raft node"})
      sock.close
      parsed = JSON.parse(raw)
      return parsed if parsed.as_h?
      JSON.parse(%({"ok":false,"error":"invalid response from Raft node"}))
    rescue ex
      JSON.parse(%({"ok":false,"error":#{ex.message.to_json}}))
    ensure
      sock.try(&.close) rescue nil
    end

    private def _propose(sql : String, args : Array(TrashPandaDB::SQL::Value)) : Nil
      resp = send_request("propose", sql, args)
      raise ::DB::Error.new(resp["error"]?.try(&.as_s?) || "Raft propose failed") unless resp["ok"]?.try(&.as_bool?) == true
    end

    private def read_bounded_line(io : IO, limit : Int32, deadline : Time::Instant? = nil) : String?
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
          raise "reply line exceeds #{limit} byte limit" if buffer.size > limit
          return String.new(buffer.to_slice)
        end
        saw_any = true
        break if byte == '\n'.ord
        buffer.write_byte(byte)
        raise "reply line exceeds #{limit} byte limit" if buffer.size > limit + 1
        if buffer.size == limit + 1 && byte != '\r'.ord
          raise "reply line exceeds #{limit} byte limit"
        end
      end
      content = String.new(buffer.to_slice)
      content = content.byte_slice(0, content.bytesize - 1) if content.ends_with?('\r')
      raise "reply line exceeds #{limit} byte limit" if content.bytesize > limit
      content
    end

    private def encode_value(j : JSON::Builder, v : TrashPandaDB::SQL::Value) : Nil
      case v
      when Nil     then j.null
      when Bool    then j.number(v ? 1_i64 : 0_i64)
      when Int64   then j.number(v)
      when Float64 then j.number(v)
      when String  then j.string(v)
      when Bytes   then j.object { j.field "type", "blob"; j.field "hex", v.hexstring }
      end
    end
  end

  class Statement < ::DB::Statement
    def initialize(connection : ::DB::Connection, command : String)
      super(connection, command)
    end

    protected def perform_query(args : Enumerable) : ::DB::ResultSet
      conn = @connection.as(Connection)
      sql_args = coerce_args(args)
      action = select_action(@command)
      resp = conn.send_request(action, @command, sql_args)
      unless resp["ok"]?.try(&.as_bool?) == true
        raise ::DB::Error.new(resp["error"]?.try(&.as_s?) || "Raft #{action} failed")
      end
      col_names = if cols = resp["cols"]?.try(&.as_a?)
                    cols.compact_map(&.as_s?)
                  else
                    [] of String
                  end
      rows = if raw_rows = resp["rows"]?.try(&.as_a?)
               raw_rows.compact_map(&.as_a?).map do |row|
                 row.map { |v| json_to_value(v) }
               end
             else
               [] of Array(TrashPandaDB::SQL::Value)
             end
      TrashPandaDB::ResultSet.new(self, rows, col_names)
    end

    protected def perform_exec(args : Enumerable) : ::DB::ExecResult
      conn = @connection.as(Connection)
      sql_args = coerce_args(args)
      resp = conn.send_request("propose", @command, sql_args)
      unless resp["ok"]?.try(&.as_bool?) == true
        raise ::DB::Error.new(resp["error"]?.try(&.as_s?) || "Raft propose failed")
      end
      rows_affected = resp["rows_affected"]?.try(&.as_i64?) || 0_i64
      last_id = resp["last_id"]?.try(&.as_i64?) || 0_i64
      ::DB::ExecResult.new(rows_affected, last_id)
    end

    protected def do_close
      super
    end

    private def select_action(sql : String) : String
      stmt = TrashPandaDB::SQL::Parser.new(TrashPandaDB::SQL::Lexer.new(sql).tokenize).parse rescue nil
      case stmt
      when TrashPandaDB::SQL::AST::Select, TrashPandaDB::SQL::AST::CompoundSelect,
           TrashPandaDB::SQL::AST::WithSelect, TrashPandaDB::SQL::AST::Explain
        "query"
      when TrashPandaDB::SQL::AST::With
        stmt.stmt.is_a?(TrashPandaDB::SQL::AST::Select) ||
          stmt.stmt.is_a?(TrashPandaDB::SQL::AST::CompoundSelect) ||
          stmt.stmt.is_a?(TrashPandaDB::SQL::AST::WithSelect) ? "query" : "propose"
      when TrashPandaDB::SQL::AST::Pragma
        arg = stmt.arg
        read_only = arg.nil? || arg.empty? || stmt.name == "table_info" || stmt.name == "table_xinfo" ||
          stmt.name == "index_list" || stmt.name == "index_info" || stmt.name == "foreign_key_list" ||
          stmt.name == "database_list"
        read_only ? "query" : "propose"
      else
        s = sql.strip.upcase
        (s.starts_with?("SELECT") || s.starts_with?("EXPLAIN") || s.starts_with?("PRAGMA") || s.starts_with?("VALUES")) ? "query" : "propose"
      end
    end

    private def json_to_value(v : JSON::Any) : TrashPandaDB::SQL::Value
      if obj = v.as_h?
        if obj["type"]?.try(&.as_s?) == "blob"
          hex = obj["hex"]?.try(&.as_s?)
          raise ::DB::Error.new("invalid blob in reply") if hex.nil?
          begin
            return hex.hexbytes
          rescue
            raise ::DB::Error.new("invalid blob hex in reply")
          end
        end
      end
      case v.raw
      when Nil     then nil.as(TrashPandaDB::SQL::Value)
      when Bool    then (v.as_bool ? 1_i64 : 0_i64).as(TrashPandaDB::SQL::Value)
      when Int64   then v.as_i64.as(TrashPandaDB::SQL::Value)
      when Float64 then v.as_f.as(TrashPandaDB::SQL::Value)
      when String  then v.as_s.as(TrashPandaDB::SQL::Value)
      else              nil.as(TrashPandaDB::SQL::Value)
      end
    end

    private def coerce_args(args : Enumerable) : Array(TrashPandaDB::SQL::Value)
      result = Array(TrashPandaDB::SQL::Value).new
      args.each { |v| result << coerce_one(v) }
      result
    end

    private def coerce_one(v) : TrashPandaDB::SQL::Value
      case v
      when Nil     then nil
      when Bool    then v ? 1_i64 : 0_i64
      when Int64   then v
      when Int32   then v.to_i64
      when Int16   then v.to_i64
      when Int8    then v.to_i64
      when UInt64  then v.to_i64
      when UInt32  then v.to_i64
      when UInt16  then v.to_i64
      when UInt8   then v.to_i64
      when Float64 then v
      when Float32 then v.to_f64
      when String  then v
      when Bytes   then v
      when Time    then v.to_s(TrashPandaDB::DATE_FORMAT_SUBSECOND_Z)
      else              raise ::DB::Error.new("TrashPandaDB: unsupported parameter type #{v.class}")
      end
    end
  end

  class ConnectionBuilder < ::DB::ConnectionBuilder
    def initialize(@options : ::DB::Connection::Options, @uri : URI)
    end

    def build : ::DB::Connection
      Connection.new(@options, @uri)
    end
  end

  def connection_builder(uri : URI) : ::DB::ConnectionBuilder
    params = HTTP::Params.parse(uri.query || "")
    ConnectionBuilder.new(connection_options(params), uri)
  end
end

DB.register_driver "trashpandaraft", TrashPandaDB::RaftDriver
