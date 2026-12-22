require "./spec_helper"

class ResultSetTypedReadMethodsTest < TPDBTest
  def test_read_int64_returns_int64_for_integer_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x INTEGER)"
      db.exec "INSERT INTO t VALUES (42)"
      val = db.query_one("SELECT x FROM t", as: Int64)
      assert_equal 42_i64, val
    end
  end

  def test_read_int64_returns_nil_for_null_integer_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x INTEGER)"
      db.exec "INSERT INTO t VALUES (NULL)"
      val = db.query_one("SELECT x FROM t", as: Int64?)
      assert_nil val
    end
  end

  def test_read_int64_returns_int64_for_non_null_integer_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x INTEGER)"
      db.exec "INSERT INTO t VALUES (99)"
      val = db.query_one("SELECT x FROM t", as: Int64?)
      assert_equal 99_i64, val
    end
  end

  def test_read_float64_returns_float64_for_real_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x REAL)"
      db.exec "INSERT INTO t VALUES (3.14)"
      val = db.query_one("SELECT x FROM t", as: Float64)
      assert_in_delta 3.14, val, 0.001
    end
  end

  def test_read_float64_returns_nil_for_null_real_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x REAL)"
      db.exec "INSERT INTO t VALUES (NULL)"
      val = db.query_one("SELECT x FROM t", as: Float64?)
      assert_nil val
    end
  end

  def test_read_float64_accepts_int64_column_value_integer_widening
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x INTEGER)"
      db.exec "INSERT INTO t VALUES (10)"
      val = db.query_one("SELECT x FROM t", as: Float64)
      assert_equal 10.0, val
    end
  end

  def test_read_string_returns_string_for_text_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x TEXT)"
      db.exec "INSERT INTO t VALUES ('hello')"
      val = db.query_one("SELECT x FROM t", as: String)
      assert_equal "hello", val
    end
  end

  def test_read_string_returns_nil_for_null_text_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x TEXT)"
      db.exec "INSERT INTO t VALUES (NULL)"
      val = db.query_one("SELECT x FROM t", as: String?)
      assert_nil val
    end
  end

  def test_read_string_raises_columntypemismatcherror_for_integer_column_value
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x INTEGER)"
      db.exec "INSERT INTO t VALUES (42)"
      assert_raises(DB::ColumnTypeMismatchError) do
        db.query_one("SELECT x FROM t", as: String?)
      end
    end
  end

  def test_read_int64_raises_db_columntypemismatcherror_for_null_value
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x INTEGER)"
      db.exec "INSERT INTO t VALUES (NULL)"
      assert_raises(DB::ColumnTypeMismatchError) do
        db.query_one("SELECT x FROM t", as: Int64)
      end
    end
  end

  def test_read_string_raises_db_columntypemismatcherror_for_null_value
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x TEXT)"
      db.exec "INSERT INTO t VALUES (NULL)"
      assert_raises(DB::ColumnTypeMismatchError) do
        db.query_one("SELECT x FROM t", as: String)
      end
    end
  end

  def test_read_float64_raises_db_columntypemismatcherror_for_null_value
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x REAL)"
      db.exec "INSERT INTO t VALUES (NULL)"
      assert_raises(DB::ColumnTypeMismatchError) do
        db.query_one("SELECT x FROM t", as: Float64)
      end
    end
  end

  def test_read_int32_works_for_pre_migration_not_null_default_0_column
    # read(Int32) calls read(Int64) — this now dispatches to our read(Int64.class)
    # which raises for nil. With the DEFAULT fix, pre-migration rows return 0 not nil.
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'test')"
      db.exec "ALTER TABLE t ADD COLUMN count INTEGER NOT NULL DEFAULT 0"
      val = db.query_one("SELECT count FROM t WHERE id = 1", as: Int32)
      assert_equal 0, val
    end
  end
end

