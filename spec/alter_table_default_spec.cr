require "./spec_helper"

private def with_fresh_db(&block : DB::Database ->)
  delete_db_files(DB_FILENAME)
  DB.open "trashpanda:#{DB_FILENAME}", &block
end

private def with_db_no_delete(&block : DB::Database ->)
  DB.open "trashpanda:#{DB_FILENAME}", &block
end

private def cleanup_persisted_db
  delete_db_files(DB_FILENAME)
end

class AlterTableAddColumnNotNullDefaultPreMigrationRowSemanticsTest < TPDBTest
  def teardown
    cleanup_persisted_db
  end
  def test_returns_integer_default_value_for_pre_migration_rows_via_specific_column_select
    with_mem_db do |db|
      db.exec "CREATE TABLE nodes (id INTEGER PRIMARY KEY, name TEXT NOT NULL)"
      db.exec "INSERT INTO nodes VALUES (1, 'node-1')"
      db.exec "INSERT INTO nodes VALUES (2, 'node-2')"

      # Simulate ALTER TABLE ADD COLUMN (as done in production migrations)
      db.exec "ALTER TABLE nodes ADD COLUMN probe_failure_count INTEGER NOT NULL DEFAULT 0"

      # Insert a new row with the column present
      db.exec "INSERT INTO nodes VALUES (3, 'node-3', 5)"

      # Old rows should return DEFAULT 0, not nil
      counts = [] of Int32?
      db.query_each("SELECT probe_failure_count FROM nodes ORDER BY id") do |rs|
        counts << rs.read(Int32?)
      end
      assert_equal [0, 0, 5], counts
    end
  end

  def test_returns_integer_default_value_for_select_on_pre_migration_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, val TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'hello')"
      db.exec "ALTER TABLE t ADD COLUMN counter INTEGER NOT NULL DEFAULT 42"

      row = db.query_one("SELECT id, val, counter FROM t WHERE id = 1", as: {Int64, String, Int64})
      assert_equal 42_i64, row[2]
    end
  end

  def test_returns_text_default_value_for_pre_migration_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE items (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO items VALUES (1)"
      db.exec "ALTER TABLE items ADD COLUMN status TEXT NOT NULL DEFAULT 'pending'"

      status = db.query_one("SELECT status FROM items WHERE id = 1", as: String)
      assert_equal "pending", status
    end
  end

  def test_nullable_column_without_default_returns_nil_for_pre_migration_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO t VALUES (1)"
      db.exec "ALTER TABLE t ADD COLUMN optional TEXT"

      val = db.query_one("SELECT optional FROM t WHERE id = 1", as: String?)
      assert_nil val
    end
  end

  def test_where_clause_uses_default_value_for_pre_migration_rows_with_not_null_default
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'old')"
      db.exec "INSERT INTO t VALUES (2, 'newer')"
      db.exec "ALTER TABLE t ADD COLUMN score INTEGER NOT NULL DEFAULT 0"
      db.exec "INSERT INTO t VALUES (3, 'new', 100)"

      # old rows have score = 0 (default) — should NOT match score > 50
      results = [] of Int64
      db.query_each("SELECT id FROM t WHERE score > 50") do |rs|
        results << rs.read(Int64)
      end
      assert_equal [3_i64], results
    end
  end

  def test_order_by_uses_default_value_for_pre_migration_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'a')"
      db.exec "INSERT INTO t VALUES (2, 'b')"
      db.exec "ALTER TABLE t ADD COLUMN priority INTEGER NOT NULL DEFAULT 5"
      db.exec "INSERT INTO t VALUES (3, 'c', 10)"
      db.exec "INSERT INTO t VALUES (4, 'd', 1)"

      ids = [] of Int64
      db.query_each("SELECT id FROM t ORDER BY priority ASC") do |rs|
        ids << rs.read(Int64)
      end
      # priority: 1(row4), 5(row1), 5(row2), 10(row3) — stable sort within ties
      assert_equal 4_i64, ids[0]
      assert_equal 3_i64, ids[3]
    end
  end

  def test_select_pads_pre_migration_rows_with_default_values
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'old')"
      db.exec "ALTER TABLE t ADD COLUMN active INTEGER NOT NULL DEFAULT 1"
      db.exec "INSERT INTO t VALUES (2, 'new', 0)"

      ids = [] of Int64
      actives = [] of Int64
      db.query_each("SELECT id, name, active FROM t ORDER BY id") do |rs|
        ids << rs.read(Int64)
        rs.read(String)  # name
        actives << rs.read(Int64)
      end
      assert_equal [1_i64, 2_i64], ids
      assert_equal 1_i64, actives[0]  # old row: DEFAULT 1
      assert_equal 0_i64, actives[1]  # new row: explicitly set 0
    end
  end

  def test_emulates_granite_style_non_nilable_int32_column_with_default_on_pre_migration_row
    # This test reproduces the production issue:
    # probe_failure_count INTEGER NOT NULL DEFAULT 0 was added via ALTER TABLE.
    # Old nodes (pre-migration) have no value for it. TPDB must return 0, not nil.
    # Without this fix, result_set.read(Int32) → read(Int64) fails with
    # ColumnTypeMismatchError because nil.is_a?(Int64) is false.
    with_mem_db do |db|
      db.exec "CREATE TABLE nodes (id INTEGER PRIMARY KEY, name TEXT, ip TEXT)"
      db.exec "INSERT INTO nodes VALUES (1, 'prod-eu-01', '1.2.3.4')"
      db.exec "ALTER TABLE nodes ADD COLUMN probe_failure_count INTEGER NOT NULL DEFAULT 0"

      # This must NOT raise ColumnTypeMismatchError
      count = db.query_one("SELECT probe_failure_count FROM nodes WHERE id = 1", as: Int32)
      assert_equal 0, count
    end
  end

  def test_additive_default_expression_applies_and_persists_across_reopen
    with_fresh_db do |db|
      db.exec "CREATE TABLE d (id INTEGER PRIMARY KEY, x INTEGER DEFAULT 1+2)"
      db.exec "INSERT INTO d (id) VALUES (1)"
      assert_equal 3_i64, db.query_one("SELECT x FROM d WHERE id = 1", as: Int64)
    end
    with_db_no_delete do |db|
      db.exec "INSERT INTO d (id) VALUES (2)"
      assert_equal 3_i64, db.query_one("SELECT x FROM d WHERE id = 2", as: Int64)
    end
  end

  def test_precedence_preserved_through_persistence
    with_fresh_db do |db|
      db.exec "CREATE TABLE d (id INTEGER PRIMARY KEY, x INTEGER DEFAULT 1+2*3, y INTEGER DEFAULT (1+2)*3)"
    end
    with_db_no_delete do |db|
      db.exec "INSERT INTO d (id) VALUES (1)"
      row = db.query_one("SELECT x, y FROM d WHERE id = 1", as: {Int64, Int64})
      assert_equal 7_i64, row[0]
      assert_equal 9_i64, row[1]
    end
  end

  def test_other_binary_operators_persist
    with_fresh_db do |db|
      db.exec <<-SQL
        CREATE TABLE d (
          id INTEGER PRIMARY KEY,
          a INTEGER DEFAULT 10-4,
          b INTEGER DEFAULT 10/3,
          c INTEGER DEFAULT 10%3,
          d INTEGER DEFAULT 1<<3,
          e INTEGER DEFAULT 8>>1,
          f INTEGER DEFAULT 5&3,
          g INTEGER DEFAULT 5|2,
          h TEXT DEFAULT 'a'||'b',
          i INTEGER DEFAULT -3+1,
          j INTEGER DEFAULT ~0
        )
        SQL
    end
    with_db_no_delete do |db|
      db.exec "INSERT INTO d (id) VALUES (1)"
      row = db.query_one("SELECT a, b, c, d, e, f, g, h, i, j FROM d WHERE id = 1", as: {Int64, Int64, Int64, Int64, Int64, Int64, Int64, String, Int64, Int64})
      assert_equal 6_i64, row[0]
      assert_equal 3_i64, row[1]
      assert_equal 1_i64, row[2]
      assert_equal 8_i64, row[3]
      assert_equal 4_i64, row[4]
      assert_equal 1_i64, row[5]
      assert_equal 7_i64, row[6]
      assert_equal "ab", row[7]
      assert_equal(-2_i64, row[8])
      assert_equal(-1_i64, row[9])
    end
  end

  def test_case_cast_like_in_isnull_defaults_persist
    with_fresh_db do |db|
      db.exec <<-SQL
        CREATE TABLE d (
          id INTEGER PRIMARY KEY,
          a INTEGER DEFAULT CASE WHEN 1=1 THEN 10 ELSE 20 END,
          b TEXT DEFAULT CAST(42 AS TEXT),
          c INTEGER DEFAULT 'x' LIKE 'x',
          e INTEGER DEFAULT 2 IN (1, 2, 3),
          f INTEGER DEFAULT NULL IS NULL,
          g INTEGER DEFAULT NULL IS NOT NULL
        )
        SQL
    end
    with_db_no_delete do |db|
      db.exec "INSERT INTO d (id) VALUES (1)"
      assert_equal 10_i64, db.scalar("SELECT a FROM d WHERE id = 1").as(Int64)
      assert_equal "42", db.scalar("SELECT b FROM d WHERE id = 1").as(String)
      assert db.scalar("SELECT c FROM d WHERE id = 1").as(Bool)
      assert db.scalar("SELECT e FROM d WHERE id = 1").as(Bool)
      assert db.scalar("SELECT f FROM d WHERE id = 1").as(Bool)
      refute db.scalar("SELECT g FROM d WHERE id = 1").as(Bool)
    end
  end

  def test_alter_add_column_with_expression_default_persists
    with_fresh_db do |db|
      db.exec "CREATE TABLE d (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO d (id) VALUES (1)"
      db.exec "ALTER TABLE d ADD COLUMN x INTEGER NOT NULL DEFAULT 2*3+1"
      assert_equal 7_i64, db.query_one("SELECT x FROM d WHERE id = 1", as: Int64)
    end
    with_db_no_delete do |db|
      db.exec "INSERT INTO d (id) VALUES (2)"
      assert_equal 7_i64, db.query_one("SELECT x FROM d WHERE id = 2", as: Int64)
    end
  end

  def test_check_expression_with_arithmetic_persists_and_enforces_after_reopen
    with_fresh_db do |db|
      db.exec "CREATE TABLE d (id INTEGER PRIMARY KEY, x INTEGER CHECK (x > 1+2))"
    end
    with_db_no_delete do |db|
      assert_raises DB::Error do
        db.exec "INSERT INTO d VALUES (1, 2)"
      end
      db.exec "INSERT INTO d VALUES (1, 4)"
      assert_equal 4_i64, db.query_one("SELECT x FROM d WHERE id = 1", as: Int64)
    end
  end

  def test_emulates_granite_style_bool_column_with_not_null_default_1_on_pre_migration_row
    # email_verified INTEGER NOT NULL DEFAULT 1 was added via ALTER TABLE to customer_accounts.
    # Old accounts have no value for it. TPDB must return 1 (true), not nil.
    with_mem_db do |db|
      db.exec "CREATE TABLE accounts (id INTEGER PRIMARY KEY, email TEXT)"
      db.exec "INSERT INTO accounts VALUES (1, 'user@example.com')"
      db.exec "ALTER TABLE accounts ADD COLUMN email_verified INTEGER NOT NULL DEFAULT 1"

      val = db.query_one("SELECT email_verified FROM accounts WHERE id = 1", as: Int64)
      assert_equal 1_i64, val
    end
  end

  def test_default_ast_cached_on_col_schema_is_reused
    col = TrashPandaDB::SQL::ColSchema.new("x", "INTEGER", false, "1+2*3")
    first = col.default_ast
    assert first.is_a?(TrashPandaDB::SQL::AST::BinOp)
    assert_same first, col.default_ast
  end

  def test_default_ast_nil_without_default_sql
    col = TrashPandaDB::SQL::ColSchema.new("x", "INTEGER", false)
    assert_nil col.default_ast
  end

  def test_default_ast_cache_is_per_instance_so_altered_default_reparses
    old_col = TrashPandaDB::SQL::ColSchema.new("x", "INTEGER", false, "1+2")
    new_col = TrashPandaDB::SQL::ColSchema.new("x", "INTEGER", false, "1+2*3")
    refute_same old_col.default_ast, new_col.default_ast
    assert_same new_col.default_ast, new_col.default_ast
  end

  def test_repeated_inserts_apply_cached_expression_default
    with_mem_db do |db|
      db.exec "CREATE TABLE d (id INTEGER PRIMARY KEY, x INTEGER DEFAULT 1+2*3, y TEXT DEFAULT 'a'||'b')"
      3.times { |i| db.exec "INSERT INTO d (id) VALUES (#{i + 1})" }
      db.query_each("SELECT x, y FROM d ORDER BY id") do |rs|
        assert_equal 7_i64, rs.read(Int64)
        assert_equal "ab", rs.read(String)
      end
      # Explicit values still win over the default on later inserts.
      db.exec "INSERT INTO d (id, x, y) VALUES (4, 99, 'z')"
      row = db.query_one("SELECT x, y FROM d WHERE id = 4", as: {Int64, String})
      assert_equal 99_i64, row[0]
      assert_equal "z", row[1]
    end
  end

  def test_repeated_reads_of_pre_migration_rows_apply_cached_default
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO t VALUES (1)"
      db.exec "INSERT INTO t VALUES (2)"
      db.exec "ALTER TABLE t ADD COLUMN x INTEGER NOT NULL DEFAULT 40+2"
      2.times do
        rows = [] of Int64
        db.query_each("SELECT x FROM t ORDER BY id") { |rs| rows << rs.read(Int64) }
        assert_equal [42_i64, 42_i64], rows
      end
      star_rows = [] of Array(Int64)
      db.query_each("SELECT * FROM t ORDER BY id") do |rs|
        star_rows << [rs.read(Int64), rs.read(Int64)]
      end
      assert_equal [[1_i64, 42_i64], [2_i64, 42_i64]], star_rows
    end
  end
end

