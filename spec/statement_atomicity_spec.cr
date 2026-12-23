require "./spec_helper"

class StatementAtomicityTest < TPDBTest
  # Issue #20, SQL layer: a statement that raises part-way through must roll
  # back every dirty page it produced. Before the fix, autocommit persisted
  # whatever partial writes (e.g. a delete half of update) had happened.

  def test_failing_multi_row_update_preserves_all_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER NOT NULL)"
      db.exec "INSERT INTO t VALUES (1, 10), (2, 20), (3, 30)"
      # Second row violates NOT NULL via CASE -> whole statement must fail.
      assert_raises(DB::Error) do
        db.exec "UPDATE t SET v = CASE WHEN id = 2 THEN NULL ELSE v + 1 END"
      end
      assert_equal 10_i64, db.scalar("SELECT v FROM t WHERE id = 1")
      assert_equal 20_i64, db.scalar("SELECT v FROM t WHERE id = 2")
      assert_equal 30_i64, db.scalar("SELECT v FROM t WHERE id = 3")
    end
  end

  def test_failing_update_to_null_preserves_overflow_row
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT NOT NULL)"
      big = "x" * 9000
      db.exec "INSERT INTO t VALUES (1, ?)", big
      assert_raises(DB::Error) do
        db.exec "UPDATE t SET v = NULL WHERE id = 1"
      end
      assert_equal big, db.scalar("SELECT v FROM t WHERE id = 1")
    end
  end

  def test_failing_check_update_preserves_row_and_file_backed_db
    with_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, age INTEGER CHECK (age > 0))"
      db.exec "INSERT INTO t VALUES (1, 42)"
      assert_raises(DB::Error) do
        db.exec "UPDATE t SET age = -5 WHERE id = 1"
      end
      assert_equal 42_i64, db.scalar("SELECT age FROM t WHERE id = 1")
    end
  end

  def test_failing_multi_row_insert_rolls_back_partial_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT NOT NULL)"
      assert_raises(DB::Error) do
        db.exec "INSERT INTO t VALUES (1, 'a'), (2, NULL), (3, 'c')"
      end
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_failed_statement_inside_explicit_transaction_rolls_back_only_that_statement
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT NOT NULL)"
      db.transaction do |tx|
        conn = tx.connection
        conn.exec "INSERT INTO t VALUES (1, 'kept')"
        assert_raises(DB::Error) do
          conn.exec "UPDATE t SET v = NULL WHERE id = 1"
        end
        assert_equal "kept", conn.scalar("SELECT v FROM t WHERE id = 1")
        conn.exec "INSERT INTO t VALUES (2, 'also')"
      end
      assert_equal "kept", db.scalar("SELECT v FROM t WHERE id = 1")
      assert_equal "also", db.scalar("SELECT v FROM t WHERE id = 2")
    end
  end

  def test_failed_create_table_leaves_no_table
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      # Duplicate create must fail without disturbing the existing table.
      assert_raises(DB::Error) do
        db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, extra TEXT)"
      end
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t")
      db.exec "INSERT INTO t VALUES (1)"
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_failed_drop_of_missing_table_does_not_disturb_other_tables
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'a')"
      assert_raises(DB::Error) do
        db.exec "DROP TABLE nope"
      end
      assert_equal "a", db.scalar("SELECT v FROM t WHERE id = 1")
    end
  end

  def test_successful_update_still_persists
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'old')"
      db.exec "UPDATE t SET v = 'new' WHERE id = 1"
      assert_equal "new", db.scalar("SELECT v FROM t WHERE id = 1")
    end
  end
end
