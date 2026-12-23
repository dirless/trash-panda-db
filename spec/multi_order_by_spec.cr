require "./spec_helper"

class MultiOrderByTest < TPDBTest
  private def setup_many(db)
    db.exec "CREATE TABLE t (a INT, b INT)"
    db.exec "INSERT INTO t VALUES (1, 2), (1, 1), (1, 3), (2, 2), (2, 1)"
  end

  def test_issue47_example_main_select
    with_mem_db do |db|
      setup_many(db)
      rows = db.query_all("SELECT a, b FROM t ORDER BY a ASC, b DESC", as: {Int64, Int64})
      assert_equal [{1_i64, 3_i64}, {1_i64, 2_i64}, {1_i64, 1_i64}, {2_i64, 2_i64}, {2_i64, 1_i64}], rows
    end
  end

  def test_mixed_directions_and_nulls_main_select
    with_mem_db do |db|
      db.exec "CREATE TABLE t (a INT, b INT)"
      db.exec "INSERT INTO t VALUES (1, NULL), (1, 2), (1, 1), (2, NULL), (2, 5)"
      rows = db.query_all("SELECT a, b FROM t ORDER BY a ASC, b DESC NULLS LAST", as: {Int64, Int64?})
      assert_equal [{1_i64, 2_i64}, {1_i64, 1_i64}, {1_i64, nil}, {2_i64, 5_i64}, {2_i64, nil}], rows
    end
  end

  def test_three_keys_main_select
    with_mem_db do |db|
      db.exec "CREATE TABLE t (a INT, b INT, c INT)"
      db.exec "INSERT INTO t VALUES (1, 1, 3), (1, 1, 1), (1, 2, 9), (1, 1, 2), (2, 0, 0)"
      rows = db.query_all("SELECT a, b, c FROM t ORDER BY a ASC, b ASC, c DESC", as: {Int64, Int64, Int64})
      assert_equal [{1_i64, 1_i64, 3_i64}, {1_i64, 1_i64, 2_i64}, {1_i64, 1_i64, 1_i64}, {1_i64, 2_i64, 9_i64}, {2_i64, 0_i64, 0_i64}], rows
    end
  end

  def test_ties_preserve_input_order_across_main_distinct_group_join_subquery
    with_mem_db do |db|
      db.exec "CREATE TABLE t (a INT, b INT, c INT)"
      inserts = (0...60).map { |i| "(#{i % 3}, #{i % 7}, #{i})" }
      db.exec "INSERT INTO t VALUES #{inserts.join(", ")}"
      expected = db.query_all("SELECT a, b, c FROM t", as: {Int64, Int64, Int64})
        .sort { |(a1, b1, _), (a2, b2, _)| a1 != a2 ? (a1 <=> a2) : (b2 <=> b1) }
      assert_equal expected, db.query_all("SELECT a, b, c FROM t ORDER BY a ASC, b DESC", as: {Int64, Int64, Int64})

      db.exec "CREATE TABLE u (a INT)"
      db.exec "INSERT INTO u VALUES (0), (1), (2)"
      assert_equal expected, db.query_all("SELECT t.a, t.b, t.c FROM t JOIN u ON u.a = t.a ORDER BY t.a ASC, t.b DESC", as: {Int64, Int64, Int64})
      assert_equal expected, db.query_all("SELECT a, b, c FROM (SELECT a, b, c FROM t) AS s ORDER BY a ASC, b DESC", as: {Int64, Int64, Int64})
      assert_equal expected, db.query_all("SELECT a, b, c FROM (SELECT a, b, c FROM t ORDER BY a ASC, b DESC) AS s", as: {Int64, Int64, Int64})

      distinct_rows = db.query_all("SELECT DISTINCT a, b FROM t ORDER BY a ASC, b DESC", as: {Int64, Int64})
      assert_equal expected.map { |a, b, _| {a, b} }.uniq, distinct_rows
      group_rows = db.query_all("SELECT a, b FROM t GROUP BY a, b ORDER BY a ASC, b DESC", as: {Int64, Int64})
      assert_equal expected.map { |a, b, _| {a, b} }.uniq, group_rows
    end
  end

  def test_ordinal_and_expression_multi_key_paths
    with_mem_db do |db|
      setup_many(db)
      expected = [{1_i64, 3_i64}, {1_i64, 2_i64}, {1_i64, 1_i64}, {2_i64, 2_i64}, {2_i64, 1_i64}]
      assert_equal expected, db.query_all("SELECT a, b FROM t ORDER BY 1 ASC, 2 DESC", as: {Int64, Int64})
      assert_equal expected, db.query_all("SELECT a, b FROM t ORDER BY a + 0 ASC, b DESC", as: {Int64, Int64})
      assert_equal expected, db.query_all("SELECT a AS x, b AS y FROM t ORDER BY x ASC, y DESC", as: {Int64, Int64})
      assert_equal expected, db.query_all("SELECT DISTINCT a, b FROM t ORDER BY a ASC, b DESC", as: {Int64, Int64})
      assert_equal expected, db.query_all("SELECT a, b FROM t GROUP BY a, b ORDER BY a ASC, b DESC", as: {Int64, Int64})
      assert_equal expected, db.query_all("SELECT a, b, ROW_NUMBER() OVER (ORDER BY a ASC, b DESC) AS rn FROM t ORDER BY a ASC, b DESC", as: {Int64, Int64, Int64}).map { |a, b, _| {a, b} }
    end
  end

  def test_window_order_by_multi_key
    with_mem_db do |db|
      db.exec "CREATE TABLE w (a INT, b INT, c INT)"
      db.exec "INSERT INTO w VALUES (1, 2, 30), (1, 2, 10), (1, 2, 20), (1, 3, 5), (2, 1, 7)"
      rows = db.query_all("SELECT a, b, c, ROW_NUMBER() OVER (PARTITION BY a ORDER BY b DESC, c ASC) AS rn FROM w", as: {Int64, Int64, Int64, Int64})
      partition1 = rows.select { |a, _, _, _| a == 1_i64 }.sort_by { |_, _, _, rn| rn }
      assert_equal [5_i64, 10_i64, 20_i64, 30_i64], partition1.map { |_, _, c, _| c }
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64], partition1.map { |_, _, _, rn| rn }
    end
  end
end
