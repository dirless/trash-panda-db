require "uri"
require "./storage/pager"

class TrashPandaDB::Connection < DB::Connection
  getter sql_db : SQL::Database
  getter pager : Storage::Pager?
  @tx_depth : Int32 = 0
  @savepoints : Array(String?) = [] of String?
  @shared_close : Proc(Nil)?
  @shared_closed : Bool = false
  # The fiber that began this connection's current outermost transaction
  # (C-06 residual). crystal-db checks a pooled connection out to one
  # fiber at a time, so this is normally the checking-out fiber; recording
  # it lets perform_* verify that commit/rollback/savepoint calls claim
  # the transaction this connection actually began, instead of the shared
  # SQL::Database silently letting any connection settle (or nest into)
  # another connection's transaction.
  @tx_owner_fiber : Fiber? = nil

  def initialize(options : ::DB::Connection::Options, @uri : URI, @sql_db : SQL::Database, @pager : Storage::Pager? = nil, @shared_close : Proc(Nil)? = nil)
    super(options)
  end

  def in_transaction? : Bool
    @tx_depth > 0
  end

  def build_prepared_statement(query) : Statement
    Statement.new(self, query)
  end

  def build_unprepared_statement(query) : Statement
    Statement.new(self, query)
  end

  def do_close
    active = @tx_depth > 0 ||
      (@sql_db.in_transaction? && @sql_db.transaction_owner_fiber == Fiber.current)
    if active
      begin
        @sql_db.rollback_transaction(force: true)
      rescue
      end
      @savepoints.clear
      @tx_depth = 0
      @tx_owner_fiber = nil
    end
    super
    unless @shared_closed
      @shared_closed = true
      @shared_close.try &.call
    end
  end

  def sync_to_storage
    # Only the transaction owner may flush: a foreign fiber's autocommit
    # statement must never commit_pager underneath another connection's
    # open transaction (SQL::Database#rollback/commit already enforce
    # ownership for writes; sync_to_storage is the embedded-layer flush
    # that runs after every exec).
    return if @tx_depth > 0
    return if @sql_db.in_transaction? && !tx_owner?
    unless @sql_db.in_transaction?
      @sql_db.commit_pager
    end
  end

  # True when this connection began the shared database's active
  # transaction: it records the beginning fiber, and a managed-transaction
  # owner always holds @tx_depth > 0. A connection with neither is, at
  # best, a bystander (raw-SQL BEGIN on another connection) -- never the
  # owner -- which is exactly the distinction check_tx_ownership! needs.
  private def tx_owner? : Bool
    return false unless @tx_depth > 0
    owner = @tx_owner_fiber
    owner.is_a?(Fiber) && Fiber.current.same?(owner)
  end

  # Guard for the managed-transaction entry points: this connection may
  # only begin/commit/roll back a transaction it owns. All pooled
  # connections share one SQL::Database (and one global transaction
  # stack), so without this check a second connection's `begin` nests
  # into the first's stack and its `commit` clears BOTH connections'
  # frames -- C-06's reproduced cross-connection commit/rollback.
  # Raising here (instead of nesting) is the safe interim isolation the
  # report allows; SQL::Database's fiber-ownership check is the second
  # line of defence.
  private def check_tx_ownership!(action : String) : Nil
    if @sql_db.in_transaction? && !tx_owner?
      raise DB::Error.new("cannot #{action} - transaction owned by another connection")
    end
  end

  def perform_begin_transaction
    check_tx_ownership!("begin transaction")
    @sql_db.begin_transaction
    @tx_owner_fiber = Fiber.current if @tx_depth == 0
    @savepoints << nil
    @tx_depth += 1
  end

  def perform_commit_transaction
    check_tx_ownership!("commit transaction")
    @sql_db.commit_transaction
    @savepoints.clear
    @tx_depth = 0
    @tx_owner_fiber = nil
  end

  def perform_rollback_transaction
    check_tx_ownership!("rollback transaction")
    @sql_db.rollback_transaction
    @savepoints.clear
    @tx_depth = 0
    @tx_owner_fiber = nil
  end

  def perform_create_savepoint(name)
    check_tx_ownership!("create savepoint")
    @sql_db.create_savepoint(name)
    @tx_owner_fiber = Fiber.current if @tx_depth == 0 && @sql_db.in_transaction?
    @savepoints << name
    @tx_depth += 1
  end

  def perform_release_savepoint(name)
    check_tx_ownership!("release savepoint")
    @sql_db.release_savepoint(name)
    if idx = @savepoints.rindex(name)
      @savepoints = @savepoints[0...idx]
    end
    @tx_depth = @savepoints.size
    @tx_owner_fiber = nil if @tx_depth == 0 && !@sql_db.in_transaction?
  end

  def perform_rollback_savepoint(name)
    check_tx_ownership!("rollback to savepoint")
    @sql_db.rollback_to_savepoint(name)
    if idx = @savepoints.rindex(name)
      @savepoints = @savepoints[0..idx]
    end
    @tx_depth = @savepoints.size
    @tx_owner_fiber = nil if @tx_depth == 0 && !@sql_db.in_transaction?
  end
end
