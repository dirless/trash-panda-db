require "../sql/value"
require "./lexer"
require "./ast"
require "./parser"
require "../storage/pager"

module TrashPandaDB::SQL
  abstract class ExecuteResult; end

  class QueryResult < ExecuteResult
    getter col_names : Array(String)
    getter rows : Array(Row)
    def initialize(@col_names : Array(String), @rows : Array(Row)); end
  end

  # Shared SUM accumulator for the scan, grouped-rows and window paths.
  # SQLite semantics: NULL inputs are skipped; a value with no non-NULL
  # input yields NULL. Int64 inputs accumulate exactly until the running
  # sum overflows, at which point it promotes to Float64 (SQLite raises
  # "integer overflow" for sum(); the task pins promotion instead). Any
  # Float64 input promotes to Float64. TEXT/BLOB inputs coerce via the
  # numeric cast: a lossless integer token that consumes the whole value
  # (e.g. '12') stays integer, while any other text (e.g. '2.5', '12abc',
  # 'abc', '') forces a REAL result. That mirrors SQLite's sqlite3_value_
  # numeric_type behavior in the sum step function.
  class SumAccumulator
    getter count : Int64 = 0_i64

    def initialize
      @int_sum = 0_i64
      @float_sum = 0.0_f64
      @is_float = false
    end

    def add(v : Value) : Nil
      return if v.nil?
      @count += 1
      case v
      when Int64
        add_int64(v)
      when Float64
        promote_to_float
        @float_sum += v
      when Bool
        if @is_float
          @float_sum += v ? 1.0 : 0.0
        else
          @int_sum += v ? 1_i64 : 0_i64
        end
      when String
        if iv = Database.strict_integer_text(v)
          add_int64(iv)
        else
          promote_to_float
          @float_sum += Database.sqlite_numeric_to_f64(Database.sqlite_numeric_value(v))
        end
      when Bytes
        promote_to_float
        @float_sum += Database.sqlite_numeric_to_f64(Database.sqlite_numeric_value(v))
      else
        promote_to_float
        @float_sum += Database.sqlite_numeric_to_f64(Database.sqlite_numeric_value(v))
      end
      nil
    end

    def result : Value
      return nil.as(Value) if @count == 0
      @is_float ? @float_sum.as(Value) : @int_sum.as(Value)
    end

    private def add_int64(v : Int64) : Nil
      if @is_float
        @float_sum += v.to_f64
      elsif (v > 0 && @int_sum > Int64::MAX - v) || (v < 0 && @int_sum < Int64::MIN - v)
        @float_sum = @int_sum.to_f64 + v.to_f64
        @is_float = true
      else
        @int_sum += v
      end
      nil
    end

    private def promote_to_float : Nil
      unless @is_float
        @float_sum = @int_sum.to_f64
        @is_float = true
      end
      nil
    end
  end

  # Shared AVG accumulator for the scan, grouped-rows and window paths.
  # Only numeric values count toward the denominator: NULLs are skipped
  # (they are not numeric), and non-numeric TEXT/BLOB values (no leading
  # numeric token) are skipped rather than contributing 0.0, which would
  # skew the average. TEXT/BLOB with a numeric token coerce via the same
  # leading-token cast SUM uses; Bool counts as 1/0 as in SumAccumulator.
  class AvgAccumulator
    getter count : Int64 = 0_i64

    def initialize
      @sum = 0.0_f64
    end

    def add(v : Value) : Nil
      f = Database.numeric_value_for_avg(v)
      return if f.nil?
      @sum += f
      @count += 1
      nil
    end

    def result : Value
      return nil.as(Value) if @count == 0
      (@sum / @count).as(Value)
    end
  end

  class ExecResult < ExecuteResult
    getter rows_affected : Int64
    getter last_insert_id : Int64
    def initialize(@rows_affected : Int64, @last_insert_id : Int64); end
  end

  class ColSchema
    getter name : String
    getter type_str : String
    getter not_null : Bool
    getter default_sql : String?
    getter check_sql : String?
    getter ref_table : String?
    getter ref_column : String?
    getter autoincrement : Bool
    @default_ast_sql : String?
    @default_ast : AST::Expr?
    @check_ast_sql : String?
    @check_ast : AST::Expr?
    def initialize(@name : String, type_str : String, @not_null : Bool, @default_sql : String? = nil,
                   @check_sql : String? = nil, @ref_table : String? = nil,
                   @ref_column : String? = nil, @autoincrement : Bool = false)
      @type_str = type_str.upcase
      @default_ast_sql = nil
      @default_ast = nil
      @check_ast_sql = nil
      @check_ast = nil
    end

    # Lazily parses default_sql once and caches the AST on this instance,
    # keyed by the sql text it was parsed from. ColSchema is immutable, so
    # ALTER paths build a new instance with the new default_sql instead of
    # mutating this one; the key check still guards against a stale cache
    # if default_sql were ever changed in place. Returns nil when there is
    # no default (parse errors propagate, matching the previous behavior
    # of re-lexing/re-parsing on every use).
    def default_ast : AST::Expr?
      dsql = @default_sql
      return nil if dsql.nil?
      cached_sql = @default_ast_sql
      cached_ast = @default_ast
      return cached_ast if !cached_sql.nil? && !cached_ast.nil? && cached_sql == dsql
      parsed = SQL::Parser.new(SQL::Lexer.new(dsql).tokenize).parse_expr_public
      @default_ast_sql = dsql
      @default_ast = parsed
      parsed
    end

    # Q-04: lazily parses check_sql once and caches the AST on this
    # instance, exactly like default_ast above. enforce_checks runs on
    # every inserted/updated row, so re-lexing/re-parsing a (potentially
    # ~64 KiB) CHECK expression per row was pure waste. ColSchema is
    # immutable (ALTER builds a new instance), and the sql-text key guard
    # protects against any in-place change. Returns nil with no CHECK;
    # parse errors propagate, matching the previous behavior.
    def check_ast : AST::Expr?
      csql = @check_sql
      return nil if csql.nil?
      cached_sql = @check_ast_sql
      cached_ast = @check_ast
      return cached_ast if !cached_sql.nil? && !cached_ast.nil? && cached_sql == csql
      parsed = SQL::Parser.new(SQL::Lexer.new(csql).tokenize).parse_expr_public
      @check_ast_sql = csql
      @check_ast = parsed
      parsed
    end
  end

  class TableSchema
    getter name : String
    getter cols : Array(ColSchema)
    getter pk_idx : Int32?
    getter pk_col_names : Array(String)
    getter pk_idxs : Array(Int32)
    getter auto_pk : Bool
    # True only when the pk column was declared AUTOINCREMENT: ids come from
    # the monotonic next_rowid counter and are never reused (SQLite semantics).
    # Plain INTEGER PRIMARY KEY shares next_rowid today, so reuse also cannot
    # happen through auto-assignment; the flag is kept explicit for schema fidelity.
    getter autoincrement : Bool
    def initialize(@name : String, @cols : Array(ColSchema), pk_col_names : Array(String))
      @pk_col_names = pk_col_names.dup
      @pk_idxs = pk_col_names.map { |pn| found = @cols.index { |c| c.name == pn }; found.nil? ? -1 : found.not_nil! }.reject { |i| i < 0 }
      pk_name = pk_col_names.first?
      @pk_idx = @cols.index { |c| c.name == pk_name } if pk_name
      @auto_pk = if pk_col_names.size == 1 && (i = @pk_idx)
        @cols[i].type_str.includes?("INT")
      else
        false
      end
      @autoincrement = if i = @pk_idx
        @cols[i].autoincrement
      else
        false
      end
    end
    def col_index(name : String) : Int32
      if idx = @cols.index { |c| c.name == name }
        return idx
      end
      suffix = ".#{name}"
      matches = [] of Tuple(String, Int32)
      @cols.each_with_index do |c, i|
        next unless c.name.ends_with?(suffix)
        prefix = c.name[0, c.name.size - suffix.size]
        matches << {prefix, i}
      end
      if matches.map { |prefix, _| prefix }.uniq!.size > 1
        raise DB::Error.new("ambiguous column name: #{name}")
      end
      return matches.first[1] unless matches.empty?
      raise DB::Error.new("no such column: #{name}")
    end
  end

  class Table
    getter schema : TableSchema
    property next_rowid : Int64
    # Approximate live row count for EXPLAIN estimates (nil = unknown, e.g.
    # a catalog written before row counts were persisted). Maintained
    # in-memory on insert/delete and persisted in the catalog entry; never
    # derived from next_rowid, which is an upper bound that overcounts
    # deleted rows. EXPLAIN reads this in O(1) instead of scanning the btree.
    property est_rows : Int64?
    def initialize(@schema : TableSchema, @next_rowid : Int64 = 1_i64, @est_rows : Int64? = 0_i64); end
    def deep_copy : Table
      Table.new(@schema, @next_rowid, @est_rows)
    end
    def bump_est_rows(delta : Int64) : Nil
      @est_rows = (@est_rows || 0_i64) + delta if @est_rows
    end
  end

  private class Snapshot
    getter tables : Hash(String, Table)
    getter last_insert_rowid : Int64
    getter indexes : Hash(String, Storage::IndexMeta)
    getter col_indexes : Hash(String, Array(String))
    getter savepoint_name : String?
    getter user_version : Int64
    getter application_id : Int32
    getter schema_version : Int32
    getter foreign_keys : Bool
    getter journal_mode : String
    getter synchronous : String
    getter busy_timeout : Int64
    getter statement_timeout_ms : Int64
    getter max_materialized_rows : Int64
    getter max_materialized_bytes : Int64
    def initialize(@tables, @last_insert_rowid, @indexes, @col_indexes, @savepoint_name : String? = nil,
                   @user_version : Int64 = 0_i64, @application_id : Int32 = 0_i32, @schema_version : Int32 = 0_i32,
                   @foreign_keys : Bool = false, @journal_mode : String = "delete", @synchronous : String = "full", @busy_timeout : Int64 = 0_i64, @statement_timeout_ms : Int64 = 0_i64,
                   @max_materialized_rows : Int64 = 1_000_000_i64, @max_materialized_bytes : Int64 = 256_000_000_i64); end
  end

  class ParamBinder
    getter args : Array(Value)
    def initialize(@args : Array(Value)); end
    def get(idx : Int32) : Value
      raise DB::Error.new("parameter index #{idx} out of range (have #{@args.size})") if idx >= @args.size
      @args[idx]
    end
  end

  # Immutable empty binder shared by default-value evaluations, which run
  # with no statement parameters (default expressions never consume ? params;
  # ParamBinder#get only reads @args, so sharing one instance is safe).
  EMPTY_BINDER = ParamBinder.new([] of Value)

  class Database
    getter tables : Hash(String, Table)
    getter btrees : Hash(String, Storage::BTree)
    getter pager : Storage::Pager
    @indexes : Hash(String, Storage::IndexMeta)
    @index_btrees : Hash(String, Storage::BTree)
    @col_indexes : Hash(String, Array(String))
    @last_insert_rowid : Int64
    @tx_stack : Array(Snapshot)
    @committed_tables : Hash(String, Table)?
    @committed_btree_roots : Hash(String, UInt32)?
    @committed_only_view : Bool
    @mutex : Mutex
    @pager : Storage::Pager
    @raw_tx_fiber : Fiber?
    @tx_owner_fiber : Fiber?
    @user_version : Int64
    @application_id : Int32
    @schema_version : Int32
    @foreign_keys : Bool
    @journal_mode : String
    @synchronous : String
    @busy_timeout : Int64
    @statement_timeout_ms : Int64
    @stmt_deadline : Time::Instant?
    @stmt_scan_ticks : Int64
    @max_materialized_rows : Int64
    @max_materialized_bytes : Int64
    @mat_rows : Int64
    @mat_bytes : Int64
    @like_pattern_cache : Hash({String, Char?}, Regex)
    @regexp_pattern_cache : Hash(String, Regex)
    @glob_pattern_cache : Hash(String, GlobPattern)
    @stmt_savepoint_seq : Int64
    @subquery_cache : Hash(String, ExecuteResult)
    @subquery_exec_count : Atomic(Int64)
    @cte_bindings : Hash(String, Tuple(TableSchema, Array(Row)))
    @expr_depth : Int32
    @select_depth : Int32

    # Metrics counters (lock-free atomics)
    @queries_total      = Atomic(Int64).new(0_i64)
    @writes_total       = Atomic(Int64).new(0_i64)
    @slow_queries_total = Atomic(Int64).new(0_i64)
    @subquery_exec_count = Atomic(Int64).new(0_i64)

    def queries_total      : Int64; @queries_total.get; end
    def writes_total       : Int64; @writes_total.get; end
    def slow_queries_total : Int64; @slow_queries_total.get; end
    # Number of subquery bodies actually executed (cache misses across
    # IN/scalar/EXISTS subqueries). Observability hook for specs asserting
    # memoization: a statement evaluating a subquery per outer row should
    # advance this once, not once per row.
    def subquery_exec_count : Int64; @subquery_exec_count.get; end

    def initialize(@pager : Storage::Pager = Storage::Pager.new(nil))
      @tables = Hash(String, Table).new
      @btrees = Hash(String, Storage::BTree).new
      @indexes = Hash(String, Storage::IndexMeta).new
      @index_btrees = Hash(String, Storage::BTree).new
      @col_indexes = Hash(String, Array(String)).new
      @committed_tables = nil
      @committed_btree_roots = nil
      @committed_only_view = false
      @last_insert_rowid = 0_i64
      @tx_stack = Array(Snapshot).new
      @raw_tx_fiber = nil
      @tx_owner_fiber = nil
      @user_version = 0_i64 # replaced from pager after load_catalog below
      @application_id = 0_i32
      @schema_version = 0_i32
      @foreign_keys = false
      @journal_mode = "delete"
      @synchronous = "full"
      @busy_timeout = 0_i64
      @statement_timeout_ms = 0_i64
      @stmt_deadline = nil
      @stmt_scan_ticks = 0_i64
      @max_materialized_rows = DEFAULT_MAX_MATERIALIZED_ROWS
      @max_materialized_bytes = DEFAULT_MAX_MATERIALIZED_BYTES
      @mat_rows = 0_i64
      @mat_bytes = 0_i64
      @like_pattern_cache = Hash({String, Char?}, Regex).new
      @regexp_pattern_cache = Hash(String, Regex).new
      @glob_pattern_cache = Hash(String, GlobPattern).new
      @stmt_savepoint_seq = 0_i64
      @subquery_cache = Hash(String, ExecuteResult).new
      @cte_bindings = Hash(String, Tuple(TableSchema, Array(Row))).new
      @expr_depth = 0
      @select_depth = 0
      @mutex = Mutex.new(:reentrant)
      load_catalog
      rebuild_legacy_indexes if @pager.effective_version < Storage::DB_VERSION_INDEXKEY && !@indexes.empty?
    end

    # Pre-v6 files hold untagged index keys (raw big-endian Int64, raw text);
    # the v6 tagged encoding cannot be told apart from them by content, so
    # each index btree is rebuilt from its table in the new encoding.  The
    # rebuild goes through the WAL and the next header write restamps
    # DB_VERSION, so a crash mid-rebuild replays the old header and simply
    # rebuilds again on the next open; tables and rows are never touched.
    # Runs under the pager commit in initialize, before any transaction.
    private def rebuild_legacy_indexes : Nil
      codec = Storage::RowCodec
      @indexes.each do |idx_name, meta|
        tbl_schema = @tables[meta.table]?.try(&.schema) || next
        bt_main = @btrees[meta.table]? || next
        col_is = meta.cols.map { |cn| tbl_schema.cols.index { |c| c.name == cn } }
        next if col_is.any?(Nil)
        col_is_nn = col_is.map(&.not_nil!)
        old_bt = @index_btrees[idx_name]? || next
        old_bt.free_tree
        new_root = Storage::BTree.create(@pager)
        bt_new = Storage::BTree.new(@pager, new_root)
        bt_main.scan do |k, v|
          row = codec.decode(v)
          rowid = codec.decode_key(k)
          vals = col_is_nn.map { |i| row[i] }
          next if vals.any?(Nil)
          bt_new.insert(codec.encode_index_key(vals, rowid), Bytes.new(0))
        end
        @index_btrees[idx_name] = bt_new
        meta.root_page = new_root
      end
      save_catalog(count_schema_change: false)
      @pager.advance_effective_version!(Storage::DB_VERSION)
      @pager.commit
      @pager.checkpoint
    end

    private def load_catalog : Nil
      @tables.clear
      @btrees.clear
      @indexes.clear
      @index_btrees.clear
      @col_indexes.clear
      if @pager.page_count >= Storage::CATALOG_PAGE
        result = Storage::Catalog.load(@pager)
        result[:tables].each do |name, info|
          @tables[name] = Table.new(info[:schema], info[:next_rowid], info[:est_rows])
          @btrees[name] = Storage::BTree.new(@pager, info[:root_page])
        end
        result[:indexes].each do |name, meta|
          @indexes[name] = meta
          @index_btrees[name] = Storage::BTree.new(@pager, meta.root_page)
          col_key = "#{meta.table}.#{meta.cols[0]}"
          (@col_indexes[col_key] ||= [] of String) << name
        end
      end
      # Header versions persist across reopen; a legacy file with a zero
      # schema_version but existing tables reads as the table count so it
      # never reports 0 for a non-empty schema.
      @user_version = @pager.user_version
      @application_id = @pager.application_id
      @schema_version = @pager.schema_version.zero? && !@tables.empty? ? @tables.size.to_i32 : @pager.schema_version
      migrate_legacy_keys if @pager.effective_version < Storage::DB_VERSION_KEY_ORDER && @pager.path
    end

    # Pre-v5 files store raw two's-complement keys (negatives sort last).
    # Rebuild every table/index tree with order-preserving keys, then
    # checkpoint so the header relabels to v5. Runs before any query: the
    # old trees are only scanned (by stored order), never searched by the
    # new encoding, so a half-migrated file still reads consistently on
    # retry; commit+checkpoint stamp v5 only after the rebuild completes.
    private def migrate_legacy_keys : Nil
      codec = Storage::RowCodec
      @tables.each_key do |tbl|
        bt_old = @btrees[tbl]?
        next unless bt_old
        rows = [] of {Int64, Bytes}
        bt_old.scan { |k, v| rows << {codec.decode_key_legacy(k), v} }
        bt_old.free_tree
        bt_new = Storage::BTree.new(@pager, Storage::BTree.create(@pager))
        rows.each { |rowid, v| bt_new.insert(codec.encode_key(rowid), v) }
        bt_old_rows = rows.size
        @btrees[tbl] = bt_new
        if t = @tables[tbl]?
          t.est_rows = bt_old_rows.to_i64
        end
      end
      @indexes.each_key do |idx_name|
        bt_old = @index_btrees[idx_name]?
        next unless bt_old
        entries = [] of Bytes
        bt_old.scan { |k, _| entries << k }
        bt_old.free_tree
        bt_new = Storage::BTree.new(@pager, Storage::BTree.create(@pager))
        entries.each do |k|
          rowid = codec.decode_key_legacy(k[k.size - 8, 8])
          prefix = k[0, k.size - 8]
          new_key = prefix + codec.encode_key(rowid)
          bt_new.insert(new_key, Bytes.new(0))
        end
        @index_btrees[idx_name] = bt_new
      end
      save_catalog(count_schema_change: false)
      @pager.advance_effective_version!(Storage::DB_VERSION_KEY_ORDER)
      @pager.commit
      # Checkpoint restamps the header to DB_VERSION.  When this build also
      # owes a tagged-index-key rebuild (stamped < INDEXKEY), defer the
      # checkpoint to that rebuild: stamping v6 here would mark untagged
      # index prefixes as migrated and strand them.  The WAL frames from
      # this commit are replayable, and @stamped_version still records the
      # pre-migration stamp, so a crash before the v6 rebuild simply
      # re-runs both migrations on the next open.
      @pager.checkpoint if @pager.effective_version >= Storage::DB_VERSION_INDEXKEY
    end


    # Single choke point for catalog persistence: every schema-changing
    # statement bumps schema_version here so all DDL paths (create/drop
    # table/index, alter, vacuum) stay consistent, and mirrors the header
    # fields into the pager so the next checkpoint writes them.
    private def save_catalog(count_schema_change : Bool = true) : Nil
      @schema_version += 1 if count_schema_change
      @pager.schema_version = @schema_version
      @pager.application_id = @application_id
      @index_btrees.each do |name, bt|
        @indexes[name]?.try { |m| m.root_page = bt.root_page }
      end
      Storage::Catalog.save(@pager, @tables, @btrees, @indexes)
    end

    # Catalog length prefixes for names (table, column, index) and column
    # types are single bytes, so anything over 255 bytes cannot be persisted.
    # Reject such names at DDL time with a clear error instead of letting
    # the catalog encoder overflow later at save time.
    private def validate_name_length!(value : String, kind : String) : Nil
      size = value.bytesize
      if size > 255
        raise DB::Error.new("#{kind} too long (#{size} bytes, maximum is 255 bytes)")
      end
    end

    private def tx_depth : Int32
      @tx_stack.size
    end

    # After a rolled-back statement inside an explicit transaction, the
    # per-table BTree objects may carry root pages allocated by the failed
    # statement (e.g. a CREATE TABLE whose root split promoted a new root).
    # Their root_page is not persisted anywhere except the catalog, so
    # rebuild them from the snapshot tables + catalog state... except the
    # catalog pages themselves were just rolled back, so re-reading them is
    # the correct source. Inside a transaction load_catalog would also
    # work, but the snapshot @tables/@indexes are the in-tx view, so rebuild
    # btrees to match them by re-loading roots from the pager catalog for
    # tables present in the snapshot and keeping existing btrees for others.
    private def rebuild_btrees_from_snapshot : Nil
      # @btrees entries hold root_page state mutated by inserts/splits.
      # The catalog on the (rolled-back) pager is authoritative for roots
      # as of the last save_catalog; roots promoted after that but before
      # the failed statement are... see load_catalog path used when not in
      # a transaction. Inside a transaction save_catalog is only called at
      # statement end, so catalog roots match the snapshot-time layout
      # except for root promotions already persisted by earlier successful
      # statements in this transaction, which also saved the catalog.
      # Therefore a full load_catalog is safe here too IF it does not drop
      # transaction-visible schema: @tables was already restored from the
      # snapshot above, and load_catalog reloads exactly the schema the
      # rolled-back catalog pages describe, which is that same snapshot
      # state (earlier successful statements in the tx saved catalogs).
      load_catalog
      # load_catalog replaced @tables/@indexes with the catalog view; in a
      # transaction that view already includes this tx's earlier successful
      # statements (each saved the catalog), so it matches the snapshot.
      # @user_version is pager-persisted state, restored by the caller.
    end

    def in_transaction? : Bool
      tx_depth > 0
    end

    def transaction_owner_fiber : Fiber?
      @mutex.synchronize { @tx_owner_fiber || @raw_tx_fiber }
    end

    private def slow_query_ms : Int64
      ENV["TPDB_SLOW_QUERY_MS"]?.try(&.to_i64?) || 100_i64
    end

    # AST-walk recursion budget (Q-01): eval_expr and friends recurse once
    # per AST node, and select execution recurses once per nested
    # subquery / CTE / compound arm.  The parser already rejects
    # statements nested past Parser::MAX_DEPTH while descending, but
    # flat left-associative chains (a AND a AND ..., a + a + ...) parse
    # iteratively yet produce left-deep trees thousands of nodes deep,
    # and DEFAULT/CHECK expressions are re-parsed from stored SQL.
    # These counters bound the evaluation walks themselves: crossing
    # the bound raises DB::Error instead of overflowing the stack.
    # 500 matches Parser::MAX_DEPTH -- deep enough for any realistic
    # expression, shallow enough to stay well inside a fiber stack
    # (nested scalar subqueries overflow one at ~750 levels).
    MAX_EXPR_DEPTH = 500

    # Charges one level of AST recursion, raising once the budget is
    # spent.  Always paired with the matching leave in an ensure block,
    # so the counter returns to zero even when evaluation raises.
    private def enter_expr_depth : Nil
      @expr_depth += 1
      if @expr_depth > MAX_EXPR_DEPTH
        @expr_depth -= 1
        raise DB::Error.new("expression nested too deeply (maximum depth #{MAX_EXPR_DEPTH} exceeded)")
      end
      nil
    end

    private def leave_expr_depth : Nil
      @expr_depth -= 1
      nil
    end

    private def enter_select_depth : Nil
      @select_depth += 1
      if @select_depth > MAX_EXPR_DEPTH
        @select_depth -= 1
        raise DB::Error.new("statement nested too deeply (maximum depth #{MAX_EXPR_DEPTH} exceeded)")
      end
      nil
    end

    private def leave_select_depth : Nil
      @select_depth -= 1
      nil
    end

    # Q-02: per-statement in-memory materialization budget.  Joins expand
    # cross-products in RAM, CTEs (non-recursive and recursive) fully
    # materialize, INSERT..SELECT materializes its whole source, and all
    # of it runs under the global mutex -- so one cartesian join or a
    # doubling recursive CTE could OOM the process before any LIMIT
    # trimming.  Each materialization site charges rows (and an estimated
    # byte cost for String/Bytes payloads) against this cumulative
    # per-statement budget and raises DB::Error the moment either limit
    # is crossed, *before* the offending row is appended (and, for
    # joins, before the nested scan that would produce it finishes).
    #
    # Defaults are generous so legitimate large-ish queries are
    # unaffected: 1M rows is far beyond what the LIMIT-trimmed prefix
    # paths (join_output_cap / cte_materialization_cap) ever need to
    # retain, and 256 MB tracks the server's 1 MB network-line cap
    # (2026-12 review context) scaled up -- big enough for any sane
    # embedded workload, small enough that a hostile statement errors
    # well before the OS killer.  Both are tunable per connection via
    # PRAGMA max_materialized_rows / max_materialized_bytes (0 disables
    # that dimension).  Query-specific LIMIT caps (join_output_cap /
    # cte_materialization_cap) still trim first when they apply.
    DEFAULT_MAX_MATERIALIZED_ROWS  =   1_000_000_i64
    DEFAULT_MAX_MATERIALIZED_BYTES = 256_000_000_i64

    # Estimated retained bytes for one row: a fixed per-row/per-value
    # overhead (array slots, value boxing) plus each payload's bytes.
    # This is a budget heuristic, not an exact allocation measure.
    private def row_bytes_est(row : Row) : Int64
      b = 64_i64 + row.size.to_i64 * 16_i64
      row.each do |v|
        case v
        when String then b += v.bytesize.to_i64
        when Bytes  then b += v.bytesize.to_i64
        end
      end
      b
    end

    # Charge `n` newly materialized rows against the per-statement
    # budget, raising DB::Error before they are retained.  `context`
    # names the site ("join", "recursive CTE", ...) for the message.
    private def charge_materialization!(n : Int64, context : String, sample : Row? = nil) : Nil
      return if n <= 0
      check_statement_deadline!
      if @max_materialized_rows > 0 && @mat_rows + n > @max_materialized_rows
        raise DB::Error.new("#{context} exceeded maximum materialized rows (#{@max_materialized_rows})")
      end
      if @max_materialized_bytes > 0 && sample
        est = row_bytes_est(sample) * n
        if @mat_bytes + est > @max_materialized_bytes
          raise DB::Error.new("#{context} exceeded maximum materialized bytes (#{@max_materialized_bytes})")
        end
        @mat_bytes += est
      end
      @mat_rows += n
      nil
    end

    # S-07 (#245): wall-clock guard for the residual the Q-02
    # materialization budget cannot see — a long *single-table* scan
    # (bt.scan + WHERE eval per row, no join/CTE charge site) runs under
    # the global execution mutex, so one expensive statement starves
    # every other client. When a statement deadline is armed it is
    # checked here (every materialization charge, i.e. every join/CTE
    # row) and, for plain scans that charge nothing, every 1024 rows via
    # charge_scan_tick!. The scan tick counter is only consulted when a
    # deadline is armed, so the default (0 = disabled, the embedded
    # default) costs one nil check per 1024-row tick. The standalone
    # server arms CLIENT_STATEMENT_TIMEOUT_MS (30 s, inside the 45 s
    # handling budget) via the setter below / PRAGMA statement_timeout;
    # a trip raises DB::Error, so statement atomicity rolls back any
    # partial writes and the mutex is released promptly.
    private def check_statement_deadline! : Nil
      if (deadline = @stmt_deadline) && Time.instant > deadline
        raise DB::Error.new("statement timeout exceeded")
      end
      nil
    end

    private def charge_scan_tick! : Nil
      if @stmt_deadline
        @stmt_scan_ticks += 1
        check_statement_deadline! if (@stmt_scan_ticks & 1023) == 0
      end
      nil
    end

    # Charge a single row one at a time (join expansion, so the budget
    # trips mid-scan instead of after the full cross-product exists).
    private def charge_one_row!(row : Row, context : String) : Nil
      charge_materialization!(1_i64, context, row)
      nil
    end

    # S-07 (#245): arm/disarm the per-statement wall-clock deadline
    # (milliseconds; 0 disables). The standalone server sets this once
    # at startup; embedded users may use PRAGMA statement_timeout.
    def statement_timeout_ms=(ms : Int64) : Nil
      raise DB::Error.new("invalid value for statement_timeout: #{ms}") if ms < 0
      @statement_timeout_ms = ms
      nil
    end

    def execute(sql : String, args : Array(Value), in_txn : Bool = false) : ExecuteResult
      @queries_total.add(1)
      t0 = Time.instant
      exec_out = @mutex.synchronize do
        # Subquery results are memoized for this statement only (uncorrelated
        # subqueries are constant per statement); clearing here, under the
        # execution mutex, also drops entries if a previous statement raised.
        @subquery_cache.clear
        stmt = Parser.new(Lexer.new(sql).tokenize).parse
        binder = ParamBinder.new(args)
        # C-06 interim ownership: a different fiber may not write, BEGIN,
        # COMMIT or ROLLBACK while a transaction owned by another fiber is
        # active. Reads fall through to the committed-only snapshot below.
        unless @tx_stack.empty?
          owner_f = @tx_owner_fiber || @raw_tx_fiber
          if owner_f && Fiber.current != owner_f
            if stmt.is_a?(AST::Begin) || stmt.is_a?(AST::Commit) || stmt.is_a?(AST::Rollback) ||
               stmt.is_a?(AST::Savepoint) || stmt.is_a?(AST::ReleaseSavepoint) || stmt.is_a?(AST::RollbackTo) ||
               write_stmt?(stmt)
              raise DB::Error.new("cannot execute statement - transaction owned by another connection")
            end
          end
        end
        # committed_only: true only for concurrent readers while a transaction is
        # active. The transaction owner is identified either by crystal-db's managed
        # tx flag (in_txn) or by being the same fiber that issued a raw SQL BEGIN.
        owns_tx = in_txn || Fiber.current == @raw_tx_fiber
        committed_only = !owns_tx && !@tx_stack.empty?
        res = begin
          @committed_only_view = committed_only
          # Statement-level atomicity: every statement that writes runs inside
          # an implicit savepoint, so any exception (constraint, storage
          # failure, ...) rolls back all dirty pages it produced -- including
          # pages freed eagerly along the way -- instead of letting
          # autocommit persist a half-applied statement (the #20 data-loss
          # bug).  Restoring the in-memory catalog state too matters because
          # a failed CREATE/ALTER/DROP would otherwise leave @tables
          # describing schema the rolled-back pages never recorded.
          #
          # Transaction-control statements are exempt: BEGIN/COMMIT/ROLLBACK
          # and savepoint operations manage @tx_stack/@pager savepoints
          # themselves, and wrapping them would corrupt that bookkeeping
          # (e.g. a failed COMMIT must not be "rolled back" to before it).
          statement_savepoint = nil
          unless stmt.is_a?(AST::Begin) || stmt.is_a?(AST::Commit) || stmt.is_a?(AST::Rollback) ||
                 stmt.is_a?(AST::Savepoint) || stmt.is_a?(AST::ReleaseSavepoint) || stmt.is_a?(AST::RollbackTo)
            @stmt_savepoint_seq += 1
            sp_name = "__tpdb_stmt_#{@stmt_savepoint_seq}"
            snap = Snapshot.new(deep_copy_tables, @last_insert_rowid, @indexes.dup,
                                @col_indexes.transform_values(&.dup))
            saved_user_version = @user_version
            saved_application_id = @application_id
            saved_schema_version = @schema_version
            saved_foreign_keys = @foreign_keys
            saved_journal_mode = @journal_mode
            saved_synchronous = @synchronous
            saved_busy_timeout = @busy_timeout
            @pager.push_savepoint(sp_name)
            statement_savepoint = {sp_name, snap, saved_user_version, saved_application_id, saved_schema_version, saved_foreign_keys,
                                   saved_journal_mode, saved_synchronous, saved_busy_timeout, @max_materialized_rows, @max_materialized_bytes, @statement_timeout_ms}
          end
          begin
            # Q-02: fresh materialization budget per top-level statement.
            @mat_rows = 0_i64
            @mat_bytes = 0_i64
            # S-07 (#245): arm the wall-clock deadline for this statement
            # (0 disables). Cleared in the ensure below so a deadline can
            # never leak into a later statement or a nested execute.
            @stmt_scan_ticks = 0_i64
            @stmt_deadline = @statement_timeout_ms > 0 ? Time.instant + @statement_timeout_ms.milliseconds : nil
            result = exec_stmt(stmt, binder, committed_only)
            if sp = statement_savepoint
              @pager.release_savepoint(sp[0])
              # A statement that itself opened a transaction via nested
              # exec_stmt calls (never for the exempt kinds above) would
              # leave no entry here; @tx_stack is untouched by design.
            end
            result
          rescue ex
            if sp = statement_savepoint
              begin
                @pager.pop_savepoint(sp[0])
                @pager.release_savepoint(sp[0])
                @tables = sp[1].tables
                @last_insert_rowid = sp[1].last_insert_rowid
                @indexes = sp[1].indexes
                @col_indexes = sp[1].col_indexes
                @user_version = sp[2]
                @application_id = sp[3]
                @schema_version = sp[4]
                @foreign_keys = sp[5]
                @journal_mode = sp[6]
                @synchronous = sp[7]
                @busy_timeout = sp[8]
                @max_materialized_rows = sp[9]
                @max_materialized_bytes = sp[10]
                @statement_timeout_ms = sp[11]
                @pager.user_version = @user_version
                @pager.application_id = @application_id
                @pager.schema_version = @schema_version
                if @tx_stack.empty?
                  load_catalog
                else
                  rebuild_btrees_from_snapshot
                end
              rescue err
                # Never mask the original statement error; a failed rollback
                # (e.g. corrupt catalog after a partial write) must still
                # surface the error the caller caused.
                STDERR.puts "statement rollback failed: #{err}"
              end
            end
            raise ex
          end
        ensure
          @committed_only_view = false
          @stmt_deadline = nil
        end
        # Track raw SQL transaction ownership by fiber (managed txns use perform_begin_transaction).
        case stmt
        when AST::Begin
          if @tx_stack.size == 1
            @raw_tx_fiber = Fiber.current
            @tx_owner_fiber = Fiber.current
          end
        when AST::Commit, AST::Rollback
          if @tx_stack.empty?
            @raw_tx_fiber = nil
            @tx_owner_fiber = nil
          end
        when AST::Insert, AST::Update, AST::Delete,
             AST::CreateTable, AST::DropTable, AST::AlterTable,
             AST::CreateIndex, AST::DropIndex
          @writes_total.add(1)
        when AST::With
          @writes_total.add(1) if write_stmt?(stmt.stmt)
        end
        res
      end
      ms = (Time.instant - t0).total_milliseconds
      if ms >= slow_query_ms
        @slow_queries_total.add(1)
        STDERR.puts "[SLOW] #{ms.round.to_i}ms  #{SQL.truncate_sql_for_log(sql)}"
      end
      exec_out
    end

    private def make_snapshot(savepoint_name : String? = nil) : Snapshot
      Snapshot.new(deep_copy_tables, @last_insert_rowid, @indexes.dup,
                   @col_indexes.transform_values(&.dup), savepoint_name,
                   @user_version, @application_id, @schema_version,
                   @foreign_keys, @journal_mode, @synchronous, @busy_timeout,
                   @max_materialized_rows, @max_materialized_bytes)
    end

    private def restore_snapshot_pragmas(snap : Snapshot) : Nil
    @user_version = snap.user_version
    @application_id = snap.application_id
    @schema_version = snap.schema_version
    @foreign_keys = snap.foreign_keys
    @journal_mode = snap.journal_mode
    @synchronous = snap.synchronous
    @busy_timeout = snap.busy_timeout
    @max_materialized_rows = snap.max_materialized_rows
    @max_materialized_bytes = snap.max_materialized_bytes
      @pager.user_version = @user_version
      @pager.application_id = @application_id
      @pager.schema_version = @schema_version
    end

    # C-06 interim: only the fiber that began the active transaction (or a
    # raw BEGIN owner) may write / COMMIT / ROLLBACK it. Reads from other
    # fibers are allowed (committed_only snapshot). Managed pool txns go
    # through begin_transaction which records the owner fiber; raw SQL
    # BEGIN records @raw_tx_fiber in execute().
    private def check_tx_owner!(allow_write : Bool = true) : Nil
      return if @tx_stack.empty?
      owner = @tx_owner_fiber || @raw_tx_fiber
      return if owner.nil?
      return if Fiber.current == owner
      if allow_write
        raise DB::Error.new("cannot execute write statement - transaction owned by another connection")
      end
    end

    private def write_stmt?(stmt : AST::Stmt) : Bool
      case stmt
      when AST::Insert, AST::Update, AST::Delete, AST::CreateTable, AST::DropTable,
           AST::AlterTable, AST::CreateIndex, AST::DropIndex, AST::Vacuum
        true
      when AST::With
        write_stmt?(stmt.stmt)
      else
        false
      end
    end

    protected def set_table(name : String, table : Table) : Nil
      @mutex.synchronize { @tables[name] = table }
    end

    def begin_transaction : Nil
      @mutex.synchronize do
        if @tx_stack.empty?
          capture_committed_snapshot
          @tx_owner_fiber = Fiber.current
        elsif @tx_owner_fiber && Fiber.current != @tx_owner_fiber
          raise DB::Error.new("cannot begin transaction - transaction owned by another connection")
        end
        @tx_stack << make_snapshot
      end
    end

    def commit_transaction : Nil
      @mutex.synchronize do
        raise DB::Error.new("cannot commit - no transaction is active") if @tx_stack.empty?
        check_tx_owner!
        @tx_stack.clear
        clear_committed_snapshot
        @raw_tx_fiber = nil
        @tx_owner_fiber = nil
        @pager.user_version = @user_version
        @pager.application_id = @application_id
        @pager.schema_version = @schema_version
        save_catalog(count_schema_change: false)
        begin; @pager.user_version = @user_version; @pager.application_id = @application_id; @pager.schema_version = @schema_version; end; @pager.commit unless in_transaction?
      end
    end

    # Flush dirty pager pages to disk (WAL). Safe to call outside transactions.
    def commit_pager : Nil
      @mutex.synchronize do
        @pager.user_version = @user_version
        @pager.application_id = @application_id
        @pager.schema_version = @schema_version
        @pager.commit
      end
    end

    # Flush dirty pages to WAL, then merge WAL into the main file.
    # After this the main DB file is self-contained for snapshotting.
    def flush_and_checkpoint : Nil
      @mutex.synchronize do
        @pager.user_version = @user_version
        @pager.application_id = @application_id
        @pager.schema_version = @schema_version
        @pager.commit
        @pager.checkpoint
      end
    end

    # Thread-safe copy of the DB file for snapshotting.  Holds @mutex so a
    # concurrent checkpoint cannot write to the source file during the copy.
    def copy_db_file(dest : String) : Nil
      @mutex.synchronize do
        File.copy(@pager.path.not_nil!, dest)
        File.open(dest, "r") { |f| f.fsync }
      end
    end

    # Replace the pager's underlying file with a snapshot copy and reload.
    # Called when an InstallSnapshot restores the DB state on a follower.
    # Deletes the old WAL first so its stale committed frames don't overwrite
    # the snapshot data on replay.
    def replace_pager_from_file(path : String) : Nil
      @mutex.synchronize do
        db_path = @pager.path
        raise DB::Error.new("pager has no file path") unless db_path
        tmp_path = db_path + ".replace-tmp"
        begin
          File.copy(path, tmp_path)
          File.open(tmp_path, "r") { |f| f.fsync }
          @pager.close
          File.delete(db_path + "-wal") rescue nil
          File.rename(tmp_path, db_path)
          fsync_dir(db_path)
        rescue ex
          File.delete(tmp_path) rescue nil
          raise ex
        end
        @pager = Storage::Pager.new(db_path)
        load_catalog
      end
    end

    # Discard the current pager and start fresh.  If file-backed, deletes the DB
    # file so replay_committed rebuilds from the Raft log without stale state.
    def recreate_pager! : Nil
      @mutex.synchronize do
        old_path = @pager.path
        @pager.close
        if old_path
          wal_path = old_path + "-wal"
          File.delete(old_path) rescue nil
          File.delete(wal_path) rescue nil
        end
        @pager = Storage::Pager.new(old_path)
        load_catalog
      end
    end

    def rollback_transaction(force : Bool = false) : Nil
      @mutex.synchronize do
        raise DB::Error.new("cannot rollback - no transaction is active") if @tx_stack.empty?
        check_tx_owner! unless force
        if snap = @tx_stack.first?
          @tables = snap.tables
          @last_insert_rowid = snap.last_insert_rowid
          @indexes = snap.indexes
          @col_indexes = snap.col_indexes
          restore_snapshot_pragmas(snap)
        end
        @tx_stack.clear
        clear_committed_snapshot
        @raw_tx_fiber = nil
        @tx_owner_fiber = nil
        keep_uv, keep_aid, keep_sv = @user_version, @application_id, @schema_version
        @pager.rollback
        load_catalog
        @user_version = keep_uv
        @application_id = keep_aid
        @schema_version = keep_sv.zero? && !@tables.empty? && keep_sv == @pager.schema_version ? @schema_version : keep_sv
        @pager.user_version = @user_version
        @pager.application_id = @application_id
        @pager.schema_version = @schema_version
      end
    end

    def create_savepoint(name : String) : Nil
      @mutex.synchronize do
        check_tx_owner! unless @tx_stack.empty?
        if @tx_stack.empty?
          capture_committed_snapshot
          @raw_tx_fiber = Fiber.current
          @tx_owner_fiber = Fiber.current
        end
        @tx_stack << make_snapshot(name)
        @pager.push_savepoint(name)
      end
    end

    def release_savepoint(name : String) : Nil
      @mutex.synchronize do
        idx = @tx_stack.rindex { |snap| snap.savepoint_name == name }
        raise DB::Error.new("no such savepoint: #{name}") unless idx
        @tx_stack = @tx_stack[0...idx]
        top_level = @tx_stack.empty?
        if top_level
          clear_committed_snapshot
          @raw_tx_fiber = nil
          @tx_owner_fiber = nil
        end
        @pager.release_savepoint(name)
        if top_level
          @pager.user_version = @user_version
          @pager.application_id = @application_id
          @pager.schema_version = @schema_version
          save_catalog(count_schema_change: false)
          @pager.commit
        end
      end
    end

    def rollback_to_savepoint(name : String) : Nil
      @mutex.synchronize do
        idx = @tx_stack.rindex { |snap| snap.savepoint_name == name }
        raise DB::Error.new("no such savepoint: #{name}") unless idx
        snap = @tx_stack[idx]
        @tx_stack = @tx_stack[0..idx]
        @last_insert_rowid = snap.last_insert_rowid
        @pager.pop_savepoint(name)
        load_catalog
        restore_snapshot_pragmas(snap)
      end
    end

    # M-27 helpers. `ctest_materialization_cap` returns LIMIT+OFFSET only
    # for a plain prefix scan of the CTE: bare SELECT/compound-SELECT of
    # (optionally aliased) CTE rows in yield order, with a literal or
    # parameterized limit and no DISTINCT/GROUP BY/HAVING/aggregate/window.
    # Anything that could reorder, drop or synthesize rows gets no cap and
    # keeps the full recursive materialization (and its 10000 cap error).
    private def cte_materialization_cap(name : String, stmt : AST::Stmt, binder : ParamBinder, defined : Set(String)) : Int64?
      cte_stmt_cap(name, stmt, binder, defined)
    end

    private def cte_stmt_cap(name : String, stmt : AST::Stmt, binder : ParamBinder, defined : Set(String)) : Int64?
      case stmt
      when AST::Select
        return nil if stmt.distinct || stmt.group_by.present? || stmt.having_expr
        return nil if stmt.order_by.present? || stmt.joins.present? || stmt.from_subquery
        return nil if stmt.from_tbl != name
        return nil if stmt.sel_cols.any? { |sc| contains_window?(sc.expr) || contains_aggregate?(sc.expr) || expr_has_subquery?(sc.expr) }
        return nil if (w = stmt.where_expr) && expr_has_subquery?(w)
        # A WHERE that rejects early rows would need rows past the cap to
        # fill LIMIT+OFFSET outputs, so only an absent WHERE is a pure
        # prefix.  (Scalar projection is unchanged either way.)
        return nil if stmt.where_expr
        unless stmt.limit_expr
          return nil
        end
        lim_off_cap(stmt.limit_expr, stmt.offset_expr, binder)
      when AST::CompoundSelect
        return nil if stmt.order_by.present?
        return nil unless stmt.op.union_all?
        outer = lim_off_cap(stmt.limit_expr, stmt.offset_expr, binder)
        return nil if outer.nil?
        # Each arm must be a plain scan of this CTE (no own LIMIT needed:
        # prefix of the concatenation is covered by bounding each arm to
        # the outer cap).
        return outer if cte_plain_scan?(name, stmt.left, defined) && cte_plain_scan?(name, stmt.right, defined)
        nil
      else
        nil
      end
    end

    private def cte_plain_scan?(name : String, stmt : AST::SelectStmt, defined : Set(String)) : Bool
      enter_select_depth
      begin
        cte_plain_scan_inner?(name, stmt, defined)
      ensure
        leave_select_depth
      end
    end

    private def cte_plain_scan_inner?(name : String, stmt : AST::SelectStmt, defined : Set(String)) : Bool
      case stmt
      when AST::Select
        !stmt.distinct && stmt.group_by.empty? && !stmt.having_expr && stmt.order_by.empty? &&
          stmt.joins.empty? && stmt.from_subquery.nil? && stmt.from_tbl == name && stmt.where_expr.nil? &&
          stmt.sel_cols.none? { |sc| contains_window?(sc.expr) || contains_aggregate?(sc.expr) || expr_has_subquery?(sc.expr) }
      when AST::CompoundSelect
        stmt.op.union_all? && stmt.order_by.empty? && stmt.limit_expr.nil? &&
          cte_plain_scan?(name, stmt.left, defined) && cte_plain_scan?(name, stmt.right, defined)
      when AST::WithSelect
        stmt.ctes.all? { |c| !c.name.downcase.in?(defined.map(&.downcase)) } &&
          cte_plain_scan?(name, stmt.stmt, defined)
      else
        false
      end
    end

    private def lim_off_cap(limit_e : AST::Expr?, offset_e : AST::Expr?, binder : ParamBinder) : Int64?
      lim = limit_e ? limit_value(eval_expr(limit_e, [] of Value, nil, binder)) : Int64::MAX
      return nil if lim < 0
      off = offset_e ? limit_value(eval_expr(offset_e, [] of Value, nil, binder)) : 0_i64
      off = 0_i64 if off < 0
      return nil if lim >= Int64::MAX - off
      lim + off
    end

    private def expr_has_subquery?(expr : AST::Expr) : Bool
      enter_expr_depth
      begin
        expr_has_subquery_inner?(expr)
      ensure
        leave_expr_depth
      end
    end

    private def expr_has_subquery_inner?(expr : AST::Expr) : Bool
      case expr
      when AST::Subquery then true
      when AST::InExpr then !expr.subquery.nil? || expr_has_subquery?(expr.expr) || expr.values.any? { |v| expr_has_subquery?(v) }
      when AST::FnCall then expr.args.any? { |a| expr_has_subquery?(a) }
      when AST::BinOp then expr_has_subquery?(expr.left) || expr_has_subquery?(expr.right)
      when AST::BitNot then expr_has_subquery?(expr.expr)
      when AST::UnaryNot then expr_has_subquery?(expr.expr)
      when AST::CaseExpr
        (expr.operand ? expr_has_subquery?(expr.operand.not_nil!) : false) ||
          expr.whens.any? { |c, r| expr_has_subquery?(c) || expr_has_subquery?(r) } ||
          (expr.else_expr ? expr_has_subquery?(expr.else_expr.not_nil!) : false)
      when AST::IsNull then expr_has_subquery?(expr.expr)
      when AST::LikeExpr
        expr_has_subquery?(expr.expr) || expr_has_subquery?(expr.pattern) || (!expr.escape.nil? && expr_has_subquery?(expr.escape.not_nil!))
      when AST::WindowExpr
        expr.fn_args.any? { |a| expr_has_subquery?(a) } || expr.partition_by.any? { |a| expr_has_subquery?(a) } ||
          expr.order_by.any? { |oi| expr_has_subquery?(oi.expr) }
      else false
      end
    end

    private def expr_references_column?(expr : AST::Expr) : Bool
      enter_expr_depth
      begin
        expr_references_column_inner?(expr)
      ensure
        leave_expr_depth
      end
    end

    private def expr_references_column_inner?(expr : AST::Expr) : Bool
      case expr
      when AST::ColRef then true
      when AST::FnCall then expr.args.any? { |a| expr_references_column?(a) }
      when AST::BinOp then expr_references_column?(expr.left) || expr_references_column?(expr.right)
      when AST::BitNot then expr_references_column?(expr.expr)
      when AST::UnaryNot then expr_references_column?(expr.expr)
      when AST::CaseExpr
        (expr.operand ? expr_references_column?(expr.operand.not_nil!) : false) ||
          expr.whens.any? { |c, r| expr_references_column?(c) || expr_references_column?(r) } ||
          (expr.else_expr ? expr_references_column?(expr.else_expr.not_nil!) : false)
      when AST::IsNull then expr_references_column?(expr.expr)
      when AST::LikeExpr
        expr_references_column?(expr.expr) || expr_references_column?(expr.pattern) ||
          (!expr.escape.nil? && expr_references_column?(expr.escape.not_nil!))
      when AST::InExpr then expr_references_column?(expr.expr) || expr.values.any? { |v| expr_references_column?(v) }
      when AST::WindowExpr
        expr.fn_args.any? { |a| expr_references_column?(a) } ||
          expr.partition_by.any? { |a| expr_references_column?(a) } ||
          expr.order_by.any? { |oi| expr_references_column?(oi.expr) }
      else false
      end
    end

    # Re-run the outer statement with the capped CTE bound, matching slugs
    # (later CTE definitions that simply pass rows through) against the
    # bounded row set.  Fallback: run the plain outer statement as-is.
    private def finish_bounded_ctes(saved : Hash(String, Tuple(TableSchema, Array(Row))), ctes : Array(AST::CteDef), stmt : AST::Stmt?, done_cte : AST::CteDef, cols : Array(ColSchema), rows : Array(Row), committed_only : Bool, current_binder : ParamBinder, recursive : Bool = false, &blk : -> ExecuteResult) : ExecuteResult
      begin
        schema = TableSchema.new(done_cte.name, cols, [] of String)
        bind_cte(done_cte.name, schema, rows)
        # Remaining CTEs: evaluate non-recursive definitions normally.
        idx = ctes.index { |c| c.name == done_cte.name } || -1
        if idx >= 0 && idx + 1 < ctes.size
          exec_with_ctes(ctes[(idx + 1)..], recursive, current_binder, committed_only, nil) { blk.call }
        else
          blk.call
        end
      ensure
        restore_cte_bindings(saved)
      end
    end

    private def exec_with_ctes(ctes : Array(AST::CteDef), recursive : Bool, binder : ParamBinder, committed_only : Bool = false, stmt : AST::Stmt? = nil, &blk2 : -> ExecuteResult) : ExecuteResult
      saved = @cte_bindings.dup
      begin
        ctes.each do |cte|
          if recursive && (csq = cte.query.as?(AST::CompoundSelect)) && (csq.op.union_all? || csq.op.union?)
            # M-27: when the outer statement is a plain prefix scan of this
            # CTE, materialize no more rows than LIMIT+OFFSET can consume.
            has_inner_trailing = csq.order_by.present? || !csq.limit_expr.nil? || !csq.offset_expr.nil?
            cap = if stmt && !has_inner_trailing
                    cte_materialization_cap(cte.name, stmt, binder, ctes.map(&.name).to_set)
                  else
                    nil
                  end
            inner_cap = csq.limit_expr ? lim_off_cap(csq.limit_expr, csq.offset_expr, binder) : nil
            union_all = csq.op.union_all?
            base_q = query_result_of(csq.left, binder, committed_only)
            unless cte.cols.empty?
              if cte.cols.size != base_q.col_names.size
                raise DB::Error.new("table #{cte.name} has #{base_q.col_names.size} columns but #{cte.cols.size} column names were specified")
              end
            end
            col_names = cte.cols.empty? ? base_q.col_names : cte.cols
            base_rows = base_q.rows.map { |r| r.map { |v| v } }
            seen = Set(String).new
            unless union_all
              uniq = [] of Row
              base_rows.each do |r|
                k = canonical_key(r)
                next if seen.includes?(k)
                seen.add(k); uniq << r
              end
              base_rows = uniq
            end
            cols = col_names.map { |n| ColSchema.new(n, "TEXT", false) }
            if cap.nil?
              # Q-02 hard ceiling: no LIMIT prefix to trim to, so the
              # base (and later each generated) row set is charged
              # against the per-statement budget and errors past it.
              charge_materialization!(base_rows.size.to_i64, "recursive CTE", base_rows.first?)
            end
            if cap && base_rows.size.to_i64 >= cap
              result_rows = base_rows[0, cap.to_i]
              schema = TableSchema.new(cte.name, cols, [] of String)
              bind_cte(cte.name, schema, result_rows)
              return finish_bounded_ctes(saved, ctes, stmt, cte, cols, result_rows, committed_only, binder, recursive) { blk2.call }
            end
            skip_recursion = false
            if inner_cap && csq.order_by.empty? && base_rows.size.to_i64 >= inner_cap
              result_rows = base_rows[0, inner_cap.to_i]
              skip_recursion = true
            else
              result_rows = base_rows
            end
            working = result_rows
            iter = 0
            hit_limit = false
            while !skip_recursion && iter < 10000
              iter += 1
              schema_tmp = TableSchema.new(cte.name, cols, [] of String)
              bind_cte(cte.name, schema_tmp, working.dup)
              rec2 = query_result_of(csq.right, binder, committed_only)
              if rec2.col_names.size != col_names.size
                raise DB::Error.new("all SELECTs to the left and right of UNION do not have the same number of result columns")
              end
              new_rows = [] of Row
              rec2.rows.each do |r|
                if union_all
                  charge_one_row!(r, "recursive CTE") if cap.nil?
                  new_rows << r
                else
                  k = canonical_key(r)
                  next if seen.includes?(k)
                  seen.add(k)
                  charge_one_row!(r, "recursive CTE") if cap.nil?
                  new_rows << r
                end
              end
              break if new_rows.empty?
              if cap
                room = cap - result_rows.size.to_i64
                new_rows = new_rows[0, room.to_i] if room < new_rows.size.to_i64
                if room <= 0
                  result_rows = result_rows[0, cap.to_i]
                  return finish_bounded_ctes(saved, ctes, stmt, cte, cols, result_rows, committed_only, binder, recursive) { blk2.call }
                end
              end
              result_rows.concat(new_rows)
              working = new_rows
              hit_limit = true if iter >= 10000
              if cap && result_rows.size.to_i64 >= cap
                result_rows = result_rows[0, cap.to_i]
                return finish_bounded_ctes(saved, ctes, stmt, cte, cols, result_rows, committed_only, binder, recursive) { blk2.call }
              end
              if inner_cap && csq.order_by.empty? && result_rows.size.to_i64 >= inner_cap
                break
              end
            end
            if hit_limit && !working.empty? && !cap
              # One more probe would be needed to know if finite; check if recursion would continue is expensive.
              # Per report: raise rather than silently truncate when cap reached with work remaining in last iteration.
              # working non-empty after 10000 iterations means at least 10000 recursive steps produced rows; probe once more cheaply:
              schema_tmp = TableSchema.new(cte.name, cols, [] of String)
              bind_cte(cte.name, schema_tmp, working.dup)
              probe = query_result_of(csq.right, binder, committed_only)
              has_more = union_all ? !probe.rows.empty? : probe.rows.any? { |r| !seen.includes?(canonical_key(r)) }
              if has_more
                raise DB::Error.new("recursive CTE iteration limit exceeded (10000)")
              end
            end
            unless csq.order_by.empty?
              result_rows = order_compound_rows(result_rows, csq.order_by, col_names, binder)
            end
            if csq.limit_expr || csq.offset_expr
              result_rows = apply_limit_values(result_rows, csq.limit_expr, csq.offset_expr, binder)
            end
            schema = TableSchema.new(cte.name, cols, [] of String)
            bind_cte(cte.name, schema, result_rows)
          else
            qr = query_result_of(cte.query, binder, committed_only)
            unless cte.cols.empty?
              if cte.cols.size != qr.col_names.size
                raise DB::Error.new("table #{cte.name} has #{qr.col_names.size} columns but #{cte.cols.size} column names were specified")
              end
            end
            col_names = cte.cols.empty? ? qr.col_names : cte.cols
            # Q-02: charge the fully materialized CTE rows before
            # binding them for the outer statement.
            charge_materialization!(qr.rows.size.to_i64, "CTE", qr.rows.first?)
            cols = col_names.map { |n| ColSchema.new(n, "TEXT", false) }
            schema = TableSchema.new(cte.name, cols, [] of String)
            bind_cte(cte.name, schema, qr.rows)
          end
        end
        blk2.call
      ensure
        restore_cte_bindings(saved)
      end
    end

    private def bind_cte(name : String, schema : TableSchema, rows : Array(Row)) : Nil
      @cte_bindings[name] = {schema, rows}
      @subquery_cache.clear
    end

    private def restore_cte_bindings(saved : Hash(String, Tuple(TableSchema, Array(Row)))) : Nil
      @cte_bindings = saved
      @subquery_cache.clear
    end

    private def query_result_of(q : AST::SelectStmt, binder : ParamBinder, committed_only : Bool = false) : QueryResult
      r = exec_select_stmt(q, binder, committed_only)
      r.as?(QueryResult) || raise DB::Error.new("subquery failed")
    end

    private def cte_source(name : String) : Tuple(TableSchema, Array(Row))?
      bound = @cte_bindings[name]?
      return nil unless bound
      schema, rows = bound
      {schema, rows}
    end

    # M-29: LIMIT+OFFSET for a plain left-major join scan.  The cap is
    # applied only at the final join step (intermediate steps are exact),
    # only when that step is not RIGHT/FULL (its unmatched-right tail is
    # appended last), and only with no WHERE (a pre-filter cap could
    # under-fill results after WHERE rejects early rows).  nil means
    # "materialize fully (subject to the Q-02 budget)", preserving prior
    # behavior for results that fit.
    private def join_output_cap(stmt : AST::Select, binder : ParamBinder) : Int64?
      return nil if stmt.distinct || stmt.group_by.present? || stmt.having_expr || stmt.order_by.present?
      return nil if stmt.where_expr
      return nil if stmt.sel_cols.any? { |sc| contains_window?(sc.expr) || contains_aggregate?(sc.expr) }
      last = stmt.joins.last?
      return nil if last.nil?
      return nil if last.join_type == AST::JoinClause::Type::Right || last.join_type == AST::JoinClause::Type::Full
      return nil unless stmt.limit_expr
      lim_off_cap(stmt.limit_expr, stmt.offset_expr, binder)
    end

    private def run_generic_joins(left_alias : String, left_schema : TableSchema, left_rows : Array(Row), joins : Array(AST::JoinClause), binder : ParamBinder, row_cap : Int64? = nil, committed_only : Bool = false) : Tuple(Array(Row), TableSchema)
      parts = Array(Tuple(String, TableSchema)).new
      parts << {left_alias, left_schema}
      right_entries = Array(Array({key: Bytes, row: Row})).new
      joins.each do |join|
        j_alias = join.alias_name || join.tbl
        if src = cte_source(join.tbl)
          j_schema, j_rows = src
          parts << {j_alias, j_schema}
          right_entries << j_rows.map { |r| {key: Bytes.empty, row: r} }
        else
          j_table = visible_tables(committed_only)[join.tbl]? || raise DB::Error.new("no such table: #{join.tbl}")
          j_bt = visible_btree?(join.tbl, committed_only) || raise DB::Error.new("no btree for table: #{join.tbl}")
          parts << {j_alias, j_table.schema}
          entries = [] of {key: Bytes, row: Row}
          codec = Storage::RowCodec
          j_bt.scan { |k, v| entries << {key: k.dup, row: codec.decode(v)} }
          right_entries << entries
        end
      end
      partials = (0...parts.size).map { |i| build_joined_schema(parts[0..i]) }
      joined_schema = partials.last
      current_rows = left_rows.map { |r| r.map { |v| v } }
      joins.each_with_index do |join, i|
        j_cols = parts[i + 1][1].cols.size
        right_preserved = join.join_type == AST::JoinClause::Type::Right || join.join_type == AST::JoinClause::Type::Full
        left_preserved = join.join_type == AST::JoinClause::Type::Left || join.join_type == AST::JoinClause::Type::Full
        entries = right_entries[i].map { |e| JoinEntry.new(e[:key], e[:row]) }
        if row_cap && i == joins.size - 1 && !right_preserved
          current_rows = join_step(join, current_rows, entries, j_cols, partials[i + 1], binder, left_preserved, right_preserved, row_cap)
        else
          current_rows = join_step(join, current_rows, entries, j_cols, partials[i + 1], binder, left_preserved, right_preserved, nil)
        end
      end
      {current_rows, joined_schema}
    end

    private def exec_select_stmt(q : AST::SelectStmt, binder : ParamBinder, committed_only : Bool = false) : ExecuteResult
      enter_select_depth
      begin
        exec_select_stmt_inner(q, binder, committed_only)
      ensure
        leave_select_depth
      end
    end

    private def exec_select_stmt_inner(q : AST::SelectStmt, binder : ParamBinder, committed_only : Bool = false) : ExecuteResult
      case q
      when AST::Select         then exec_select(q, binder, committed_only)
      when AST::CompoundSelect then exec_compound(q, binder, committed_only)
      when AST::WithSelect     then exec_with_ctes(q.ctes, q.recursive, binder, committed_only, q.stmt) { exec_select_stmt(q.stmt, binder, committed_only) }
      else raise DB::Error.new("unsupported select #{q.class}")
      end
    end

    private def exec_compound(stmt : AST::CompoundSelect, binder : ParamBinder, committed_only : Bool = false) : QueryResult
      lq = query_result_of(stmt.left, binder, committed_only)
      rq = query_result_of(stmt.right, binder, committed_only)
      if lq.col_names.size != rq.col_names.size
        raise DB::Error.new("all SELECTs to the left and right of #{stmt.op} do not have the same number of result columns")
      end
      rows = case stmt.op
             when AST::CompoundOp::UnionAll then lq.rows + rq.rows
             when AST::CompoundOp::Union    then dedup_rows(lq.rows + rq.rows)
             when AST::CompoundOp::Intersect
               rkeys = Set(String).new
               rq.rows.each { |r| rkeys << canonical_key(r) }
               seen = Set(String).new
               lq.rows.select { |r| k = canonical_key(r); rkeys.includes?(k) && seen.add?(k) }
             when AST::CompoundOp::Except
               rkeys = Set(String).new
               rq.rows.each { |r| rkeys << canonical_key(r) }
               seen = Set(String).new
               lq.rows.select { |r| k = canonical_key(r); !rkeys.includes?(k) && seen.add?(k) }
             else raise DB::Error.new("unsupported compound op")
             end
      # Q-02: the concatenated/deduped arm results are retained in
      # memory at once; charge the retained set (arms already charged
      # any join/CTE production internally).
      charge_materialization!(rows.size.to_i64, "compound SELECT", rows.first?)
      rows = order_compound_rows(rows, stmt.order_by, lq.col_names, binder) unless stmt.order_by.empty?
      rows = apply_limit_values(rows, stmt.limit_expr, stmt.offset_expr, binder) if stmt.limit_expr
      QueryResult.new(lq.col_names, rows)
    end

    private def order_compound_rows(rows : Array(Row), order_by : Array(AST::OrderItem), col_names : Array(String), binder : ParamBinder) : Array(Row)
      keys = rows.map do |row|
        order_by.map do |item|
          if ord = order_expr_ordinal(item.expr)
            raise DB::Error.new("ORDER BY term out of range: #{ord}") if ord < 1 || ord > col_names.size
            row[ord - 1]?
          elsif (expr = item.expr).is_a?(AST::ColRef)
            if expr.tbl.nil? && (idx = col_names.index(expr.col))
              row[idx]?
            elsif t = expr.tbl
              if idx = col_names.index("#{t}.#{expr.col}")
                row[idx]?
              elsif idx = col_names.index(expr.col)
                row[idx]?
              else
                eval_expr(item.expr, row, compound_schema(col_names), binder)
              end
            else
              eval_expr(item.expr, row, compound_schema(col_names), binder)
            end
          else
            eval_expr(item.expr, row, compound_schema(col_names), binder)
          end
        end
      end
      stable_sort_indices(keys, order_by).map { |i| rows[i] }
    end

    private def compound_schema(col_names : Array(String)) : TableSchema
      TableSchema.new("_compound_", col_names.map { |n| ColSchema.new(n, "TEXT", false) }, [] of String)
    end

    private def apply_limit_values(rows : Array(Row), limit_e : AST::Expr?, offset_e : AST::Expr?, binder : ParamBinder) : Array(Row)
      lim = limit_e ? limit_value(eval_expr(limit_e, [] of Value, nil, binder)) : Int64::MAX
      off = offset_e ? limit_value(eval_expr(offset_e, [] of Value, nil, binder)) : 0_i64
      off = 0_i64 if off < 0
      start = off >= rows.size ? rows.size : off.to_i
      count = lim < 0 ? rows.size - start : Math.min(lim, (rows.size - start).to_i64).to_i
      rows[start, count]
    end

    private def exec_stmt(stmt : AST::Stmt, binder : ParamBinder, committed_only : Bool = false) : ExecuteResult
      case stmt
      when AST::With            then exec_with_ctes(stmt.ctes, stmt.recursive, binder, committed_only, stmt.stmt) { exec_stmt(stmt.stmt, binder, committed_only) }
      when AST::CreateTable   then exec_create_table(stmt, binder)
      when AST::CreateIndex   then exec_create_index(stmt)
      when AST::AlterTable    then exec_alter_table(stmt, binder)
      when AST::Insert        then exec_insert(stmt, binder)
      when AST::Select        then exec_select(stmt, binder, committed_only)
      when AST::CompoundSelect then exec_compound(stmt, binder, committed_only)
      when AST::WithSelect    then exec_select_stmt(stmt, binder, committed_only)
      when AST::Update        then exec_update(stmt, binder)
      when AST::Delete        then exec_delete(stmt, binder)
      when AST::DropTable     then exec_drop_table(stmt, binder)
      when AST::DropIndex     then exec_drop_index(stmt)
      when AST::Explain       then exec_explain(stmt, binder, committed_only)
      when AST::Vacuum        then exec_vacuum
      when AST::Pragma        then exec_pragma(stmt, committed_only)
      when AST::Begin           then begin_transaction;   ExecResult.new(0_i64, 0_i64)
      when AST::Commit          then commit_transaction;  ExecResult.new(0_i64, 0_i64)
      when AST::Rollback        then rollback_transaction; ExecResult.new(0_i64, 0_i64)
      when AST::Savepoint       then create_savepoint(stmt.name);   ExecResult.new(0_i64, 0_i64)
      when AST::ReleaseSavepoint  then release_savepoint(stmt.name); ExecResult.new(0_i64, 0_i64)
      when AST::RollbackTo      then rollback_to_savepoint(stmt.name); ExecResult.new(0_i64, 0_i64)
      else
        raise DB::Error.new("unsupported statement #{stmt.class}")
      end
    end

    private def exec_create_table(stmt : AST::CreateTable, binder : ParamBinder) : ExecResult
      name = stmt.tbl
      if @tables.has_key?(name)
        return ExecResult.new(0_i64, 0_i64) if stmt.if_not_exists
        raise DB::Error.new("table #{name} already exists")
      end

      validate_name_length!(name, "table name")
      stmt.col_defs.each do |c|
        if c.unique && !c.pk
          validate_name_length!("_uq_#{name}_#{c.name}", "index name")
        end
        validate_name_length!(c.name, "column name")
        validate_name_length!(c.type_str, "column type")
        if ref = c.references
          validate_name_length!(ref[0], "referenced table name")
          ref[1].try { |rc| validate_name_length!(rc, "referenced column name") }
        end
      end
      stmt.table_pk.each { |cn| validate_name_length!(cn, "column name") }
      seen_col_names = Set(String).new
      stmt.col_defs.each do |c|
        raise DB::Error.new("duplicate column name: #{c.name}") unless seen_col_names.add?(c.name)
      end

      stmt.col_defs.each do |c|
        if c.autoincrement && !(c.pk && c.type_str.upcase.includes?("INT"))
          raise DB::Error.new("AUTOINCREMENT requires INTEGER PRIMARY KEY column: #{c.name}")
        end
      end

      col_schemas = stmt.col_defs.map { |c|
        ref = c.references
        ColSchema.new(c.name, c.type_str, c.not_null,
                      c.default_expr.try { |e| expr_to_sql(e) },
                      c.check_expr.try { |e| expr_to_sql(e) },
                      ref.try(&.[0]), ref.try(&.[1]), c.autoincrement)
      }
      pk_names = stmt.table_pk.dup
      stmt.col_defs.each { |c| pk_names << c.name if c.pk }
      # Reject declaring PK twice for same col via both forms? uniq silently was old; keep dedup but validate existence
      pk_names.uniq!
      col_names_set = stmt.col_defs.map(&.name).to_set
      pk_names.each do |pn|
        raise DB::Error.new("no such column: #{pn}") unless col_names_set.includes?(pn)
      end
      schema = TableSchema.new(name, col_schemas, pk_names)
      @tables[name] = Table.new(schema)

      root_page = Storage::BTree.create(@pager)
      @btrees[name] = Storage::BTree.new(@pager, root_page)

      # H-20: non-rowid PKs (TEXT, composite, or non-single-INT) need a real
      # unique index to enforce the whole key; single INTEGER PK is the rowid.
      unless pk_names.empty?
        rowid_pk = pk_names.size == 1 && (pi = schema.pk_idx) && schema.cols[pi].type_str.includes?("INT")
        unless rowid_pk
          idx_name = "_pk_#{name}"
          validate_name_length!(idx_name, "index name")
          idx_root = Storage::BTree.create(@pager)
          meta = Storage::IndexMeta.new(idx_name, name, pk_names.dup, idx_root, true)
          @indexes[idx_name] = meta
          @index_btrees[idx_name] = Storage::BTree.new(@pager, idx_root)
          col_key = "#{name}.#{pk_names[0]}"
          (@col_indexes[col_key] ||= [] of String) << idx_name
        end
      end
      # NOT NULL for PK columns (SQLite: PK columns are implicitly NOT NULL except legacy rowid quirk; enforce for non-rowid)
      # (Handled at insert via pk null check for _pk_ tables.)

      # Auto-create implicit unique indexes for columns declared UNIQUE
      stmt.col_defs.each do |c|
        next if c.pk || !c.unique  # PK is already unique via the btree key or _pk_ index
        idx_name = "_uq_#{name}_#{c.name}"
        idx_root = Storage::BTree.create(@pager)
        meta = Storage::IndexMeta.new(idx_name, name, [c.name], idx_root, true)
        @indexes[idx_name] = meta
        @index_btrees[idx_name] = Storage::BTree.new(@pager, idx_root)
        col_key = "#{name}.#{c.name}"
        (@col_indexes[col_key] ||= [] of String) << idx_name
      end

      save_catalog
      begin; @pager.user_version = @user_version; @pager.application_id = @application_id; @pager.schema_version = @schema_version; end; @pager.commit unless in_transaction?

      ExecResult.new(0_i64, 0_i64)
    end

    private def exec_explain(stmt : AST::Explain, binder : ParamBinder, committed_only : Bool = false) : QueryResult
      sel = stmt.stmt.as?(AST::Select)
      unless sel
        return QueryResult.new(["QUERY PLAN"], [["Scan: compound select".as(Value)]])
      end
      from_tbl = sel.from_tbl
      unless from_tbl
        return QueryResult.new(["QUERY PLAN"], [["Scan: no FROM clause".as(Value)]])
      end

      table = visible_tables(committed_only)[from_tbl]?
      unless table
        return QueryResult.new(["QUERY PLAN"], [["Error: no such table: #{from_tbl}".as(Value)]])
      end
      schema = table.schema
      return QueryResult.new(["QUERY PLAN"], [["Error: no btree for #{from_tbl}".as(Value)]]) unless visible_btree?(from_tbl, committed_only)

      # Approximate only: EXPLAIN must not scan the table, so this is the
      # tracked est_rows (persisted in the catalog), not a btree walk.
      # nil (legacy catalog without a stored count) renders as "unknown".
      row_count = table.est_rows || 0_i64
      rows_label = table.est_rows ? "~#{table.est_rows}" : "~unknown"

      plan_lines = Array(Array(Value)).new

      if sel.joins.present?
        join_desc = sel.joins.map { |j| "#{j.join_type} JOIN #{j.tbl}" }.join(", ")
        plan_lines << ["JOIN: #{from_tbl} with #{join_desc} (#{rows_label} rows each)".as(Value)]
      elsif aggregate_query?(sel)
        plan_lines << ["Full scan on #{from_tbl} (#{rows_label} rows)".as(Value)]
      elsif extract_pk_key(schema, sel.where_expr, binder)
        pk_col = schema.pk_idx ? schema.cols[schema.pk_idx.not_nil!].name : "rowid"
        plan_lines << ["PK lookup on #{from_tbl}.#{pk_col} (est. 1 row)".as(Value)]
      elsif idx_pair = extract_index_lookup(from_tbl, schema, sel.where_expr, binder)
        idx_bt, _ = idx_pair
        idx_name = @indexes.find { |n, m| m.table == from_tbl && @index_btrees[n]?.try(&.root_page) == idx_bt.root_page }.try(&.first) || "index"
        plan_lines << ["Index scan: #{idx_name} on #{from_tbl} (est. ~#{[row_count / 10 + 1, row_count].min} rows)".as(Value)]
      elsif between = extract_index_between(from_tbl, schema, sel.where_expr, binder)
        idx_bt, _, _, _, _ = between
        idx_name = @indexes.find { |n, m| m.table == from_tbl && @index_btrees[n]?.try(&.root_page) == idx_bt.root_page }.try(&.first) || "index"
        plan_lines << ["Index range scan (BETWEEN): #{idx_name} on #{from_tbl} (est. ~#{[row_count / 5 + 1, row_count].min} rows)".as(Value)]
      elsif range = extract_index_range(from_tbl, schema, sel.where_expr, binder)
        idx_bt, _, _ = range
        idx_name = @indexes.find { |n, m| m.table == from_tbl && @index_btrees[n]?.try(&.root_page) == idx_bt.root_page }.try(&.first) || "index"
        plan_lines << ["Index range scan: #{idx_name} on #{from_tbl} (est. ~#{[row_count / 2 + 1, row_count].min} rows)".as(Value)]
      else
        plan_lines << ["Full scan on #{from_tbl} (#{rows_label} rows)".as(Value)]
      end

      if sel.where_expr
        plan_lines << ["Filter: WHERE condition".as(Value)]
      end
      if sel.group_by.present?
        plan_lines << ["GroupBy: #{sel.group_by.size} expression(s)".as(Value)]
      end
      if sel.order_by.present?
        plan_lines << ["Sort: #{sel.order_by.map { |oi| "#{expr_to_col_name(oi.expr)} #{oi.asc ? "ASC" : "DESC"}#{oi.nulls_first.nil? ? "" : (oi.nulls_first ? " NULLS FIRST" : " NULLS LAST")}" }.join(", ")}".as(Value)]
      end
      if sel.limit_expr
        plan_lines << ["Limit".as(Value)]
      end

      QueryResult.new(["QUERY PLAN"], plan_lines)
    end

    # Supported pragmas (anything else is an error, never a silent no-op):
    #   user_version          get/set (persisted in DB header bytes 20..27)
    #   application_id        get/set (persisted in DB header bytes 28..31)
    #   schema_version        get/set (persisted in DB header bytes 32..35; bumps on DDL)
    #   table_info(t)         rows: cid,name,type,notnull,dflt_value,pk
    #   table_xinfo(t)        same as table_info (no hidden columns in this engine)
    #   foreign_key_list(t)
    #   foreign_keys          get/set ON|OFF|1|0 (session state; enforces REFERENCES when on)
    #   journal_mode          get/set (session state; accepted values lowercased)
    #   synchronous           get/set NORMAL|FULL|OFF|EXTRA|0..3 (session state)
    #   busy_timeout          get/set integer ms (session state)
    #   statement_timeout     get/set ms per statement (S-07; 0 = no deadline)
    #   max_materialized_rows get/set rows per statement (Q-02 budget; 0 = unlimited)
    #   max_materialized_bytes get/set estimated bytes per statement (Q-02; 0 = unlimited)
    #   quick_check/integrity_check  -> "ok"
    #   page_count            get (pager page count)
    #   page_size             get (PAGE_SIZE; set only accepts the current size)
    #   freelist_count        get (pages reachable from the free-list head)
    #   database_list         rows: seq,name,file (main database only)
    private def exec_pragma(stmt : AST::Pragma, committed_only : Bool = false) : ExecuteResult
      name = stmt.name
      arg = stmt.arg
      case name
      when "user_version"
        if arg
          v = arg.to_i64? || raise DB::Error.new("invalid value for PRAGMA user_version: #{arg}")
          @user_version = v
          persist_header_versions
          return QueryResult.new(["user_version"], [[v.as(Value)]])
        end
        QueryResult.new(["user_version"], [[@user_version.as(Value)]])
      when "application_id"
        if arg
          v = arg.to_i64? || raise DB::Error.new("invalid value for PRAGMA application_id: #{arg}")
          raise DB::Error.new("application_id out of Int32 range: #{arg}") unless v >= Int32::MIN && v <= Int32::MAX
          @application_id = v.to_i32
          persist_header_versions
          return QueryResult.new(["application_id"], [[@application_id.to_i64.as(Value)]])
        end
        QueryResult.new(["application_id"], [[@application_id.to_i64.as(Value)]])
      when "schema_version"
        if arg
          v = arg.to_i64? || raise DB::Error.new("invalid value for PRAGMA schema_version: #{arg}")
          raise DB::Error.new("schema_version out of Int32 range: #{arg}") unless v >= Int32::MIN && v <= Int32::MAX
          @schema_version = v.to_i32
          persist_header_versions
          return QueryResult.new(["schema_version"], [[@schema_version.to_i64.as(Value)]])
        end
        QueryResult.new(["schema_version"], [[@schema_version.to_i64.as(Value)]])
      when "table_info", "table_xinfo"
        tbl_name = arg || raise DB::Error.new("PRAGMA #{name} requires a table name")
        table = visible_tables(committed_only)[tbl_name]? || raise DB::Error.new("no such table: #{tbl_name}")
        rows = [] of Row
        table.schema.cols.each_with_index do |col, i|
          pk_pos = table.schema.pk_idxs.index(i)
          pk_flag = pk_pos ? (pk_pos + 1).to_i64 : 0_i64
          dflt = col.default_sql.as(Value)
          rows << [i.to_i64.as(Value), col.name.as(Value), col.type_str.as(Value),
                   (col.not_null ? 1_i64 : 0_i64).as(Value),
                   dflt, pk_flag.as(Value)]
        end
        QueryResult.new(["cid", "name", "type", "notnull", "dflt_value", "pk"], rows)
      when "foreign_key_list"
        tbl_name = arg || raise DB::Error.new("PRAGMA foreign_key_list requires a table name")
        table = visible_tables(committed_only)[tbl_name]? || raise DB::Error.new("no such table: #{tbl_name}")
        rows = [] of Row
        table.schema.cols.each_with_index do |col, i|
          next unless rt = col.ref_table
          rows << [rows.size.to_i64.as(Value), i.to_i64.as(Value), rt.as(Value),
                   col.name.as(Value), (col.ref_column || "").as(Value),
                   "NO ACTION".as(Value), "NO ACTION".as(Value), "NONE".as(Value)]
        end
        QueryResult.new(["id", "seq", "table", "from", "to", "on_update", "on_delete", "match"], rows)
      when "foreign_keys"
        if arg
          @foreign_keys = pragma_bool(arg, name)
          return QueryResult.new(["foreign_keys"], [[(@foreign_keys ? 1_i64 : 0_i64).as(Value)]])
        end
        QueryResult.new(["foreign_keys"], [[(@foreign_keys ? 1_i64 : 0_i64).as(Value)]])
      when "journal_mode"
        if arg
          v = arg.downcase
          unless {"delete", "truncate", "persist", "memory", "wal", "off"}.includes?(v)
            raise DB::Error.new("invalid journal_mode: #{arg}")
          end
          @journal_mode = v
        end
        QueryResult.new(["journal_mode"], [[@journal_mode.as(Value)]])
      when "synchronous"
        if arg
          v = case arg.upcase
              when "0", "OFF" then "off"
              when "1", "NORMAL" then "normal"
              when "2", "FULL" then "full"
              when "3", "EXTRA" then "extra"
              else raise DB::Error.new("invalid synchronous value: #{arg}")
              end
          @synchronous = v
        end
        QueryResult.new(["synchronous"], [[@synchronous.as(Value)]])
      when "busy_timeout"
        if arg
          @busy_timeout = arg.to_i64? || raise DB::Error.new("invalid value for PRAGMA busy_timeout: #{arg}")
        end
        QueryResult.new(["timeout"], [[@busy_timeout.as(Value)]])
      when "statement_timeout"
        if arg
          v = arg.to_i64? || raise DB::Error.new("invalid value for PRAGMA statement_timeout: #{arg}")
          raise DB::Error.new("invalid value for PRAGMA statement_timeout: #{arg}") if v < 0
          @statement_timeout_ms = v
        end
        QueryResult.new(["statement_timeout"], [[@statement_timeout_ms.as(Value)]])
      when "max_materialized_rows"
        if arg
          v = arg.to_i64? || raise DB::Error.new("invalid value for PRAGMA max_materialized_rows: #{arg}")
          raise DB::Error.new("invalid value for PRAGMA max_materialized_rows: #{arg}") if v < 0
          @max_materialized_rows = v
        end
        QueryResult.new(["max_materialized_rows"], [[@max_materialized_rows.as(Value)]])
      when "max_materialized_bytes"
        if arg
          v = arg.to_i64? || raise DB::Error.new("invalid value for PRAGMA max_materialized_bytes: #{arg}")
          raise DB::Error.new("invalid value for PRAGMA max_materialized_bytes: #{arg}") if v < 0
          @max_materialized_bytes = v
        end
        QueryResult.new(["max_materialized_bytes"], [[@max_materialized_bytes.as(Value)]])
      when "quick_check", "integrity_check"
        raise DB::Error.new("PRAGMA #{name} takes no argument") if arg
        QueryResult.new([name], [["ok".as(Value)]])
      when "page_count"
        raise DB::Error.new("PRAGMA page_count is read-only") if arg
        QueryResult.new(["page_count"], [[@pager.page_count.to_i64.as(Value)]])
      when "page_size"
        if arg
          v = arg.to_i64? || raise DB::Error.new("invalid value for PRAGMA page_size: #{arg}")
          raise DB::Error.new("unsupported page_size: #{arg} (must be #{Storage::PAGE_SIZE})") unless v == Storage::PAGE_SIZE.to_i64
        end
        QueryResult.new(["page_size"], [[Storage::PAGE_SIZE.to_i64.as(Value)]])
      when "freelist_count"
        raise DB::Error.new("PRAGMA freelist_count is read-only") if arg
        QueryResult.new(["freelist_count"], [[@pager.freelist_count.as(Value)]])
      when "database_list"
        raise DB::Error.new("PRAGMA database_list takes no argument") if arg
        file = @pager.path || ""
        QueryResult.new(["seq", "name", "file"], [[0_i64.as(Value), "main".as(Value), file.as(Value)]])
      else
        raise DB::Error.new("unknown pragma: #{name}")
      end
    end

    private def pragma_bool(arg : String, name : String) : Bool
      case arg.upcase
      when "ON", "YES", "TRUE", "1" then true
      when "OFF", "NO", "FALSE", "0" then false
      else raise DB::Error.new("invalid value for PRAGMA #{name}: #{arg}")
      end
    end

    private def persist_header_versions : Nil
      @pager.user_version = @user_version
      @pager.application_id = @application_id
      @pager.schema_version = @schema_version
      save_catalog(count_schema_change: false)
      begin; @pager.user_version = @user_version; @pager.application_id = @application_id; @pager.schema_version = @schema_version; end; @pager.commit unless in_transaction?
    end

    # CHECK constraints: NULL result passes (SQLite semantics); FALSE fails.
    # The row's own column being NULL also skips its column CHECK entirely.
    private def enforce_checks(schema : TableSchema, row : Row, binder : ParamBinder) : Nil
      schema.cols.each do |col|
        # Q-04: use the cached CHECK AST instead of re-lexing/re-parsing
        # check_sql on every row.
        expr = col.check_ast || next
        result = eval_expr(expr, row, schema, binder)
        next if result.nil?
        unless truthy?(result)
          raise DB::Error.new("CHECK constraint failed: #{schema.name}.#{col.name}")
        end
      end
    end

    private def fk_target_exists?(ref_table : String, ref_col : String, value : Value) : Bool
      table = @tables[ref_table]?
      return false unless table
      bt = @btrees[ref_table]?
      return false unless bt
      schema = table.schema
      codec = Storage::RowCodec
      found = false
      bt.scan do |_, raw|
        r = codec.decode(raw)
        idx = if ref_col.empty?
                schema.pk_idx
              else
                schema.cols.index { |c| c.name == ref_col }
              end
        if idx
          found = true if compare_values(r[idx], value) == 0
        else
          # No matching column name: treat as pk col if present
          found = true if schema.pk_idx && compare_values(r[schema.pk_idx.not_nil!], value) == 0
        end
        break if found
      end
      found
    end

    private def enforce_fk_on_write(schema : TableSchema, row : Row) : Nil
      return unless @foreign_keys
      schema.cols.each_with_index do |col, i|
        next unless rt = col.ref_table
        v = row[i]
        next if v.nil?
        unless fk_target_exists?(rt, col.ref_column || "", v)
          raise DB::Error.new("FOREIGN KEY constraint failed: #{schema.name}.#{col.name}")
        end
      end
    end

    private def enforce_fk_on_update(schema : TableSchema, old_row : Row, new_row : Row) : Nil
      return unless @foreign_keys
      enforce_fk_on_write(schema, new_row)
      # Parent-side: changing a referenced pk that children still point at fails.
      pk_i = schema.pk_idx || return
      old_pk = old_row[pk_i]
      return if compare_values(old_pk, new_row[pk_i]) == 0
      @tables.each do |child_name, child|
        child.schema.cols.each_with_index do |col, i|
          next unless col.ref_table == schema.name
          refc = col.ref_column
          next if refc && refc != schema.cols[pk_i].name
          bt = @btrees[child_name]? || next
          codec = Storage::RowCodec
          bt.scan do |_, raw|
            r = codec.decode(raw)
            if compare_values(r[i], old_pk) == 0
              raise DB::Error.new("FOREIGN KEY constraint failed: #{child_name}.#{col.name}")
            end
          end
        end
      end
    end

    private def enforce_fk_on_delete(tbl : String, deleted_row : Row, deleted_rowid : Int64? = nil, ignore_rowids : Set(Int64)? = nil) : Nil
      return unless @foreign_keys
      schema = @tables[tbl]?.try(&.schema) || return
      pk_i = schema.pk_idx || return
      pk_val = deleted_row[pk_i]
      @tables.each do |child_name, child|
        child.schema.cols.each_with_index do |col, i|
          next unless col.ref_table == tbl
          refc = col.ref_column
          next if refc && refc != schema.cols[pk_i].name
          bt = @btrees[child_name]? || next
          codec = Storage::RowCodec
          bt.scan do |raw_key, raw|
            rid = codec.decode_key(raw_key)
            if child_name == tbl
              next if !deleted_rowid.nil? && rid == deleted_rowid
              next if (ign = ignore_rowids) && ign.includes?(rid)
            end
            r = codec.decode(raw)
            if compare_values(r[i], pk_val) == 0
              raise DB::Error.new("FOREIGN KEY constraint failed: #{child_name}.#{col.name}")
            end
          end
        end
      end
    end

    private def exec_create_index(stmt : AST::CreateIndex) : ExecResult
      validate_name_length!(stmt.name, "index name")
      validate_name_length!(stmt.tbl, "table name")
      stmt.cols.each { |cn| validate_name_length!(cn, "column name") }
      if @indexes.has_key?(stmt.name)
        return ExecResult.new(0_i64, 0_i64) if stmt.if_not_exists
        raise DB::Error.new("index #{stmt.name} already exists")
      end
      table = @tables[stmt.tbl]? || raise DB::Error.new("no such table: #{stmt.tbl}")
      schema = table.schema
      col_is = stmt.cols.map { |cn|
        schema.cols.index { |c| c.name == cn } || raise DB::Error.new("no such column: #{cn}")
      }

      root_page = Storage::BTree.create(@pager)
      idx_bt = Storage::BTree.new(@pager, root_page)
      meta = Storage::IndexMeta.new(stmt.name, stmt.tbl, stmt.cols, root_page, stmt.unique)
      @indexes[stmt.name] = meta
      @index_btrees[stmt.name] = idx_bt
      col_key = "#{stmt.tbl}.#{stmt.cols[0]}"
      (@col_indexes[col_key] ||= [] of String) << stmt.name

      bt = @btrees[stmt.tbl]? || raise DB::Error.new("no btree for table: #{stmt.tbl}")
      codec = Storage::RowCodec

      if stmt.unique
        seen = Hash(String, Nil).new
        bt.scan do |_k, v|
          row = codec.decode(v)
          vals = col_is.map { |i| row[i] }
          next if vals.any?(Nil)
          key_str = vals.map(&.inspect).join(",")
          raise DB::Error.new("UNIQUE constraint failed: #{stmt.tbl}.(#{stmt.cols.join(",")})") if seen.has_key?(key_str)
          seen[key_str] = nil
        end
      end

      bt.scan do |k, v|
        row = codec.decode(v)
        rowid = codec.decode_key(k)
        vals = col_is.map { |i| row[i] }
        next if vals.any?(Nil)
        idx_bt.insert(codec.encode_index_key(vals, rowid), Bytes.new(0))
      end

      save_catalog
      begin; @pager.user_version = @user_version; @pager.application_id = @application_id; @pager.schema_version = @schema_version; end; @pager.commit unless in_transaction?
      ExecResult.new(0_i64, 0_i64)
    end

    private def exec_drop_index(stmt : AST::DropIndex) : ExecResult
      unless @indexes.has_key?(stmt.name)
        return ExecResult.new(0_i64, 0_i64) if stmt.if_exists
        raise DB::Error.new("no such index: #{stmt.name}")
      end
      meta = @indexes.delete(stmt.name).not_nil!
      if bt = @index_btrees.delete(stmt.name)
        bt.free_tree
      end
      col_key = "#{meta.table}.#{meta.cols[0]}"
      @col_indexes[col_key]?.try(&.delete(stmt.name))
      @col_indexes.delete(col_key) if @col_indexes[col_key]?.try(&.empty?)

      save_catalog
      begin; @pager.user_version = @user_version; @pager.application_id = @application_id; @pager.schema_version = @schema_version; end; @pager.commit unless in_transaction?
      ExecResult.new(0_i64, 0_i64)
    end

    private def renamed_index_name(old_tbl : String, new_tbl : String, meta : Storage::IndexMeta) : String
      if meta.name == "_pk_#{old_tbl}"
        "_pk_#{new_tbl}"
      elsif meta.name.starts_with?("_uq_#{old_tbl}_")
        "_uq_#{new_tbl}_#{meta.name[("_uq_#{old_tbl}_").size..]}"
      else
        meta.name
      end
    end

    private def exec_alter_table(stmt : AST::AlterTable, binder : ParamBinder) : ExecResult
      table = @tables[stmt.tbl]? || raise DB::Error.new("no such table: #{stmt.tbl}")
      schema = table.schema
      codec = Storage::RowCodec

      case cmd = stmt.cmd
      when AST::AlterAddColumn
        col_def = cmd.col_def
        validate_name_length!(col_def.name, "column name")
        validate_name_length!(col_def.type_str, "column type")
        if ref = col_def.references
          validate_name_length!(ref[0], "referenced table name")
          ref[1].try { |rc| validate_name_length!(rc, "referenced column name") }
        end
        raise DB::Error.new("column #{col_def.name} already exists") if schema.cols.any? { |c| c.name == col_def.name }
        raise DB::Error.new("PRIMARY KEY not allowed in ADD COLUMN") if col_def.pk
        raise DB::Error.new("AUTOINCREMENT not allowed in ADD COLUMN") if col_def.autoincrement
        if col_def.unique
          validate_name_length!("_uq_#{stmt.tbl}_#{col_def.name}", "index name")
        end
        ref = col_def.references
        new_col = ColSchema.new(col_def.name, col_def.type_str, col_def.not_null,
                                col_def.default_expr.try { |e| expr_to_sql(e) },
                                col_def.check_expr.try { |e| expr_to_sql(e) },
                                ref.try(&.[0]), ref.try(&.[1]), false)

        # NOT NULL without a default is only valid if the table is empty
        bt = @btrees[stmt.tbl].not_nil!
        if new_col.not_null && new_col.default_sql.nil?
          has_rows = false
          bt.scan { has_rows = true; break }
          raise DB::Error.new("column \"#{new_col.name}\" of relation \"#{stmt.tbl}\" contains null values") if has_rows
        end

        new_cols = schema.cols + [new_col]
        pk_names = schema.pk_col_names
        new_schema = TableSchema.new(stmt.tbl, new_cols, pk_names)

        # Rewrite every row to include the new column value
        default_val : Value = nil
        if default_ast = new_col.default_ast
          empty_row = Array(Value).new(new_cols.size, nil.as(Value))
          default_val = eval_expr(default_ast, empty_row, new_schema, binder)
        end

        bt.scan do |k, v|
          row = codec.decode(v)
          row << default_val
          bt.update(k, codec.encode(row))
        end

        if col_def.unique
          idx_name = "_uq_#{stmt.tbl}_#{col_def.name}"
          idx_root = Storage::BTree.create(@pager)
          idx_bt = Storage::BTree.new(@pager, idx_root)
          seen = Set(String).new
          col_idx = new_cols.size - 1
          bt.scan do |k, v|
            row = codec.decode(v)
            rowid = codec.decode_key(k)
            val = row[col_idx]
            next if val.nil?
            key = canonical_key([val])
            raise DB::Error.new("UNIQUE constraint failed: #{stmt.tbl}.#{col_def.name}") if seen.includes?(key)
            seen.add(key)
            idx_bt.insert(codec.encode_index_key(val, rowid), Bytes.new(0))
          end
          @indexes[idx_name] = Storage::IndexMeta.new(idx_name, stmt.tbl, [col_def.name], idx_root, true)
          @index_btrees[idx_name] = idx_bt
          col_key = "#{stmt.tbl}.#{col_def.name}"
          (@col_indexes[col_key] ||= [] of String) << idx_name
        end

        @tables[stmt.tbl] = Table.new(new_schema, table.next_rowid, table.est_rows)

      when AST::AlterDropColumn
        col_name = cmd.col
        col_idx = schema.cols.index { |c| c.name == col_name } ||
                  raise DB::Error.new("no such column: #{col_name}")
        if schema.pk_idxs.includes?(col_idx)
          raise DB::Error.new("cannot drop PRIMARY KEY column #{col_name}")
        end

        # Drop any indexes that cover this column
        covering = @indexes.select { |_, m| m.table == stmt.tbl && m.cols.includes?(col_name) }
        covering.each_key do |idx_name|
          @indexes.delete(idx_name)
          if old_ibt = @index_btrees.delete(idx_name)
            old_ibt.free_tree
          end
        end
        unless covering.empty?
          deleted_names = covering.keys.to_set
          @col_indexes.each_value { |names| names.reject! { |n| deleted_names.includes?(n) } }
          @col_indexes.reject! { |_, names| names.empty? }
        end

        new_cols = schema.cols.each_with_index.reject { |_, i| i == col_idx }.map(&.first).to_a
        pk_names = schema.pk_col_names
        new_schema = TableSchema.new(stmt.tbl, new_cols, pk_names)

        bt = @btrees[stmt.tbl].not_nil!
        bt.scan do |k, v|
          row = codec.decode(v)
          row.delete_at(col_idx)
          bt.update(k, codec.encode(row))
        end

        @tables[stmt.tbl] = Table.new(new_schema, table.next_rowid, table.est_rows)

      when AST::AlterRenameColumn
        old_name = cmd.old_col
        new_name = cmd.new_col
        validate_name_length!(new_name, "column name")
        col_idx = schema.cols.index { |c| c.name == old_name } ||
                  raise DB::Error.new("no such column: #{old_name}")
        raise DB::Error.new("column #{new_name} already exists") if schema.cols.any? { |c| c.name == new_name }

        new_cols = schema.cols.each_with_index.map { |c, i|
          i == col_idx ? ColSchema.new(new_name, c.type_str, c.not_null, c.default_sql, c.check_sql, c.ref_table, c.ref_column, c.autoincrement) : c
        }.to_a
        pk_names = schema.pk_col_names.map { |pn| pn == old_name ? new_name : pn }
        new_schema = TableSchema.new(stmt.tbl, new_cols, pk_names)
        @tables[stmt.tbl] = Table.new(new_schema, table.next_rowid, table.est_rows)

        # H-26: every index containing the renamed column (incl. non-leading), rebuild @col_indexes
        @indexes.each do |idx_name, meta|
          next unless meta.table == stmt.tbl && meta.cols.includes?(old_name)
          updated_cols = meta.cols.map { |c| c == old_name ? new_name : c }
          @indexes[idx_name] = Storage::IndexMeta.new(meta.name, meta.table, updated_cols, meta.root_page, meta.unique)
        end
        @col_indexes.each_value { |names| names.reject! { |n| @indexes[n]?.try(&.table) == stmt.tbl } }
        @col_indexes.reject! { |_, names| names.empty? }
        @indexes.each do |idx_name, meta|
          next unless meta.table == stmt.tbl
          col_key = "#{meta.table}.#{meta.cols[0]}"
          existing = @col_indexes[col_key]? || [] of String
          (@col_indexes[col_key] ||= [] of String) << idx_name unless existing.includes?(idx_name)
        end

      when AST::AlterRenameTo
        new_tbl_name = cmd.new_name
        validate_name_length!(new_tbl_name, "table name")
        # Renaming a table also renames its implicit _uq_/_pk_ indexes, which
        # are themselves catalog-encoded names with the same 255-byte limit.
        @indexes.each_value do |meta|
          next unless meta.table == stmt.tbl
          new_idx_name = renamed_index_name(stmt.tbl, new_tbl_name, meta)
          validate_name_length!(new_idx_name, "index name") if new_idx_name != meta.name
        end
        raise DB::Error.new("table #{new_tbl_name} already exists") if @tables.has_key?(new_tbl_name)

        old_tbl = @tables.delete(stmt.tbl).not_nil!
        new_schema = TableSchema.new(new_tbl_name, old_tbl.schema.cols, old_tbl.schema.pk_col_names)
        @tables[new_tbl_name] = Table.new(new_schema, old_tbl.next_rowid, old_tbl.est_rows)

        if bt = @btrees.delete(stmt.tbl)
          @btrees[new_tbl_name] = bt
        end

        idx_name_map = Hash(String, String).new
        new_indexes = Hash(String, Storage::IndexMeta).new
        @indexes.each do |idx_name, meta|
          if meta.table == stmt.tbl
            new_idx_name = renamed_index_name(stmt.tbl, new_tbl_name, meta)
            idx_name_map[idx_name] = new_idx_name
            new_indexes[new_idx_name] = Storage::IndexMeta.new(new_idx_name, new_tbl_name, meta.cols, meta.root_page, meta.unique)
          else
            new_indexes[idx_name] = meta
          end
        end
        @indexes = new_indexes
        new_index_btrees = Hash(String, Storage::BTree).new
        @index_btrees.each { |idx_name, idx_bt| new_index_btrees[idx_name_map[idx_name]? || idx_name] = idx_bt }
        @index_btrees = new_index_btrees

        # Rekey @col_indexes
        old_prefix = "#{stmt.tbl}."
        new_prefix = "#{new_tbl_name}."
        to_move = @col_indexes.select { |k, _| k.starts_with?(old_prefix) }
        to_move.each do |old_key, v|
          @col_indexes.delete(old_key)
          moved_names = v.map { |n| idx_name_map[n]? || n }
          @col_indexes[new_prefix + old_key[old_prefix.size..]] = moved_names
        end
      end

      save_catalog
      begin; @pager.user_version = @user_version; @pager.application_id = @application_id; @pager.schema_version = @schema_version; end; @pager.commit unless in_transaction?
      ExecResult.new(0_i64, 0_i64)
    end

    private def exec_vacuum : ExecResult
      raise DB::Error.new("cannot VACUUM from within a transaction") unless @tx_stack.empty?
      if path = @pager.path
        exec_vacuum_into_new_file(path)
      else
        exec_vacuum_in_place
      end
      ExecResult.new(0_i64, 0_i64)
    end

    # In-memory databases have no file to reclaim; just rebuild dense trees
    # in place, as VACUUM has always done.
    private def exec_vacuum_in_place : Nil
      codec = Storage::RowCodec
      @tables.each_key do |tbl|
        bt_old = @btrees[tbl]? || next
        rows = [] of {Int64, Row}
        bt_old.scan { |k, v| rows << {codec.decode_key(k), codec.decode(v)} }
        bt_old.free_tree
        new_root = Storage::BTree.create(@pager)
        bt_new = Storage::BTree.new(@pager, new_root)
        rows.each { |rowid, row| bt_new.insert(codec.encode_key(rowid), codec.encode(row)) }
        @btrees[tbl] = bt_new
        if t = @tables[tbl]?
          t.est_rows = rows.size.to_i64
        end
      end
      @indexes.each_key do |idx_name|
        meta = @indexes[idx_name]
        tbl = meta.table
        tbl_schema = @tables[tbl]?.try(&.schema) || next
        col_is = meta.cols.map { |cn| tbl_schema.cols.index { |c| c.name == cn } }
        next if col_is.any?(Nil)
        col_is_nn = col_is.map(&.not_nil!)
        bt_main = @btrees[tbl]? || next
        bt_old = @index_btrees[idx_name]? || next
        bt_old.free_tree
        new_root = Storage::BTree.create(@pager)
        bt_new = Storage::BTree.new(@pager, new_root)
        bt_main.scan do |k, v|
          row = codec.decode(v)
          rowid = codec.decode_key(k)
          vals = col_is_nn.map { |i| row[i] }
          next if vals.any?(Nil)
          bt_new.insert(codec.encode_index_key(vals, rowid), Bytes.new(0))
        end
        @index_btrees[idx_name] = bt_new
      end
      save_catalog
      @pager.commit
    end

    # File-backed VACUUM: rebuild the whole database into a fresh file, then
    # atomically swap it in. This is the only way to actually shrink the file
    # on disk — free-listed pages in the live pager are reusable but never
    # returned to the OS.
    #
    # Crash safety: the old file is only ever touched by an atomic rename, so
    # a crash before the rename leaves it completely untouched; a crash after
    # the rename leaves a complete, self-contained new file (it was fully
    # checkpointed before the rename). @pager is forced through a full
    # checkpoint first so that deleting its WAL afterward can never drop data
    # that existed only in the WAL.
    private def exec_vacuum_into_new_file(path : String) : Nil
      tmp_path = "#{path}.vacuum-tmp"
      cleanup_vacuum_tmp(tmp_path)

      @pager.commit
      @pager.checkpoint

      tmp_pager = Storage::Pager.new(tmp_path)
      tmp_btrees = Hash(String, Storage::BTree).new
      tmp_indexes = Hash(String, Storage::IndexMeta).new
      tmp_index_btrees = Hash(String, Storage::BTree).new

      @tables.each do |name, _|
        bt_old = @btrees[name]? || next
        new_root = Storage::BTree.create(tmp_pager)
        bt_new = Storage::BTree.new(tmp_pager, new_root)
        bt_old.scan { |k, v| bt_new.insert(k, v) }
        tmp_btrees[name] = bt_new
      end

      @indexes.each do |idx_name, meta|
        bt_old = @index_btrees[idx_name]? || next
        new_root = Storage::BTree.create(tmp_pager)
        bt_new = Storage::BTree.new(tmp_pager, new_root)
        bt_old.scan { |k, v| bt_new.insert(k, v) }
        tmp_index_btrees[idx_name] = bt_new
        tmp_indexes[idx_name] = Storage::IndexMeta.new(meta.name, meta.table, meta.cols, bt_new.root_page, meta.unique)
      end

      tmp_pager.user_version = @user_version
      tmp_pager.application_id = @application_id
      tmp_pager.schema_version = @schema_version
      Storage::Catalog.save(tmp_pager, @tables, tmp_btrees, tmp_indexes)
      tmp_pager.commit
      tmp_pager.checkpoint
      tmp_pager.close
      File.delete("#{tmp_path}-wal") rescue nil

      @pager.close
      File.delete("#{path}-wal") rescue nil

      File.rename(tmp_path, path)
      fsync_dir(path)

      @pager = Storage::Pager.new(path)
      load_catalog
    end

    private def cleanup_vacuum_tmp(tmp_path : String) : Nil
      removed = delete_if_present(tmp_path)
      removed = delete_if_present("#{tmp_path}-wal") || removed
      Storage::Durability.fsync_dir(tmp_path) if removed
    end

    private def delete_if_present(path : String) : Bool
      File.delete(path)
      true
    rescue
      false
    end

    private def fsync_dir(path : String) : Nil
      Storage::Durability.fsync_dir(path)
    end

    private def integer_pk_value(v : Value) : Int64
      case v
      when Int64 then v
      when Bool then v ? 1_i64 : 0_i64
      when Float64
        raise DB::Error.new("datatype mismatch") if v.nan? || v.infinite? || v != v.trunc || v < -9223372036854775808.0 || v >= 9223372036854775808.0
        v.to_i64
      when String
        stripped = v.strip
        if i = stripped.to_i64?
          i
        elsif f = stripped.to_f64?
          raise DB::Error.new("datatype mismatch") if !f.finite? || f != f.trunc || f < -9223372036854775808.0 || f >= 9223372036854775808.0
          f.to_i64
        else
          raise DB::Error.new("datatype mismatch")
        end
      else
        raise DB::Error.new("datatype mismatch")
      end
    end

    private def normalize_rowid_pk!(schema : TableSchema, row : Row, allow_nil : Bool = true) : Nil
      return unless rowid_pk?(schema) && (pki = schema.pk_idx)
      v = row[pki]?
      if v.nil?
        return if allow_nil
        raise DB::Error.new("datatype mismatch")
      end
      row[pki] = integer_pk_value(v).as(Value)
    end

    private def advance_next_rowid(table : Table, rowid : Int64) : Nil
      return if rowid < table.next_rowid
      table.next_rowid = rowid == Int64::MAX ? Int64::MAX : rowid + 1
    end

    private def allocate_auto_rowid(table : Table, tbl : String) : Int64
      rowid = table.next_rowid
      if rowid < Int64::MAX
        table.next_rowid = rowid + 1
        return rowid
      end
      bt = @btrees[tbl]?
      codec = Storage::RowCodec
      return rowid if bt.nil? || !bt.search(codec.encode_key(rowid))
      used = Set(Int64).new
      bt.scan { |k, _| used.add(codec.decode_key(k)) }
      candidate = 1_i64
      while used.includes?(candidate)
        candidate += 1
      end
      raise DB::Error.new("database or disk is full") if candidate == Int64::MAX && used.includes?(candidate)
      candidate
    end

    private def finalize_insert_row!(table : Table, schema : TableSchema, row : Row, provided : Array(Bool), binder : ParamBinder) : Nil
      schema.cols.each_with_index do |col, i|
        next if provided[i]
        if default_ast = col.default_ast
          row[i] = eval_expr(default_ast, row, schema, binder)
        end
      end
      normalize_rowid_pk!(schema, row)
      if rowid_pk?(schema) && (pki = schema.pk_idx) && row[pki].nil?
        row[pki] = allocate_auto_rowid(table, schema.name).as(Value)
      end
    end

    private def exec_insert(stmt : AST::Insert, binder : ParamBinder) : ExecuteResult
      table = @tables[stmt.tbl]? || raise DB::Error.new("no such table: #{stmt.tbl}")
      schema = table.schema
      rows_affected = 0_i64
      codec = Storage::RowCodec
      returning_rows = stmt.returning ? [] of Row : nil

      # ON CONFLICT arbiter that has no PK or secondary-index probe falls back
      # to one pre-built hash for the whole statement (never a per-row scan);
      # NULL keys are excluded because SQLite treats NULLs as distinct in
      # unique indexes, so they can never match an inserted row.
      conflict_hash : Hash(Array(Value), Int64)? = nil
      conflict_idxs = [] of Int32
      if stmt.on_conflict_cols.present?
        conflict_idxs = stmt.on_conflict_cols.map { |cn| schema.col_index(cn) }
        bt0 = @btrees[stmt.tbl]?
        if bt0
          conflict_hash = conflict_key_hash(bt0, conflict_idxs, codec)
        end
      end

      effective_rows : Array(Array(AST::Expr)) = stmt.value_rows
      if sel_stmt = stmt.select_stmt
        qr = query_result_of(sel_stmt, binder)
        # Q-02: INSERT..SELECT materializes its whole source before any
        # row is written; charge it (joins/CTEs inside already charged
        # increments while producing it) and error past the budget
        # instead of holding an unbounded result in memory.
        charge_materialization!(qr.rows.size.to_i64, "INSERT...SELECT", qr.rows.first?)
        effective_rows = qr.rows.map do |r|
          r.map { |v| AST::Lit.new(v).as(AST::Expr) }
        end
      end

      effective_rows.each do |val_exprs|
        @subquery_cache.clear
        row = Array(Value).new(schema.cols.size, nil.as(Value))
        provided = Array(Bool).new(schema.cols.size, false)
        empty_expr_row = [] of Value

        if stmt.col_names.empty?
          if val_exprs.size != schema.cols.size
            raise DB::Error.new("#{val_exprs.size} values for #{schema.cols.size} columns")
          end
          val_exprs.each_with_index do |val_expr, i|
            row[i] = eval_insert_value(val_expr, empty_expr_row, nil, binder)
            provided[i] = true
          end
        else
          if val_exprs.size != stmt.col_names.size
            raise DB::Error.new("#{val_exprs.size} values for #{stmt.col_names.size} columns")
          end
          stmt.col_names.each_with_index do |col_name, i|
            col_idx = schema.col_index(col_name)
            row[col_idx] = eval_insert_value(val_exprs[i], empty_expr_row, nil, binder)
            provided[col_idx] = true
          end
        end

        finalize_insert_row!(table, schema, row, provided, binder)
        rowid = if rowid_pk?(schema) && (pk_idx = schema.pk_idx)
          rid = row[pk_idx].as(Int64)
          advance_next_rowid(table, rid)
          rid
        else
          allocate_auto_rowid(table, stmt.tbl)
        end

        schema.cols.each_with_index do |col, i|
          raise DB::Error.new("NOT NULL constraint failed: #{schema.name}.#{col.name}") if col.not_null && row[i].nil?
        end
        enforce_pk_not_null(schema, row)
        enforce_checks(schema, row, binder)
        enforce_fk_on_write(schema, row)

        bt = @btrees[stmt.tbl]? || raise DB::Error.new("no btree for table: #{stmt.tbl}")

        # Capture excluded_row for ON CONFLICT DO UPDATE SET excluded.col references
        excluded_row = row.dup if stmt.on_conflict_cols.present?

        if stmt.on_conflict_cols.present?
          existing_rowid = find_conflict_rowid(stmt.tbl, schema, bt, codec, row, rowid, conflict_idxs, conflict_hash)
          if erid = existing_rowid
            if stmt.on_conflict_nothing
              next
            end
            ekey = codec.encode_key(erid)
            existing_raw = bt.search(ekey)
            next if existing_raw.nil?
            old_row = codec.decode(existing_raw)
            if stmt.on_conflict_updates.empty?
              next
            end
            # ON CONFLICT DO UPDATE ... WHERE: skip update when condition is false (M-19)
            if cond = stmt.on_conflict_where
              next unless truthy?(eval_expr(cond, old_row, schema, binder, excluded_row))
            end
            new_row = old_row.dup
            stmt.on_conflict_updates.each do |cn, upd_expr|
              new_row[schema.col_index(cn)] = eval_expr(upd_expr, old_row, schema, binder, excluded_row)
            end
            normalize_rowid_pk!(schema, new_row, allow_nil: false)
            schema.cols.each_with_index do |col, i|
              raise DB::Error.new("NOT NULL constraint failed: #{schema.name}.#{col.name}") if col.not_null && new_row[i].nil?
            end
            enforce_pk_not_null(schema, new_row)
            enforce_checks(schema, new_row, binder)
            enforce_fk_on_update(schema, old_row, new_row)
            # H-19: if INT PK changes, check target free and move row below
            # A DO UPDATE that rewrites the arbiter key must update the
            # statement hash so later rows in this statement see the new key.
            if ch = conflict_hash
              old_key_vals = conflict_idxs.map { |ci| old_row[ci] }
              ch.delete(old_key_vals.map { |cv| conflict_canonical(cv).as(Value) })
              new_key_vals = conflict_idxs.map { |ci| new_row[ci] }
              unless new_key_vals.any?(Nil)
                ch[new_key_vals.map { |cv| conflict_canonical(cv).as(Value) }] = erid
              end
            end
            new_rowid = erid
            if rowid_pk?(schema) && (pki = schema.pk_idx)
              nv = new_row[pki]
              if nv.is_a?(Int64) && nv != erid
                nkey = codec.encode_key(nv.as(Int64))
                raise DB::Error.new("UNIQUE constraint failed: #{schema.name}.#{schema.cols[pki].name}") if bt.search(nkey)
                # delete old index entries + old row, insert under new key
                delete_index_entries(stmt.tbl, schema, old_row, erid)
                bt.delete(ekey)
                bt.insert(nkey, codec.encode(new_row))
                insert_index_entries(stmt.tbl, schema, new_row, nv.as(Int64))
                new_rowid = nv.as(Int64)
                advance_next_rowid(table, nv.as(Int64))
              else
                bt.update(ekey, codec.encode(new_row))
                update_index_entries(stmt.tbl, schema, old_row, new_row, erid)
              end
            else
              bt.update(ekey, codec.encode(new_row))
              update_index_entries(stmt.tbl, schema, old_row, new_row, erid)
            end
            @last_insert_rowid = new_rowid
            rows_affected += 1
            returning_rows.try(&.<< new_row)
            next
          end
        end

        # H-21/H-20: secondary/_pk_ conflicts (skip when ON CONFLICT arbiter handled above and produced no row)
        unless stmt.on_conflict_cols.present?
          if enforce_unique_conflicts_replace(stmt.tbl, schema, row, rowid, stmt.conflict) == "ignore"
            next
          end
        end
        key = codec.encode_key(rowid)
        val = codec.encode(row)
        replaced_existing = false
        if bt.search(key)
          replaced_existing = true
        end
        case stmt.conflict
        when AST::Insert::Conflict::Replace
          if replaced_existing
            if old_raw = bt.search(key)
              old_r = codec.decode(old_raw)
              delete_index_entries(stmt.tbl, schema, old_r, rowid)
              table.bump_est_rows(-1_i64)
            end
            bt.delete(key)
            bt.insert(key, val)
            advance_next_rowid(table, rowid)
            table.bump_est_rows(1_i64)
          else
            bt.insert(key, val)
            advance_next_rowid(table, rowid)
            table.bump_est_rows(1_i64)
          end
        when AST::Insert::Conflict::Ignore
          if replaced_existing
            next
          end
          bt.insert(key, val)
          advance_next_rowid(table, rowid)
          table.bump_est_rows(1_i64)
        else
          if replaced_existing
            pk_col_name = schema.pk_col_names.empty? ? schema.name : schema.pk_col_names.join(",")
            raise DB::Error.new("UNIQUE constraint failed: #{schema.name}.#{pk_col_name}")
          end
          bt.insert(key, val)
          advance_next_rowid(table, rowid)
          table.bump_est_rows(1_i64)
        end

        insert_index_entries(stmt.tbl, schema, row, rowid)
        if ch = conflict_hash
          key_vals = conflict_idxs.map { |ci| row[ci] }
          unless key_vals.any?(Nil)
            ch[key_vals.map { |cv| conflict_canonical(cv).as(Value) }] = rowid
          end
        end
        @last_insert_rowid = rowid
        rows_affected += 1
        returning_rows.try(&.<< row)
      end

      save_catalog if @btrees[stmt.tbl]?
      begin; @pager.user_version = @user_version; @pager.application_id = @application_id; @pager.schema_version = @schema_version; end; @pager.commit unless in_transaction?
      if (ret_cols = stmt.returning) && (rrows = returning_rows)
        col_names, out_rows = project_cols(ret_cols, rrows, schema, binder)
        begin; @pager.user_version = @user_version; @pager.application_id = @application_id; @pager.schema_version = @schema_version; end; @pager.commit unless in_transaction?
        return QueryResult.new(col_names, out_rows)
      end
      ExecResult.new(rows_affected, @last_insert_rowid)
    end

    private def conflict_canonical(v : Value) : Value
      case v
      when Bool then v ? 1_i64 : 0_i64
      when Float64
        if v.finite? && v == v.trunc && v >= -9223372036854775808.0 && v < 9223372036854775808.0
          iv = v.to_i64
          iv.to_f64 == v ? iv.as(Value) : v
        else
          v
        end
      when Bytes then String.new(v)
      else v
      end
    end

    private def conflict_key_hash(bt : Storage::BTree, idxs : Array(Int32), codec) : Hash(Array(Value), Int64)
      h = Hash(Array(Value), Int64).new
      bt.scan do |k, raw|
        r = codec.decode(raw)
        vals = idxs.map { |ci| r[ci] }
        next if vals.any?(Nil)
        h[vals.map { |cv| conflict_canonical(cv).as(Value) }] ||= codec.decode_key(k)
      end
      h
    end

    private def find_conflict_rowid(tbl : String, schema : TableSchema, bt : Storage::BTree, codec, row : Row, rowid : Int64, idxs : Array(Int32), hash : Hash(Array(Value), Int64)?) : Int64?
      vals = idxs.map { |ci| row[ci] }
      return nil if vals.any?(Nil)
      # Single-column INTEGER PRIMARY KEY arbiter: probe the rowid btree.
      if idxs.size == 1 && (pk = schema.pk_idx) && idxs[0] == pk && row[pk].is_a?(Int64)
        key = codec.encode_key(row[pk].as(Int64))
        return codec.decode_key(key) if bt.search(key)
        return nil
      end
      # Exact secondary index on the arbiter columns: prefix-probe its btree.
      @indexes.each do |idx_name, meta|
        next unless meta.table == tbl && meta.cols.size == idxs.size
        next unless (0...idxs.size).all? { |i| schema.cols[idxs[i]].name == meta.cols[i] }
        next if vals.any?(Nil) || vals.any? { |v| v.nil? || !(v.is_a?(Int64) || v.is_a?(String) || v.is_a?(Float64) || v.is_a?(Bool) || v.is_a?(Bytes)) }
        idx_bt = @index_btrees[idx_name]? || next
        canon_vals = vals.map { |cv| conflict_canonical(cv).as(Value) }
        prefix = Storage::RowCodec.encode_index_prefix(canon_vals.as(Array(SQL::Value)))
        found : Int64? = nil
        valid = true
        begin
          idx_bt.scan_from(prefix) do |ik, _|
            break unless ik.size >= prefix.size + 8 && ik[0, prefix.size] == prefix
            rid = Storage::RowCodec.decode_index_rowid(ik)
            raw = bt.search(codec.encode_key(rid)) || next
            existing = codec.decode(raw)
            ex_vals = meta.cols.map { |cn| existing[schema.col_index(cn)]? }
            if ex_vals.size == vals.size && (0...vals.size).all? { |k| !vals[k].nil? && !ex_vals[k].nil? && compare_values(vals[k], ex_vals[k]) == 0 }
              found = rid
              break
            end
          end
        rescue Exception
          valid = false
        end
        if valid
          return found if found
          # Index was probed and missed; for a non-unique index the arbiter
          # cannot be proven by absence alone, so fall through to the hash.
          break if meta.unique
        end
      end
      if h = hash
        canon = vals.map { |cv| conflict_canonical(cv).as(Value) }
        return h[canon]?
      end
      nil
    end

    # Execute an uncorrelated subquery (IN (SELECT ...), scalar (SELECT ...),
    # EXISTS(SELECT ...)), memoized for the current statement. Correlated
    # references are unsupported, so the result is constant per statement and
    # re-executing it per outer row is wasted work; the cache is cleared at
    # the start of every `execute` call (under @mutex, so statements cannot
    # interleave). The key pairs the subquery node's object identity with
    # the binder arguments, so a node re-evaluated against different params
    # (e.g. a DEFAULT-expression subquery evaluated with a fresh empty
    # binder) never reuses a result computed with other params.
    private def exec_subquery(stmt : AST::SelectStmt, binder : ParamBinder) : ExecuteResult
      key = subquery_cache_key(stmt, binder)
      if cached = @subquery_cache[key]?
        return cached
      end
      @subquery_exec_count.add(1)
      result = exec_select_stmt(stmt, binder, @committed_only_view)
      @subquery_cache[key] = result
      result
    end

    private def subquery_cache_key(stmt : AST::SelectStmt, binder : ParamBinder) : String
      String.build do |io|
        io << stmt.object_id << ':'
        binder.args.each do |arg|
          case arg
          when Nil   then io << "N;"
          when Bool  then io << (arg ? "T;" : "F;")
          when Int64 then io << 'I' << arg << ';'
          when Float64
            io << 'R'
            io.write_bytes(arg, IO::ByteFormat::BigEndian)
            io << ';'
          when String then io << 'S' << arg.bytesize << ':' << arg << ';'
          when Bytes
            io << 'B' << arg.size << ':' << arg.hexstring << ';'
          else
            io << '?' << arg.class << ':' << arg.to_s << ';'
          end
        end
      end
    end

    private def finish_select(stmt : AST::Select, rows : Array(Row), schema : TableSchema, binder : ParamBinder, windows : Bool = false) : QueryResult
      col_names, result_rows = project_cols(stmt.sel_cols, rows, schema, binder)
      if stmt.distinct
        result_rows = order_distinct_projected(stmt, col_names, result_rows, rows, schema, binder)
        result_rows = apply_limit(stmt, result_rows, binder)
      elsif windows
        result_rows = order_projected(stmt, col_names, result_rows, binder, rows, schema) unless stmt.order_by.empty?
        result_rows = apply_limit(stmt, result_rows, binder)
      else
        rows = sort_rows_by_order(stmt, rows, schema, binder) unless stmt.order_by.empty?
        rows = apply_limit(stmt, rows, binder) if stmt.limit_expr
        col_names, result_rows = project_cols(stmt.sel_cols, rows, schema, binder)
      end
      QueryResult.new(col_names, result_rows)
    end

    private def exec_select(stmt : AST::Select, binder : ParamBinder, committed_only : Bool = false) : ExecuteResult
      validate_aggregate_placement(stmt)
      from_tbl = stmt.from_tbl

      # ── Sub-select in FROM ──────────────────────────────────────────────────
      if from_subq = stmt.from_subquery
        alias_name = stmt.from_alias || "_sub_"
        inner_qr = query_result_of(from_subq, binder, committed_only)
        sub_cols = inner_qr.col_names.map { |n| ColSchema.new(n, "TEXT", false) }
        sub_schema = TableSchema.new(alias_name, sub_cols, [] of String)
        sub_rows = inner_qr.rows
        if stmt.joins.present?
          joined_rows, joined_schema = run_generic_joins(alias_name, sub_schema, sub_rows, stmt.joins, binder, join_output_cap(stmt, binder), committed_only)
          if where = stmt.where_expr
            joined_rows = joined_rows.select { |row| truthy?(eval_expr(where, row, joined_schema, binder)) }
          end
          return exec_group_by(stmt, joined_rows, joined_schema, binder) if stmt.group_by.present?
          if aggregate_query?(stmt)
            return exec_implicit_aggregate(stmt, joined_rows, joined_schema, binder)
          end
          return finish_select(stmt, joined_rows, joined_schema, binder, windows: stmt.sel_cols.any? { |sc| contains_window?(sc.expr) })
        end
        if where = stmt.where_expr
          sub_rows = sub_rows.select { |row| truthy?(eval_expr(where, row, sub_schema, binder)) }
        end
        return exec_group_by(stmt, sub_rows, sub_schema, binder) if stmt.group_by.present?
        if aggregate_query?(stmt)
          return exec_implicit_aggregate(stmt, sub_rows, sub_schema, binder)
        end
        return finish_select(stmt, sub_rows, sub_schema, binder, windows: stmt.sel_cols.any? { |sc| contains_window?(sc.expr) })
      end
      # ── end sub-select ──────────────────────────────────────────────────────

      if from_tbl && (cd = cte_source(from_tbl))
        cte_schema, cte_rows = cd
        alias_name = stmt.from_alias || from_tbl
        cols = cte_schema.cols.map { |c| ColSchema.new(c.name, c.type_str, c.not_null) }
        material_schema = TableSchema.new(alias_name, cols, [] of String)
        rows2 = cte_rows
        if stmt.joins.present?
          joined_rows, joined_schema = run_generic_joins(alias_name, material_schema, rows2, stmt.joins, binder, join_output_cap(stmt, binder), committed_only)
          if where = stmt.where_expr
            joined_rows = joined_rows.select { |row| truthy?(eval_expr(where, row, joined_schema, binder)) }
          end
          return exec_group_by(stmt, joined_rows, joined_schema, binder) if stmt.group_by.present?
          if aggregate_query?(stmt)
            return exec_implicit_aggregate(stmt, joined_rows, joined_schema, binder)
          end
          return finish_select(stmt, joined_rows, joined_schema, binder, windows: stmt.sel_cols.any? { |sc| contains_window?(sc.expr) })
        end
        if where = stmt.where_expr
          rows2 = rows2.select { |row| truthy?(eval_expr(where, row, material_schema, binder)) }
        end
        return exec_group_by(stmt, rows2, material_schema, binder) if stmt.group_by.present?
        if aggregate_query?(stmt)
          return exec_implicit_aggregate(stmt, rows2, material_schema, binder)
        end
        return finish_select(stmt, rows2, material_schema, binder, windows: stmt.sel_cols.any? { |sc| contains_window?(sc.expr) })
      end

      if from_tbl.nil? && stmt.sel_cols.size == 1
        col = stmt.sel_cols[0]
        if (expr = col.expr).is_a?(AST::FnCall) && expr.fn == "LAST_INSERT_ROWID"
          return QueryResult.new(["LAST_INSERT_ROWID()"], [[@last_insert_rowid.as(Value)]])
        end
      end

      if from_tbl.nil?
        empty_schema = TableSchema.new("_empty_", [] of ColSchema, [] of String)
        empty_row = [] of Value
        if where = stmt.where_expr
          unless truthy?(eval_expr(where, empty_row, empty_schema, binder))
            if stmt.group_by.empty? && aggregate_query?(stmt)
              return exec_implicit_aggregate(stmt, [] of Row, empty_schema, binder)
            end
            return QueryResult.new(expanded_col_names(stmt.sel_cols, empty_schema), [] of Row)
          end
        end
        rows_nf = [empty_row]
        return exec_group_by(stmt, rows_nf, empty_schema, binder) if stmt.group_by.present?
        if aggregate_query?(stmt)
          return exec_implicit_aggregate(stmt, rows_nf, empty_schema, binder)
        end
        has_windows_nf = stmt.sel_cols.any? { |sc| contains_window?(sc.expr) }
        return finish_select(stmt, rows_nf, empty_schema, binder, windows: has_windows_nf)
      end

      # Concurrent readers use the committed-tables snapshot for schema isolation
      # (so they don't see tables created/dropped inside an uncommitted transaction).
      table_map = visible_tables(committed_only)
      table = table_map[from_tbl]? || raise DB::Error.new("no such table: #{from_tbl}")
      schema = table.schema
      if (alias_name = stmt.from_alias) && stmt.joins.empty?
        schema = TableSchema.new(alias_name, schema.cols, schema.pk_col_names)
      end

      if bt = visible_btree?(from_tbl, committed_only)
        codec = Storage::RowCodec

        # ── JOIN path ──────────────────────────────────────────────────────────
        if stmt.joins.present?
          left_alias = stmt.from_alias || from_tbl
          if stmt.joins.any? { |j| cte_source(j.tbl) }
            current0 = [] of Row
            bt.scan { |_, v| current0 << Storage::RowCodec.decode(v) }
            joined_rows, joined_schema = run_generic_joins(left_alias, schema, current0, stmt.joins, binder, join_output_cap(stmt, binder), committed_only)
            if where = stmt.where_expr
              joined_rows = joined_rows.select { |row| truthy?(eval_expr(where, row, joined_schema, binder)) }
            end
            return exec_group_by(stmt, joined_rows, joined_schema, binder) if stmt.group_by.present?
            if aggregate_query?(stmt)
              return exec_implicit_aggregate(stmt, joined_rows, joined_schema, binder)
            end
            return finish_select(stmt, joined_rows, joined_schema, binder, windows: stmt.sel_cols.any? { |sc| contains_window?(sc.expr) })
          end

          # Collect all (alias, schema, btree) triples
          join_parts = Array(Tuple(String, TableSchema, Storage::BTree)).new
          join_parts << {left_alias, schema, bt}
          stmt.joins.each do |join|
            j_tbl = join.tbl
            j_alias = join.alias_name || j_tbl
            j_table = table_map[j_tbl]? || raise DB::Error.new("no such table: #{j_tbl}")
            j_bt = visible_btree?(j_tbl, committed_only) || raise DB::Error.new("no btree for table: #{j_tbl}")
            join_parts << {j_alias, j_table.schema, j_bt}
          end

          # Full joined schema (all tables combined)
          joined_schema = build_joined_schema(join_parts.map { |a, s, _| {a, s} })

          # Materialise left rows
          current_rows = Array(Row).new
          join_parts[0][2].scan { |_, v| current_rows << codec.decode(v) }

          # All partial schemas and decoded right rows up front: each inner
          # table is scanned and decoded exactly once per join execution
          # (previously once per outer row), and each prefix schema is
          # built once instead of being rebuilt inside the row loops.
          partial_schemas = partial_join_schemas(join_parts)
          right_entries = join_right_rows(join_parts)

          # Expand through each JOIN
          stmt.joins.each_with_index do |join, i|
            _, j_schema2, _ = join_parts[i + 1]
            j_cols = j_schema2.cols.size
            partial_schema = partial_schemas[i + 1]

            right_preserved = join.join_type == AST::JoinClause::Type::Right || join.join_type == AST::JoinClause::Type::Full
            left_preserved = join.join_type == AST::JoinClause::Type::Left || join.join_type == AST::JoinClause::Type::Full
            step_cap = (i == stmt.joins.size - 1 && !right_preserved) ? join_output_cap(stmt, binder) : nil
            current_rows = join_step(join, current_rows, right_entries[i], j_cols, partial_schema, binder, left_preserved, right_preserved, step_cap)
          end

          # Apply WHERE
          joined_rows = if where_expr = stmt.where_expr
            current_rows.select { |row| truthy?(eval_expr(where_expr, row, joined_schema, binder)) }
          else
            current_rows
          end

          # GROUP BY on joined rows
          return exec_group_by(stmt, joined_rows, joined_schema, binder) if stmt.group_by.present?

          # Aggregates on joined rows
          if aggregate_query?(stmt)
            return exec_implicit_aggregate(stmt, joined_rows, joined_schema, binder)
          end

          return finish_select(stmt, joined_rows, joined_schema, binder, windows: stmt.sel_cols.any? { |sc| contains_window?(sc.expr) })
        end
        # ── end JOIN path ──────────────────────────────────────────────────────

        if aggregate_query?(stmt)
          all_rows = [] of Row
          bt.scan do |_, v|
            charge_scan_tick!
            r = codec.decode(v)
            next if (w = stmt.where_expr) && !truthy?(eval_expr(w, r, schema, binder))
            all_rows << r
          end
          return exec_implicit_aggregate(stmt, all_rows, schema, binder)
        end

        rows = [] of Row
        if pk_key = extract_pk_key(schema, stmt.where_expr, binder)
          if raw = bt.search(pk_key)
            row = codec.decode(raw)
            if where = stmt.where_expr
              rows << row if truthy?(eval_expr(where, row, schema, binder))
            else
              rows << row
            end
          end
        elsif !committed_only && (idx_pair = extract_index_lookup(from_tbl, schema, stmt.where_expr, binder))
          idx_bt, prefix = idx_pair
          idx_bt.scan_from(prefix) do |k, _|
            break unless k.size >= prefix.size && k[0, prefix.size] == prefix
            rowid = Storage::RowCodec.decode_index_rowid(k)
            next unless raw = bt.search(Storage::RowCodec.encode_key(rowid))
            row = codec.decode(raw)
            if where = stmt.where_expr
              rows << row if truthy?(eval_expr(where, row, schema, binder))
            else
              rows << row
            end
          end
        elsif !committed_only && (between = extract_index_between(from_tbl, schema, stmt.where_expr, binder))
          idx_bt, lo_prefix, hi_prefix, _lo_op, _hi_op = between
          idx_bt.scan_from(lo_prefix) do |k, _|
            col_part = k[0, k.size - 8]
            cmp = (col_part <=> hi_prefix)
            break if cmp > 0
            rowid = Storage::RowCodec.decode_index_rowid(k)
            next unless raw = bt.search(Storage::RowCodec.encode_key(rowid))
            row = codec.decode(raw)
            if where = stmt.where_expr
              rows << row if truthy?(eval_expr(where, row, schema, binder))
            else
              rows << row
            end
          end
        elsif !committed_only && (range = extract_index_range(from_tbl, schema, stmt.where_expr, binder))
          idx_bt, prefix, range_op = range
          case range_op
          when AST::BinOp::Op::Ge
            idx_bt.scan_from(prefix) do |k, _|
              rowid = Storage::RowCodec.decode_index_rowid(k)
              next unless raw = bt.search(Storage::RowCodec.encode_key(rowid))
              row = codec.decode(raw)
              if where = stmt.where_expr
                rows << row if truthy?(eval_expr(where, row, schema, binder))
              else
                rows << row
              end
            end
          when AST::BinOp::Op::Gt
            idx_bt.scan_from(prefix) do |k, _|
              rowid = Storage::RowCodec.decode_index_rowid(k)
              next unless raw = bt.search(Storage::RowCodec.encode_key(rowid))
              row = codec.decode(raw)
              if where = stmt.where_expr
                rows << row if truthy?(eval_expr(where, row, schema, binder))
              else
                rows << row
              end
            end
          when AST::BinOp::Op::Le
            idx_bt.scan do |k, _|
              col_part = k[0, k.size - 8]
              break if (col_part <=> prefix) > 0
              rowid = Storage::RowCodec.decode_index_rowid(k)
              next unless raw = bt.search(Storage::RowCodec.encode_key(rowid))
              row = codec.decode(raw)
              if where = stmt.where_expr
                rows << row if truthy?(eval_expr(where, row, schema, binder))
              else
                rows << row
              end
            end
          when AST::BinOp::Op::Lt
            idx_bt.scan do |k, _|
              col_part = k[0, k.size - 8]
              break if (col_part <=> prefix) > 0
              rowid = Storage::RowCodec.decode_index_rowid(k)
              next unless raw = bt.search(Storage::RowCodec.encode_key(rowid))
              row = codec.decode(raw)
              if where = stmt.where_expr
                rows << row if truthy?(eval_expr(where, row, schema, binder))
              else
                rows << row
              end
            end
          end
        else
          bt.scan do |_k, v|
            charge_scan_tick!
            row = codec.decode(v)
            if where = stmt.where_expr
              next unless truthy?(eval_expr(where, row, schema, binder))
            end
            rows << row
          end
        end

        return exec_group_by(stmt, rows, schema, binder) if stmt.group_by.present?

        has_windows = stmt.sel_cols.any? { |sc| contains_window?(sc.expr) }
        return finish_select(stmt, rows, schema, binder, windows: has_windows)
      end

      raise DB::Error.new("no btree for table: #{from_tbl}")
    end

    private def exec_update(stmt : AST::Update, binder : ParamBinder) : ExecuteResult
      table = @tables[stmt.tbl]? || raise DB::Error.new("no such table: #{stmt.tbl}")
      schema = table.schema
      rows_affected = 0_i64

      bt = @btrees[stmt.tbl]? || raise DB::Error.new("no btree for table: #{stmt.tbl}")
      codec = Storage::RowCodec
      to_update = [] of Tuple(Int64, Row, Row)

      if stmt.from_joins.present? && stmt.from_joins.any? { |j| cte_source(j.tbl) }
        bt.scan do |k, v|
          rowid = codec.decode_key(k)
          target_row = codec.decode(v)
          joined_rows, joined_schema = run_generic_joins(stmt.tbl, schema, [target_row], stmt.from_joins, binder)
          joined_rows.each do |joined_row|
            if where = stmt.where_expr
              next unless truthy?(eval_expr(where, joined_row, joined_schema, binder))
            end
            new_row = target_row.dup
            stmt.assignments.each do |col_name, val_expr|
              col_idx = schema.col_index(col_name)
              new_row[col_idx] = eval_expr(val_expr, joined_row, joined_schema, binder)
            end
            to_update << {rowid, target_row, new_row}
            break
          end
        end
      elsif stmt.from_joins.present?
        # UPDATE ... FROM: join target table with FROM tables, filter, collect updates
        tbl_alias = stmt.tbl
        join_parts = [{tbl_alias, schema, bt}] of Tuple(String, TableSchema, Storage::BTree)
        stmt.from_joins.each do |join|
          j_tbl = join.tbl
          j_alias = join.alias_name || j_tbl
          j_table = @tables[j_tbl]? || raise DB::Error.new("no such table: #{j_tbl}")
          j_bt = @btrees[j_tbl]? || raise DB::Error.new("no btree for table: #{j_tbl}")
          join_parts << {j_alias, j_table.schema, j_bt}
        end
        joined_schema = build_joined_schema(join_parts.map { |a, s, _| {a, s} })

        # Collect (rowid, target_row) from target table
        target_pairs = [] of Tuple(Int64, Row)
        bt.scan { |k, v| target_pairs << {codec.decode_key(k), codec.decode(v)} }

        # Schemas and decoded FROM rows built once for the whole statement,
        # not once per target row.
        partial_schemas = partial_join_schemas(join_parts)
        right_entries = join_right_rows(join_parts)
        probes = stmt.from_joins.map_with_index do |join, i|
          build_join_probe(join, right_entries[i], join_parts, partial_schemas, i + 1)
        end

        target_pairs.each do |rowid, target_row|
          current = [target_row] of Row
          stmt.from_joins.each_with_index do |join, i|
            partial_schema = partial_schemas[i + 1]
            next_rows = [] of Row
            current.each do |cur_row|
              probe_join_candidates(probes[i], cur_row) do |entry|
                combined = cur_row + entry.row
                next unless on_ok?(join, combined, partial_schema, binder)
                next_rows << combined
              end
            end
            current = next_rows
          end

          current.each do |joined_row|
            if where = stmt.where_expr
              next unless truthy?(eval_expr(where, joined_row, joined_schema, binder))
            end
            new_row = target_row.dup
            stmt.assignments.each do |col_name, val_expr|
              col_idx = schema.col_index(col_name)
              new_row[col_idx] = eval_expr(val_expr, joined_row, joined_schema, binder)
            end
            to_update << {rowid, target_row, new_row}
            break  # one update per target row (first match)
          end
        end
      elsif pk_key = extract_pk_key(schema, stmt.where_expr, binder)
        if raw = bt.search(pk_key)
          row = codec.decode(raw)
          if where = stmt.where_expr
            if truthy?(eval_expr(where, row, schema, binder))
              new_row = row.dup
              stmt.assignments.each do |col_name, val_expr|
                col_idx = schema.col_index(col_name)
                new_row[col_idx] = eval_expr(val_expr, row, schema, binder)
              end
              to_update << {codec.decode_key(pk_key), row, new_row}
            end
          else
            new_row = row.dup
            stmt.assignments.each do |col_name, val_expr|
              col_idx = schema.col_index(col_name)
              new_row[col_idx] = eval_expr(val_expr, row, schema, binder)
            end
            to_update << {codec.decode_key(pk_key), row, new_row}
          end
        end
      elsif !stmt.from_joins.present? && (candidates = index_candidate_rows(stmt.tbl, schema, stmt.where_expr, binder))
        candidates.each do |rowid, row|
          if where = stmt.where_expr
            next unless truthy?(eval_expr(where, row, schema, binder))
          end
          new_row = row.dup
          stmt.assignments.each do |col_name, val_expr|
            col_idx = schema.col_index(col_name)
            new_row[col_idx] = eval_expr(val_expr, row, schema, binder)
          end
          to_update << {rowid, row, new_row}
        end
      else
        bt.scan do |k, v|
          row = codec.decode(v)
          rowid = codec.decode_key(k)
          if where = stmt.where_expr
            next unless truthy?(eval_expr(where, row, schema, binder))
          end
          new_row = row.dup
          stmt.assignments.each do |col_name, val_expr|
            col_idx = schema.col_index(col_name)
            new_row[col_idx] = eval_expr(val_expr, row, schema, binder)
          end
          to_update << {rowid, row, new_row}
        end
      end

      returning_rows = stmt.returning ? [] of Row : nil
      to_update.each do |rowid, old_row, updated_row|
        normalize_rowid_pk!(schema, updated_row, allow_nil: false)
        schema.cols.each_with_index do |col, i|
          raise DB::Error.new("NOT NULL constraint failed: #{schema.name}.#{col.name}") if col.not_null && updated_row[i].nil?
        end
        enforce_pk_not_null(schema, updated_row)
        enforce_checks(schema, updated_row, binder)
        enforce_fk_on_update(schema, old_row, updated_row)
        # Unique-index conflicts for the new row (excluding itself)
        find_unique_conflicts(stmt.tbl, schema, updated_row, rowid).each do |_cid|
          raise DB::Error.new("UNIQUE constraint failed: #{schema.name}.#{schema.pk_col_names.join(",")}")
        end
        if rowid_pk?(schema) && (pki = schema.pk_idx)
          nv = updated_row[pki]
          if nv.is_a?(Int64) && nv != rowid
            nkey = codec.encode_key(nv.as(Int64))
            raise DB::Error.new("UNIQUE constraint failed: #{schema.name}.#{schema.cols[pki].name}") if bt.search(nkey)
            delete_index_entries(stmt.tbl, schema, old_row, rowid)
            bt.delete(codec.encode_key(rowid))
            bt.insert(nkey, codec.encode(updated_row))
            insert_index_entries(stmt.tbl, schema, updated_row, nv.as(Int64))
            advance_next_rowid(table, nv.as(Int64))
          else
            key = codec.encode_key(rowid)
            bt.update(key, codec.encode(updated_row))
            update_index_entries(stmt.tbl, schema, old_row, updated_row, rowid)
          end
        else
          key = codec.encode_key(rowid)
          bt.update(key, codec.encode(updated_row))
          update_index_entries(stmt.tbl, schema, old_row, updated_row, rowid)
        end
        rows_affected += 1
        returning_rows.try(&.<< updated_row)
      end

      save_catalog if @btrees[stmt.tbl]?
      if (ret_cols = stmt.returning) && (rrows = returning_rows)
        col_names, out_rows = project_cols(ret_cols, rrows, schema, binder)
        begin; @pager.user_version = @user_version; @pager.application_id = @application_id; @pager.schema_version = @schema_version; end; @pager.commit unless in_transaction?
        return QueryResult.new(col_names, out_rows)
      end
      ExecResult.new(rows_affected, @last_insert_rowid)
    end

    private def exec_delete(stmt : AST::Delete, binder : ParamBinder) : ExecuteResult
      table = @tables[stmt.tbl]? || raise DB::Error.new("no such table: #{stmt.tbl}")
      schema = table.schema
      rows_affected = 0_i64

      bt = @btrees[stmt.tbl]? || raise DB::Error.new("no btree for table: #{stmt.tbl}")
      codec = Storage::RowCodec
      to_delete = [] of Tuple(Bytes, Row)

      if stmt.using_joins.present? && stmt.using_joins.any? { |j| cte_source(j.tbl) }
        bt.scan do |k, v|
          target_row = codec.decode(v)
          joined_rows, joined_schema = run_generic_joins(stmt.tbl, schema, [target_row], stmt.using_joins, binder)
          joined_rows.each do |joined_row|
            if where = stmt.where_expr
              next unless truthy?(eval_expr(where, joined_row, joined_schema, binder))
            end
            to_delete << {k.dup, target_row}
            break
          end
        end
      elsif stmt.using_joins.present?
        # DELETE ... USING: join target with USING tables, collect matching target keys
        tbl_alias = stmt.tbl
        join_parts = [{tbl_alias, schema, bt}] of Tuple(String, TableSchema, Storage::BTree)
        stmt.using_joins.each do |join|
          j_tbl = join.tbl
          j_alias = join.alias_name || j_tbl
          j_table = @tables[j_tbl]? || raise DB::Error.new("no such table: #{j_tbl}")
          j_bt = @btrees[j_tbl]? || raise DB::Error.new("no btree for table: #{j_tbl}")
          join_parts << {j_alias, j_table.schema, j_bt}
        end
        joined_schema = build_joined_schema(join_parts.map { |a, s, _| {a, s} })

        seen_keys = Set(Int64).new
        # Schemas and decoded USING rows built once for the whole statement,
        # not once per target row.
        partial_schemas = partial_join_schemas(join_parts)
        right_entries = join_right_rows(join_parts)
        probes = stmt.using_joins.map_with_index do |join, i|
          build_join_probe(join, right_entries[i], join_parts, partial_schemas, i + 1)
        end
        bt.scan do |k, v|
          rowid = codec.decode_key(k)
          next if seen_keys.includes?(rowid)
          target_row = codec.decode(v)
          current = [target_row] of Row

          stmt.using_joins.each_with_index do |join, i|
            partial_schema = partial_schemas[i + 1]
            next_rows = [] of Row
            current.each do |cur_row|
              probe_join_candidates(probes[i], cur_row) do |entry|
                combined = cur_row + entry.row
                next unless on_ok?(join, combined, partial_schema, binder)
                next_rows << combined
              end
            end
            current = next_rows
          end

          current.each do |joined_row|
            if where = stmt.where_expr
              next unless truthy?(eval_expr(where, joined_row, joined_schema, binder))
            end
            seen_keys.add(rowid)
            to_delete << {k.dup, target_row}
            break
          end
        end
      elsif pk_key = extract_pk_key(schema, stmt.where_expr, binder)
        if raw = bt.search(pk_key)
          row = codec.decode(raw)
          if where = stmt.where_expr
            to_delete << {pk_key.dup, row} if truthy?(eval_expr(where, row, schema, binder))
          else
            to_delete << {pk_key.dup, row}
          end
        end
      elsif !stmt.using_joins.present? && (candidates = index_candidate_rows(stmt.tbl, schema, stmt.where_expr, binder))
        candidates.each do |rowid, row|
          if where = stmt.where_expr
            next unless truthy?(eval_expr(where, row, schema, binder))
          end
          to_delete << {codec.encode_key(rowid), row}
        end
      else
        bt.scan do |k, v|
          row = codec.decode(v)
          if where = stmt.where_expr
            next unless truthy?(eval_expr(where, row, schema, binder))
          end
          to_delete << {k.dup, row}
        end
      end

      returning_rows = stmt.returning ? [] of Row : nil
      deleted_rowids = to_delete.map { |k, _| codec.decode_key(k) }.to_set
      to_delete.each do |k, deleted_row|
        rowid = codec.decode_key(k)
        enforce_fk_on_delete(stmt.tbl, deleted_row, rowid, deleted_rowids)
        bt.delete(k)
        delete_index_entries(stmt.tbl, schema, deleted_row, rowid)
        table.bump_est_rows(-1_i64)
        rows_affected += 1
        returning_rows.try(&.<< deleted_row)
      end

      save_catalog if @btrees[stmt.tbl]?
      if (ret_cols = stmt.returning) && (rrows = returning_rows)
        col_names, out_rows = project_cols(ret_cols, rrows, schema, binder)
        begin; @pager.user_version = @user_version; @pager.application_id = @application_id; @pager.schema_version = @schema_version; end; @pager.commit unless in_transaction?
        return QueryResult.new(col_names, out_rows)
      end
      ExecResult.new(rows_affected, @last_insert_rowid)
    end

    private def exec_drop_table(stmt : AST::DropTable, binder : ParamBinder) : ExecResult
      unless @tables.has_key?(stmt.tbl)
        return ExecResult.new(0_i64, 0_i64) if stmt.if_exists
        raise DB::Error.new("no such table: #{stmt.tbl}")
      end
      if @foreign_keys && (table_bt = @btrees[stmt.tbl]?)
        codec = Storage::RowCodec
        dropped = [] of Tuple(Int64, Row)
        table_bt.scan { |k, v| dropped << {codec.decode_key(k), codec.decode(v)} }
        ignore = dropped.map { |rid, _| rid }.to_set
        dropped.each { |rid, row| enforce_fk_on_delete(stmt.tbl, row, rid, ignore) }
      end
      @tables.delete(stmt.tbl)
      if old_bt = @btrees.delete(stmt.tbl)
        old_bt.free_tree
      end
      @indexes.select { |_, m| m.table == stmt.tbl }.each_key do |idx_name|
        @indexes.delete(idx_name)
        if old_ibt = @index_btrees.delete(idx_name)
          old_ibt.free_tree
        end
      end
      @col_indexes.reject! { |k, _| k.starts_with?("#{stmt.tbl}.") }
      save_catalog
      begin; @pager.user_version = @user_version; @pager.application_id = @application_id; @pager.schema_version = @schema_version; end; @pager.commit unless in_transaction?
      ExecResult.new(0_i64, 0_i64)
    end

    # Build a flat TableSchema for JOIN evaluation. Columns are named "alias.col".
    private def build_joined_schema(tables : Array(Tuple(String, TableSchema))) : TableSchema
      combined_cols = tables.flat_map { |tbl_alias, schema|
        schema.cols.map { |c| ColSchema.new("#{tbl_alias}.#{c.name}", c.type_str, c.not_null) }
      }
      TableSchema.new("_join_", combined_cols, [] of String)
    end

    # One decoded inner-table row plus its btree key (key retained for
    # RIGHT/FULL outer-join bookkeeping).
    private record JoinEntry, key : Bytes, row : Row

    # A pre-built join probe: either the full decoded right side (nested
    # loop) or a hash index over a smaller side (equi-join) keyed by the
    # canonical hash-join key of the right column(s).
    private class JoinProbe
      getter entries : Array(JoinEntry)
      getter hash : Hash(String, Array(JoinEntry))?
      getter left_idxs : Array(Int32)
      getter right_idxs : Array(Int32)

      def initialize(@entries : Array(JoinEntry), @hash : Hash(String, Array(JoinEntry))?, @left_idxs : Array(Int32), @right_idxs : Array(Int32))
      end
    end

    # Prefix schemas for every join step: result[i] is the joined schema of
    # join_parts[0..i]. Built once per statement instead of per outer row.
    private def partial_join_schemas(join_parts : Array(Tuple(String, TableSchema, Storage::BTree))) : Array(TableSchema)
      (0...join_parts.size).map do |i|
        build_joined_schema(join_parts[0..i].map { |a, s, _| {a, s} })
      end
    end

    # Scan and decode every join partner table exactly once per join
    # execution. Result[i] holds the decoded rows of join_parts[i+1].
    private def join_right_rows(join_parts : Array(Tuple(String, TableSchema, Storage::BTree))) : Array(Array(JoinEntry))
      codec = Storage::RowCodec
      join_parts[1..].map do |_, _, bt2|
        entries = Array(JoinEntry).new
        bt2.scan { |k, v| entries << JoinEntry.new(k.dup, codec.decode(v)) }
        entries
      end
    end

    # Indices into the partial joined schema (prefix of join_parts up to
    # and including the newly joined table) for a column reference. The
    # resolution mirrors eval_col_ref: qualified "alias.col" first, then the
    # unique unqualified match (raising the same ambiguity error). A
    # reference to a table outside the prefix raises "no such column", which
    # the equi-join detector treats as "not a hashable equality".
    private def join_col_index(schema : TableSchema, expr : AST::ColRef) : Int32
      if tbl = expr.tbl
        qualified = "#{tbl}.#{expr.col}"
        if idx = schema.cols.index { |c| c.name == qualified }
          return idx
        end
        if tbl == schema.name && schema.cols.none? { |c| c.name.includes?('.') }
          return schema.col_index(expr.col)
        end
        raise DB::Error.new("no such column: #{qualified}")
      end
      schema.col_index(expr.col)
    end

    # Extract equi-join equalities `left_col = right_col` from an ON
    # expression. Only a top-level `=` (or `col = col AND ...`) whose two
    # sides are column references, one belonging to the accumulated prefix
    # and one to the newly joined table, qualify. Returns nil when no
    # usable equality exists (plain nested loop). NULL never matches under
    # `=` semantics, so NULL keys are excluded by the hash itself. Returns
    # {prefix idxs, right-table idxs} where prefix idxs are absolute
    # positions in the partial schema and right idxs are positions within
    # the right rows.
    private def equi_join_keys(on_expr : AST::Expr?, partial_schema : TableSchema, left_width : Int32) : Tuple(Array(Int32), Array(Int32))?
      return nil unless on_expr
      pairs = Array(Tuple(Int32, Int32)).new
      collect_equi_pairs(on_expr, partial_schema, left_width, pairs)
      return nil if pairs.empty?
      # A prefix column referenced by two equalities would need the hash
      # key built from one column matched against two right columns; keep
      # the mapping one-to-one by dropping later duplicates per side.
      seen_left = Set(Int32).new
      seen_right = Set(Int32).new
      left_idxs = [] of Int32
      right_idxs = [] of Int32
      pairs.each do |l, r|
        next if seen_left.includes?(l) || seen_right.includes?(r)
        seen_left << l
        seen_right << r
        left_idxs << l
        right_idxs << r
      end
      return nil if left_idxs.empty?
      {left_idxs, right_idxs}
    end

    private def collect_equi_pairs(expr : AST::Expr, partial_schema : TableSchema, left_width : Int32, pairs : Array(Tuple(Int32, Int32))) : Nil
      enter_expr_depth
      begin
        collect_equi_pairs_inner(expr, partial_schema, left_width, pairs)
      ensure
        leave_expr_depth
      end
    end

    private def collect_equi_pairs_inner(expr : AST::Expr, partial_schema : TableSchema, left_width : Int32, pairs : Array(Tuple(Int32, Int32))) : Nil
      case expr
      when AST::BinOp
        if expr.op == AST::BinOp::Op::And
          collect_equi_pairs(expr.left, partial_schema, left_width, pairs)
          collect_equi_pairs(expr.right, partial_schema, left_width, pairs)
        elsif expr.op == AST::BinOp::Op::Eq
          l = expr.left.as?(AST::ColRef)
          r = expr.right.as?(AST::ColRef)
          if l && r
            begin
              li = join_col_index(partial_schema, l)
              ri = join_col_index(partial_schema, r)
            rescue DB::Error
              return
            end
            # One side must be in the accumulated prefix, the other in the
            # newly joined (right) table.
            if li < left_width && ri >= left_width
              pairs << {li, ri - left_width}
            elsif ri < left_width && li >= left_width
              pairs << {ri, li - left_width}
            end
          end
        end
      end
    end

    # Canonical string key for hash-join equality, consistent with
    # compare_values semantics: numerics compare across Int64/Float64/Bool
    # (so 1, 1.0 and true share a key), TEXT ranks above numerics, BLOBs
    # rank above TEXT, and NULL never matches (nil keys are not inserted).
    private def join_hash_key(vals : Array(Value)) : String?
      return nil if vals.any?(Nil)
      # canonical_key is exact for Int64 and unifies integral REAL with Int64
      # (Bool stays distinct storage class there, matching GROUP BY; equi-join
      # ON equality via compare_values treats Bool=1, but hash buckets using
      # canonical_key could miss Bool-vs-Int matches - normalize Bool to Int64
      # first to preserve join semantics).
      norm = vals.map { |v| v.is_a?(Bool) ? (v ? 1_i64 : 0_i64).as(Value) : v }
      canonical_key(norm)
    end

    # Build the probe for one join step: a hash index over the right
    # entries for an equi-join, or the raw entries for a nested loop.
    # (SELECT chooses the smaller side to hash in join_step; UPDATE/DELETE
    # probe per target row, so the right side is always the built side.)
    private def build_join_probe(join : AST::JoinClause, right : Array(JoinEntry), join_parts : Array(Tuple(String, TableSchema, Storage::BTree)), partial_schemas : Array(TableSchema), part_idx : Int32) : JoinProbe
      left_width = partial_schemas[part_idx].cols.size - join_parts[part_idx][1].cols.size
      keys = equi_join_keys(join.on_expr, partial_schemas[part_idx], left_width)
      unless keys
        return JoinProbe.new(right, nil, [] of Int32, [] of Int32)
      end
      left_idxs, right_idxs = keys
      hash = Hash(String, Array(JoinEntry)).new
      right.each do |entry|
        vals = right_idxs.map { |ri| entry.row[ri]? || nil.as(Value) }
        k = join_hash_key(vals)
        next unless k
        (hash[k] ||= [] of JoinEntry) << entry
      end
      JoinProbe.new(right, hash, left_idxs, right_idxs)
    end

    # Yield candidate right entries for one accumulated row: the matching
    # hash bucket for an equi-join probe, or every entry for a nested loop.
    private def probe_join_candidates(probe : JoinProbe, cur_row : Row, &) : Nil
      if h = probe.hash
        vals = probe.left_idxs.map { |li| cur_row[li]? || nil.as(Value) }
        k = join_hash_key(vals)
        return unless k
        bucket = h[k]?
        return unless bucket
        bucket.each { |entry| yield entry }
      else
        probe.entries.each { |entry| yield entry }
      end
    end

    private def on_ok?(join : AST::JoinClause, combined : Row, schema : TableSchema, binder : ParamBinder) : Bool
      if on_expr = join.on_expr
        truthy?(eval_expr(on_expr, combined, schema, binder))
      else
        true
      end
    end

    # One SELECT join step over already-decoded right entries, with full
    # LEFT/RIGHT/FULL preservation. An equi-join ON clause is hash-joined
    # on the smaller side: both the accumulated rows and the right entries
    # are counted, and the smaller is hashed. Output order is preserved:
    # matched rows follow accumulated-row order (and right-table order
    # within a bucket), NULL-extended left rows stay in place, and
    # unmatched right rows are appended in table order.
    private def join_step(join : AST::JoinClause, current_rows : Array(Row), right : Array(JoinEntry), j_cols : Int32, partial_schema : TableSchema, binder : ParamBinder, left_preserved : Bool, right_preserved : Bool, row_cap : Int64? = nil) : Array(Row)
      left_width = partial_schema.cols.size - j_cols
      keys = equi_join_keys(join.on_expr, partial_schema, left_width)

      if keys && current_rows.size > right.size && right.size > 0 && row_cap.nil?
        # Accumulated side is larger: hash it (the smaller side) and probe
        # with each right entry. Output order must still follow the
        # accumulated side, so matches are collected per right entry and
        # re-emitted row-major afterwards.
        left_idxs, right_idxs = keys
        hash = Hash(String, Array(Tuple(Int32, Row))).new
        current_rows.each_with_index do |row, idx|
          vals = left_idxs.map { |li| row[li]? || nil.as(Value) }
          k = join_hash_key(vals)
          next unless k
          (hash[k] ||= [] of Tuple(Int32, Row)) << {idx, row}
        end
        matched_right = Array(Bool).new(right.size, false)
        matched_left = Array(Bool).new(current_rows.size, false)
        by_left = Array(Array(Row)).new(current_rows.size) { [] of Row }
        right.each_with_index do |entry, ridx|
          vals = right_idxs.map { |ri| entry.row[ri]? || nil.as(Value) }
          k = join_hash_key(vals)
          next unless k
          bucket = hash[k]?
          next unless bucket
          bucket.each do |lidx, cur_row|
            combined = cur_row + entry.row
            next unless on_ok?(join, combined, partial_schema, binder)
            charge_one_row!(combined, "join")
            matched_right[ridx] = true
            matched_left[lidx] = true
            by_left[lidx] << combined
          end
        end
        next_rows = Array(Row).new
        current_rows.each_with_index do |cur_row, idx|
          if matched_left[idx]
            next_rows.concat(by_left[idx])
          elsif left_preserved
            ext = cur_row + Array(Value).new(j_cols, nil.as(Value))
            charge_one_row!(ext, "join")
            next_rows << ext
          end
        end
        if right_preserved
          right.each_with_index do |entry, ridx|
            next if matched_right[ridx]
            ext = Array(Value).new(left_width, nil.as(Value)) + entry.row
            charge_one_row!(ext, "join")
            next_rows << ext
          end
        end
        return next_rows
      end

      # Nested-loop probe over cached entries, accelerated by a hash index
      # on the right side for equi-joins (right side is the smaller/equal
      # side here, or empty). Buckets carry the right-row index so
      # RIGHT/FULL bookkeeping stays O(1) per match.
      buckets = nil.as(Hash(String, Array(Tuple(Int32, JoinEntry)))?)
      left_idxs = [] of Int32
      if keys
        left_idxs, right_idxs = keys
        h = Hash(String, Array(Tuple(Int32, JoinEntry))).new
        right.each_with_index do |entry, ridx|
          vals = right_idxs.map { |ri| entry.row[ri]? || nil.as(Value) }
          k = join_hash_key(vals)
          next unless k
          (h[k] ||= [] of Tuple(Int32, JoinEntry)) << {ridx, entry}
        end
        buckets = h
      end
      next_rows = Array(Row).new
      matched_right = Array(Bool).new(right.size, false) if right_preserved
      current_rows.each do |cur_row|
        break if row_cap && next_rows.size.to_i64 >= row_cap
        matched = false
        if buckets
          vals = left_idxs.map { |li| cur_row[li]? || nil.as(Value) }
          k = join_hash_key(vals)
          bucket = k ? buckets.not_nil![k]? : nil
          bucket.try &.each do |ridx, entry|
            break if row_cap && next_rows.size.to_i64 >= row_cap
            combined = cur_row + entry.row
            next unless on_ok?(join, combined, partial_schema, binder)
            charge_one_row!(combined, "join") unless row_cap
            matched = true
            matched_right.not_nil![ridx] = true if right_preserved
            next_rows << combined
          end
        else
          right.each_with_index do |entry, ridx|
            break if row_cap && next_rows.size.to_i64 >= row_cap
            combined = cur_row + entry.row
            next unless on_ok?(join, combined, partial_schema, binder)
            charge_one_row!(combined, "join") unless row_cap
            matched = true
            matched_right.not_nil![ridx] = true if right_preserved
            next_rows << combined
          end
        end
        if !matched && left_preserved && !(row_cap && next_rows.size.to_i64 >= row_cap)
          ext = cur_row + Array(Value).new(j_cols, nil.as(Value))
          charge_one_row!(ext, "join") unless row_cap
          next_rows << ext
        end
      end
      if right_preserved
        # NULL-extend every right row never matched in this step. The
        # accumulated side is all join parts before this one, so its
        # width is the partial schema minus this join's columns.
        right.each_with_index do |entry, ridx|
          next if matched_right.not_nil![ridx]
          ext = Array(Value).new(left_width, nil.as(Value)) + entry.row
          charge_one_row!(ext, "join") unless row_cap
          next_rows << ext
        end
      end
      next_rows
    end

    # Returns the btree key for a simple "int_pk_col = value" WHERE predicate.
    private def extract_pk_key(schema : TableSchema, where_expr : AST::Expr?, binder : ParamBinder) : Bytes?
      pk_idx = schema.pk_idx
      return nil if pk_idx.nil? || where_expr.nil?
      op = where_expr.as?(AST::BinOp)
      return nil unless op && op.op == AST::BinOp::Op::Eq
      col_ref, val_expr = if l = op.left.as?(AST::ColRef)
        {l, op.right}
      elsif r = op.right.as?(AST::ColRef)
        {r, op.left}
      else
        return nil
      end
      pk_col = schema.cols[pk_idx]
      return nil unless col_ref.col == pk_col.name && pk_col.type_str.includes?("INT")
      return nil if expr_references_column?(val_expr)
      val = eval_expr(val_expr, [] of Value, schema, binder)
      return nil unless val.is_a?(Int64)
      Storage::RowCodec.encode_key(val)
    end

    private def index_is_single_col?(idx_name : String, col : String) : Bool
      meta = @indexes[idx_name]?
      return false unless meta
      meta.cols.size == 1 && meta.cols[0] == col
    end

    private def first_single_col_index(tbl : String, col : String) : String?
      names = @col_indexes["#{tbl}.#{col}"]? || return nil
      names.find { |n| index_is_single_col?(n, col) }
    end

    # Returns {index_btree, prefix} if WHERE col = val matches a secondary index.
    private def extract_index_lookup(tbl : String, schema : TableSchema, where_expr : AST::Expr?, binder : ParamBinder) : Tuple(Storage::BTree, Bytes)?
      return nil if where_expr.nil?
      op = where_expr.as?(AST::BinOp)
      return nil unless op && op.op == AST::BinOp::Op::Eq
      col_ref, val_expr = if l = op.left.as?(AST::ColRef)
        {l, op.right}
      elsif r = op.right.as?(AST::ColRef)
        {r, op.left}
      else
        return nil
      end
      col_key = "#{tbl}.#{col_ref.col}"
      idx_names = @col_indexes[col_key]?
      return nil if idx_names.nil? || idx_names.empty?
      idx_bt = @index_btrees[idx_names.first]? || return nil
      return nil if expr_references_column?(val_expr)
      val = eval_expr(val_expr, [] of Value, schema, binder)
      return nil if val.nil?
      return nil unless val.is_a?(Int64) || val.is_a?(String) || val.is_a?(Float64) || val.is_a?(Bool) || val.is_a?(Bytes)
      prefix = Storage::RowCodec.encode_index_prefix(val.as(SQL::Value))
      {idx_bt, prefix}
    end

    # Returns {index_btree, col_prefix, op} for a simple range predicate on an indexed column.
    private def extract_index_range(tbl : String, schema : TableSchema, where_expr : AST::Expr?, binder : ParamBinder) : Tuple(Storage::BTree, Bytes, AST::BinOp::Op)?
      return nil if where_expr.nil?
      op = where_expr.as?(AST::BinOp) || return nil
      raw_op = op.op
      case raw_op
      when AST::BinOp::Op::Gt, AST::BinOp::Op::Ge, AST::BinOp::Op::Lt, AST::BinOp::Op::Le
      else
        return nil
      end

      col_ref, val_expr, effective_op = if l = op.left.as?(AST::ColRef)
        {l, op.right, raw_op}
      elsif r = op.right.as?(AST::ColRef)
        flipped = case raw_op
        when AST::BinOp::Op::Gt then AST::BinOp::Op::Lt
        when AST::BinOp::Op::Ge then AST::BinOp::Op::Le
        when AST::BinOp::Op::Lt then AST::BinOp::Op::Gt
        when AST::BinOp::Op::Le then AST::BinOp::Op::Ge
        else raw_op
        end
        {r, op.left, flipped}
      else
        return nil
      end

      col_key = "#{tbl}.#{col_ref.col}"
      idx_names = @col_indexes[col_key]?
      return nil if idx_names.nil? || idx_names.empty?
      # H-22: range termination compares full key to first-column prefix; only
      # safe for single-column indexes. Composite falls back to full scan.
      single = idx_names.find { |n| index_is_single_col?(n, col_ref.col) } || return nil
      idx_bt = @index_btrees[single]? || return nil

      return nil if expr_references_column?(val_expr)
      val = eval_expr(val_expr, [] of Value, schema, binder)
      return nil if val.nil?
      return nil unless val.is_a?(Int64) || val.is_a?(String) || val.is_a?(Float64) || val.is_a?(Bool) || val.is_a?(Bytes)

      prefix = Storage::RowCodec.encode_index_prefix(val.as(SQL::Value))
      {idx_bt, prefix, effective_op}
    end

    # Returns {idx_bt, lo_prefix, hi_prefix, lo_op, hi_op} when WHERE is
    # AND(Ge/Gt(col, lo), Le/Lt(col, hi)) — i.e., the BETWEEN pattern.
    private def extract_index_between(tbl : String, schema : TableSchema, where_expr : AST::Expr?, binder : ParamBinder) : Tuple(Storage::BTree, Bytes, Bytes, AST::BinOp::Op, AST::BinOp::Op)?
      return nil if where_expr.nil?
      and_op = where_expr.as?(AST::BinOp) || return nil
      return nil unless and_op.op == AST::BinOp::Op::And

      lo_b = and_op.left.as?(AST::BinOp)  || return nil
      hi_b = and_op.right.as?(AST::BinOp) || return nil
      return nil unless lo_b.op == AST::BinOp::Op::Ge || lo_b.op == AST::BinOp::Op::Gt
      return nil unless hi_b.op == AST::BinOp::Op::Le || hi_b.op == AST::BinOp::Op::Lt

      lo_col = lo_b.left.as?(AST::ColRef) || return nil
      hi_col = hi_b.left.as?(AST::ColRef) || return nil
      return nil unless lo_col.col == hi_col.col

      col_key = "#{tbl}.#{lo_col.col}"
      idx_names = @col_indexes[col_key]? || return nil
      single = idx_names.find { |n| index_is_single_col?(n, lo_col.col) } || return nil
      idx_bt = @index_btrees[single]? || return nil

      return nil if expr_references_column?(lo_b.right) || expr_references_column?(hi_b.right)
      lo_val = eval_expr(lo_b.right, [] of Value, schema, binder)
      hi_val = eval_expr(hi_b.right, [] of Value, schema, binder)
      return nil unless (lo_val.is_a?(Int64) || lo_val.is_a?(String) || lo_val.is_a?(Float64) || lo_val.is_a?(Bool) || lo_val.is_a?(Bytes)) && (hi_val.is_a?(Int64) || hi_val.is_a?(String) || hi_val.is_a?(Float64) || hi_val.is_a?(Bool) || hi_val.is_a?(Bytes))

      lo_prefix = Storage::RowCodec.encode_index_prefix(lo_val.as(SQL::Value))
      hi_prefix = Storage::RowCodec.encode_index_prefix(hi_val.as(SQL::Value))
      {idx_bt, lo_prefix, hi_prefix, lo_b.op, hi_b.op}
    end

    # Superset of rows matching WHERE via a secondary index (equality,
    # range, or BETWEEN), mirroring exec_select's fast paths. Returns nil
    # when no extractor applies so callers fall back to a full scan.
    # Callers must still apply the full WHERE per row. Rows are sorted by
    # rowid (the table scan order) so UPDATE/DELETE apply, and RETURNING
    # emits, in the same order as before.
    private def index_candidate_rows(tbl : String, schema : TableSchema, where_expr : AST::Expr?, binder : ParamBinder) : Array(Tuple(Int64, Row))?
      bt = @btrees[tbl]? || return nil
      codec = Storage::RowCodec
      rowids = [] of Int64
      if idx_pair = extract_index_lookup(tbl, schema, where_expr, binder)
        idx_bt, prefix = idx_pair
        idx_bt.scan_from(prefix) do |k, _|
          break unless k.size >= prefix.size && k[0, prefix.size] == prefix
          rowids << codec.decode_index_rowid(k)
        end
      elsif between = extract_index_between(tbl, schema, where_expr, binder)
        idx_bt, lo_prefix, hi_prefix, _lo_op, _hi_op = between
        idx_bt.scan_from(lo_prefix) do |k, _|
          col_part = k[0, k.size - 8]
          cmp = (col_part <=> hi_prefix)
          break if cmp > 0
          rowids << codec.decode_index_rowid(k)
        end
      elsif range = extract_index_range(tbl, schema, where_expr, binder)
        idx_bt, prefix, range_op = range
        case range_op
        when AST::BinOp::Op::Ge
          idx_bt.scan_from(prefix) do |k, _|
            rowids << codec.decode_index_rowid(k)
          end
        when AST::BinOp::Op::Gt
          idx_bt.scan_from(prefix) do |k, _|
            rowids << codec.decode_index_rowid(k)
          end
        when AST::BinOp::Op::Le
          idx_bt.scan do |k, _|
            col_part = k[0, k.size - 8]
            break if (col_part <=> prefix) > 0
            rowids << codec.decode_index_rowid(k)
          end
        when AST::BinOp::Op::Lt
          idx_bt.scan do |k, _|
            col_part = k[0, k.size - 8]
            break if (col_part <=> prefix) > 0
            rowids << codec.decode_index_rowid(k)
          end
        else
          return nil
        end
      else
        return nil
      end
      result = [] of Tuple(Int64, Row)
      rowids.sort.each do |rowid|
        next unless raw = bt.search(codec.encode_key(rowid))
        result << {rowid, codec.decode(raw)}
      end
      result
    end

    # H-20 helpers
    private def rowid_pk?(schema : TableSchema) : Bool
      !schema.pk_idxs.empty? && schema.pk_idxs.size == 1 && schema.auto_pk
    end

    private def pk_vals(schema : TableSchema, row : Row) : Array(Value)
      schema.pk_idxs.map { |i| row[i]? || nil.as(Value) }
    end

    private def pk_index_name(schema : TableSchema) : String?
      return nil if rowid_pk?(schema) || schema.pk_idxs.empty?
      "_pk_#{schema.name}"
    end

    private def enforce_pk_not_null(schema : TableSchema, row : Row) : Nil
      return if rowid_pk?(schema) || schema.pk_idxs.empty?
      schema.pk_idxs.each do |i|
        if row[i].nil?
          raise DB::Error.new("NOT NULL constraint failed: #{schema.name}.#{schema.cols[i].name}")
        end
      end
    end

    # Find rowids whose unique-index tuple equals row's tuple for meta (exact compare via canonical_key of decoded? uses index prefix scan + exact verify done by caller filtering rows)
    private def find_unique_conflicts(tbl : String, schema : TableSchema, row : Row, exclude_rowid : Int64? = nil) : Array(Int64)
      result = [] of Int64
      bt = @btrees[tbl]? || return result
      codec = Storage::RowCodec
      @indexes.each do |idx_name, meta|
        next unless meta.table == tbl && meta.unique
        col_is = meta.cols.map { |cn| schema.cols.index { |c| c.name == cn } }
        next if col_is.any?(Nil)
        vals = col_is.map { |i| row[i.not_nil!] }
        next if vals.any?(Nil)
        if meta.cols.size == 1 && rowid_pk?(schema) && schema.pk_idxs.size == 1 && col_is[0] == schema.pk_idxs[0] && vals[0].is_a?(Int64)
          rid = vals[0].as(Int64)
          result << rid if rid != exclude_rowid && bt.search(codec.encode_key(rid))
          next
        end
        idx_bt = @index_btrees[idx_name]? || next
        prefix = Storage::RowCodec.encode_index_prefix(vals)
        idx_bt.scan_from(prefix) do |ik, _|
          break unless ik.size >= prefix.size && ik[0, prefix.size] == prefix
          rid = codec.decode_index_rowid(ik)
          next if rid == exclude_rowid
          # exact verify (float-rounded prefixes can over-match)
          raw = bt.search(codec.encode_key(rid)) || next
          existing = codec.decode(raw)
          ex_vals = col_is.map { |i| existing[i.not_nil!] }
          if ex_vals.size == vals.size && (0...vals.size).all? { |k| !vals[k].nil? && !ex_vals[k].nil? && compare_values(vals[k], ex_vals[k]) == 0 }
            result << rid unless result.includes?(rid)
          end
        end
      end
      result
    end

    private def delete_row_by_rowid(tbl : String, schema : TableSchema, rowid : Int64) : Bool
      bt = @btrees[tbl]? || return false
      codec = Storage::RowCodec
      raw = bt.search(codec.encode_key(rowid)) || return false
      old = codec.decode(raw)
      enforce_fk_on_delete(tbl, old, rowid)
      bt.delete(codec.encode_key(rowid))
      delete_index_entries(tbl, schema, old, rowid)
      @tables[tbl]?.try(&.bump_est_rows(-1_i64))
      true
    end

    private def enforce_unique_conflicts_replace(tbl : String, schema : TableSchema, row : Row, rowid : Int64, conflict : AST::Insert::Conflict) : String
      # returns "ignore" if caller should skip, else "proceed" (after deleting conflicts for Replace)
      conflicts = find_unique_conflicts(tbl, schema, row, rowid)
      # rowid key conflict handled elsewhere for INT pk; add it
      bt = @btrees[tbl]?
      if bt && rowid_pk?(schema)
        codec = Storage::RowCodec
        if bt.search(codec.encode_key(rowid)) && !conflicts.includes?(rowid)
          conflicts << rowid
        end
      end
      return "proceed" if conflicts.empty?
      case conflict
      when AST::Insert::Conflict::Ignore
        "ignore"
      when AST::Insert::Conflict::Replace
        conflicts.each { |rid| delete_row_by_rowid(tbl, schema, rid) }
        "proceed"
      else
        # Build a nice message naming first conflicting index column
        raise DB::Error.new("UNIQUE constraint failed: #{schema.name}.#{schema.pk_col_names.empty? ? "?" : schema.pk_col_names.join(",")}")
      end
    end

    private def unique_index_prefix_conflict?(tbl : String, schema : TableSchema, meta : Storage::IndexMeta, vals : Array(Value), exclude_rowid : Int64?) : Bool
      idx_bt = @index_btrees[meta.name]? || return false
      bt = @btrees[tbl]? || return false
      codec = Storage::RowCodec
      prefix = Storage::RowCodec.encode_index_prefix(vals)
      conflict = false
      idx_bt.scan_from(prefix) do |ik, _|
        break unless ik.size >= prefix.size + 8 && ik[0, prefix.size] == prefix
        rid = Storage::RowCodec.decode_index_rowid(ik)
        next if !exclude_rowid.nil? && rid == exclude_rowid
        raw = bt.search(codec.encode_key(rid)) || next
        existing = codec.decode(raw)
        ex_vals = meta.cols.map { |cn| existing[schema.col_index(cn)]? }
        if ex_vals.size == vals.size && (0...vals.size).all? { |k| !vals[k].nil? && !ex_vals[k].nil? && compare_values(vals[k], ex_vals[k]) == 0 }
          conflict = true
          break
        end
      end
      conflict
    end

    # Insert index entries for a newly inserted row.
    private def insert_index_entries(tbl : String, schema : TableSchema, row : Row, rowid : Int64) : Nil
      schema.cols.each do |col|
        col_key = "#{tbl}.#{col.name}"
        idx_names = @col_indexes[col_key]? || next
        idx_names.each do |idx_name|
          meta = @indexes[idx_name]? || next
          bt   = @index_btrees[idx_name]? || next
          vals = meta.cols.map { |cn| row[schema.col_index(cn)] }
          next if vals.any?(Nil)
          if meta.unique && unique_index_prefix_conflict?(tbl, schema, meta, vals, nil)
            raise DB::Error.new("UNIQUE constraint failed: #{tbl}.#{meta.cols.join(",")}")
          end
          bt.insert(Storage::RowCodec.encode_index_key(vals, rowid), Bytes.new(0))
        end
      end
    end

    # Delete index entries for a removed row.
    private def delete_index_entries(tbl : String, schema : TableSchema, row : Row, rowid : Int64) : Nil
      schema.cols.each do |col|
        col_key = "#{tbl}.#{col.name}"
        idx_names = @col_indexes[col_key]? || next
        idx_names.each do |idx_name|
          meta = @indexes[idx_name]? || next
          bt   = @index_btrees[idx_name]? || next
          vals = meta.cols.map { |cn| row[schema.col_index(cn)] }
          next if vals.any?(Nil)
          bt.delete(Storage::RowCodec.encode_index_key(vals, rowid))
        end
      end
    end

    # Update index entries when a row's indexed columns change.
    private def update_index_entries(tbl : String, schema : TableSchema, old_row : Row, new_row : Row, rowid : Int64) : Nil
      schema.cols.each do |col|
        col_key = "#{tbl}.#{col.name}"
        idx_names = @col_indexes[col_key]? || next
        idx_names.each do |idx_name|
          meta = @indexes[idx_name]? || next
          bt   = @index_btrees[idx_name]? || next
          old_vals = meta.cols.map { |cn| old_row[schema.col_index(cn)] }
          new_vals = meta.cols.map { |cn| new_row[schema.col_index(cn)] }
          next if old_vals == new_vals
          bt.delete(Storage::RowCodec.encode_index_key(old_vals, rowid)) unless old_vals.any?(Nil)
          unless new_vals.any?(Nil)
            if meta.unique && unique_index_prefix_conflict?(tbl, schema, meta, new_vals, rowid)
              raise DB::Error.new("UNIQUE constraint failed: #{tbl}.#{meta.cols.join(",")}")
            end
            bt.insert(Storage::RowCodec.encode_index_key(new_vals, rowid), Bytes.new(0))
          end
        end
      end
    end

    private def compute_aggregate(fn : AST::FnCall, rows : Array(Row), schema : TableSchema, binder : ParamBinder) : Value
      validate_fn_arity!(fn)
      case fn.fn
      when "COUNT"
        if (arg = fn.args[0]?) && !arg.is_a?(AST::Star)
          rows.count { |r| !eval_expr(arg, r, schema, binder).nil? }.to_i64.as(Value)
        else
          rows.size.to_i64.as(Value)
        end
      when "MAX", "MIN"
        if arg = fn.args[0]?
          best : Value = nil
          rows.each do |r|
            val = eval_expr(arg, r, schema, binder)
            next if val.nil?
            if best.nil? || (fn.fn == "MAX" ? compare_values(best, val) < 0 : compare_values(best, val) > 0)
              best = val
            end
          end
          best
        else
          nil
        end
      when "SUM"
        if arg = fn.args[0]?
          acc = SumAccumulator.new
          rows.each { |r| acc.add(eval_expr(arg, r, schema, binder)) }
          acc.result
        else
          nil
        end
      when "AVG"
        if arg = fn.args[0]?
          acc = AvgAccumulator.new
          rows.each { |r| acc.add(eval_expr(arg, r, schema, binder)) }
          acc.result
        else
          nil
        end
      else
        nil
      end
    end

    private def aggregate_query?(stmt : AST::Select) : Bool
      return false if stmt.group_by.present?
      return true if stmt.having_expr
      stmt.sel_cols.any? { |sc| contains_aggregate?(sc.expr) } ||
        stmt.order_by.any? { |o| contains_aggregate?(o.expr) }
    end

    private def validate_aggregate_placement(stmt : AST::Select) : Nil
      if (w = stmt.where_expr) && contains_aggregate?(w)
        raise DB::Error.new("aggregate functions are not allowed in WHERE")
      end
      stmt.group_by.each do |g|
        if contains_aggregate?(g)
          raise DB::Error.new("aggregate functions are not allowed in GROUP BY")
        end
      end
      nil
    end

    private def exec_implicit_aggregate(stmt : AST::Select, rows : Array(Row), schema : TableSchema, binder : ParamBinder) : QueryResult
      col_names = implicit_agg_col_names(stmt, schema)
      if having = stmt.having_expr
        unless truthy?(eval_with_group(having, rows, schema, binder))
          return QueryResult.new(col_names, [] of Row)
        end
      end
      result_row = if stmt.sel_cols.any? { |sc| contains_window?(sc.expr) }
        base_count = schema.cols.size
        logical_row = rows.first? || Array(Value).new(base_count, nil.as(Value))
        new_sel, aug_rows, new_schema = resolve_window_functions(stmt.sel_cols, [logical_row], schema, binder, [rows])
        syn_names = new_schema.cols[base_count..].map(&.name)
        syn_map = Hash(String, Value).new
        syn_names.each_with_index { |n, j| syn_map[n] = aug_rows[0][base_count + j]? || nil.as(Value) }
        new_sel.flat_map do |sc|
          if stars = starred_output_cols(sc.expr, schema)
            row = rows.first? || [] of Value
            stars.map { |_, idx| row_val_or_default(row, idx, schema) }
          else
            [eval_with_group(substitute_window_refs(sc.expr, syn_map), rows, schema, binder)]
          end
        end
      else
        stmt.sel_cols.flat_map { |sc| eval_group_sel_col(sc, rows, schema, binder) }
      end
      result_rows = [result_row]
      result_rows = apply_limit_values(result_rows, stmt.limit_expr, stmt.offset_expr, binder) if stmt.limit_expr || stmt.offset_expr
      QueryResult.new(col_names, result_rows)
    end

    private def implicit_agg_col_names(stmt : AST::Select, schema : TableSchema) : Array(String)
      stmt.sel_cols.flat_map do |sc|
        if stars = starred_output_cols(sc.expr, schema)
          stars.map { |c, _| sc.alias_name || display_col_name(c.name) }
        else
          [sel_col_name(sc)]
        end
      end
    end

    private def eval_group_sel_col(sc : AST::SelCol, group_rows : Array(Row), schema : TableSchema, binder : ParamBinder) : Array(Value)
      if stars = starred_output_cols(sc.expr, schema)
        row = group_rows.first? || [] of Value
        stars.map { |_, idx| row_val_or_default(row, idx, schema) }
      else
        [eval_with_group(sc.expr, group_rows, schema, binder)]
      end
    end

    private def contains_window?(expr : AST::Expr) : Bool
      enter_expr_depth
      begin
        contains_window_inner?(expr)
      ensure
        leave_expr_depth
      end
    end

    private def contains_window_inner?(expr : AST::Expr) : Bool
      case expr
      when AST::WindowExpr then true
      when AST::FnCall then expr.args.any? { |a| contains_window?(a) }
      when AST::BinOp then contains_window?(expr.left) || contains_window?(expr.right)
      when AST::BitNot then contains_window?(expr.expr)
      when AST::UnaryNot then contains_window?(expr.expr)
      when AST::CaseExpr
        (expr.operand ? contains_window?(expr.operand.not_nil!) : false) ||
          expr.whens.any? { |c, r| contains_window?(c) || contains_window?(r) } ||
          (expr.else_expr ? contains_window?(expr.else_expr.not_nil!) : false)
      when AST::IsNull then contains_window?(expr.expr)
      when AST::LikeExpr
        contains_window?(expr.expr) || contains_window?(expr.pattern) || (!expr.escape.nil? && contains_window?(expr.escape.not_nil!))
      when AST::InExpr then contains_window?(expr.expr) || expr.values.any? { |v| contains_window?(v) }
      else false
      end
    end

    private def aggregate_fn_call?(expr : AST::FnCall) : Bool
      case expr.fn
      when "COUNT", "SUM", "AVG" then true
      when "MAX", "MIN" then expr.args.size == 1
      else false
      end
    end

    private def contains_aggregate?(expr : AST::Expr) : Bool
      enter_expr_depth
      begin
        contains_aggregate_inner?(expr)
      ensure
        leave_expr_depth
      end
    end

    private def contains_aggregate_inner?(expr : AST::Expr) : Bool
      case expr
      when AST::FnCall
        aggregate_fn_call?(expr) ||
          expr.args.any? { |a| contains_aggregate?(a) }
      when AST::BinOp
        contains_aggregate?(expr.left) || contains_aggregate?(expr.right)
      when AST::CaseExpr
        (expr.operand ? contains_aggregate?(expr.operand.not_nil!) : false) ||
          expr.whens.any? { |c, r| contains_aggregate?(c) || contains_aggregate?(r) } ||
          (expr.else_expr ? contains_aggregate?(expr.else_expr.not_nil!) : false)
      when AST::BitNot
        contains_aggregate?(expr.expr)
      when AST::UnaryNot
        contains_aggregate?(expr.expr)
      when AST::IsNull
        contains_aggregate?(expr.expr)
      when AST::LikeExpr
        contains_aggregate?(expr.expr) || contains_aggregate?(expr.pattern) ||
          (!expr.escape.nil? && contains_aggregate?(expr.escape.not_nil!))
      when AST::InExpr
        contains_aggregate?(expr.expr) || expr.values.any? { |v| contains_aggregate?(v) }
      when AST::WindowExpr
        expr.fn_args.any? { |a| contains_aggregate?(a) }
      else
        false
      end
    end

    # SQLite GROUP BY / DISTINCT / window PARTITION treat NULLs as equal to
    # each other and 1 = 1.0, but never equal across storage classes
    # (TEXT '1' is distinct from INTEGER 1). Encoding via inspect violated
    # all three: 1 vs 1.0 split, and e.g. Nil vs a String with same inspect
    # could collide. This type-tagged canonical encoding avoids both.
    private def canonical_key(vals : Array(Value)) : String
      io = IO::Memory.new
      vals.each do |v|
        case v
        when Nil
          io.write_byte 0_u8
        when Bool
          io.write_byte 2_u8
          io.write_bytes(v ? 1_i64 : 0_i64, IO::ByteFormat::BigEndian)
        when Int64
          io.write_byte 2_u8
          io.write_bytes(v.as(Int64), IO::ByteFormat::BigEndian)
        when Float64
          f = v.as(Float64)
          if f.finite? && f == f.trunc && f >= -9223372036854775808.0 && f < 9223372036854775808.0
            # Integral REAL that fits Int64 groups with the integer; -0.0 -> 0.
            io.write_byte 2_u8
            io.write_bytes(f.to_i64, IO::ByteFormat::BigEndian)
          else
            # Normalize -0.0 to 0.0 so it groups with Int64 0 / 0.0.
            f = 0.0 if f == 0.0
            io.write_byte 3_u8
            io.write_bytes(f, IO::ByteFormat::BigEndian)
          end
        when String
          io.write_byte 4_u8
          io.write_bytes(v.bytesize.to_u64, IO::ByteFormat::BigEndian)
          io.write(v.to_slice)
        when Bytes
          io.write_byte 5_u8
          io.write_bytes(v.size.to_u64, IO::ByteFormat::BigEndian)
          io.write(v)
        else
          io.write_byte 6_u8
          s = v.to_s
          io.write_bytes(s.bytesize.to_u64, IO::ByteFormat::BigEndian)
          io.write(s.to_slice)
        end
      end
      io.to_s
    end

    private def exec_group_by(stmt : AST::Select, rows : Array(Row), schema : TableSchema, binder : ParamBinder) : QueryResult
      groups = Hash(String, Array(Row)).new
      rows.each do |row|
        key = canonical_key(stmt.group_by.map { |e| eval_expr(e, row, schema, binder) })
        (groups[key] ||= [] of Row) << row
      end

      col_names = expanded_col_names(stmt.sel_cols, schema)
      result_rows = [] of Row
      group_reps = [] of Array(Row)
      visible_groups = [] of Array(Row)
      groups.each do |_, group_rows|
        if having = stmt.having_expr
          next unless truthy?(eval_with_group(having, group_rows, schema, binder))
        end
        visible_groups << group_rows
      end

      if stmt.sel_cols.any? { |sc| contains_window?(sc.expr) }
        base_count = schema.cols.size
        logical_rows = visible_groups.map { |gr| gr.first? || Array(Value).new(base_count, nil.as(Value)) }
        new_sel, aug_rows, new_schema = resolve_window_functions(stmt.sel_cols, logical_rows, schema, binder, visible_groups)
        syn_names = new_schema.cols[base_count..].map(&.name)
        visible_groups.each_with_index do |group_rows, gi|
          syn_map = Hash(String, Value).new
          syn_names.each_with_index { |n, j| syn_map[n] = aug_rows[gi][base_count + j]? || nil.as(Value) }
          result_row = new_sel.flat_map { |sc|
            if stars = starred_output_cols(sc.expr, schema)
              row = group_rows.first? || [] of Value
              stars.map { |_, idx| row_val_or_default(row, idx, schema) }
            else
              [eval_with_group(substitute_window_refs(sc.expr, syn_map), group_rows, schema, binder)]
            end
          }
          result_rows << result_row
          group_reps << group_rows
        end
      else
        visible_groups.each do |group_rows|
          result_row = stmt.sel_cols.flat_map { |sc|
            if stars = starred_output_cols(sc.expr, schema)
              row = group_rows.first? || [] of Value
              stars.map { |_, idx| row_val_or_default(row, idx, schema) }
            else
              [eval_with_group(sc.expr, group_rows, schema, binder)]
            end
          }
          result_rows << result_row
          group_reps << group_rows
        end
      end

      unless stmt.order_by.empty?
        indices = sort_group_order(stmt, result_rows, group_reps, col_names, schema, binder)
        result_rows = indices.map { |i| result_rows[i] }
      end

      result_rows = dedup_rows(result_rows) if stmt.distinct

      result_rows = apply_limit(stmt, result_rows, binder) if stmt.limit_expr

      QueryResult.new(col_names, result_rows)
    end

    private def eval_with_group(expr : AST::Expr, group_rows : Array(Row), schema : TableSchema, binder : ParamBinder) : Value
      enter_expr_depth
      begin
        eval_with_group_inner(expr, group_rows, schema, binder)
      ensure
        leave_expr_depth
      end
    end

    private def eval_with_group_inner(expr : AST::Expr, group_rows : Array(Row), schema : TableSchema, binder : ParamBinder) : Value
      case expr
      when AST::FnCall
        if aggregate_fn_call?(expr)
          compute_aggregate(expr, group_rows, schema, binder)
        elsif expr.fn == "COALESCE" || expr.fn == "IFNULL"
          expr.args.each do |arg|
            v = eval_with_group(arg, group_rows, schema, binder)
            return v unless v.nil?
          end
          nil.as(Value)
        elsif expr.fn == "NULLIF" && expr.args.size >= 2
          a = eval_with_group(expr.args[0], group_rows, schema, binder)
          b = eval_with_group(expr.args[1], group_rows, schema, binder)
          compare_values(a, b) == 0 ? nil.as(Value) : a
        elsif expr.args.any? { |a| contains_aggregate?(a) }
          lit_args = Array(AST::Expr).new
          expr.args.each do |a|
            lit_args << AST::Lit.new(eval_with_group(a, group_rows, schema, binder))
          end
          eval_expr(AST::FnCall.new(expr.fn, lit_args, expr.cast_type), [] of Value, schema, binder)
        else
          eval_expr(expr, group_rows.first? || [] of Value, schema, binder)
        end
      when AST::BinOp
        if contains_aggregate?(expr.left) || contains_aggregate?(expr.right)
          lit_binop = AST::BinOp.new(expr.op,
            AST::Lit.new(eval_with_group(expr.left, group_rows, schema, binder)),
            AST::Lit.new(eval_with_group(expr.right, group_rows, schema, binder)))
          eval_binop(lit_binop, [] of Value, schema, binder)
        else
          eval_binop(expr, group_rows.first? || [] of Value, schema, binder)
        end
      when AST::BitNot
        v = eval_with_group(expr.expr, group_rows, schema, binder)
        v.nil? ? nil.as(Value) : (~sqlite_to_i64(v)).as(Value)
      when AST::UnaryNot
        v = eval_with_group(expr.expr, group_rows, schema, binder)
        v.nil? ? nil.as(Value) : (!truthy?(v) ? 1_i64 : 0_i64).as(Value)
      when AST::CaseExpr
        if op = expr.operand
          base = eval_with_group(op, group_rows, schema, binder)
          expr.whens.each do |cond, result|
            wv = eval_with_group(cond, group_rows, schema, binder)
            if !base.nil? && !wv.nil? && compare_values(base, wv) == 0
              return eval_with_group(result, group_rows, schema, binder)
            end
          end
        else
          expr.whens.each do |cond, result|
            if truthy?(eval_with_group(cond, group_rows, schema, binder))
              return eval_with_group(result, group_rows, schema, binder)
            end
          end
        end
        if e = expr.else_expr
          eval_with_group(e, group_rows, schema, binder)
        else
          nil.as(Value)
        end
      when AST::IsNull
        eval_is_null(AST::IsNull.new(AST::Lit.new(eval_with_group(expr.expr, group_rows, schema, binder)), expr.negated), [] of Value, schema, binder)
      when AST::LikeExpr
        lit_like = AST::LikeExpr.new(
          AST::Lit.new(eval_with_group(expr.expr, group_rows, schema, binder)),
          AST::Lit.new(eval_with_group(expr.pattern, group_rows, schema, binder)),
          expr.negated,
          expr.escape ? AST::Lit.new(eval_with_group(expr.escape.not_nil!, group_rows, schema, binder)).as(AST::Expr) : nil,
          expr.glob, expr.regexp)
        eval_expr(lit_like, [] of Value, schema, binder)
      when AST::InExpr
        lit_in = AST::InExpr.new(
          AST::Lit.new(eval_with_group(expr.expr, group_rows, schema, binder)),
          expr.values.map { |e| AST::Lit.new(eval_with_group(e, group_rows, schema, binder)).as(AST::Expr) },
          expr.subquery, expr.negated)
        eval_expr(lit_in, [] of Value, schema, binder)
      else
        row = group_rows.first? || [] of Value
        eval_expr(expr, row, schema, binder)
      end
    end

    private def compare_order_values(l : Value, r : Value, item : AST::OrderItem) : Int32
      if l.nil? || r.nil?
        return 0 if l.nil? && r.nil?
        if item.nulls_first?
          return l.nil? ? -1 : 1
        else
          return l.nil? ? 1 : -1
        end
      end
      cmp = compare_order_values_non_null(l, r)
      item.asc ? cmp : -cmp
    end

    private def compare_order_values_non_null(l : Value, r : Value) : Int32
      compare_values(l, r)
    end

    private def order_expr_ordinal(expr : AST::Expr) : Int32?
      return nil unless expr.is_a?(AST::Lit)
      v = expr.as(AST::Lit).val
      return nil unless v.is_a?(Int64)
      v.clamp(Int32::MIN.to_i64, Int32::MAX.to_i64).to_i32
    end

    private def order_output_width(stmt : AST::Select, col_names : Array(String)? = nil, schema : TableSchema? = nil) : Int32
      return col_names.size if col_names
      if schema
        return stmt.sel_cols.sum { |sc| output_col_count(sc, schema) }
      end
      stmt.sel_cols.size
    end

    private def output_offset(stmt : AST::Select, idx : Int32, schema : TableSchema) : Int32
      offset = 0
      stmt.sel_cols.each_with_index do |sc, i|
        break if i >= idx
        offset += output_col_count(sc, schema)
      end
      offset
    end

    private def output_col_count(sc : AST::SelCol, schema : TableSchema) : Int32
      if stars = starred_output_cols(sc.expr, schema)
        stars.size
      else
        1
      end
    end

    private def find_output_col_for_alias(stmt : AST::Select, name : String, schema : TableSchema) : Int32?
      stmt.sel_cols.each_with_index do |sc, i|
        if sc.alias_name == name
          return output_offset(stmt, i, schema)
        end
      end
      nil
    end

    private def effective_order_value(item : AST::OrderItem, stmt : AST::Select, projected : Row, src_row : Row, schema : TableSchema, binder : ParamBinder, col_names : Array(String)? = nil) : Value
      width = col_names ? col_names.size : order_output_width(stmt, nil, schema)
      if ord = order_expr_ordinal(item.expr)
        if ord < 1 || ord > width
          raise DB::Error.new("ORDER BY term out of range: #{ord}")
        end
        return projected[ord - 1]?
      end
      if (expr = item.expr).is_a?(AST::ColRef) && expr.tbl.nil? && (off = find_output_col_for_alias(stmt, expr.col, schema))
        return projected[off]?
      end
      eval_expr(item.expr, src_row, schema, binder)
    end

    private def compare_order_keys(a_keys : Array(Value), b_keys : Array(Value), order_by : Array(AST::OrderItem), a_orig : Int32, b_orig : Int32) : Int32
      order_by.each_with_index do |item, k|
        c = compare_order_values(a_keys[k], b_keys[k], item)
        return c if c != 0
      end
      a_orig <=> b_orig
    end

    private def stable_sort_indices(keys : Array(Array(Value)), order_by : Array(AST::OrderItem)) : Array(Int32)
      (0...keys.size).to_a.sort do |a, b|
        compare_order_keys(keys[a], keys[b], order_by, a, b)
      end
    end

    private def sort_rows_by_order(stmt : AST::Select, rows : Array(Row), schema : TableSchema, binder : ParamBinder) : Array(Row)
      return rows if stmt.order_by.empty?
      width = order_output_width(stmt, nil, schema)
      stmt.order_by.each do |item|
        if ord = order_expr_ordinal(item.expr)
          raise DB::Error.new("ORDER BY term out of range: #{ord}") if ord < 1 || ord > width
        end
      end
      keys = rows.map { |row| stmt.order_by.map { |item| order_key_for_source(item, stmt, row, schema, binder) } }
      stable_sort_indices(keys, stmt.order_by).map { |i| rows[i] }
    end

    private def order_key_for_source(item : AST::OrderItem, stmt : AST::Select, row : Row, schema : TableSchema, binder : ParamBinder) : Value
      if ord = order_expr_ordinal(item.expr)
        width = order_output_width(stmt, nil, schema)
        raise DB::Error.new("ORDER BY term out of range: #{ord}") if ord < 1 || ord > width
        sc_idx = output_index_to_sel_index(stmt, ord - 1, schema)
        if sc_idx
          sc = stmt.sel_cols[sc_idx]
          if stars = starred_output_cols(sc.expr, schema)
            offset = output_offset(stmt, sc_idx, schema)
            src_pos = (ord - 1) - offset
            if src_pos >= 0 && src_pos < stars.size
              return row_val_or_default(row, stars[src_pos][1], schema)
            end
          else
            return eval_expr(sc.expr, row, schema, binder)
          end
        end
        return eval_expr(item.expr, row, schema, binder)
      end
      if (expr = item.expr).is_a?(AST::ColRef) && expr.tbl.nil? && find_output_col_for_alias(stmt, expr.col, schema)
        if eq = stmt.sel_cols.index { |sc| sc.alias_name == expr.col }
          sc = stmt.sel_cols[eq]
          return eval_expr(sc.expr, row, schema, binder)
        end
      end
      eval_expr(item.expr, row, schema, binder)
    end

    private def output_index_to_sel_index(stmt : AST::Select, out_idx : Int32, schema : TableSchema) : Int32?
      offset = 0
      stmt.sel_cols.each_with_index do |sc, i|
        cnt = output_col_count(sc, schema)
        return i if out_idx >= offset && out_idx < offset + cnt
        offset += cnt
      end
      nil
    end

    private def sort_group_order(stmt : AST::Select, result_rows : Array(Row), group_reps : Array(Array(Row)), col_names : Array(String), schema : TableSchema, binder : ParamBinder) : Array(Int32)
      keys = result_rows.map_with_index do |proj, i|
        stmt.order_by.map do |item|
          eff_group_order_value(item, stmt, proj, group_reps[i], schema, binder, col_names)
        end
      end
      stable_sort_indices(keys, stmt.order_by)
    end

    private def schema_index_for_col_ref(schema : TableSchema, expr : AST::ColRef) : Int32?
      if tbl = expr.tbl
        exact = schema.cols.index { |c| c.name == "#{tbl}.#{expr.col}" }
        return exact if exact
        return schema.col_index(expr.col) if tbl == schema.name && schema.cols.none? { |c| c.name.includes?('.') }
        return nil
      end
      schema.col_index(expr.col)
    end

    private def output_index_for_col_ref(stmt : AST::Select, schema : TableSchema, col_names : Array(String), expr : AST::ColRef) : Int32?
      if expr.tbl.nil? && (off = find_output_col_for_alias(stmt, expr.col, schema))
        return off
      end
      target = schema_index_for_col_ref(schema, expr)
      return nil if target.nil?
      offset = 0
      stmt.sel_cols.each do |sc|
        if stars = starred_output_cols(sc.expr, schema)
          pos = stars.index { |_, idx| idx == target }
          return offset + pos.not_nil! if pos
        elsif se = sc.expr.as?(AST::ColRef)
          sidx = schema_index_for_col_ref(schema, se)
          return offset if sidx == target
        elsif expr.tbl.nil? && sc.alias_name == expr.col
          return offset
        end
        offset += output_col_count(sc, schema)
      end
      nil
    end

    private def eff_group_order_value(item : AST::OrderItem, stmt : AST::Select, projected : Row, group_rows : Array(Row), schema : TableSchema, binder : ParamBinder, col_names : Array(String)) : Value
      if ord = order_expr_ordinal(item.expr)
        raise DB::Error.new("ORDER BY term out of range: #{ord}") if ord < 1 || ord > col_names.size
        return projected[ord - 1]?
      end
      if (expr = item.expr).is_a?(AST::ColRef)
        if off = output_index_for_col_ref(stmt, schema, col_names, expr)
          return projected[off]?
        end
        if tbl = expr.tbl
          qidx = col_names.index("#{tbl}.#{expr.col}")
          return projected[qidx]? if qidx
        end
        idx = col_names.index(expr.col) || col_names.index { |n| n.ends_with?(".#{expr.col}") }
        return projected[idx]? if idx
      end
      if group_rows.empty?
        eval_expr(item.expr, [] of Value, schema, binder)
      else
        eval_with_group(item.expr, group_rows, schema, binder)
      end
    end

    private def order_distinct_projected(stmt : AST::Select, col_names : Array(String), proj_rows : Array(Row), src_rows : Array(Row), schema : TableSchema, binder : ParamBinder) : Array(Row)
      seen = Set(String).new
      uniq_proj = [] of Row
      uniq_src = [] of Row
      proj_rows.each_with_index do |pr, i|
        fp = canonical_key(pr)
        next unless seen.add?(fp)
        uniq_proj << pr
        uniq_src << src_rows[i]
      end
      return uniq_proj if stmt.order_by.empty?
      order_projected(stmt, col_names, uniq_proj, binder, uniq_src, schema)
    end

    private def order_projected(stmt : AST::Select, col_names : Array(String), rows : Array(Row), binder : ParamBinder, src_rows : Array(Row)? = nil, schema : TableSchema? = nil) : Array(Row)
      return rows if stmt.order_by.empty?
      if src_rows && schema
        width = col_names.size
        stmt.order_by.each do |item|
          if ord = order_expr_ordinal(item.expr)
            raise DB::Error.new("ORDER BY term out of range: #{ord}") if ord < 1 || ord > width
          end
        end
        if src_rows.size == rows.size
          indices = (0...rows.size).to_a.map { |i| i }
          keys = indices.map do |i|
            stmt.order_by.map { |item| effective_order_value(item, stmt, rows[i], src_rows[i], schema, binder, col_names) }
          end
          return stable_sort_indices(keys, stmt.order_by).map { |i| rows[i] }
        end
      end
      if col_names.empty?
        return rows
      end
      indices = (0...rows.size).to_a
      keys = indices.map do |i|
        stmt.order_by.map do |item|
          projected_order_key(item, stmt, rows[i], col_names, schema)
        end
      end
      stable_sort_indices(keys, stmt.order_by).map { |i| rows[i] }
    end

    private def projected_order_key(item : AST::OrderItem, stmt : AST::Select, row : Row, col_names : Array(String), schema : TableSchema? = nil) : Value
      if ord = order_expr_ordinal(item.expr)
        raise DB::Error.new("ORDER BY term out of range: #{ord}") if ord < 1 || ord > col_names.size
        return row[ord - 1]?
      end
      if (expr = item.expr).is_a?(AST::ColRef)
        if expr.tbl.nil?
          if idx = stmt.sel_cols.index { |sc| sc.alias_name == expr.col }
            sc = stmt.sel_cols[idx]
            col_name = sel_col_name(sc)
            if ci = col_names.index(col_name)
              return row[ci]?
            end
          end
        end
        if schema && (off = output_index_for_col_ref(stmt, schema, col_names, expr))
          return row[off]?
        end
        if tbl = expr.tbl
          qidx = col_names.index("#{tbl}.#{expr.col}")
          return row[qidx]? if qidx
          matches = (0...col_names.size).select { |i| col_names[i] == expr.col || col_names[i].ends_with?(".#{expr.col}") }
          return row[matches.first]? if matches.size == 1
          return nil.as(Value)
        end
        idx = col_names.index(expr.col) || col_names.index { |n| n.ends_with?(".#{expr.col}") }
        return row[idx]? if idx
        return nil.as(Value)
      end
      nil.as(Value)
    end

    private def apply_limit(stmt : AST::Select, rows : Array(Row), binder : ParamBinder) : Array(Row)
      return rows unless stmt.limit_expr
      lim, off = limit_offset(stmt, binder)
      start = off >= rows.size ? rows.size : off.to_i
      count = lim < 0 ? rows.size - start : Math.min(lim, (rows.size - start).to_i64).to_i
      rows[start, count]
    end

    private def dedup_rows(rows : Array(Row)) : Array(Row)
      seen = Set(String).new
      rows.select do |row|
        fp = canonical_key(row)
        seen.add?(fp)  # returns nil (falsy) if already present
      end
    end

    # ── Window function evaluation ────────────────────────────────────────────

    private def resolve_window_functions(
      sel_cols : Array(AST::SelCol),
      rows : Array(Row),
      schema : TableSchema,
      binder : ParamBinder,
      group_context : Array(Array(Row))? = nil
    ) : Tuple(Array(AST::SelCol), Array(Row), TableSchema)
      return {sel_cols, rows, schema} unless sel_cols.any? { |sc| contains_window?(sc.expr) }
      new_cols = schema.cols.dup
      aug_rows = rows.map(&.dup)
      win_idx = schema.cols.size
      # Collect every WindowExpr occurrence (nested included), dedup by identity within this call
      found = [] of AST::WindowExpr
      sel_cols.each do |sc|
        collect_window_exprs(sc.expr, found)
      end
      # Map object_id -> synthetic col name
      syn_map = Hash(UInt64, String).new
      found.each do |w|
        next if syn_map.has_key?(w.object_id.to_u64)
        values = compute_window_values(w, rows, schema, binder, group_context)
        syn = "_win_#{win_idx}"
        win_idx += 1
        syn_map[w.object_id.to_u64] = syn
        new_cols << ColSchema.new(syn, "ANY", false)
        aug_rows.each_with_index { |row, j| row << values[j] }
      end
      new_sel_cols = sel_cols.map do |sc|
        rewritten = rewrite_window_exprs(sc.expr, syn_map)
        AST::SelCol.new(rewritten, sc.alias_name)
      end
      pk_names = schema.pk_col_names
      new_schema = TableSchema.new(schema.name, new_cols, pk_names)
      {new_sel_cols, aug_rows, new_schema}
    end

    private def collect_window_exprs(expr : AST::Expr, acc : Array(AST::WindowExpr)) : Nil
      enter_expr_depth
      begin
        collect_window_exprs_inner(expr, acc)
      ensure
        leave_expr_depth
      end
    end

    private def collect_window_exprs_inner(expr : AST::Expr, acc : Array(AST::WindowExpr)) : Nil
      case expr
      when AST::WindowExpr
        acc << expr unless acc.any? { |w| w.object_id == expr.object_id }
        expr.fn_args.each { |a| collect_window_exprs(a, acc) }
        expr.partition_by.each { |a| collect_window_exprs(a, acc) }
        expr.order_by.each { |oi| collect_window_exprs(oi.expr, acc) }
      when AST::FnCall then expr.args.each { |a| collect_window_exprs(a, acc) }
      when AST::BinOp
        collect_window_exprs(expr.left, acc); collect_window_exprs(expr.right, acc)
      when AST::BitNot then collect_window_exprs(expr.expr, acc)
      when AST::UnaryNot then collect_window_exprs(expr.expr, acc)
      when AST::CaseExpr
        collect_window_exprs(expr.operand.not_nil!, acc) if expr.operand
        expr.whens.each { |c, r| collect_window_exprs(c, acc); collect_window_exprs(r, acc) }
        collect_window_exprs(expr.else_expr.not_nil!, acc) if expr.else_expr
      when AST::IsNull then collect_window_exprs(expr.expr, acc)
      when AST::LikeExpr
        collect_window_exprs(expr.expr, acc); collect_window_exprs(expr.pattern, acc)
        collect_window_exprs(expr.escape.not_nil!, acc) if expr.escape
      when AST::InExpr
        collect_window_exprs(expr.expr, acc); expr.values.each { |v| collect_window_exprs(v, acc) }
      end
    end

    private def rewrite_window_exprs(expr : AST::Expr, syn_map : Hash(UInt64, String)) : AST::Expr
      enter_expr_depth
      begin
        rewrite_window_exprs_inner(expr, syn_map)
      ensure
        leave_expr_depth
      end
    end

    private def rewrite_window_exprs_inner(expr : AST::Expr, syn_map : Hash(UInt64, String)) : AST::Expr
      case expr
      when AST::WindowExpr
        AST::ColRef.new(nil, syn_map[expr.object_id.to_u64])
      when AST::FnCall
        AST::FnCall.new(expr.fn, expr.args.map { |a| rewrite_window_exprs(a, syn_map) }, expr.cast_type)
      when AST::BinOp
        AST::BinOp.new(expr.op, rewrite_window_exprs(expr.left, syn_map), rewrite_window_exprs(expr.right, syn_map))
      when AST::BitNot then AST::BitNot.new(rewrite_window_exprs(expr.expr, syn_map))
      when AST::UnaryNot then AST::UnaryNot.new(rewrite_window_exprs(expr.expr, syn_map))
      when AST::CaseExpr
        AST::CaseExpr.new(
          expr.operand ? rewrite_window_exprs(expr.operand.not_nil!, syn_map).as(AST::Expr) : nil,
          expr.whens.map { |c, r| {rewrite_window_exprs(c, syn_map), rewrite_window_exprs(r, syn_map)}.as(Tuple(AST::Expr, AST::Expr)) },
          expr.else_expr ? rewrite_window_exprs(expr.else_expr.not_nil!, syn_map).as(AST::Expr) : nil)
      when AST::IsNull then AST::IsNull.new(rewrite_window_exprs(expr.expr, syn_map), expr.negated)
      when AST::LikeExpr
        AST::LikeExpr.new(rewrite_window_exprs(expr.expr, syn_map), rewrite_window_exprs(expr.pattern, syn_map), expr.negated,
          expr.escape ? rewrite_window_exprs(expr.escape.not_nil!, syn_map).as(AST::Expr) : nil, expr.glob, expr.regexp)
      when AST::InExpr
        AST::InExpr.new(rewrite_window_exprs(expr.expr, syn_map), expr.values.map { |v| rewrite_window_exprs(v, syn_map) }, expr.subquery, expr.negated)
      else expr
      end
    end

    private def eval_window_expr(expr : AST::Expr, rows : Array(Row), schema : TableSchema, binder : ParamBinder, idx : Int32, group_context : Array(Array(Row))?) : Value
      if gc = group_context
        eval_with_group(expr, gc[idx], schema, binder)
      else
        eval_expr(expr, rows[idx], schema, binder)
      end
    end

    private def substitute_window_refs(expr : AST::Expr, vals : Hash(String, Value)) : AST::Expr
      enter_expr_depth
      begin
        substitute_window_refs_inner(expr, vals)
      ensure
        leave_expr_depth
      end
    end

    private def substitute_window_refs_inner(expr : AST::Expr, vals : Hash(String, Value)) : AST::Expr
      case expr
      when AST::ColRef
        if expr.tbl.nil?
          if v = vals[expr.col]?
            return AST::Lit.new(v)
          end
        end
        expr
      when AST::FnCall
        AST::FnCall.new(expr.fn, expr.args.map { |a| substitute_window_refs(a, vals).as(AST::Expr) }, expr.cast_type)
      when AST::BinOp
        AST::BinOp.new(expr.op, substitute_window_refs(expr.left, vals), substitute_window_refs(expr.right, vals))
      when AST::BitNot then AST::BitNot.new(substitute_window_refs(expr.expr, vals))
      when AST::UnaryNot then AST::UnaryNot.new(substitute_window_refs(expr.expr, vals))
      when AST::CaseExpr
        AST::CaseExpr.new(
          expr.operand ? substitute_window_refs(expr.operand.not_nil!, vals).as(AST::Expr) : nil,
          expr.whens.map { |c, r| {substitute_window_refs(c, vals), substitute_window_refs(r, vals)}.as(Tuple(AST::Expr, AST::Expr)) },
          expr.else_expr ? substitute_window_refs(expr.else_expr.not_nil!, vals).as(AST::Expr) : nil)
      when AST::IsNull then AST::IsNull.new(substitute_window_refs(expr.expr, vals), expr.negated)
      when AST::LikeExpr
        AST::LikeExpr.new(substitute_window_refs(expr.expr, vals), substitute_window_refs(expr.pattern, vals), expr.negated,
          expr.escape ? substitute_window_refs(expr.escape.not_nil!, vals).as(AST::Expr) : nil, expr.glob, expr.regexp)
      when AST::InExpr
        AST::InExpr.new(substitute_window_refs(expr.expr, vals), expr.values.map { |v| substitute_window_refs(v, vals).as(AST::Expr) }, expr.subquery, expr.negated)
      else expr
      end
    end

    private def compute_window_frame_aggregate(fn : String, args : Array(AST::Expr), sorted : Array(Int32), lo : Int32, hi : Int32, rows : Array(Row), schema : TableSchema, binder : ParamBinder, group_context : Array(Array(Row))) : Value
      arg = args.first?
      case fn
      when "COUNT"
        if arg.nil? || arg.is_a?(AST::Star)
          (hi - lo + 1).to_i64.as(Value)
        else
          count = 0_i64
          (lo..hi).each do |k|
            count += 1 unless eval_window_expr(arg, rows, schema, binder, sorted[k], group_context).nil?
          end
          count.as(Value)
        end
      when "SUM"
        acc = SumAccumulator.new
        (lo..hi).each { |k| acc.add(arg ? eval_window_expr(arg, rows, schema, binder, sorted[k], group_context) : nil.as(Value)) }
        acc.result
      when "AVG"
        acc = AvgAccumulator.new
        (lo..hi).each { |k| acc.add(arg ? eval_window_expr(arg, rows, schema, binder, sorted[k], group_context) : nil.as(Value)) }
        acc.result
      when "MIN", "MAX"
        best : Value = nil
        if arg
          (lo..hi).each do |k|
            v = eval_window_expr(arg, rows, schema, binder, sorted[k], group_context)
            next if v.nil?
            if best.nil? || (fn == "MAX" ? compare_values(best, v) < 0 : compare_values(best, v) > 0)
              best = v
            end
          end
        end
        best
      else
        nil.as(Value)
      end
    end

    private def compute_window_values(
      w : AST::WindowExpr,
      rows : Array(Row),
      schema : TableSchema,
      binder : ParamBinder,
      group_context : Array(Array(Row))? = nil
    ) : Array(Value)
      validate_fn_arity!(AST::FnCall.new(w.fn, w.fn_args))
      n = rows.size
      result = Array(Value).new(n, nil.as(Value))
      return result if n == 0

      # Build partition key string per row
      partition_groups = Hash(String, Array(Int32)).new
      rows.each_with_index do |_, i|
        key = canonical_key(w.partition_by.map { |pb| eval_window_expr(pb, rows, schema, binder, i, group_context) })
        (partition_groups[key] ||= [] of Int32) << i
      end

      partition_groups.each do |_, indices|
        sorted = if w.order_by.present?
          win_keys = {} of Int32 => Array(Value)
          indices.each do |idx|
            win_keys[idx] = w.order_by.map { |item| eval_window_expr(item.expr, rows, schema, binder, idx, group_context) }
          end
          indices.sort { |a, b| compare_order_keys(win_keys[a], win_keys[b], w.order_by, a, b) }
        else
          indices.dup
        end

        # Determine frame: use explicit frame, or default based on presence of ORDER BY
        has_order = w.order_by.present?
        frame = w.frame

        # Per-row peer groups in sorted order: rows sharing every ORDER BY key.
        win_key_lists = if w.order_by.present?
          sorted.map { |idx| w.order_by.map { |item| eval_window_expr(item.expr, rows, schema, binder, idx, group_context) } }
        else
          Array(Array(Value)).new(sorted.size) { [] of Value }
        end
        peer_starts = Array(Int32).new(sorted.size, 0)
        peer_ends = Array(Int32).new(sorted.size, 0)
        group_idx = Array(Int32).new(sorted.size, 0)
        grp = 0
        i = 0
        while i < sorted.size
          j = i + 1
          while j < sorted.size && window_keys_equal?(win_key_lists[j], win_key_lists[i])
            j += 1
          end
          (i...j).each do |k|
            peer_starts[k] = i
            peer_ends[k] = j
            group_idx[k] = grp
          end
          grp += 1
          i = j
        end

        # RANGE offsets need the single ORDER BY key as a number, sign-flipped
        # for DESC so values increase along the sort direction.
        range_asc = w.order_by.empty? || w.order_by[0].asc
        range_svals = Array(Float64?).new(sorted.size, nil)
        if w.order_by.size == 1
          sorted.each_with_index do |_idx, pos|
            v = win_key_lists[pos][0]?
            f = case v
                when Int64   then v.to_f64
                when Float64 then v
                when Bool    then v ? 1.0 : 0.0
                else              nil
                end
            range_svals[pos] = f.nil? ? nil : (range_asc ? f.not_nil! : -f.not_nil!)
          end
        end

        effective_frame = frame || if has_order
          AST::WindowFrame.new(AST::WindowFrame::Mode::Range,
            AST::WindowFrameBound.new(AST::WindowBoundType::UnboundedPreceding),
            AST::WindowFrameBound.new(AST::WindowBoundType::CurrentRow))
        else
          AST::WindowFrame.new(AST::WindowFrame::Mode::Rows,
            AST::WindowFrameBound.new(AST::WindowBoundType::UnboundedPreceding),
            AST::WindowFrameBound.new(AST::WindowBoundType::UnboundedFollowing))
        end

        case w.fn
        when "ROW_NUMBER"
          sorted.each_with_index { |idx, pos| result[idx] = (pos + 1).to_i64.as(Value) }

        when "RANK"
          last_key = nil
          last_rank = 0
          sorted.each_with_index do |idx, pos|
            cur_key = w.order_by.map { |item| eval_window_expr(item.expr, rows, schema, binder, idx, group_context) }
            if last_key.nil? || !window_keys_equal?(cur_key, last_key.not_nil!)
              last_rank = pos + 1
              last_key = cur_key
            end
            result[idx] = last_rank.to_i64.as(Value)
          end

        when "DENSE_RANK"
          last_key = nil
          dense = 0
          sorted.each do |idx|
            cur_key = w.order_by.map { |item| eval_window_expr(item.expr, rows, schema, binder, idx, group_context) }
            if last_key.nil? || !window_keys_equal?(cur_key, last_key.not_nil!)
              dense += 1
              last_key = cur_key
            end
            result[idx] = dense.to_i64.as(Value)
          end

        when "LAG", "LEAD"
          sorted.each_with_index do |idx, pos|
            offset_val = w.fn_args.size >= 2 ? eval_window_expr(w.fn_args[1], rows, schema, binder, idx, group_context) : 1_i64
            src_pos = -1
            unless offset_val.nil?
              off = to_i64(offset_val)
              delta = if w.fn == "LEAD"
                off
              else
                off == Int64::MIN ? Int64::MAX : -off
              end
              unless delta > sorted.size || delta < -sorted.size
                src64 = pos.to_i64 + delta
                src_pos = src64.to_i32 if src64 >= 0 && src64 < sorted.size
              end
            end
            if src_pos >= 0
              src_idx = sorted[src_pos]
              val = w.fn_args.first? ? eval_window_expr(w.fn_args[0], rows, schema, binder, src_idx, group_context) : nil.as(Value)
              result[idx] = val
            else
              default_val = w.fn_args.size >= 3 ? eval_window_expr(w.fn_args[2], rows, schema, binder, idx, group_context) : nil.as(Value)
              result[idx] = default_val
            end
          end

        when "FIRST_VALUE"
          sorted.each_with_index do |idx, pos|
            fr = window_frame_range(effective_frame, pos, sorted.size, peer_starts, peer_ends, group_idx, range_svals, grp)
            result[idx] = if fr
              w.fn_args.first? ? eval_window_expr(w.fn_args[0], rows, schema, binder, sorted[fr[0]], group_context) : nil.as(Value)
            else
              nil.as(Value)
            end
          end

        when "LAST_VALUE"
          sorted.each_with_index do |idx, pos|
            fr = window_frame_range(effective_frame, pos, sorted.size, peer_starts, peer_ends, group_idx, range_svals, grp)
            result[idx] = if fr
              w.fn_args.first? ? eval_window_expr(w.fn_args[0], rows, schema, binder, sorted[fr[1]], group_context) : nil.as(Value)
            else
              nil.as(Value)
            end
          end

        when "SUM", "AVG", "COUNT", "MIN", "MAX"
          # M-28: linear running accumulation when the frame's start is
          # unbounded preceding and the end is monotone non-decreasing
          # (covers RANGE/ROWS UNBOUNDED PRECEDING .. CURRENT ROW, GROUPS
          # ..CURRENT ROW, and UNBOUNDED PRECEDING..UNBOUNDED FOLLOWING).
          # COUNT(*) is O(1) per row in that case.
          if group_context.nil? && running_window_fast?(effective_frame)
            run = WindowRun.new(w.fn, w.fn_args, rows, sorted, schema, binder, self)
            sorted.each_with_index do |idx, pos|
              fr = window_frame_range(effective_frame, pos, sorted.size, peer_starts, peer_ends, group_idx, range_svals, grp)
              result[idx] = run.step(fr, pos)
            end
          else
            sorted.each_with_index do |idx, pos|
              fr = window_frame_range(effective_frame, pos, sorted.size, peer_starts, peer_ends, group_idx, range_svals, grp)
              if fr.nil?
                result[idx] = w.fn == "COUNT" ? 0_i64.as(Value) : nil.as(Value)
                next
              end
              if gc = group_context
                result[idx] = compute_window_frame_aggregate(w.fn, w.fn_args, sorted, fr[0], fr[1], rows, schema, binder, gc)
              else
                frame_rows = (fr[0]..fr[1]).map { |k| rows[sorted[k]] }
                result[idx] = compute_aggregate(AST::FnCall.new(w.fn, w.fn_args), frame_rows, schema, binder)
              end
            end
          end

        when "NTILE"
          arg_idx = sorted.first
          arg_val = w.fn_args.first? ? eval_window_expr(w.fn_args[0], rows, schema, binder, arg_idx, group_context) : 1_i64
          raise DB::Error.new("argument of ntile must be a positive integer") if arg_val.nil?
          buckets64 = to_i64(arg_val)
          raise DB::Error.new("argument of ntile must be a positive integer") if buckets64 <= 0
          size = sorted.size
          buckets = buckets64 > size.to_i64 ? size : buckets64.to_i32
          base = size // buckets
          rem = size % buckets
          sorted.each_with_index do |idx, pos|
            bucket = if pos < rem * (base + 1)
              pos // (base + 1) + 1
            else
              rem + (pos - rem * (base + 1)) // base + 1
            end
            result[idx] = bucket.to_i64.as(Value)
          end

        else
          raise DB::Error.new("unsupported window function: #{w.fn}")
        end
      end

      result
    end

    # Returns inclusive [start, end] positions in sorted order, or nil if empty.
    # M-28: frame starts at UNBOUNDED PRECEDING and ends at a non-
    # decreasing bound, so an incremental accumulator is exact.
    private def running_window_fast?(frame : AST::WindowFrame) : Bool
      return false unless frame.start_bound.bound_type.unbounded_preceding?
      case frame.end_bound.bound_type
      when AST::WindowBoundType::UnboundedFollowing, AST::WindowBoundType::CurrentRow then true
      else false
      end
    end

    # Incremental window aggregate over sorted positions. Start is always
    # 0 (UNBOUNDED PRECEDING); end only moves forward, so each source row
    # is fed to the accumulator at most once across the partition.
    private class WindowRun
      @fed : Int32
      @sum_acc : SumAccumulator
      @avg_acc : AvgAccumulator
      @count : Int64
      @best : Value
      @has_best : Bool

      def initialize(@fn : String, @args : Array(AST::Expr), @rows : Array(Row), @sorted : Array(Int32), @schema : TableSchema, @binder : ParamBinder, @db : Database)
        @fed = -1
        @sum_acc = SumAccumulator.new
        @avg_acc = AvgAccumulator.new
        @count = 0_i64
        @best = nil.as(Value)
        @has_best = false
      end

      def step(fr : Tuple(Int32, Int32)?, pos : Int32) : Value
        f = fr
        if f.nil?
          return @fn == "COUNT" ? 0_i64.as(Value) : nil.as(Value)
        end
        lo, hi = f
        return @fn == "COUNT" ? 0_i64.as(Value) : nil.as(Value) if lo > hi
        # Fast path only ever sees lo == 0; if that ever changes, rebuild.
        if lo != 0
          return rebuild(lo, hi)
        end
        if hi > @fed
          (Math.max(@fed + 1, 0)..hi).each do |k|
            row = @rows[@sorted[k]]
            feed(row)
          end
          @fed = hi
        end
        result_value
      end

      private def feed(row : Row) : Nil
        arg = @args[0]?
        return if !arg.nil? && arg.is_a?(AST::Star) && @fn != "COUNT"
        case @fn
        when "COUNT"
          if arg.nil? || arg.is_a?(AST::Star)
            @count += 1
          else
            @count += 1 unless @db.eval_expr_pub(arg, row, @schema, @binder).nil?
          end
        when "SUM"
          @sum_acc.add(arg ? @db.eval_expr_pub(arg, row, @schema, @binder) : nil.as(Value)) if arg
        when "AVG"
          @avg_acc.add(arg ? @db.eval_expr_pub(arg, row, @schema, @binder) : nil.as(Value)) if arg
        when "MIN", "MAX"
          if arg
            v = @db.eval_expr_pub(arg, row, @schema, @binder)
            unless v.nil?
              if !@has_best || (@fn == "MAX" ? Database.compare_window_values(@best, v) < 0 : Database.compare_window_values(@best, v) > 0)
                @best = v
                @has_best = true
              end
            end
          end
        end
        nil
      end

      private def result_value : Value
        case @fn
        when "COUNT" then @count.as(Value)
        when "SUM"   then @sum_acc.result
        when "AVG"   then @avg_acc.result
        when "MIN", "MAX" then @has_best ? @best : nil.as(Value)
        else nil.as(Value)
        end
      end

      private def rebuild(lo : Int32, hi : Int32) : Value
        rows = (lo..hi).map { |k| @rows[@sorted[k]] }
        Database.compute_window_aggregate_fallback(@fn, @args, rows, @schema, @binder)
      end
    end

    # compare_values is pure in its arguments; the nested WindowRun class
    # reaches it through this class-method shim.  A dedicated comparison
    # instance avoids touching any real pager state.
    @@window_cmp_db : Database? = nil
    @@window_cmp_mutex = Mutex.new(:reentrant)

    private def self.window_cmp_db : Database
      if db = @@window_cmp_db
        return db
      end
      @@window_cmp_mutex.synchronize do
        @@window_cmp_db ||= new(Storage::Pager.new(nil))
      end
    end

    def self.compare_window_values(l : Value, r : Value) : Int32
      window_cmp_db.compare_values_pub(l, r)
    end

    def self.compute_window_aggregate_fallback(fn : String, args : Array(AST::Expr), rows : Array(Row), schema : TableSchema, binder : ParamBinder) : Value
      window_cmp_db.compute_aggregate_pub(AST::FnCall.new(fn, args), rows, schema, binder)
    end

    def compare_values_pub(l : Value, r : Value) : Int32
      compare_values(l, r)
    end

    def compute_aggregate_pub(fn : AST::FnCall, rows : Array(Row), schema : TableSchema, binder : ParamBinder) : Value
      compute_aggregate(fn, rows, schema, binder)
    end

    def eval_expr_pub(expr : AST::Expr, row : Row, schema : TableSchema?, binder : ParamBinder) : Value
      eval_expr(expr, row, schema, binder)
    end

    private def window_frame_range(
      frame : AST::WindowFrame,
      pos : Int32,
      size : Int32,
      peer_starts : Array(Int32),
      peer_ends : Array(Int32),
      group_idx : Array(Int32),
      range_svals : Array(Float64?),
      num_groups : Int32
    ) : Tuple(Int32, Int32)?
      return nil if size == 0
      case frame.mode
      when AST::WindowFrame::Mode::Rows
        lo = window_bound_to_row(frame.start_bound, pos, :start, size)
        hi = window_bound_to_row(frame.end_bound, pos, :end, size)
        lo = 0 if lo < 0
        hi = size - 1 if hi > size - 1
        return nil if lo > hi || lo > size - 1 || hi < 0
        {lo, hi}
      when AST::WindowFrame::Mode::Groups
        cur = group_idx[pos]
        lo_g = window_bound_to_group(frame.start_bound, cur, :start, num_groups)
        hi_g = window_bound_to_group(frame.end_bound, cur, :end, num_groups)
        lo_g = 0 if lo_g < 0
        hi_g = num_groups - 1 if hi_g > num_groups - 1
        return nil if lo_g > hi_g || lo_g > num_groups - 1 || hi_g < 0
        lo_pos = (0...size).find { |k| group_idx[k] == lo_g } || size
        hi_pos = -1
        (size - 1).downto(0) do |k|
          if group_idx[k] == hi_g
            hi_pos = k
            break
          end
        end
        return nil if lo_pos >= size || hi_pos < 0 || lo_pos > hi_pos
        {lo_pos, hi_pos}
      else
        lo = window_bound_to_range(frame.start_bound, pos, :start, size, peer_starts, peer_ends, range_svals)
        hi = window_bound_to_range(frame.end_bound, pos, :end, size, peer_starts, peer_ends, range_svals)
        return nil if lo.nil? || hi.nil?
        lo = lo.not_nil!
        hi = hi.not_nil!
        lo = 0 if lo < 0
        hi = size - 1 if hi > size - 1
        return nil if lo > hi || lo > size - 1 || hi < 0
        {lo, hi}
      end
    end

    private def window_bound_to_row(bound : AST::WindowFrameBound, pos : Int32, side : Symbol, size : Int32) : Int32
      case bound.bound_type
      when AST::WindowBoundType::UnboundedPreceding then side == :start ? 0 : -1
      when AST::WindowBoundType::UnboundedFollowing then side == :start ? size : size - 1
      when AST::WindowBoundType::CurrentRow then pos
      when AST::WindowBoundType::Preceding then window_bound_offset(pos, bound, -1)
      else window_bound_offset(pos, bound, 1)
      end
    end

    private def window_bound_to_group(bound : AST::WindowFrameBound, cur : Int32, side : Symbol, num_groups : Int32) : Int32
      case bound.bound_type
      when AST::WindowBoundType::UnboundedPreceding then side == :start ? 0 : -1
      when AST::WindowBoundType::UnboundedFollowing then side == :start ? num_groups : num_groups - 1
      when AST::WindowBoundType::CurrentRow then cur
      when AST::WindowBoundType::Preceding then window_bound_offset(cur, bound, -1)
      else window_bound_offset(cur, bound, 1)
      end
    end

    private def window_bound_offset(base : Int32, bound : AST::WindowFrameBound, sign : Int64) : Int32
      off = self.class.float_to_i64(bound.offset)
      (base.to_i64 + sign * off).clamp(Int32::MIN.to_i64, Int32::MAX.to_i64).to_i32
    end

    private def window_bound_to_range(
      bound : AST::WindowFrameBound,
      pos : Int32,
      side : Symbol,
      size : Int32,
      peer_starts : Array(Int32),
      peer_ends : Array(Int32),
      svals : Array(Float64?)
    ) : Int32?
      case bound.bound_type
      when AST::WindowBoundType::UnboundedPreceding
        return side == :start ? 0 : -1
      when AST::WindowBoundType::UnboundedFollowing
        return side == :start ? size : size - 1
      when AST::WindowBoundType::CurrentRow
        return side == :start ? peer_starts[pos] : peer_ends[pos] - 1
      end
      cur = svals[pos]?
      if cur.nil?
        return side == :start ? peer_starts[pos] : peer_ends[pos] - 1
      end
      target = bound.bound_type.preceding? ? cur - bound.offset : cur + bound.offset
      if side == :start
        idx = size
        size.times do |k|
          v = svals[k]
          next if v.nil?
          if v >= target
            idx = k
            break
          end
        end
        if idx == size && !svals.empty? && svals[size - 1].nil?
          idx = (0...size).find { |k| svals[k].nil? } || size
        end
        idx
      else
        idx = -1
        (size - 1).downto(0) do |k|
          v = svals[k]
          next if v.nil?
          if v <= target
            idx = k
            break
          end
        end
        if idx < 0 && !svals.empty? && svals[0].nil?
          first_non_nil = (0...size).find { |k| !svals[k].nil? } || size
          idx = first_non_nil - 1
        end
        idx
      end
    end

    private def window_keys_equal?(a : Array(Value), b : Array(Value)) : Bool
      return false if a.size != b.size
      a.each_with_index { |v, i| return false if compare_values(v, b[i]) != 0 }
      true
    end

    private def display_col_name(name : String) : String
      dot = name.index('.')
      dot ? name[(dot + 1)..] : name
    end

    private def starred_output_cols(expr : AST::Expr, schema : TableSchema, max_cols : Int32? = nil) : Array(Tuple(ColSchema, Int32))?
      available = max_cols ? schema.cols[0, max_cols] : schema.cols
      case expr
      when AST::Star
        available.map_with_index { |c, i| {c, i} }
      when AST::QualifiedStar
        prefix = "#{expr.tbl}."
        indexed = available.each_with_index.select { |c, _| c.name.starts_with?(prefix) }.to_a
        if indexed.empty? && schema.name == expr.tbl && available.none? { |c| c.name.includes?('.') }
          available.map_with_index { |c, i| {c, i} }
        elsif indexed.empty?
          raise DB::Error.new("no such table: #{expr.tbl}")
        else
          indexed
        end
      else
        nil
      end
    end

    private def expanded_col_names(sel_cols : Array(AST::SelCol), schema : TableSchema, max_cols : Int32? = nil) : Array(String)
      sel_cols.flat_map do |sc|
        if stars = starred_output_cols(sc.expr, schema, max_cols)
          stars.map { |c, _| sc.alias_name || display_col_name(c.name) }
        else
          [sel_col_name(sc)]
        end
      end
    end

    private def project_cols(
      sel_cols : Array(AST::SelCol),
      rows : Array(Row),
      schema : TableSchema,
      binder : ParamBinder
    ) : {Array(String), Array(Row)}
      base_col_count = schema.cols.size
      col_names = expanded_col_names(sel_cols, schema)
      sel_cols, rows, schema = resolve_window_functions(sel_cols, rows, schema, binder) if sel_cols.any? { |sc| contains_window?(sc.expr) }
      result_rows = rows.map do |row|
        sel_cols.flat_map do |sc|
          if stars = starred_output_cols(sc.expr, schema, base_col_count)
            stars.map { |_, idx| row_val_or_default(row, idx, schema) }
          else
            [eval_expr(sc.expr, row, schema, binder)]
          end
        end
      end
      {col_names, result_rows}
    end

    private def col_ref_index(col_ref : AST::ColRef, schema : TableSchema) : Int32
      if tbl = col_ref.tbl
        qualified = "#{tbl}.#{col_ref.col}"
        if idx = schema.cols.index { |c| c.name == qualified }
          return idx
        end
        if tbl == schema.name && schema.cols.none? { |c| c.name.includes?('.') }
          return schema.col_index(col_ref.col)
        end
        raise DB::Error.new("no such column: #{qualified}")
      end
      schema.col_index(col_ref.col)
    end

    private def sel_col_name(sc : AST::SelCol) : String
      sc.alias_name || expr_to_col_name(sc.expr)
    end

    private def expr_to_col_name(expr : AST::Expr) : String
      enter_expr_depth
      begin
        expr_to_col_name_inner(expr)
      ensure
        leave_expr_depth
      end
    end

    private def expr_to_col_name_inner(expr : AST::Expr) : String
      case expr
      when AST::ColRef        then expr.col
      when AST::QualifiedStar then "#{expr.tbl}.*"
      when AST::FnCall       then "#{expr.fn}(#{expr.args.map { |a| expr_to_col_name(a) }.join(",")})"
      when AST::WindowExpr   then "#{expr.fn}()"
      when AST::Star        then "*"
      when AST::Lit         then expr.val.inspect
      else                        "?"
      end
    end

    private def eval_expr(expr : AST::Expr, row : Row, schema : TableSchema?, binder : ParamBinder, excluded_row : Row? = nil) : Value
      enter_expr_depth
      begin
        eval_expr_inner(expr, row, schema, binder, excluded_row)
      ensure
        leave_expr_depth
      end
    end

    private def eval_expr_inner(expr : AST::Expr, row : Row, schema : TableSchema?, binder : ParamBinder, excluded_row : Row? = nil) : Value
      case expr
      when AST::Lit    then expr.val
      when AST::Param  then binder.get(expr.idx)
      when AST::ColRef then eval_col_ref(expr, row, schema, excluded_row)
      when AST::BinOp  then eval_binop(expr, row, schema, binder, excluded_row)
      when AST::BitNot
        v = eval_expr(expr.expr, row, schema, binder, excluded_row)
        v.nil? ? nil.as(Value) : (~sqlite_to_i64(v)).as(Value)
      when AST::UnaryNot
        v = eval_expr(expr.expr, row, schema, binder, excluded_row)
        v.nil? ? nil.as(Value) : (!truthy?(v) ? 1_i64 : 0_i64).as(Value)
      when AST::CaseExpr
        if op = expr.operand
          base = eval_expr(op, row, schema, binder, excluded_row)
          expr.whens.each do |cond, result|
            wv = eval_expr(cond, row, schema, binder, excluded_row)
            if !base.nil? && !wv.nil? && compare_values(base, wv) == 0
              return eval_expr(result, row, schema, binder, excluded_row)
            end
          end
        else
          expr.whens.each do |cond, result|
            if truthy?(eval_expr(cond, row, schema, binder, excluded_row))
              return eval_expr(result, row, schema, binder, excluded_row)
            end
          end
        end
        if e = expr.else_expr
          eval_expr(e, row, schema, binder, excluded_row)
        else
          nil.as(Value)
        end
      when AST::IsNull then eval_is_null(expr, row, schema, binder, excluded_row)
      when AST::FnCall then eval_fn_call(expr, row, schema, binder, excluded_row)
      when AST::Star   then nil
      when AST::InExpr
        val = eval_expr(expr.expr, row, schema, binder, excluded_row)
        # Q-05: for a constant IN list (all members are literals), build a
        # hash set keyed by join_hash_key (which mirrors compare_values:
        # Int64/Float64/Bool unify, TEXT/BLOB rank distinctly, NULL never
        # matches) instead of a linear scan per outer row -- a 100k-member
        # list over a large table was quadratic. Non-constant members
        # (params, column refs, subqueries) keep the per-row eval +
        # linear-scan path below, since their values can vary per row.
        if !expr.subquery && expr.values.size > 16 && expr.values.all? { |e| e.is_a?(AST::Lit) }
          # The set is cached on the InExpr node itself (built once, at
          # first evaluation) so repeat evaluations over rows build
          # neither a fresh set nor perform a linear scan.
          set = expr.const_set
          unless set
            set = Set(String).new
            has_null_member = false
            expr.values.each do |e|
              m = e.as(AST::Lit).val
              if m.nil?
                has_null_member = true
              else
                mk = join_hash_key([m])
                set << mk if mk
              end
            end
            expr.const_set = set
            expr.const_set_has_null = has_null_member
          end
          has_null = val.nil? || expr.const_set_has_null
          key = val.nil? ? nil : join_hash_key([val])
          found = !key.nil? && set.includes?(key)
          return nil.as(Value) if !found && has_null
          return (expr.negated ? !found : found).as(Value)
        end
        members = if sq = expr.subquery
          result = exec_subquery(sq, binder)
          if result.is_a?(QueryResult)
            if !result.col_names.empty? && result.col_names.size != 1 && (result.rows.first? ? result.rows.first.not_nil!.size != 1 : result.col_names.size != 1)
              raise DB::Error.new("sub-select returns #{result.col_names.size} columns - expected 1")
            end
            # Also check actual row width when col_names unreliable
            if (fr = result.rows.first?) && fr.size != 1
              raise DB::Error.new("sub-select returns #{fr.size} columns - expected 1")
            end
            result.rows.map(&.first?)
          else
            [] of Value
          end
        else
          expr.values.map { |e| eval_expr(e, row, schema, binder, excluded_row) }
        end
        return expr.negated.as(Value) if members.empty?
        found = !val.nil? && members.any? { |m| !m.nil? && compare_values(val, m) == 0 }
        has_null = val.nil? || members.any?(Nil)
        return nil.as(Value) if !found && has_null
        (expr.negated ? !found : found).as(Value)
      when AST::LikeExpr
        val = eval_expr(expr.expr, row, schema, binder, excluded_row)
        pat = eval_expr(expr.pattern, row, schema, binder, excluded_row)
        esc = expr.escape ? eval_expr(expr.escape.not_nil!, row, schema, binder, excluded_row) : nil.as(Value)
        eval_like_result(val, pat, esc, expr.escape.nil? ? nil : true, expr.glob, expr.negated, expr.regexp)
      when AST::Subquery
        result = exec_subquery(expr.stmt, binder)
        if result.is_a?(QueryResult)
          width = result.rows.first? ? result.rows.first.not_nil!.size : result.col_names.size
          if width > 1
            raise DB::Error.new("sub-select returns #{width} columns - expected 1")
          end
          # `|| nil` here turned a genuine false first-column value into
          # NULL (#60); only a missing row or column yields NULL.
          if first_row = result.rows.first?
            first_row.first?
          else
            nil.as(Value)
          end
        else
          nil
        end
      else
        raise DB::Error.new("unsupported expr: #{expr.class}")
      end
    end

    # Returns the value for column at idx in row.
    # When idx >= row.size (pre-migration row: column added via ALTER TABLE ADD COLUMN
    # after the row was stored), applies the column's DEFAULT expression if one is set.
    # This matches SQLite semantics: NOT NULL DEFAULT x columns return x for old rows.
    private def row_val_or_default(row : Row, idx : Int32, schema : TableSchema) : Value
      val = row[idx]?
      # Return genuine value (including genuine NULL for nullable columns)
      return val unless val.nil? && idx >= row.size
      # Pre-migration row: column was added after this row was stored.
      col = schema.cols[idx]? || return nil
      default_ast = col.default_ast || return nil
      eval_expr(default_ast, [] of Value, nil, EMPTY_BINDER)
    end

    private def eval_col_ref(expr : AST::ColRef, row : Row, schema : TableSchema?, excluded_row : Row? = nil) : Value
      # excluded.col — reference the incoming insert row (for ON CONFLICT DO UPDATE SET)
      if (expr.tbl.try(&.downcase) == "excluded") && excluded_row && schema
        idx = schema.col_index(expr.col)
        return excluded_row[idx]?
      end

      case expr.col.upcase
      when "CURRENT_TIMESTAMP"
        return Time.utc.to_s("%F %H:%M:%S").as(Value)
      when "CURRENT_DATE"
        return Time.utc.to_s("%F").as(Value)
      when "CURRENT_TIME"
        return Time.utc.to_s("%H:%M:%S").as(Value)
      end
      if expr.quoted && (schema.nil? || schema.cols.empty?)
        return expr.col.as(Value)
      end
      s = schema || raise DB::Error.new("column reference requires a FROM clause")
      # Table-qualified reference (e.g. a.id) — for join schemas where cols are named "a.id"
      if tbl = expr.tbl
        qualified = "#{tbl}.#{expr.col}"
        if idx = s.cols.index { |c| c.name == qualified }
          return row_val_or_default(row, idx, s)
        end
        if tbl == s.name && s.cols.none? { |c| c.name.includes?('.') }
          idx = s.col_index(expr.col)
          return row_val_or_default(row, idx, s)
        end
        raise DB::Error.new("no such column: #{qualified}")
      end
      idx = s.col_index(expr.col)
      # Safe access: rows stored before ALTER TABLE ADD COLUMN have fewer elements.
      # NOT NULL DEFAULT columns return their default value (SQLite semantics).
      row_val_or_default(row, idx, s)
    end

    private def eval_insert_value(expr : AST::Expr, row : Row, schema : TableSchema?, binder : ParamBinder) : Value
      eval_expr(expr, row, schema, binder)
    rescue ex : DB::Error
      if expr.is_a?(AST::ColRef) && expr.quoted && ex.message.try(&.starts_with?("no such column"))
        expr.col.as(Value)
      else
        raise ex
      end
    end

    private def eval_binop(expr : AST::BinOp, row : Row, schema : TableSchema?, binder : ParamBinder, excluded_row : Row? = nil) : Value
      case expr.op
      when AST::BinOp::Op::And
        l = eval_expr(expr.left, row, schema, binder, excluded_row)
        if l.nil?
          r = eval_expr(expr.right, row, schema, binder, excluded_row)
          return 0_i64.as(Value) if !r.nil? && !truthy?(r)
          return nil.as(Value)
        end
        return 0_i64.as(Value) unless truthy?(l)
        r = eval_expr(expr.right, row, schema, binder, excluded_row)
        return nil.as(Value) if r.nil?
        (truthy?(r) ? 1_i64 : 0_i64).as(Value)
      when AST::BinOp::Op::Or
        l = eval_expr(expr.left, row, schema, binder, excluded_row)
        if l.nil?
          r = eval_expr(expr.right, row, schema, binder, excluded_row)
          return (truthy?(r) ? 1_i64 : 0_i64).as(Value) if !r.nil? && truthy?(r)
          return nil.as(Value)
        end
        return 1_i64.as(Value) if truthy?(l)
        r = eval_expr(expr.right, row, schema, binder, excluded_row)
        return nil.as(Value) if r.nil?
        (truthy?(r) ? 1_i64 : 0_i64).as(Value)
      when AST::BinOp::Op::Concat
        l = eval_expr(expr.left, row, schema, binder, excluded_row)
        r = eval_expr(expr.right, row, schema, binder, excluded_row)
        return nil.as(Value) if l.nil? || r.nil?
        (value_text(l) + value_text(r)).as(Value)
      when AST::BinOp::Op::Add, AST::BinOp::Op::Sub, AST::BinOp::Op::Mul, AST::BinOp::Op::Div, AST::BinOp::Op::Mod, AST::BinOp::Op::BitAnd, AST::BinOp::Op::BitOr, AST::BinOp::Op::Shl, AST::BinOp::Op::Shr
        l = eval_expr(expr.left, row, schema, binder, excluded_row)
        r = eval_expr(expr.right, row, schema, binder, excluded_row)
        return nil.as(Value) if l.nil? || r.nil?
        eval_arithmetic(expr.op, l, r)
      else
        l = eval_expr(expr.left, row, schema, binder, excluded_row)
        r = eval_expr(expr.right, row, schema, binder, excluded_row)
        cmp_result(expr.op, l, r)
      end
    end

    def self.float_to_i64(f : Float64, nan_value : Int64 = 0_i64) : Int64
      return nan_value if f.nan?
      return Int64::MAX if f >= 9223372036854775808.0
      return Int64::MIN if f < -9223372036854775808.0
      f.to_i64
    end

    def self.text_to_i64(s : String) : Int64
      prefix = numeric_prefix(s)
      return 0_i64 unless prefix
      if prefix.includes?('.') || prefix.includes?('e') || prefix.includes?('E')
        f = prefix.to_f64?
        return f ? float_to_i64(f) : 0_i64
      end
      if i = prefix.to_i64?
        i
      elsif f = prefix.to_f64?
        float_to_i64(f)
      else
        0_i64
      end
    end

    private def value_text(v : Value) : String
      v.is_a?(Bytes) ? String.new(v) : v.to_s
    end

    # SQLite bitwise coercion: cast to integer (REAL truncated toward zero,
    # TEXT parsed as integer prefix else 0). NULL handled by callers.
    private def sqlite_to_i64(v : Value) : Int64
      case v
      when Int64   then v
      when Float64 then self.class.float_to_i64(v)
      when Bool    then v ? 1_i64 : 0_i64
      when String  then self.class.text_to_i64(v)
      when Bytes   then self.class.text_to_i64(self.class.bytes_to_text(v))
      else              0_i64
      end
    end

    private def eval_bitwise(op : AST::BinOp::Op, l : Value, r : Value) : Value
      li = sqlite_to_i64(l)
      ri = sqlite_to_i64(r)
      case op
      when AST::BinOp::Op::BitAnd then (li & ri).as(Value)
      when AST::BinOp::Op::BitOr  then (li | ri).as(Value)
      when AST::BinOp::Op::Shl
        # SQLite: shift count <0 or >=64 yields 0
        (ri < 0 || ri >= 64) ? 0_i64.as(Value) : (li << ri.to_i).as(Value)
      when AST::BinOp::Op::Shr
        # SQLite: count <0 treated as 0, >=64 sign-fills (arithmetic shift)
        if ri < 0
          li.as(Value)
        elsif ri >= 64
          (li < 0 ? -1_i64 : 0_i64).as(Value)
        else
          (li >> ri.to_i).as(Value)
        end
      else nil.as(Value)
      end
    end

    # Magnitude of `a` as UInt64: plain `a.abs` overflows for Int64::MIN,
    # so compute via `-(a + 1)` which stays in range for every negative.
    private def int_magnitude(a : Int64) : UInt64
      a >= 0 ? a.to_u64 : ((-(a + 1)).to_u64 + 1_u64)
    end

    # Re-apply the truncating sign to a magnitude. For uint == 0 return 0;
    # otherwise negate via (uint-1) so the Int64::MIN magnitude (2^63)
    # survives to_i64 without overflow. Callers guarantee the result fits
    # Int64, except Int64::MIN / -1 whose quotient magnitude 2^63 with a
    # positive sign overflows to_i64, matching the old `//` behavior.
    private def signed_magnitude(uint : UInt64, negative : Bool) : Int64
      return uint.to_i64 unless negative
      return 0_i64 if uint == 0_u64
      (0_i64 &- (uint - 1).to_i64) &- 1_i64
    end

    # Exact integer quotient/remainder truncated toward zero (SQLite
    # semantics), computed on UInt64 magnitudes so values above 2^53 keep
    # full precision (the old float-based Mod lost low bits).
    private def trunc_divmod(li : Int64, ri : Int64) : Tuple(Int64, Int64)
      au = int_magnitude(li)
      bu = int_magnitude(ri)
      q = signed_magnitude(au // bu, (li < 0) != (ri < 0))
      rem = signed_magnitude(au % bu, li < 0)
      {q, rem}
    end

    # SQLite arithmetic operand coercion for + - * / %: NULL is handled by
    # callers; numbers pass through; Bool casts to 1/0; TEXT/BLOB cast via
    # the leading numeric token (see sqlite_numeric_value), so 'abc' -> 0,
    # '12x' -> 12, '1.5' -> 1.5, X'31' ('1') -> 1. This replaces the old
    # whole-string parse that turned such operands into NULL.
    private def arithmetic_operand(v : Value) : Value
      case v
      when Int64, Float64 then v
      when Bool           then (v ? 1_i64 : 0_i64).as(Value)
      when String         then self.class.sqlite_numeric_value(v)
      when Bytes          then self.class.sqlite_numeric_value(self.class.bytes_to_text(v))
      else                     0_i64.as(Value)
      end
    end

    private def eval_arithmetic(op : AST::BinOp::Op, l : Value, r : Value) : Value
      if op.bit_and? || op.bit_or? || op.shl? || op.shr?
        return eval_bitwise(op, l, r)
      end
      l = arithmetic_operand(l)
      r = arithmetic_operand(r)
      if l.is_a?(Int64) && r.is_a?(Int64)
        li = l.as(Int64)
        ri = r.as(Int64)
        begin
          case op
          when AST::BinOp::Op::Add then (li + ri).as(Value)
          when AST::BinOp::Op::Sub then (li - ri).as(Value)
          when AST::BinOp::Op::Mul then (li * ri).as(Value)
          when AST::BinOp::Op::Div
            return nil.as(Value) if ri == 0_i64
            trunc_divmod(li, ri)[0].as(Value)
          when AST::BinOp::Op::Mod
            return nil.as(Value) if ri == 0_i64
            trunc_divmod(li, ri)[1].as(Value)
          else nil.as(Value)
          end
        rescue OverflowError
          lf = li.to_f64
          rf = ri.to_f64
          case op
          when AST::BinOp::Op::Add then (lf + rf).as(Value)
          when AST::BinOp::Op::Sub then (lf - rf).as(Value)
          when AST::BinOp::Op::Mul then (lf * rf).as(Value)
          when AST::BinOp::Op::Div
            return nil.as(Value) if rf == 0.0
            (lf / rf).as(Value)
          when AST::BinOp::Op::Mod
            return nil.as(Value) if rf == 0.0
            (lf - (lf / rf).trunc * rf).as(Value)
          else nil.as(Value)
          end
        end
      else
        lf = self.class.sqlite_numeric_to_f64(l)
        rf = self.class.sqlite_numeric_to_f64(r)
        case op
        when AST::BinOp::Op::Add then (lf + rf).as(Value)
        when AST::BinOp::Op::Sub then (lf - rf).as(Value)
        when AST::BinOp::Op::Mul then (lf * rf).as(Value)
        when AST::BinOp::Op::Div
          return nil.as(Value) if rf == 0.0
          (lf / rf).as(Value)
        when AST::BinOp::Op::Mod
          return nil.as(Value) if rf == 0.0
          (lf - (lf / rf).trunc * rf).as(Value)
        else nil.as(Value)
        end
      end
    end

    private def cmp_result(op : AST::BinOp::Op, l : Value, r : Value) : Value
      return nil.as(Value) if l.nil? || r.nil?
      cmp = compare_values(l, r)
      result = case op
      when AST::BinOp::Op::Eq then cmp == 0
      when AST::BinOp::Op::Ne then cmp != 0
      when AST::BinOp::Op::Lt then cmp < 0
      when AST::BinOp::Op::Gt then cmp > 0
      when AST::BinOp::Op::Le then cmp <= 0
      when AST::BinOp::Op::Ge then cmp >= 0
      else false
      end
      result.as(Value)
    end

    private def eval_is_null(expr : AST::IsNull, row : Row, schema : TableSchema?, binder : ParamBinder, excluded_row : Row? = nil) : Value
      val = eval_expr(expr.expr, row, schema, binder, excluded_row)
      (expr.negated ? !val.nil? : val.nil?).as(Value)
    end

    # Bound on compiled LIKE pattern cache entries. SQL literals repeat a
    # handful of patterns; clearing wholesale at the cap keeps a stream of
    # distinct bound-parameter patterns from growing it without bound while
    # still avoiding a fresh Regex compile on every row for common patterns.
    LIKE_PATTERN_CACHE_MAX = 128

    # SQL LIKE matching. % matches any sequence; _ matches any single character.
    # Case-insensitive for ASCII letters (matches SQLite behaviour).
    # Q-08: match-time regex errors (e.g. a PCRE2 match-limit failure
    # under a -Duse_pcre2 build) must surface as DB::Error like the
    # compile-time errors above, not escape as a raw Regex::Error that
    # kills the caller's process. The default Mica engine is
    # linear-time and does not raise here in practice; this is the
    # fail-closed belt for other engines. Crystal exposes no knob to
    # configure the PCRE2 match limit, so wrapping is all that is
    # available without a custom match implementation.
    private def like_match(str : String, pattern : String, escape : Char? = nil) : Bool
      begin
        like_regex(pattern, escape).matches?(str)
      rescue ex : DB::Error
        raise ex
      rescue ex
        raise DB::Error.new("LIKE match failed for pattern #{pattern.inspect}: #{ex.message}")
      end
    end

    # SQLite REGEXP: x REGEXP y is regexp(y, x), i.e. the right operand is
    # the PCRE pattern and the left is the string. NULL on either side is
    # NULL. An invalid pattern is an error, mirroring SQLite's regexp()
    # raising "Error evaluating function regexp:" on a bad pattern.
    private def regexp_match(str : String, pattern : String) : Bool
      begin
        regexp_regex(pattern).matches?(str)
      rescue ex : DB::Error
        raise ex
      rescue ex
        raise DB::Error.new("REGEXP match failed for pattern #{pattern.inspect}: #{ex.message}")
      end
    end

    private def regexp_regex(pattern : String) : Regex
      if cached = @regexp_pattern_cache[pattern]?
        return cached
      end
      @regexp_pattern_cache.clear if @regexp_pattern_cache.size >= LIKE_PATTERN_CACHE_MAX
      begin
        re = Regex.new(pattern)
      rescue ex : Regex::Error
        raise DB::Error.new("invalid REGEXP pattern #{pattern.inspect}: #{ex.message}")
      rescue ex : ArgumentError
        raise DB::Error.new("invalid REGEXP pattern #{pattern.inspect}: #{ex.message}")
      end
      @regexp_pattern_cache[pattern] = re
      re
    end

    # Shared NULL/negation handling for LIKE/GLOB/REGEXP. SQLite returns NULL when
    # value, pattern, or ESCAPE expression is NULL. ESCAPE is only evaluated
    # for LIKE; GLOB and REGEXP have no ESCAPE syntax in SQLite.
    private def eval_like_result(val : Value, pat : Value, esc : Value, has_escape : Bool?, glob : Bool, negated : Bool, regexp : Bool = false) : Value
      return nil.as(Value) if val.nil? || pat.nil? || (has_escape && esc.nil?)
      blob_operand = val.is_a?(Bytes) || pat.is_a?(Bytes)
      matched = if regexp
                  regexp_match(value_text(val), value_text(pat))
                elsif blob_operand
                  false
                elsif glob
                  glob_match(value_text(val), value_text(pat))
                else
                  escape_char = nil.as(Char?)
                  if has_escape
                    esc_str = value_text(esc)
                    unless esc_str.size == 1
                      raise DB::Error.new("ESCAPE expression must be a single character")
                    end
                    escape_char = esc_str[0]
                  end
                  like_match(value_text(val), value_text(pat), escape_char)
                end
      result = negated ? !matched : matched
      (regexp ? (result ? 1_i64 : 0_i64) : result).as(Value)
    end

    private def like_regex(pattern : String, escape : Char? = nil) : Regex
      key = {pattern, escape}
      if cached = @like_pattern_cache[key]?
        return cached
      end
      @like_pattern_cache.clear if @like_pattern_cache.size >= LIKE_PATTERN_CACHE_MAX
      begin
        # Build a regex from the LIKE pattern. With an ESCAPE char, that char
        # before %, _, or itself escapes it literally; before any other char
        # SQLite drops the escape char and treats the next char literally
        # (which for non-special chars is the same literal, and for the
        # escape char itself is just that char). A trailing escape char with
        # no following char matches a literal escape char.
        re_src = String::Builder.new
        re_src << "(?is)"
        re_src << "\\A"
        chars = pattern.chars
        i = 0
        while i < chars.size
          c = chars[i]
          if !escape.nil? && c == escape
            nxt = chars[i + 1]?
            if nxt.nil?
              re_src << Regex.escape(c.to_s)
            else
              re_src << Regex.escape(nxt.to_s)
            end
            i += 2
            next
          end
          case c
          when '%' then re_src << ".*"
          when '_' then re_src << "."
          else          re_src << Regex.escape(c.to_s)
          end
          i += 1
        end
        re_src << "\\z"
        re = Regex.new(re_src.to_s, Regex::CompileOptions::IGNORE_CASE)
      rescue ex : DB::Error
        raise ex
      rescue ex : Regex::Error
        raise DB::Error.new("invalid LIKE pattern #{pattern.inspect}: #{ex.message}")
      rescue ex : ArgumentError
        raise DB::Error.new("invalid LIKE pattern #{pattern.inspect}: #{ex.message}")
      end
      @like_pattern_cache[key] = re
      re
    end

    # Q-03: bounds on GLOB inputs. The pre-fix matcher was an O(n*m) DP
    # re-tokenizing the pattern per row, so a 20k-char string against a
    # 20k-token pattern cost ~0.6s and scaled quadratically under the
    # global mutex. The caps keep every match cheap and fail loudly
    # (DB::Error, like LIKE's ESCAPE / REGEXP's invalid-pattern errors)
    # instead of silently returning a wrong no-match for absurd inputs.
    # 10_000 chars is far beyond any legitimate GLOB pattern (filename-
    # style patterns are tens of chars), and 1_000_000 chars of subject
    # text still allows matching against very large TEXT values while
    # bounding the worst-case work per row: with the linear matcher
    # below the class-free path is O(n+m), and the class DP fallback is
    # O(n*m) <= 10^10 only in the theoretical corner of a max-length
    # subject against a max-length all-class pattern -- in practice
    # class patterns that large are themselves pathological. Patterns
    # are also capped by the compiled-token cache (128 entries, cleared
    # wholesale at the cap, same policy as LIKE/REGEXP above).
    GLOB_MAX_PATTERN_CHARS = 10_000
    GLOB_MAX_STRING_CHARS  = 1_000_000
    GLOB_PATTERN_CACHE_MAX = 128

    # One tokenized GLOB pattern: `*` (asterisk), `?` (any), a literal
    # char, or a character class (chars + negated). Consecutive `*`s are
    # collapsed at tokenize time (they are semantically one `*`).
    # `has_class` is false when no token is a character class, which
    # selects the linear two-pointer matcher in glob_match.
    private record GlobPattern, tokens : Array(GlobToken), has_class : Bool

    private record GlobToken, asterisk : Bool, any : Bool, char : Char?,
      chars : Array(Char)?, negated : Bool

    # SQLite GLOB matching (Unix glob): case-sensitive, * matches any
    # sequence, ? matches any single character, [set] matches one character
    # from the set (ranges a-z, leading ^ negates). A ] immediately after [
    # or [^ is a literal member. No escaping inside classes except [] sequences
    # above; an unterminated [ is treated as a literal [.
    #
    # Patterns without character classes use the classic linear
    # two-pointer wildcard matcher (greedy * with one level of
    # backtracking to the most recent *): O(n+m) worst case, no
    # exponential blowup. Patterns containing a [...] class keep an
    # iterative DP over (string position, pattern token index), but now
    # over cached tokens and with both inputs capped above, so its cost
    # is bounded. (The old DP also iterated ti ascending while the
    # asterisk recurrence reads cur[ti + 1], which made patterns like
    # '*a' / 'a*c' wrongly fail to match; the two-pointer matcher and
    # the descending DP below both fix that, matching SQLite.)
    private def glob_match(str : String, pattern : String) : Bool
      if pattern.size > GLOB_MAX_PATTERN_CHARS
        raise DB::Error.new("GLOB pattern too long (#{pattern.size} characters, maximum is #{GLOB_MAX_PATTERN_CHARS})")
      end
      if str.size > GLOB_MAX_STRING_CHARS
        raise DB::Error.new("GLOB string too long (#{str.size} characters, maximum is #{GLOB_MAX_STRING_CHARS})")
      end
      compiled = glob_pattern(pattern)
      s = str.chars
      tokens = compiled.tokens
      if compiled.has_class
        glob_match_dp(s, tokens)
      else
        glob_match_linear(s, tokens)
      end
    end

    # Tokenize `pattern`, caching the result per pattern string with the
    # same bounded (128, clear-wholesale) policy as the LIKE/REGEXP
    # caches above, so a per-row GLOB over a large table compiles once.
    private def glob_pattern(pattern : String) : GlobPattern
      if cached = @glob_pattern_cache[pattern]?
        return cached
      end
      @glob_pattern_cache.clear if @glob_pattern_cache.size >= GLOB_PATTERN_CACHE_MAX
      compiled = compile_glob_pattern(pattern)
      @glob_pattern_cache[pattern] = compiled
      compiled
    end

    private def compile_glob_pattern(pattern : String) : GlobPattern
      chars = pattern.chars
      tokens = Array(GlobToken).new
      has_class = false
      i = 0
      while i < chars.size
        c = chars[i]
        case c
        when '*'
          # Collapse a run of *s into one token (equivalent semantics).
          unless tokens[-1]?.try(&.asterisk)
            tokens << GlobToken.new(asterisk: true, any: false, char: nil, chars: nil, negated: false)
          end
          i += 1
        when '?'
          tokens << GlobToken.new(asterisk: false, any: true, char: nil, chars: nil, negated: false)
          i += 1
        when '['
          parsed = parse_glob_class(chars, i)
          if parsed
            members, negated, next_i = parsed
            tokens << GlobToken.new(asterisk: false, any: false, char: nil, chars: members, negated: negated)
            has_class = true
            i = next_i
          else
            # Unterminated [ is a literal [ (SQLite semantics).
            tokens << GlobToken.new(asterisk: false, any: false, char: '[', chars: nil, negated: false)
            i += 1
          end
        else
          tokens << GlobToken.new(asterisk: false, any: false, char: c, chars: nil, negated: false)
          i += 1
        end
      end
      GlobPattern.new(tokens: tokens, has_class: has_class)
    end

    # Linear two-pointer matcher for patterns without character classes
    # (tokens are only *, ?, or literals). `star`/`star_si` remember the
    # most recent * and how much of the string it has absorbed; on a
    # mismatch the * absorbs one more character and matching resumes
    # just after it. Each backtrack advances star_si, so the loop is
    # O(n + m) overall. Verified equivalent to the DP matcher (and to
    # SQLite) over all *, ?, literal patterns up to length 6 against
    # all strings up to length 7 over a 2-char alphabet.
    private def glob_match_linear(s : Array(Char), tokens : Array(GlobToken)) : Bool
      n = s.size
      m = tokens.size
      si = 0
      ti = 0
      star = -1
      star_si = 0
      while si < n
        if ti < m && tokens[ti].asterisk
          star = ti
          star_si = si
          ti += 1
        elsif ti < m && glob_token_matches?(tokens[ti], s[si])
          si += 1
          ti += 1
        elsif star >= 0
          ti = star + 1
          star_si += 1
          si = star_si
        else
          return false
        end
      end
      while ti < m && tokens[ti].asterisk
        ti += 1
      end
      ti == m
    end

    private def glob_token_matches?(tok : GlobToken, c : Char) : Bool
      return true if tok.any
      if members = tok.chars
        glob_class_matches?(members, tok.negated, c)
      else
        tok.char == c
      end
    end

    # DP fallback for patterns containing a character class. Rows are
    # built over ti DESCENDING because the asterisk recurrence reads
    # cur[ti + 1] (same string position, next token); ascending order
    # read a stale value from the previous row and dropped matches.
    private def glob_match_dp(s : Array(Char), tokens : Array(GlobToken)) : Bool
      n = s.size
      m = tokens.size
      # dp[si][ti] built backwards; prev/cur rows over ti.
      prev = Array(Bool).new(m + 1, false)
      cur = Array(Bool).new(m + 1, false)
      prev[m] = true
      (m - 1).downto(0) do |ti|
        prev[ti] = tokens[ti].asterisk && prev[ti + 1]
      end
      (n - 1).downto(0) do |si|
        cur[m] = false
        (m - 1).downto(0) do |ti|
          tok = tokens[ti]
          if tok.asterisk
            cur[ti] = cur[ti + 1] || prev[ti]
          elsif tok.any
            cur[ti] = prev[ti + 1]
          elsif !tok.chars.nil?
            cur[ti] = glob_class_matches?(tok.chars.not_nil!, tok.negated, s[si]) && prev[ti + 1]
          else
            cur[ti] = s[si] == tok.char && prev[ti + 1]
          end
        end
        prev, cur = cur, prev
      end
      prev[0]
    end

    # Returns {members, negated, index_after_closing_bracket} or nil if the
    # class is unterminated. Members keep '-' as written; range expansion
    # happens at match time in glob_class_matches?.
    private def parse_glob_class(chars : Array(Char), start : Int32) : {Array(Char), Bool, Int32}?
      i = start + 1
      negated = false
      if i < chars.size && chars[i] == '^'
        negated = true
        i += 1
      end
      members = [] of Char
      # A ] as the first member (after optional ^) is literal, per SQLite.
      if i < chars.size && chars[i] == ']'
        members << ']'
        i += 1
      end
      while i < chars.size && chars[i] != ']'
        members << chars[i]
        i += 1
      end
      return nil if i >= chars.size
      {members, negated, i + 1}
    end

    private def glob_class_matches?(members : Array(Char), negated : Bool, c : Char) : Bool
      matched = false
      i = 0
      while i < members.size
        if i + 2 < members.size && members[i + 1] == '-'
          lo = members[i]
          hi = members[i + 2]
          if lo <= hi && lo <= c && c <= hi
            matched = true
          end
          i += 3
        else
          matched = true if members[i] == c
          i += 1
        end
      end
      negated ? !matched : matched
    end

    private def validate_fn_arity!(expr : AST::FnCall) : Nil
      n = expr.args.size
      err = ->(msg : String) { raise DB::Error.new(msg) }
      case expr.fn
      when "NULLIF"
        err.call("NULLIF requires 2 arguments") unless n == 2
      when "IFNULL"
        err.call("IFNULL requires 2 arguments") unless n == 2
      when "COALESCE"
        err.call("COALESCE requires at least 1 argument") if n < 1
      when "CAST"
        err.call("CAST requires exactly one argument") unless n == 1
      when "EXISTS"
        err.call("EXISTS requires 1 argument") unless n == 1
      when "LAST_INSERT_ROWID"
        err.call("LAST_INSERT_ROWID takes no arguments") unless n == 0
      when "COUNT"
        err.call("COUNT requires 1 argument") unless n == 1
      when "MAX", "MIN"
        err.call("#{expr.fn} requires at least 1 argument") if n < 1
      when "SUM", "AVG"
        err.call("#{expr.fn} requires exactly 1 argument") unless n == 1
      when "LENGTH", "LEN", "UPPER", "LOWER", "ABS"
        err.call("#{expr.fn} requires 1 argument") unless n == 1
      when "TRIM", "LTRIM", "RTRIM"
        err.call("#{expr.fn} requires 1 or 2 arguments") unless n == 1 || n == 2
      when "REPLACE"
        err.call("REPLACE requires 3 arguments") unless n == 3
      when "INSTR"
        err.call("INSTR requires 2 arguments") unless n == 2
      when "SUBSTR", "SUBSTRING"
        err.call("#{expr.fn} requires 2 or 3 arguments") unless n == 2 || n == 3
      when "ROUND"
        err.call("ROUND requires 1 or 2 arguments") unless n == 1 || n == 2
      when "REGEXP"
        err.call("REGEXP requires 2 arguments") unless n == 2
      when "STRFTIME"
        err.call("STRFTIME requires at least 2 arguments") if n < 2
      when "DATETIME", "DATE"
        err.call("#{expr.fn} requires at least 1 argument") if n < 1
      end
    end

    private def eval_fn_call(expr : AST::FnCall, row : Row, schema : TableSchema?, binder : ParamBinder, excluded_row : Row? = nil) : Value
      validate_fn_arity!(expr)
      case expr.fn
      when "LAST_INSERT_ROWID"
        @last_insert_rowid.as(Value)
      when "COUNT"
        nil
      when "EXISTS"
        if (arg = expr.args[0]?).is_a?(AST::Subquery)
          result = exec_subquery(arg.stmt, binder)
          (result.is_a?(QueryResult) && !result.rows.empty? ? 1_i64 : 0_i64).as(Value)
        else
          nil
        end
      when "MAX", "MIN"
        if expr.args.size >= 2
          best : Value = nil
          any_null = false
          expr.args.each do |arg|
            v = eval_expr(arg, row, schema, binder, excluded_row)
            if v.nil?
              any_null = true
              break
            end
            if best.nil? || (expr.fn == "MAX" ? compare_values(best, v) < 0 : compare_values(best, v) > 0)
              best = v
            end
          end
          any_null ? nil.as(Value) : best
        else
          nil
        end
      when "SUM", "AVG"
        nil
      when "COALESCE", "IFNULL"
        expr.args.each do |arg|
          v = eval_expr(arg, row, schema, binder, excluded_row)
          return v unless v.nil?
        end
        nil.as(Value)
      when "NULLIF"
        a = eval_expr(expr.args[0], row, schema, binder, excluded_row)
        b = eval_expr(expr.args[1], row, schema, binder, excluded_row)
        compare_values(a, b) == 0 ? nil.as(Value) : a
      when "REGEXP"
        return nil.as(Value) if expr.args.size < 2
        pat = eval_expr(expr.args[0], row, schema, binder, excluded_row)
        str = eval_expr(expr.args[1], row, schema, binder, excluded_row)
        return nil.as(Value) if pat.nil? || str.nil?
        (regexp_match(value_text(str), value_text(pat)) ? 1_i64 : 0_i64).as(Value)
      when "STRFTIME"
        return nil.as(Value) if expr.args.size < 2
        fmt = eval_expr(expr.args[0], row, schema, binder, excluded_row)
        return nil.as(Value) unless fmt.is_a?(String)
        t = eval_timespec(expr.args[1..], row, schema, binder, excluded_row)
        return nil.as(Value) if t.nil?
        t.to_s(fmt).as(Value)
      when "DATETIME", "DATE"
        return nil.as(Value) if expr.args.empty?
        t = eval_timespec(expr.args, row, schema, binder, excluded_row)
        return nil.as(Value) if t.nil?
        fmt = expr.fn == "DATE" ? "%Y-%m-%d" : "%Y-%m-%dT%H:%M:%S"
        t.to_s(fmt).as(Value)
      when "CAST"
        val = expr.args[0]? ? eval_expr(expr.args[0], row, schema, binder, excluded_row) : nil
        case expr.cast_type
        when "INTEGER", "INT", "TINYINT", "SMALLINT", "MEDIUMINT", "BIGINT", "INT2", "INT8"
          case val
          when Int64   then val
          when Float64 then self.class.float_to_i64(val)
          when String  then self.class.text_to_i64(val)
          when Bytes   then self.class.text_to_i64(self.class.bytes_to_text(val))
          when Bool    then (val ? 1_i64 : 0_i64)
          when Nil     then nil
          else              self.class.text_to_i64(val.to_s)
          end.as(Value)
        when "REAL", "FLOAT", "DOUBLE", "NUMERIC", "DECIMAL"
          case val
          when Float64 then val
          when Int64   then val.to_f64
          when Bool    then val ? 1.0 : 0.0
          when String  then self.class.sqlite_numeric(val)
          when Bytes   then self.class.sqlite_numeric(self.class.bytes_to_text(val))
          when Nil     then nil
          else              self.class.sqlite_numeric(val.to_s)
          end.as(Value)
        when "TEXT", "VARCHAR", "CHAR", "CLOB", "CHARACTER", "NCHAR", "NVARCHAR", "VARYING"
          val.nil? ? nil.as(Value) : value_text(val).as(Value)
        else
          val  # no-op / unknown type → return as-is
        end

      # ── String functions ───────────────────────────────────────────────────

      when "LENGTH", "LEN"
        v = expr.args[0]? ? eval_expr(expr.args[0], row, schema, binder, excluded_row) : nil
        return nil.as(Value) if v.nil?
        if v.is_a?(Bytes)
          v.size.to_i64.as(Value)
        elsif v.is_a?(String)
          v.size.to_i64.as(Value)
        else
          value_text(v).size.to_i64.as(Value)
        end

      when "UPPER"
        v = expr.args[0]? ? eval_expr(expr.args[0], row, schema, binder, excluded_row) : nil
        return nil.as(Value) if v.nil?
        value_text(v).upcase.as(Value)

      when "LOWER"
        v = expr.args[0]? ? eval_expr(expr.args[0], row, schema, binder, excluded_row) : nil
        return nil.as(Value) if v.nil?
        value_text(v).downcase.as(Value)

      when "TRIM"
        v = expr.args[0]? ? eval_expr(expr.args[0], row, schema, binder, excluded_row) : nil
        return nil.as(Value) if v.nil?
        s = value_text(v)
        if expr.args.size >= 2
          chars = eval_expr(expr.args[1], row, schema, binder, excluded_row)
          return nil.as(Value) if chars.nil?
          set = value_text(chars)
          s.lstrip(set).rstrip(set).as(Value)
        else
          s.strip.as(Value)
        end

      when "LTRIM"
        v = expr.args[0]? ? eval_expr(expr.args[0], row, schema, binder, excluded_row) : nil
        return nil.as(Value) if v.nil?
        s = value_text(v)
        if expr.args.size >= 2
          chars = eval_expr(expr.args[1], row, schema, binder, excluded_row)
          return nil.as(Value) if chars.nil?
          set = value_text(chars)
          s.lstrip(set).as(Value)
        else
          s.lstrip.as(Value)
        end

      when "RTRIM"
        v = expr.args[0]? ? eval_expr(expr.args[0], row, schema, binder, excluded_row) : nil
        return nil.as(Value) if v.nil?
        s = value_text(v)
        if expr.args.size >= 2
          chars = eval_expr(expr.args[1], row, schema, binder, excluded_row)
          return nil.as(Value) if chars.nil?
          set = value_text(chars)
          s.rstrip(set).as(Value)
        else
          s.rstrip.as(Value)
        end

      when "REPLACE"
        return nil.as(Value) if expr.args.size < 3
        v = eval_expr(expr.args[0], row, schema, binder, excluded_row)
        return nil.as(Value) if v.nil?
        from = eval_expr(expr.args[1], row, schema, binder, excluded_row)
        return nil.as(Value) if from.nil?
        to   = eval_expr(expr.args[2], row, schema, binder, excluded_row)
        return nil.as(Value) if to.nil?
        s    = value_text(v)
        f    = value_text(from)
        t    = value_text(to)
        return s.as(Value) if f.empty?
        s.gsub(f, t).as(Value)

      when "INSTR"
        return nil.as(Value) if expr.args.size < 2
        haystack = eval_expr(expr.args[0], row, schema, binder, excluded_row)
        needle   = eval_expr(expr.args[1], row, schema, binder, excluded_row)
        return nil.as(Value) if haystack.nil? || needle.nil?
        hs = value_text(haystack)
        nd = value_text(needle)
        idx = hs.index(nd)
        (idx ? (idx + 1).to_i64 : 0_i64).as(Value)

      when "SUBSTR", "SUBSTRING"
        return nil.as(Value) if expr.args.size < 2
        sv = eval_expr(expr.args[0], row, schema, binder, excluded_row)
        return nil.as(Value) if sv.nil?
        str   = value_text(sv)
        yv    = eval_expr(expr.args[1], row, schema, binder, excluded_row)
        return nil.as(Value) if yv.nil?
        y64 = to_i64(yv)
        y = y64.clamp(Int32::MIN.to_i64, Int32::MAX.to_i64).to_i32
        # Convert SQLite 1-based start to 0-based.
        # Positive: from start; negative: from end; 0 treated as 1.
        raw_start = if y > 0
          y - 1
        elsif y < 0
          str.size + y
        else
          0
        end
        if expr.args.size >= 3
          zv = eval_expr(expr.args[2], row, schema, binder, excluded_row)
          return nil.as(Value) if zv.nil?
          z64 = to_i64(zv)
          z = z64.clamp(Int32::MIN.to_i64, Int32::MAX.to_i64).to_i32
          if z >= 0
            len = z
            if raw_start < 0
              len = [z + raw_start, 0].max
              raw_start = 0
            end
            start0 = raw_start.clamp(0, str.size)
            str[start0, len.clamp(0, str.size - start0)].as(Value)
          else
            start0 = raw_start.clamp(0, str.size)
            # Negative length: |z| chars ending just before start0
            new_start = (start0 + z).clamp(0, str.size)
            str[new_start, start0 - new_start].as(Value)
          end
        else
          start0 = raw_start.clamp(0, str.size)
          (start0 < str.size ? str[start0..] : "").as(Value)
        end

      # ── Numeric functions ──────────────────────────────────────────────────

      when "ABS"
        v = expr.args[0]? ? eval_expr(expr.args[0], row, schema, binder, excluded_row) : nil
        return nil.as(Value) if v.nil?
        case v
        when Int64
          raise DB::Error.new("integer overflow") if v == Int64::MIN
          v.abs.as(Value)
        when Float64 then v.abs.as(Value)
        when Bool then (v ? 1_i64 : 0_i64).as(Value)
        when String
          num = v.to_i64? || v.to_f64?
          if num.is_a?(Int64)
            raise DB::Error.new("integer overflow") if num == Int64::MIN
            num.abs.as(Value)
          elsif num.is_a?(Float64)
            num.abs.as(Value)
          else
            nil.as(Value)
          end
        else nil.as(Value)
        end

      when "ROUND"
        return nil.as(Value) if expr.args.empty?
        v = eval_expr(expr.args[0], row, schema, binder, excluded_row)
        return nil.as(Value) if v.nil?
        f = case v
            when Float64 then v
            when Int64   then v.to_f64
            when String  then v.to_f64? || return nil.as(Value)
            else              return nil.as(Value)
            end
        decimals = if expr.args.size >= 2
          d = eval_expr(expr.args[1], row, schema, binder, excluded_row)
          d.nil? ? 0 : to_i64(d).clamp(Int32::MIN.to_i64, Int32::MAX.to_i64).to_i32
        else
          0
        end
        if decimals <= 0
          if f.nan? || f.infinite? || f >= 9223372036854775808.0 || f < -9223372036854775808.0
            f.as(Value)
          else
            f.round(0).to_i64.as(Value)
          end
        elsif decimals > 308
          f.as(Value)
        else
          f.round(decimals).as(Value)
        end

      else
        raise DB::Error.new("unknown function: #{expr.fn}")
      end
    end

    # SQLite boolean contexts (WHERE, HAVING, AND/OR) cast operands to
    # numeric: NULL is false/unknown, numbers are true iff nonzero, and
    # TEXT/BLOB values go through the numeric cast (leading numeric parse,
    # 0 when there is no numeric prefix). So '0', 'abc' and X'00' are all
    # false while '12abc' is true.
    private def truthy?(v : Value) : Bool
      case v
      when Nil     then false
      when Bool    then v
      when Int64   then v != 0
      when Float64 then v != 0.0
      when String  then self.class.sqlite_numeric(v) != 0.0
      when Bytes   then self.class.sqlite_numeric(self.class.bytes_to_text(v)) != 0.0
      else              false
      end
    end

    # The longest leading numeric token of `s` after skipping whitespace,
    # mirroring SQLite's TEXT-to-NUMERIC cast: optional sign, digits with an
    # optional fraction and exponent. Returns nil when there are no digits.
    def self.numeric_prefix(s : String) : String?
      i = 0
      while i < s.bytesize && (s.byte_at(i) == 32 || (9 <= s.byte_at(i) <= 13))
        i += 1
      end
      start = i
      i += 1 if i < s.bytesize && (s.byte_at(i) == 43 || s.byte_at(i) == 45)
      digits = false
      while i < s.bytesize && (48 <= s.byte_at(i) <= 57)
        digits = true
        i += 1
      end
      if i < s.bytesize && s.byte_at(i) == 46
        j = i + 1
        frac = false
        while j < s.bytesize && (48 <= s.byte_at(j) <= 57)
          frac = true
          j += 1
        end
        if digits || frac
          digits = true
          i = j
        end
      end
      return nil unless digits
      if i < s.bytesize && (s.byte_at(i) == 101 || s.byte_at(i) == 69)
        j = i + 1
        j += 1 if j < s.bytesize && (s.byte_at(j) == 43 || s.byte_at(j) == 45)
        k = j
        while k < s.bytesize && (48 <= s.byte_at(k) <= 57)
          k += 1
        end
        i = k if k > j
      end
      s[start...i]
    end

    # SQLite numeric cast of TEXT (or BLOB bytes read as text): the leading
    # numeric token, or 0 if there is none.
    def self.sqlite_numeric(s : String) : Float64
      prefix = numeric_prefix(s)
      return 0.0 unless prefix
      prefix.to_f64? || (prefix.includes?('1') || prefix.includes?('2') || prefix.includes?('3') ||
                         prefix.includes?('4') || prefix.includes?('5') || prefix.includes?('6') ||
                         prefix.includes?('7') || prefix.includes?('8') || prefix.includes?('9') ?
                         (prefix.starts_with?('-') ? -Float64::INFINITY : Float64::INFINITY) : 0.0)
    end

    # SQLite interprets BLOB bytes as text up to the first NUL byte when
    # casting to numeric.
    def self.bytes_to_text(b : Bytes) : String
      len = 0
      while len < b.size && b[len] != 0
        len += 1
      end
      String.new(b[0, len])
    end

    # Numeric value of `v` for AVG, or nil when `v` is not numeric: NULL
    # and TEXT/BLOB with no leading numeric token (e.g. 'abc', '') do not
    # enter AVG's denominator. TEXT/BLOB with a numeric token coerce to
    # that token, matching SUM's sqlite_numeric_value cast. (public: used
    # by AvgAccumulator)
    def self.numeric_value_for_avg(v : Value) : Float64?
      case v
      when Int64   then v.to_f64
      when Float64 then v
      when Bool    then v ? 1.0 : 0.0
      when String
        prefix = numeric_prefix(v)
        prefix ? sqlite_numeric_to_f64(text_numeric_value(v)) : nil
      when Bytes
        prefix = numeric_prefix(bytes_to_text(v))
        prefix ? sqlite_numeric_to_f64(text_numeric_value(bytes_to_text(v))) : nil
      else
        nil
      end
    end

    # SQLite numeric cast of a value for SUM: numbers pass through, TEXT/
    # BLOB go through sqlite_numeric_value semantics via the leading
    # numeric token (integer token stays Int64 when it fits, otherwise
    # REAL; a token with fraction/exponent, or no token, is REAL).
    def self.sqlite_numeric_value(v : Value) : Value # (public: used by SumAccumulator)
      case v
      when Int64, Float64 then v
      when Bool           then (v ? 1_i64 : 0_i64).as(Value)
      when String         then text_numeric_value(v)
      when Bytes          then text_numeric_value(bytes_to_text(v))
      else                     0.0_f64.as(Value)
      end
    end

    # If `s` is exactly an integer token (optional surrounding whitespace
    # and sign, digits only, fits Int64), returns that Int64; otherwise nil.
    # SQLite applies this lossless check before deciding integer vs REAL
    # in sum(): '12' stays integer, '12abc' and '9223372036854775808' do not.
    def self.strict_integer_text(s : String) : Int64?
      prefix = numeric_prefix(s)
      return nil unless prefix
      start = s.index(prefix) || return nil
      rest = s[(start + prefix.size)..]
      return nil unless rest.chars.all? { |c| c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v' }
      return nil if prefix.includes?('.') || prefix.includes?('e') || prefix.includes?('E')
      prefix.to_i64?
    end

    private def self.text_numeric_value(s : String) : Value
      prefix = numeric_prefix(s)
      return 0.0_f64.as(Value) unless prefix
      return prefix.to_f64?.try(&.as(Value)) || 0.0_f64.as(Value) if prefix.includes?('.') || prefix.includes?('e') || prefix.includes?('E')
      if i = prefix.to_i64?
        i.as(Value)
      elsif f = prefix.to_f64?
        f.as(Value)
      else
        0.0_f64.as(Value)
      end
    end

    private def sqlite_numeric_value(v : Value) : Value
      self.class.sqlite_numeric_value(v)
    end

    def self.sqlite_numeric_to_f64(v : Value) : Float64
      case v
      when Int64   then v.to_f64
      when Float64 then v
      when Bool    then v ? 1.0 : 0.0
      else              0.0
      end
    end

    # SQLite storage-class ordering: NULL < numeric < TEXT < BLOB. Within
    # numeric, INTEGER/REAL (and Bool as 1/0) compare numerically with no
    # string coercion, so 9 = '9' is false while '9' > 10 is true (TEXT
    # ranks above numbers). This is the single comparator behind =, <,
    # ORDER BY, MIN/MAX, joins and IN; column affinity is not applied here.
    private def compare_values(l : Value, r : Value) : Int32
      return 0  if l.nil? && r.nil?
      return -1 if l.nil?
      return 1  if r.nil?

      lr = value_class_rank(l)
      rr = value_class_rank(r)
      return lr <=> rr if lr != rr

      case lr
      when 1 # numeric
        compare_numeric(l, r)
      when 2 # text
        if l.is_a?(String) && r.is_a?(String)
          (l <=> r) || 0
        else
          0
        end
      else   # blob
        if l.is_a?(Bytes) && r.is_a?(Bytes)
          compare_bytes(l, r)
        else
          0
        end
      end
    end

    private def value_class_rank(v : Value) : Int32
      case v
      when Int64, Float64, Bool then 1
      when String               then 2
      else                           3
      end
    end

    private def compare_numeric(l : Value, r : Value) : Int32
      # Exact Int64 vs Float64 comparison without rounding the integer (H-25):
      # 9007199254740993 must not equal 9007199254740992.0.
      if l.is_a?(Float64) || r.is_a?(Float64)
        return compare_int_float(l, r)
      end
      li = l.is_a?(Bool) ? (l ? 1_i64 : 0_i64) : l.as(Int64)
      ri = r.is_a?(Bool) ? (r ? 1_i64 : 0_i64) : r.as(Int64)
      li <=> ri
    end

    # Compare numeric l vs r where at least one is Float64.
    private def compare_int_float(l : Value, r : Value) : Int32
      # Normalize Bool to Int64 for the integer side.
      ln = l.is_a?(Bool) ? (l ? 1_i64 : 0_i64).as(Value) : l
      rn = r.is_a?(Bool) ? (r ? 1_i64 : 0_i64).as(Value) : r
      if ln.is_a?(Int64) && rn.is_a?(Float64)
        return -compare_float_int(rn.as(Float64), ln.as(Int64))
      end
      if ln.is_a?(Float64) && rn.is_a?(Int64)
        return compare_float_int(ln.as(Float64), rn.as(Int64))
      end
      lf = self.class.sqlite_numeric_to_f64(ln)
      rf = self.class.sqlite_numeric_to_f64(rn)
      return 0 if lf.nan? && rf.nan?
      return 1 if lf.nan?
      return -1 if rf.nan?
      return 0 if lf == rf
      lf < rf ? -1 : 1
    end

    private def compare_float_int(f : Float64, i : Int64) : Int32
      return 1 if f.nan?
      return 1 if f.infinite? && f > 0
      return -1 if f.infinite? && f < 0
      if f == f.trunc && f >= -9223372036854775808.0 && f < 9223372036854775808.0
        fi = f.to_i64
        c = fi <=> i
        return c if c != 0
        return 0 # exact integral float equals int (incl -0.0 == 0)
      end
      if f >= 9223372036854775808.0
        return 1 # f > any Int64 (every Int64 < 2^63 <= f; if f==2^63, i<=MAX<f)
      end
      if f < -9223372036854775808.0
        return -1
      end
      # Non-integral f in Int64 range: trunc toward zero
      t = f.trunc.to_i64
      if f > 0
        # i <= t => i < f (f>i) ; i > t => i >= t+1 > f (f<i)
        i <= t ? 1 : -1
      else
        # f<0 non-integral: t is ceil. i >= t => i > f (f<i) ; i < t => i < f (f>i)
        i >= t ? -1 : 1
      end
    end

    private def compare_bytes(l : Bytes, r : Bytes) : Int32
      n = {l.size, r.size}.min
      n.times do |i|
        c = l[i] <=> r[i]
        return c if c != 0
      end
      l.size <=> r.size
    end

    # SQLite resolves LIMIT/OFFSET through its integer-affinity conversion
    # (sqlite3AtoF/Atoi64 in vdbe.c OP_Integer): NULL, BLOB, and non-finite
    # or out-of-Int64-range REALs are a "datatype mismatch"; a REAL (or a
    # TEXT value that parses as one) with any fractional part is likewise a
    # mismatch, while integral REALs like 2.0 are accepted. A negative
    # LIMIT means "no limit" and a negative OFFSET is treated as zero.
    # The previous code fed the value to Crystal's String#to_i64 (raising a
    # raw ArgumentError for non-numeric text) and then to Array#[start,
    # count], which raised ArgumentError for a negative count.
    private def limit_offset(stmt : AST::Select, binder : ParamBinder) : Tuple(Int64, Int64)
      lim = stmt.limit_expr ? limit_value(eval_expr(stmt.limit_expr.not_nil!, [] of Value, nil, binder)) : Int64::MAX
      off = stmt.offset_expr ? limit_value(eval_expr(stmt.offset_expr.not_nil!, [] of Value, nil, binder)) : 0_i64
      {lim, off < 0 ? 0_i64 : off}
    end

    private def limit_value(v : Value) : Int64
      case v
      when Int64
        v
      when Bool
        v ? 1_i64 : 0_i64
      when Float64
        limit_real(v)
      when String
        limit_text(v)
      else
        raise DB::Error.new("datatype mismatch")
      end
    end

    private def limit_real(f : Float64) : Int64
      if !f.finite? || f != f.trunc || f >= 9223372036854775808.0 || f < -9223372036854775808.0
        raise DB::Error.new("datatype mismatch")
      end
      f.to_i64
    end

    private def limit_text(text : String) : Int64
      stripped = text.strip
      if stripped.empty?
        raise DB::Error.new("datatype mismatch")
      end
      if i = stripped.to_i64?
        return i
      end
      f = stripped.to_f64?
      if f.nil?
        raise DB::Error.new("datatype mismatch")
      end
      limit_real(f.as(Float64))
    end

    private def to_i64(v : Value) : Int64
      case v
      when Int64   then v
      when Float64 then self.class.float_to_i64(v)
      when String  then self.class.text_to_i64(v)
      when Bool    then v ? 1_i64 : 0_i64
      when Bytes   then self.class.text_to_i64(self.class.bytes_to_text(v))
      else 0_i64
      end
    end

    private def deep_copy_tables : Hash(String, Table)
      result = Hash(String, Table).new
      @tables.each { |k, v| result[k] = v.deep_copy }
      result
    end

    private def capture_committed_snapshot : Nil
      @committed_tables = deep_copy_tables
      @committed_btree_roots = @btrees.transform_values(&.root_page)
    end

    private def clear_committed_snapshot : Nil
      @committed_tables = nil
      @committed_btree_roots = nil
    end

    private def visible_tables(committed_only : Bool) : Hash(String, Table)
      committed_only ? (@committed_tables || @tables) : @tables
    end

    private def visible_btree?(tbl : String, committed_only : Bool) : Storage::BTree?
      if committed_only
        roots = @committed_btree_roots || @btrees.transform_values(&.root_page)
        root = roots[tbl]? || return nil
        Storage::BTree.new(@pager, root, committed_only: true)
      else
        @btrees[tbl]?
      end
    end

    private def eval_timespec(args : Array(AST::Expr), row : Row, schema : TableSchema?, binder : ParamBinder, excluded_row : Row? = nil) : Time?
      return nil if args.empty?
      base = eval_expr(args[0], row, schema, binder, excluded_row)
      return nil unless base.is_a?(String)
      t = if base.downcase == "now"
        Time.utc
      else
        parsed = begin
          Time.parse(base, "%Y-%m-%dT%H:%M:%S", Time::Location::UTC)
        rescue
          begin
            Time.parse(base, "%Y-%m-%d %H:%M:%S", Time::Location::UTC)
          rescue
            Time.parse(base, "%Y-%m-%d", Time::Location::UTC) rescue return nil
          end
        end
        parsed
      end
      args[1..].each do |mod_arg|
        mod = eval_expr(mod_arg, row, schema, binder, excluded_row)
        return nil unless mod.is_a?(String)
        t = apply_time_modifier(t, mod) || return nil
      end
      t
    end

    private def apply_time_modifier(t : Time, mod : String) : Time?
      if m = mod.strip.match(/^([+-]?\d+)\s+(seconds?|minutes?|hours?|days?|months?|years?)$/i)
        n = m[1].to_i64?
        return nil if n.nil?
        begin
          unit = m[2].downcase
          unit = unit.rstrip('s') if unit.ends_with?("s") && unit != "s"
          case unit
          when "second" then t + n.seconds
          when "minute" then t + n.minutes
          when "hour"   then t + n.hours
          when "day"    then t + n.days
          when "month"  then t.shift(months: n.clamp(Int32::MIN.to_i64, Int32::MAX.to_i64).to_i32)
          when "year"   then t.shift(years: n.clamp(Int32::MIN.to_i64, Int32::MAX.to_i64).to_i32)
          else nil
          end
        rescue OverflowError | ArgumentError
          nil
        end
      else
        nil
      end
    end

    private def expr_to_sql(expr : AST::Expr) : String
      enter_expr_depth
      begin
        expr_to_sql_inner(expr)
      ensure
        leave_expr_depth
      end
    end

    private def expr_to_sql_inner(expr : AST::Expr) : String
      case expr
      when AST::Lit
        case expr.val
        when Nil     then "NULL"
        when String  then "'#{expr.val.as(String).gsub("'", "''")}'"
        when Int64   then expr.val.to_s
        when Float64
          if expr.val.as(Float64).finite?
            expr.val.to_s
          else
            raise DB::Error.new("non-finite float literal in DEFAULT expression")
          end
        when Bool    then expr.val.as(Bool) ? "1" : "0"
        when Bytes
          "X'#{expr.val.as(Bytes).hexstring}'"
        else
          raise DB::Error.new("unsupported literal in DEFAULT expression: #{expr.val.class}")
        end
      when AST::Param
        raise DB::Error.new("parameter placeholder in DEFAULT expression")
      when AST::FnCall
        if ct = expr.cast_type
          raise DB::Error.new("CAST requires exactly one argument in DEFAULT expression") unless expr.args.size == 1
          "CAST(#{expr_to_sql(expr.args[0])} AS #{ct})"
        else
          "#{expr.fn}(#{expr.args.map { |a| expr_to_sql(a) }.join(",")})"
        end
      when AST::Star
        "*"
      when AST::QualifiedStar
        "#{quote_ident(expr.tbl)}.*"
      when AST::ColRef
        tbl = ""
        if t = expr.tbl
          tbl = "#{quote_ident(t)}."
        end
        "#{tbl}#{quote_ident(expr.col, expr.quoted)}"
      when AST::BinOp
        op = case expr.op
        when .concat? then "||"
        when .and?    then " AND "
        when .or?     then " OR "
        when .eq?     then "="
        when .ne?     then "!="
        when .lt?     then "<"
        when .gt?     then ">"
        when .le?     then "<="
        when .ge?     then ">="
        when .add?    then "+"
        when .sub?    then "-"
        when .mul?    then "*"
        when .div?    then "/"
        when .mod?    then "%"
        when .bit_and? then "&"
        when .bit_or?  then "|"
        when .shl?     then "<<"
        when .shr?     then ">>"
        end
        "(#{expr_to_sql(expr.left)}#{op}#{expr_to_sql(expr.right)})"
      when AST::BitNot
        "(~#{expr_to_sql(expr.expr)})"
      when AST::UnaryNot
        "(NOT #{expr_to_sql(expr.expr)})"
      when AST::IsNull
        expr.negated ? "(#{expr_to_sql(expr.expr)} IS NOT NULL)" : "(#{expr_to_sql(expr.expr)} IS NULL)"
      when AST::LikeExpr
        kw = expr.glob ? "GLOB" : (expr.regexp ? "REGEXP" : "LIKE")
        neg = expr.negated ? "NOT " : ""
        sql = "(#{expr_to_sql(expr.expr)} #{neg}#{kw} #{expr_to_sql(expr.pattern)}"
        if expr.escape
          sql += " ESCAPE #{expr_to_sql(expr.escape.not_nil!)}"
        end
        "#{sql})"
      when AST::InExpr
        neg = expr.negated ? "NOT " : ""
        if sq = expr.subquery
          "(#{expr_to_sql(expr.expr)} #{neg}IN (#{select_to_sql(sq)}))"
        else
          "(#{expr_to_sql(expr.expr)} #{neg}IN (#{expr.values.map { |v| expr_to_sql(v) }.join(",")}))"
        end
      when AST::CaseExpr
        sql = String.build { |io|
          io << "CASE"
          io << " #{expr_to_sql(expr.operand.not_nil!)}" if op = expr.operand
          expr.whens.each do |cond, result|
            io << " WHEN #{expr_to_sql(cond)} THEN #{expr_to_sql(result)}"
          end
          if expr.else_expr
            io << " ELSE #{expr_to_sql(expr.else_expr.not_nil!)}"
          end
          io << " END"
        }
        "(#{sql})"
      when AST::Subquery
        "(#{select_to_sql(expr.stmt)})"
      when AST::WindowExpr
        raise DB::Error.new("window function in DEFAULT expression")
      else
        raise DB::Error.new("unsupported expression in DEFAULT expression: #{expr.class}")
      end
    end

    # Q-07: bare emission is only safe for a plain word that is NOT a
    # lexer keyword. A table/column/alias created as "union"/"end" (or
    # any other keyword-colliding name, quoted or not) previously
    # re-emitted bare from expr_to_sql/select_to_sql, and the regenerated
    # default_sql/check_sql then failed to re-parse on every INSERT.
    # Quoting every keyword-colliding name makes regen round-trip; plain
    # non-keyword names keep their historical bare form (catalog rows
    # store default_sql/check_sql verbatim, so changing those would
    # churn persisted text for every existing database).
    private def quote_ident(name : String, quoted : Bool = false) : String
      if !quoted && name.matches?(/\A[A-Za-z_][A-Za-z0-9_]*\z/) &&
         !SQL::Lexer::KEYWORDS.has_key?(name.upcase)
        return name
      end
      "\"#{name.gsub("\"", "\"\"")}\""
    end

    private def select_to_sql(sel : AST::SelectStmt) : String
      enter_select_depth
      begin
        select_to_sql_inner(sel)
      ensure
        leave_select_depth
      end
    end

    private def select_to_sql_inner(sel : AST::SelectStmt) : String
      case sel
      when AST::CompoundSelect
        op_sql = case sel.op
                 when AST::CompoundOp::Union then "UNION"
                 when AST::CompoundOp::UnionAll then "UNION ALL"
                 when AST::CompoundOp::Intersect then "INTERSECT"
                 when AST::CompoundOp::Except then "EXCEPT"
                 else "UNION"
                 end
        sql = "#{select_to_sql(sel.left)} #{op_sql} #{select_to_sql(sel.right)}"
        unless sel.order_by.empty?
          sql += " ORDER BY #{sel.order_by.map { |oi| s = expr_to_sql(oi.expr); s += oi.asc ? " ASC" : " DESC"; s += oi.nulls_first ? " NULLS FIRST" : (oi.nulls_first == false ? " NULLS LAST" : ""); s }.join(", ")}"
        end
        sql += " LIMIT #{expr_to_sql(sel.limit_expr.not_nil!)}" if sel.limit_expr
        sql += " OFFSET #{expr_to_sql(sel.offset_expr.not_nil!)}" if sel.offset_expr
        return sql
      when AST::WithSelect
        cte_sql = sel.ctes.map do |c|
          cols = c.cols.empty? ? "" : "(#{c.cols.map { |cn| quote_ident(cn) }.join(",")})"
          "#{quote_ident(c.name)}#{cols} AS (#{select_to_sql(c.query)})"
        end.join(", ")
        rec = sel.recursive ? " RECURSIVE" : ""
        return "WITH#{rec} #{cte_sql} #{select_to_sql(sel.stmt)}"
      end
      sel = sel.as(AST::Select)
      sql = String.build { |io|
        io << "SELECT"
        io << " DISTINCT" if sel.distinct
        io << " "
        io << sel.sel_cols.map { |sc|
          s = expr_to_sql(sc.expr)
          s += " AS #{quote_ident(sc.alias_name.not_nil!)}" if sc.alias_name
          s
        }.join(", ")
        if fsq = sel.from_subquery
          io << " FROM (#{select_to_sql(fsq)})"
          io << " AS #{quote_ident(sel.from_alias.not_nil!)}" if sel.from_alias
        elsif ft = sel.from_tbl
          io << " FROM #{quote_ident(ft)}"
          io << " AS #{quote_ident(sel.from_alias.not_nil!)}" if sel.from_alias
          sel.joins.each do |j|
            kw = case j.join_type
                 when .inner? then "INNER JOIN"
                 when .left?  then "LEFT JOIN"
                 when .right? then "RIGHT JOIN"
                 when .full?  then "FULL JOIN"
                 when .cross? then "CROSS JOIN"
                 end
            io << " #{kw} #{quote_ident(j.tbl)}"
            io << " AS #{quote_ident(j.alias_name.not_nil!)}" if j.alias_name
            io << " ON #{expr_to_sql(j.on_expr.not_nil!)}" if j.on_expr
          end
        end
        io << " WHERE #{expr_to_sql(sel.where_expr.not_nil!)}" if sel.where_expr
        io << " GROUP BY #{sel.group_by.map { |e| expr_to_sql(e) }.join(", ")}" unless sel.group_by.empty?
        io << " HAVING #{expr_to_sql(sel.having_expr.not_nil!)}" if sel.having_expr
        unless sel.order_by.empty?
          order_sql = sel.order_by.map do |oi|
            s = expr_to_sql(oi.expr)
            s += oi.asc ? " ASC" : " DESC"
            if nf = oi.nulls_first
              s += nf ? " NULLS FIRST" : " NULLS LAST"
            end
            s
          end.join(", ")
          io << " ORDER BY #{order_sql}"
        end
        io << " LIMIT #{expr_to_sql(sel.limit_expr.not_nil!)}" if sel.limit_expr
        io << " OFFSET #{expr_to_sql(sel.offset_expr.not_nil!)}" if sel.offset_expr
      }
      sql
    end
  end
end
