require "./spec_helper"

class AggregateMultiColTest < TPDBTest
  def test_count_and_sum_two_columns_one_row
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      db.exec "INSERT INTO t (v) VALUES (30)"
      rows = db.query_all("SELECT COUNT(*), SUM(v) FROM t", as: {Int64, Int64})
      assert_equal [{3_i64, 60_i64}], rows
    end
  end

  def test_count_with_bare_column_one_row
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      db.exec "INSERT INTO t (v) VALUES (30)"
      rows = db.query_all("SELECT COUNT(*), v FROM t", as: {Int64, Int64})
      assert_equal 1, rows.size
      assert_equal 3_i64, rows[0][0]
    end
  end

  def test_bare_column_value_comes_from_a_row
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      rows = db.query_all("SELECT v, COUNT(*) FROM t", as: {Int64, Int64})
      assert_equal 1, rows.size
      assert_equal 2_i64, rows[0][1]
      assert(rows[0][0] == 10_i64 || rows[0][0] == 20_i64)
    end
  end

  def test_all_aggregate_functions_together
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      db.exec "INSERT INTO t (v) VALUES (30)"
      rows = db.query_all("SELECT COUNT(*), COUNT(v), SUM(v), AVG(v), MIN(v), MAX(v) FROM t", as: {Int64, Int64, Int64, Float64, Int64, Int64})
      assert_equal [{3_i64, 3_i64, 60_i64, 20.0, 10_i64, 30_i64}], rows
    end
  end

  def test_aggregate_expression_and_mixed_columns
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      rows = db.query_all("SELECT SUM(v) + 1, COUNT(*), v * 2 FROM t", as: {Int64, Int64, Int64})
      assert_equal 1, rows.size
      assert_equal 31_i64, rows[0][0]
      assert_equal 2_i64, rows[0][1]
      assert [20_i64, 40_i64].includes?(rows[0][2])
    end
  end

  def test_aggregate_over_empty_table_one_row
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      rows = db.query_all("SELECT COUNT(*), SUM(v), v FROM t", as: {Int64, Int64?, Int64?})
      assert_equal [{0_i64, nil, nil}], rows
    end
  end

  def test_aggregate_with_where_filters_group
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      db.exec "INSERT INTO t (v) VALUES (30)"
      rows = db.query_all("SELECT COUNT(*), SUM(v) FROM t WHERE v > 10", as: {Int64, Int64})
      assert_equal [{2_i64, 50_i64}], rows
    end
  end

  def test_aggregate_in_where_errors
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      assert_raises_matching(DB::Error, /aggregate/) do
        db.query_all("SELECT v FROM t WHERE SUM(v) > 10", as: Int64)
      end
      assert_raises_matching(DB::Error, /aggregate/) do
        db.query_all("SELECT COUNT(*) FROM t WHERE COUNT(*) > 1", as: Int64)
      end
    end
  end

  def test_aggregate_in_group_by_errors
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      assert_raises_matching(DB::Error, /aggregate/) do
        db.query_all("SELECT v, COUNT(*) FROM t GROUP BY SUM(v)", as: {Int64, Int64})
      end
    end
  end

  def test_having_without_group_by_pass_and_fail
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      rows = db.query_all("SELECT COUNT(*), SUM(v) FROM t HAVING COUNT(*) >= 2", as: {Int64, Int64})
      assert_equal [{2_i64, 30_i64}], rows
      rows = db.query_all("SELECT COUNT(*), SUM(v) FROM t HAVING COUNT(*) > 5", as: {Int64, Int64})
      assert_equal [] of {Int64, Int64}, rows
      rows = db.query_all("SELECT COUNT(*) FROM t HAVING SUM(v) > 100", as: Int64)
      assert_equal [] of Int64, rows
    end
  end

  def test_having_with_group_by_filters_groups
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g TEXT, v INTEGER)"
      db.exec "INSERT INTO t (g, v) VALUES ('a', 10)"
      db.exec "INSERT INTO t (g, v) VALUES ('a', 20)"
      db.exec "INSERT INTO t (g, v) VALUES ('b', 5)"
      rows = db.query_all("SELECT g, SUM(v) FROM t GROUP BY g HAVING SUM(v) > 10 ORDER BY g", as: {String, Int64})
      assert_equal [{"a", 30_i64}], rows
    end
  end

  def test_aggregate_only_in_order_by_one_row
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      rows = db.query_all("SELECT v FROM t ORDER BY SUM(v)", as: Int64)
      assert_equal 1, rows.size
      assert [10_i64, 20_i64].includes?(rows[0])
    end
  end

  def test_aggregate_with_star_and_qualified_star
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      rows = db.query_all("SELECT *, COUNT(*) FROM t", as: {Int64, Int64, Int64})
      assert_equal 1, rows.size
      assert_equal 2_i64, rows[0][2]
      rows = db.query_all("SELECT t.*, COUNT(*) FROM t", as: {Int64, Int64, Int64})
      assert_equal 1, rows.size
      assert_equal 2_i64, rows[0][2]
    end
  end

  def test_aggregate_multi_col_with_limit
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      rows = db.query_all("SELECT COUNT(*), SUM(v) FROM t LIMIT 0", as: {Int64, Int64})
      assert_equal [] of {Int64, Int64}, rows
    end
  end

  def test_aggregate_multi_col_join
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY, a_id INTEGER, w INTEGER)"
      db.exec "INSERT INTO a (id, v) VALUES (1, 10)"
      db.exec "INSERT INTO b (a_id, w) VALUES (1, 100)"
      db.exec "INSERT INTO b (a_id, w) VALUES (1, 200)"
      rows = db.query_all("SELECT COUNT(*), SUM(b.w), a.v FROM a JOIN b ON b.a_id = a.id", as: {Int64, Int64, Int64})
      assert_equal 1, rows.size
      assert_equal 2_i64, rows[0][0]
      assert_equal 300_i64, rows[0][1]
      assert_equal 10_i64, rows[0][2]
    end
  end

  def test_aggregate_multi_col_subquery_from
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      db.exec "INSERT INTO t (v) VALUES (30)"
      rows = db.query_all("SELECT COUNT(*), SUM(sub.v) FROM (SELECT v FROM t) AS sub", as: {Int64, Int64})
      assert_equal [{3_i64, 60_i64}], rows
    end
  end

  def test_window_aggregate_not_treated_as_group_aggregate
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      rows = db.query_all("SELECT v, SUM(v) OVER () FROM t ORDER BY v", as: {Int64, Int64})
      assert_equal [{10_i64, 30_i64}, {20_i64, 30_i64}], rows
    end
  end

  def test_aggregate_inside_scalar_function
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.exec "INSERT INTO t (v) VALUES (20)"
      rows = db.query_all("SELECT ABS(SUM(v)), COUNT(*) FROM t", as: {Int64, Int64})
      assert_equal [{30_i64, 2_i64}], rows
      rows = db.query_all("SELECT COALESCE(SUM(v), 0), COUNT(*) FROM t", as: {Int64, Int64})
      assert_equal [{30_i64, 2_i64}], rows
    end
  end

  def test_col_names_for_multi_col_aggregate
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (10)"
      db.query("SELECT COUNT(*) AS n, SUM(v) AS s FROM t") do |rs|
        assert_equal ["n", "s"], rs.column_names
      end
    end
  end
end
