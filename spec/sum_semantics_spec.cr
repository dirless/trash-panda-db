require "./spec_helper"

class SumSemanticsTest < TPDBTest
  def test_sum_over_ints_stays_int
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      [1, 2, 3].each { |v| db.exec "INSERT INTO t (v) VALUES (?)", v }
      assert_equal 6_i64, db.query_one("SELECT SUM(v) FROM t", as: Int64)
      assert_raises DB::Error do
        db.query_one("SELECT SUM(v) FROM t", as: Float64)
      end rescue nil
      val = db.scalar("SELECT SUM(v) FROM t")
      assert val.is_a?(Int64), "expected Int64, got #{val.class}"
    end
  end

  def test_sum_mixed_int_and_float_is_float
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v REAL)"
      db.exec "INSERT INTO t (v) VALUES (1)"
      db.exec "INSERT INTO t (v) VALUES (2.5)"
      assert_in_delta 3.5, db.query_one("SELECT SUM(v) FROM t", as: Float64), 1e-9
      val = db.scalar("SELECT SUM(v) FROM t")
      assert val.is_a?(Float64), "expected Float64, got #{val.class}"
    end
  end

  def test_sum_all_null_and_empty_are_null
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      assert_nil db.query_one("SELECT SUM(v) FROM t", as: Int64?)
      db.exec "INSERT INTO t (v) VALUES (NULL)"
      db.exec "INSERT INTO t (v) VALUES (NULL)"
      assert_nil db.query_one("SELECT SUM(v) FROM t", as: Int64?)
    end
  end

  def test_sum_text_numeric_coercion
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES ('12')"
      db.exec "INSERT INTO t (v) VALUES ('3')"
      val = db.scalar("SELECT SUM(v) FROM t")
      assert val.is_a?(Int64), "expected Int64 for lossless integer TEXT, got #{val.class}"
      assert_equal 15_i64, val

      db.exec "DELETE FROM t"
      db.exec "INSERT INTO t (v) VALUES ('abc')"
      val = db.scalar("SELECT SUM(v) FROM t")
      assert val.is_a?(Float64)
      assert_in_delta 0.0, val.as(Float64), 1e-9

      db.exec "DELETE FROM t"
      db.exec "INSERT INTO t (v) VALUES ('2.5')"
      val = db.scalar("SELECT SUM(v) FROM t")
      assert val.is_a?(Float64)
      assert_in_delta 2.5, val.as(Float64), 1e-9

      db.exec "DELETE FROM t"
      db.exec "INSERT INTO t (v) VALUES ('12abc')"
      val = db.scalar("SELECT SUM(v) FROM t")
      assert val.is_a?(Float64), "expected Float64 for trailing-junk TEXT, got #{val.class}"
      assert_in_delta 12.0, val.as(Float64), 1e-9
    end
  end

  def test_sum_group_by_null_group
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g TEXT, v INTEGER)"
      db.exec "INSERT INTO t (g, v) VALUES ('a', NULL)"
      db.exec "INSERT INTO t (g, v) VALUES ('b', 5)"
      rows = db.query_all "SELECT g, SUM(v) FROM t GROUP BY g ORDER BY g", as: {String, Int64?}
      assert_equal [{"a", nil}, {"b", 5_i64}], rows
    end
  end

  def test_sum_integer_overflow_promotes_to_float
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (?)", Int64::MAX
      db.exec "INSERT INTO t (v) VALUES (1)"
      val = db.scalar("SELECT SUM(v) FROM t")
      assert val.is_a?(Float64), "expected Float64 on overflow, got #{val.class}"
      assert_in_delta 9.223372036854776e18, val.as(Float64), 1e3
    end
  end

  def test_sum_window_keeps_float_and_int_typing
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v REAL)"
      db.exec "INSERT INTO t (v) VALUES (1.5)"
      db.exec "INSERT INTO t (v) VALUES (2.5)"
      rows = db.query_all "SELECT SUM(v) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) FROM t ORDER BY id", as: Float64
      assert_in_delta 1.5, rows[0], 1e-9
      assert_in_delta 4.0, rows[1], 1e-9

      db.exec "DELETE FROM t"
      db.exec "INSERT INTO t (v) VALUES (1)"
      db.exec "INSERT INTO t (v) VALUES (2)"
      rows = db.query_all "SELECT SUM(v) OVER () FROM t", as: Int64
      rows.each { |r| assert_equal 3_i64, r }
    end
  end

  def test_window_sum_float_not_truncated_and_keeps_type
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v REAL)"
      db.exec "INSERT INTO t (v) VALUES (1.5)"
      db.exec "INSERT INTO t (v) VALUES (2.25)"
      rows = db.query_all "SELECT SUM(v) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) FROM t ORDER BY id", as: Float64
      assert_in_delta 1.5, rows[0], 1e-9
      assert_in_delta 3.75, rows[1], 1e-9

      val = db.scalar("SELECT SUM(v) OVER () FROM t LIMIT 1")
      assert val.is_a?(Float64), "expected Float64 for float SUM window, got #{val.class}"
      assert_in_delta 3.75, val.as(Float64), 1e-9

    end
  end

  def test_window_sum_mixed_int_and_float_is_float_all_int_is_int
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES (1)"
      db.exec "INSERT INTO t (v) VALUES (2.5)"
      val = db.scalar("SELECT SUM(v) OVER () FROM t LIMIT 1")
      assert val.is_a?(Float64), "expected Float64 for mixed SUM window, got #{val.class}"
      assert_in_delta 3.5, val.as(Float64), 1e-9

      db.exec "DELETE FROM t"
      db.exec "INSERT INTO t (v) VALUES (1)"
      db.exec "INSERT INTO t (v) VALUES (2)"
      val = db.scalar("SELECT SUM(v) OVER () FROM t LIMIT 1")
      assert val.is_a?(Int64), "expected Int64 for all-int SUM window, got #{val.class}"
      assert_equal 3_i64, val
    end
  end

  def test_avg_counts_only_numeric_values_scan_path
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES ('abc')"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (NULL)"
      assert_in_delta 10.0, db.query_one("SELECT AVG(v) FROM t", as: Float64), 1e-9

      db.exec "DELETE FROM t"
      db.exec "INSERT INTO t (v) VALUES ('12')"
      db.exec "INSERT INTO t (v) VALUES (10)"
      assert_in_delta 11.0, db.query_one("SELECT AVG(v) FROM t", as: Float64), 1e-9

      db.exec "DELETE FROM t"
      db.exec "INSERT INTO t (v) VALUES ('abc')"
      db.exec "INSERT INTO t (v) VALUES (NULL)"
      assert_nil db.query_one("SELECT AVG(v) FROM t", as: Float64?)
    end
  end

  def test_avg_counts_only_numeric_values_group_by_and_window
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g TEXT, v TEXT)"
      db.exec "INSERT INTO t (g, v) VALUES ('a', 'abc')"
      db.exec "INSERT INTO t (g, v) VALUES ('a', 10)"
      db.exec "INSERT INTO t (g, v) VALUES ('a', NULL)"
      db.exec "INSERT INTO t (g, v) VALUES ('b', 5)"
      db.exec "INSERT INTO t (g, v) VALUES ('b', 15)"
      rows = db.query_all "SELECT g, AVG(v) FROM t GROUP BY g ORDER BY g", as: {String, Float64}
      assert_in_delta 10.0, rows[0][1], 1e-9
      assert_in_delta 10.0, rows[1][1], 1e-9

      rows = db.query_all "SELECT AVG(v) OVER (PARTITION BY g) FROM t WHERE g = 'a'", as: Float64
      rows.each { |a| assert_in_delta 10.0, a, 1e-9 }
    end
  end

  def test_window_count_col_counts_non_null_only
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (1)"
      db.exec "INSERT INTO t (v) VALUES (NULL)"
      db.exec "INSERT INTO t (v) VALUES (3)"
      rows = db.query_all "SELECT COUNT(v) OVER () FROM t", as: Int64
      rows.each { |c| assert_equal 2_i64, c }
      rows = db.query_all "SELECT COUNT(*) OVER () FROM t", as: Int64
      rows.each { |c| assert_equal 3_i64, c }

      assert_equal 2_i64, db.query_one("SELECT COUNT(v) FROM t", as: Int64)
      db.exec "CREATE TABLE u (id INTEGER PRIMARY KEY, g TEXT, v INTEGER)"
      db.exec "INSERT INTO u (g, v) VALUES ('a', 1)"
      db.exec "INSERT INTO u (g, v) VALUES ('a', NULL)"
      rows = db.query_all "SELECT g, COUNT(v) FROM u GROUP BY g", as: {String, Int64}
      assert_equal [{"a", 1_i64}], rows
    end
  end
end
