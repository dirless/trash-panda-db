require "./spec_helper"

ALTER_DB = "./test_alter.tpdb"

private def cleanup_alter_db
  File.delete(ALTER_DB) rescue nil
  File.delete("#{ALTER_DB}-wal") rescue nil
end

private def open_alter_db(&block : DB::Database ->)
  DB.open "trashpanda:#{ALTER_DB}", &block
end

class AlterTableAddColumnTest < TPDBTest
  def test_adds_a_nullable_column_with_no_default
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t (name) VALUES ('Alice')"
      db.exec "ALTER TABLE t ADD COLUMN age INTEGER"
      cols = db.query_all "SELECT name, age FROM t", as: {String, Int32?}
      assert_equal [{"Alice", nil}], cols
    end
  end

  def test_adds_a_column_with_a_default_value
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t (name) VALUES ('Alice')"
      db.exec "INSERT INTO t (name) VALUES ('Bob')"
      db.exec "ALTER TABLE t ADD COLUMN score INTEGER DEFAULT 0"
      scores = db.query_all "SELECT score FROM t ORDER BY name", as: Int32
      assert_equal [0, 0], scores
      db.exec "INSERT INTO t (name, score) VALUES ('Carol', 99)"
      all = db.query_all "SELECT name, score FROM t ORDER BY name", as: {String, Int32?}
      assert_equal [{"Alice", 0}, {"Bob", 0}, {"Carol", 99}], all
    end
  end

  def test_adds_a_text_column_with_string_default
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO t (id) VALUES (1)"
      db.exec "ALTER TABLE t ADD COLUMN status TEXT DEFAULT 'active'"
      val = db.query_one "SELECT status FROM t WHERE id = 1", as: String
      assert_equal "active", val
    end
  end

  def test_allows_add_column_column_keyword
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "ALTER TABLE t ADD COLUMN extra TEXT"
      db.exec "INSERT INTO t (id, extra) VALUES (1, 'x')"
      assert_equal "x", db.query_one("SELECT extra FROM t", as: String)
    end
  end

  def test_rejects_duplicate_column_name
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      assert_raises_matching(DB::Error, /already exists/) do
        db.exec "ALTER TABLE t ADD COLUMN name TEXT"
      end
    end
  end

  def test_rejects_not_null_without_default_when_rows_exist
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO t (id) VALUES (1)"
      assert_raises_matching(DB::Error, /null values/) do
        db.exec "ALTER TABLE t ADD COLUMN val TEXT NOT NULL"
      end
    end
  end

  def test_allows_not_null_without_default_when_table_is_empty
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "ALTER TABLE t ADD COLUMN val TEXT NOT NULL"
      db.exec "INSERT INTO t (id, val) VALUES (1, 'ok')"
      assert_equal "ok", db.query_one("SELECT val FROM t", as: String)
    end
  end

  def test_persists_the_new_column_across_reconnects
    cleanup_alter_db
    open_alter_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t (name) VALUES ('Alice')"
      db.exec "ALTER TABLE t ADD COLUMN score INTEGER DEFAULT 42"
    end
    open_alter_db do |db|
      val = db.query_one "SELECT score FROM t", as: Int32
      assert_equal 42, val
    end
    cleanup_alter_db
  end
end

class AlterTableDropColumnTest < TPDBTest
  def test_removes_a_column_and_its_data
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, extra TEXT)"
      db.exec "INSERT INTO t (name, extra) VALUES ('Alice', 'foo')"
      db.exec "ALTER TABLE t DROP COLUMN extra"
      names = db.query_all "SELECT name FROM t", as: String
      assert_equal ["Alice"], names
      assert_raises_matching(DB::Error, /no such column/) do
        db.query_one "SELECT extra FROM t", as: String
      end
    end
  end

  def test_allows_drop_column_column_keyword
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, x TEXT, y TEXT)"
      db.exec "INSERT INTO t (x, y) VALUES ('a', 'b')"
      db.exec "ALTER TABLE t DROP COLUMN y"
      assert_equal "a", db.query_one("SELECT x FROM t", as: String)
    end
  end

  def test_rejects_dropping_the_primary_key_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      assert_raises_matching(DB::Error, /PRIMARY KEY/) do
        db.exec "ALTER TABLE t DROP COLUMN id"
      end
    end
  end

  def test_rejects_dropping_a_non_existent_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      assert_raises_matching(DB::Error, /no such column/) do
        db.exec "ALTER TABLE t DROP COLUMN ghost"
      end
    end
  end

  def test_drops_associated_index
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, email TEXT)"
      db.exec "CREATE INDEX idx_email ON t (email)"
      db.exec "INSERT INTO t (email) VALUES ('a@b.com')"
      db.exec "ALTER TABLE t DROP COLUMN email"
      # Index should be gone — re-creating it should succeed
      db.exec "CREATE TABLE t2 (id INTEGER PRIMARY KEY, email TEXT)"
      db.exec "CREATE INDEX idx_email ON t2 (email)"
    end
  end

  def test_drops_composite_index_covering_dropped_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT)"
      db.exec "CREATE INDEX idx_ab ON t (a, b)"
      db.exec "INSERT INTO t (a, b) VALUES ('x', 'y')"
      db.exec "ALTER TABLE t DROP COLUMN b"
      db.exec "CREATE TABLE t2 (id INTEGER PRIMARY KEY, a TEXT, b TEXT)"
      db.exec "CREATE INDEX idx_ab ON t2 (a, b)"
      assert_equal "x", db.query_one("SELECT a FROM t", as: String)
    end
  end

  def test_drop_column_clears_dangling_col_index_for_other_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT, c TEXT)"
      db.exec "CREATE INDEX idx_ab ON t (a, b)"
      db.exec "CREATE INDEX idx_a ON t (a)"
      db.exec "INSERT INTO t (a, b, c) VALUES ('x', 'y', 'z')"
      db.exec "ALTER TABLE t DROP COLUMN b"
      plan = db.query_all "EXPLAIN SELECT * FROM t WHERE a = 'x'", as: String
      assert plan.any? { |r| r.downcase.includes?("index scan: idx_a") }, "expected surviving idx_a via EXPLAIN: #{plan.inspect}"
      assert_equal "x", db.query_one("SELECT a FROM t WHERE a = 'x'", as: String)
      db.exec "INSERT INTO t (a, c) VALUES ('x2', 'z2')"
      assert_equal "x2", db.query_one("SELECT a FROM t WHERE a = 'x2'", as: String)
    end
  end

  def test_keeps_remaining_columns_correct_after_drop_of_middle_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b INTEGER, c TEXT)"
      db.exec "INSERT INTO t (a, b, c) VALUES ('x', 99, 'z')"
      db.exec "ALTER TABLE t DROP COLUMN b"
      row = db.query_one "SELECT a, c FROM t", as: {String, String}
      assert_equal({"x", "z"}, row)
    end
  end

  def test_persists_column_drop_across_reconnects
    cleanup_alter_db
    open_alter_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, tmp TEXT)"
      db.exec "INSERT INTO t (name, tmp) VALUES ('Alice', 'discard')"
      db.exec "ALTER TABLE t DROP COLUMN tmp"
    end
    open_alter_db do |db|
      assert_raises_matching(DB::Error, /no such column/) do
        db.query_one "SELECT tmp FROM t", as: String
      end
      assert_equal "Alice", db.query_one("SELECT name FROM t", as: String)
    end
    cleanup_alter_db
  end
end

class AlterTableRenameColumnTest < TPDBTest
  def test_renames_a_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, fname TEXT)"
      db.exec "INSERT INTO t (fname) VALUES ('Alice')"
      db.exec "ALTER TABLE t RENAME COLUMN fname TO first_name"
      val = db.query_one "SELECT first_name FROM t", as: String
      assert_equal "Alice", val
      assert_raises_matching(DB::Error, /no such column/) do
        db.query_one "SELECT fname FROM t", as: String
      end
    end
  end

  def test_allows_rename_column_column_keyword
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, old_name TEXT)"
      db.exec "ALTER TABLE t RENAME COLUMN old_name TO new_name"
      db.exec "INSERT INTO t (new_name) VALUES ('ok')"
      assert_equal "ok", db.query_one("SELECT new_name FROM t", as: String)
    end
  end

  def test_rejects_renaming_to_an_existing_column_name
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT)"
      assert_raises_matching(DB::Error, /already exists/) do
        db.exec "ALTER TABLE t RENAME COLUMN a TO b"
      end
    end
  end

  def test_rejects_renaming_a_non_existent_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      assert_raises_matching(DB::Error, /no such column/) do
        db.exec "ALTER TABLE t RENAME COLUMN ghost TO real"
      end
    end
  end

  def test_updates_index_metadata_when_renaming_indexed_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, email TEXT)"
      db.exec "CREATE INDEX idx_email ON t (email)"
      db.exec "INSERT INTO t (email) VALUES ('a@b.com')"
      db.exec "ALTER TABLE t RENAME COLUMN email TO mail"
      # Index still finds rows via the renamed column
      val = db.query_one "SELECT mail FROM t WHERE mail = 'a@b.com'", as: String
      assert_equal "a@b.com", val
    end
  end

  def test_persists_rename_across_reconnects
    cleanup_alter_db
    open_alter_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, old_col TEXT)"
      db.exec "INSERT INTO t (old_col) VALUES ('data')"
      db.exec "ALTER TABLE t RENAME COLUMN old_col TO new_col"
    end
    open_alter_db do |db|
      assert_equal "data", db.query_one("SELECT new_col FROM t", as: String)
    end
    cleanup_alter_db
  end
end

class AlterTableRenameToTest < TPDBTest
  def test_renames_a_table
    with_mem_db do |db|
      db.exec "CREATE TABLE old_name (id INTEGER PRIMARY KEY, val TEXT)"
      db.exec "INSERT INTO old_name (val) VALUES ('row1')"
      db.exec "ALTER TABLE old_name RENAME TO new_name"
      val = db.query_one "SELECT val FROM new_name", as: String
      assert_equal "row1", val
      assert_raises_matching(DB::Error, /no such table/) do
        db.query_one "SELECT val FROM old_name", as: String
      end
    end
  end

  def test_rejects_renaming_to_an_existing_table_name
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY)"
      assert_raises_matching(DB::Error, /already exists/) do
        db.exec "ALTER TABLE a RENAME TO b"
      end
    end
  end

  def test_rejects_renaming_a_non_existent_table
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /no such table/) do
        db.exec "ALTER TABLE ghost RENAME TO real"
      end
    end
  end

  def test_preserves_indexes_after_rename
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT)"
      db.exec "CREATE INDEX idx_email ON users (email)"
      db.exec "INSERT INTO users (email) VALUES ('a@b.com')"
      db.exec "ALTER TABLE users RENAME TO accounts"
      val = db.query_one "SELECT email FROM accounts WHERE email = 'a@b.com'", as: String
      assert_equal "a@b.com", val
    end
  end

  def test_persists_rename_across_reconnects
    cleanup_alter_db
    open_alter_db do |db|
      db.exec "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO items (name) VALUES ('thing')"
      db.exec "ALTER TABLE items RENAME TO products"
    end
    open_alter_db do |db|
      assert_equal "thing", db.query_one("SELECT name FROM products", as: String)
    end
    cleanup_alter_db
  end
end

class AlterTableRoundTripMigrationTest < TPDBTest
  def test_create_insert_alter_query_integrity
    with_mem_db do |db|
      db.exec "CREATE TABLE employees (id INTEGER PRIMARY KEY, name TEXT NOT NULL, salary INTEGER)"
      db.exec "INSERT INTO employees (name, salary) VALUES ('Alice', 50000)"
      db.exec "INSERT INTO employees (name, salary) VALUES ('Bob', 60000)"

      # Add a column with default
      db.exec "ALTER TABLE employees ADD COLUMN department TEXT DEFAULT 'engineering'"
      depts = db.query_all "SELECT department FROM employees ORDER BY name", as: String
      assert_equal ["engineering", "engineering"], depts

      # Rename a column
      db.exec "ALTER TABLE employees RENAME COLUMN salary TO compensation"
      vals = db.query_all "SELECT name, compensation FROM employees ORDER BY name", as: {String, Int32}
      assert_equal [{"Alice", 50000}, {"Bob", 60000}], vals

      # Drop a column
      db.exec "ALTER TABLE employees DROP COLUMN department"
      assert_raises_matching(DB::Error, /no such column/) do
        db.query_one "SELECT department FROM employees", as: String
      end

      # Rename table
      db.exec "ALTER TABLE employees RENAME TO staff"
      count = db.query_one "SELECT COUNT(*) FROM staff", as: Int64
      assert_equal 2_i64, count

      # New inserts into renamed table work
      db.exec "INSERT INTO staff (name, compensation) VALUES ('Carol', 70000)"
      count2 = db.query_one "SELECT COUNT(*) FROM staff", as: Int64
      assert_equal 3_i64, count2
    end
  end
end
