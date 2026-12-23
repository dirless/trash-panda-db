require "uri"
require "./storage/pager"

class TrashPandaDB::Driver < DB::Driver
  class ConnectionBuilder < ::DB::ConnectionBuilder
    # All connections in a pool share the same SQL::Database so data is visible
    # across connections (e.g., pool_spec multi-fiber writes).
    @shared_db : SQL::Database
    @pager : Storage::Pager
    @path : String?
    @open_connections : Int32 = 0
    @closed : Bool = false
    @owner_mu : Mutex = Mutex.new

    def initialize(@options : ::DB::Connection::Options, @uri : URI)
      # Extract file path from URI
      # Format: "trashpanda:/path/to/file" or "trashpanda::memory:"
      path = if @uri.path == ":memory:" || @uri.path.empty? || @uri.path.ends_with?(":memory:")
               nil.as(String?)
             else
               @uri.path
             end

      @path = path
      @pager = Storage::Pager.new(path)
      @shared_db = SQL::Database.new(@pager)
    end

    def build : ::DB::Connection
      @owner_mu.synchronize do
        if @closed && (path = @path)
          @pager = Storage::Pager.new(path)
          @shared_db = SQL::Database.new(@pager)
          @closed = false
        end
        @open_connections += 1
      end
      TrashPandaDB::Connection.new(@options, @uri, @shared_db, @pager, -> { connection_closed })
    end

    def connection_closed : Nil
      @owner_mu.synchronize do
        @open_connections -= 1 if @open_connections > 0
        return if @open_connections != 0 || @closed
        @shared_db.flush_and_checkpoint rescue nil
        return unless @path
        @pager.close rescue nil
        @closed = true
      end
    end
  end

  def connection_builder(uri : URI) : ::DB::ConnectionBuilder
    params = HTTP::Params.parse(uri.query || "")
    ConnectionBuilder.new(connection_options(params), uri)
  end
end

DB.register_driver "trashpanda", TrashPandaDB::Driver
