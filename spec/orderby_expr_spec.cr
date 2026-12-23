require "./spec_helper"

class OrderByExprTest < TPDBTest
  def setup_table(db)
    db.exec "CREATE TABLE t (a INT, b INT)"
    db.exec "INSERT INTO t VALUES (2, 10), (1, 20), (3, 5)"
  end

  def test_order_by_ordinal
    with_mem_db do |db|
      setup_table(db)
      assert_equal [1_i64, 2_i64, 3_i64], db.query_all("SELECT a, b FROM t ORDER BY 1", as: Int64)
      assert_equal [{3_i64, 5_i64}, {2_i64, 10_i64}, {1_i64, 20_i64}], db.query_all("SELECT a, b FROM t ORDER BY 2", as: {Int64, Int64})
    end
  end

  def test_order_by_ordinal_binds_output_column_not_expression
    with_mem_db do |db|
      db.exec "CREATE TABLE t (a INT, b INT)"
      db.exec "INSERT INTO t VALUES (3, 1), (1, 9), (2, 5)"
      # ORDER BY 1 sorts by a (first output), even though it coincides with no other rule
      rows = db.query_all("SELECT b, a FROM t ORDER BY 1", as: {Int64, Int64})
      assert_equal [{1_i64, 3_i64}, {5_i64, 2_i64}, {9_i64, 1_i64}], rows
      rows = db.query_all("SELECT b, a FROM t ORDER BY 2 DESC", as: {Int64, Int64})
      assert_equal [{1_i64, 3_i64}, {5_i64, 2_i64}, {9_i64, 1_i64}], rows
    end
  end

  def test_order_by_ordinal_out_of_range_errors
    with_mem_db do |db|
      setup_table(db)
      assert_raises(DB::Error) { db.query_all("SELECT a FROM t ORDER BY 2", as: Int64) }
      assert_raises(DB::Error) { db.query_all("SELECT a, b FROM t ORDER BY 3", as: Int64) }
      assert_raises(DB::Error) { db.query_all("SELECT a, b FROM t ORDER BY 0", as: Int64) }
    end
  end

  def test_order_by_expression_arithmetic
    with_mem_db do |db|
      setup_table(db)
      rows = db.query_all("SELECT a, b FROM t ORDER BY a + b", as: {Int64, Int64})
      assert_equal [{3_i64, 5_i64}, {2_i64, 10_i64}, {1_i64, 20_i64}], rows
      rows = db.query_all("SELECT a, b FROM t ORDER BY a + b DESC", as: {Int64, Int64})
      assert_equal [{1_i64, 20_i64}, {2_i64, 10_i64}, {3_i64, 5_i64}], rows
    end
  end

  def test_order_by_alias
    with_mem_db do |db|
      setup_table(db)
      rows = db.query_all("SELECT a AS x, b FROM t ORDER BY x DESC", as: {Int64, Int64})
      assert_equal [{3_i64, 5_i64}, {2_i64, 10_i64}, {1_i64, 20_i64}], rows
      rows = db.query_all("SELECT abs(a - 2) AS s FROM t ORDER BY s", as: Int64)
      assert_equal [0_i64, 1_i64, 1_i64], rows
    end
  end

  def test_order_by_case_when
    with_mem_db do |db|
      db.exec "CREATE TABLE t (a INT)"
      db.exec "INSERT INTO t VALUES (1), (2), (3), (4)"
      rows = db.query_all("SELECT a FROM t ORDER BY CASE WHEN a % 2 = 0 THEN 0 ELSE 1 END, a", as: Int64)
      assert_equal [2_i64, 4_i64, 1_i64, 3_i64], rows
      rows = db.query_all("SELECT a FROM t ORDER BY CASE a WHEN 1 THEN 2 WHEN 2 THEN 1 ELSE 3 END, a", as: Int64)
      assert_equal [2_i64, 1_i64, 3_i64, 4_i64], rows
    end
  end

  def test_order_by_function_and_parenthesized
    with_mem_db do |db|
      db.exec "CREATE TABLE t (a TEXT)"
      db.exec "INSERT INTO t VALUES ('bb'), ('a'), ('ccc')"
      rows = db.query_all("SELECT a FROM t ORDER BY LENGTH(a)", as: String)
      assert_equal ["a", "bb", "ccc"], rows
      rows = db.query_all("SELECT a FROM t ORDER BY (a)", as: String)
      assert_equal ["a", "bb", "ccc"], rows
    end
  end

  def test_order_by_multi_key_mixed
    with_mem_db do |db|
      db.exec "CREATE TABLE t (a INT, b INT)"
      db.exec "INSERT INTO t VALUES (1, 30), (1, 10), (2, 20), (1, 20)"
      rows = db.query_all("SELECT a, b FROM t ORDER BY a DESC, b ASC", as: {Int64, Int64})
      assert_equal [{2_i64, 20_i64}, {1_i64, 10_i64}, {1_i64, 20_i64}, {1_i64, 30_i64}], rows
      rows = db.query_all("SELECT a, b FROM t ORDER BY a + 0 DESC, 2 ASC", as: {Int64, Int64})
      assert_equal [{2_i64, 20_i64}, {1_i64, 10_i64}, {1_i64, 20_i64}, {1_i64, 30_i64}], rows
    end
  end

  def test_order_by_nulls_defaults_and_explicit
    with_mem_db do |db|
      db.exec "CREATE TABLE t (a INT, b INT)"
      db.exec "INSERT INTO t VALUES (1, 2), (2, NULL), (3, 1), (4, NULL)"
      assert_equal [2_i64, 4_i64, 3_i64, 1_i64], db.query_all("SELECT a, b FROM t ORDER BY b", as: Int64)
      assert_equal [1_i64, 3_i64, 2_i64, 4_i64], db.query_all("SELECT a, b FROM t ORDER BY b DESC", as: Int64)
      assert_equal [3_i64, 1_i64, 2_i64, 4_i64], db.query_all("SELECT a, b FROM t ORDER BY b ASC NULLS LAST", as: Int64)
      assert_equal [2_i64, 4_i64, 1_i64, 3_i64], db.query_all("SELECT a, b FROM t ORDER BY b DESC NULLS FIRST", as: Int64)
      assert_equal [2_i64, 4_i64, 3_i64, 1_i64], db.query_all("SELECT a, b FROM t ORDER BY b ASC NULLS FIRST", as: Int64)
      assert_equal [1_i64, 3_i64, 2_i64, 4_i64], db.query_all("SELECT a, b FROM t ORDER BY b DESC NULLS LAST", as: Int64)
      assert_equal [3_i64, 1_i64, 2_i64, 4_i64], db.query_all("SELECT a, b FROM t ORDER BY 2 ASC NULLS LAST", as: Int64)
    end
  end

  def test_order_by_colref_backcompat
    with_mem_db do |db|
      setup_table(db)
      assert_equal [1_i64, 2_i64, 3_i64], db.query_all("SELECT a FROM t ORDER BY t.a", as: Int64)
      assert_equal [3_i64, 2_i64, 1_i64], db.query_all("SELECT a FROM t ORDER BY t.a DESC", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64], db.query_all("SELECT a FROM t ORDER BY a ASC", as: Int64)
    end
  end

  def test_order_by_expression_with_distinct_and_window
    with_mem_db do |db|
      db.exec "CREATE TABLE t (a INT, b INT)"
      db.exec "INSERT INTO t VALUES (2, 10), (1, 20), (3, 5), (2, 10)"
      rows = db.query_all("SELECT DISTINCT a, b FROM t ORDER BY a + b DESC", as: {Int64, Int64})
      assert_equal [{1_i64, 20_i64}, {2_i64, 10_i64}, {3_i64, 5_i64}], rows
      rows = db.query_all("SELECT a, ROW_NUMBER() OVER (ORDER BY a + b DESC) AS rn FROM t ORDER BY rn", as: {Int64, Int64})
      assert_equal [{1_i64, 1_i64}, {2_i64, 2_i64}, {2_i64, 3_i64}, {3_i64, 4_i64}], rows
    end
  end

  def test_order_by_ordinal_with_group_by
    with_mem_db do |db|
      db.exec "CREATE TABLE t (a INT, b INT)"
      db.exec "INSERT INTO t VALUES (2, 10), (1, 20), (2, 5)"
      rows = db.query_all("SELECT a, SUM(b) AS s FROM t GROUP BY a ORDER BY 2 DESC", as: {Int64, Int64})
      assert_equal [{1_i64, 20_i64}, {2_i64, 15_i64}], rows
      rows = db.query_all("SELECT a, SUM(b) AS s FROM t GROUP BY a ORDER BY s", as: {Int64, Int64})
      assert_equal [{2_i64, 15_i64}, {1_i64, 20_i64}], rows
    end
  end
end
