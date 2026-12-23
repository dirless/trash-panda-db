require "./spec_helper"

class SqlCteTest < TPDBTest
  private def setup_tables(db)
    db.exec("CREATE TABLE t (n INTEGER)")
    db.exec("INSERT INTO t VALUES (1), (2), (3)")
    db.exec("CREATE TABLE u (n INTEGER, m TEXT)")
    db.exec("INSERT INTO u VALUES (2, 'two'), (4, 'four')")
  end

  def test_basic_cte_in_from
    with_mem_db do |db|
      setup_tables(db)
      assert_equal [1_i64, 2_i64, 3_i64], db.query_all("WITH c(x) AS (SELECT n FROM t) SELECT x FROM c ORDER BY x", as: Int64)
      assert_equal [2_i64, 3_i64], db.query_all("WITH c(x) AS (SELECT n FROM t) SELECT x FROM c WHERE x > 1 ORDER BY x", as: Int64)
    end
  end

  def test_cte_without_explicit_columns_and_chained
    with_mem_db do |db|
      setup_tables(db)
      assert_equal [2_i64], db.query_all("WITH c AS (SELECT n FROM t), d AS (SELECT n FROM c WHERE n > 1) SELECT n FROM d WHERE n = 2", as: Int64)
    end
  end

  def test_cte_in_join_both_sides
    with_mem_db do |db|
      setup_tables(db)
      assert_equal [1_i64, 2_i64, 3_i64], db.query_all("WITH c(x) AS (SELECT n FROM t) SELECT t.n FROM t JOIN c ON c.x = t.n ORDER BY t.n", as: Int64)
      assert_equal [2_i64], db.query_all("WITH c(x) AS (SELECT n FROM t) SELECT x FROM c JOIN u ON u.n = c.x", as: Int64)
    end
  end

  def test_cte_in_in_and_scalar_subqueries
    with_mem_db do |db|
      setup_tables(db)
      assert_equal [2_i64], db.query_all("SELECT n FROM t WHERE n IN (WITH c(x) AS (SELECT n FROM u) SELECT x FROM c)", as: Int64)
      assert_equal 3_i64, db.query_one("SELECT (WITH c(x) AS (SELECT MAX(n) FROM t) SELECT x FROM c)", as: Int64)
    end
  end

  def test_cte_feeding_compound_and_vice_versa
    with_mem_db do |db|
      setup_tables(db)
      assert_equal [2_i64], db.query_all("WITH c(x) AS (SELECT n FROM t) SELECT x FROM c INTERSECT SELECT n FROM u", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64], db.query_all("WITH c(x) AS (SELECT n FROM t UNION ALL SELECT 9) SELECT x FROM c WHERE x < 9 ORDER BY x", as: Int64)
    end
  end

  def test_recursive_cte_counter
    with_mem_db do |db|
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64], db.query_all("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt WHERE x < 5) SELECT x FROM cnt", as: Int64)
    end
  end

  def test_recursive_cte_limit
    with_mem_db do |db|
      # M-27: a plain outer LIMIT bounds recursive materialization, so an
      # otherwise unbounded recursion returns just the requested prefix.
      assert_equal [1_i64, 2_i64, 3_i64], db.query_all("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt) SELECT x FROM cnt LIMIT 3", as: Int64)
      # LIMIT 0 / OFFSET consume nothing beyond the requested window.
      assert_equal [] of Int64, db.query_all("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt) SELECT x FROM cnt LIMIT 0", as: Int64)
      assert_equal [3_i64, 4_i64], db.query_all("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt) SELECT x FROM cnt LIMIT 2 OFFSET 2", as: Int64)
      # Without a bounding outer LIMIT the recursion cap still errors.
      assert_raises_matching(DB::Error, /recursive CTE/) do
        db.query_all("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt) SELECT COUNT(*) FROM cnt", as: Int64)
      end
      # DISTINCT/ORDER BY/WHERE cannot be capped as a pure prefix.
      assert_raises_matching(DB::Error, /recursive CTE/) do
        db.query_all("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt) SELECT DISTINCT x FROM cnt LIMIT 3", as: Int64)
      end
    end
  end

  def test_with_insert_update_delete
    with_mem_db do |db|
      setup_tables(db)
      db.exec("WITH c(x) AS (SELECT n FROM t) INSERT INTO u SELECT x, 'x' FROM c")
      assert_equal [1_i64, 2_i64, 2_i64, 3_i64, 4_i64], db.query_all("SELECT n FROM u ORDER BY n", as: Int64)
      db.exec("WITH c(x) AS (SELECT 9) UPDATE t SET n = 9 WHERE n IN (SELECT x FROM c)")
      assert_equal [1_i64, 2_i64, 3_i64], db.query_all("SELECT n FROM t ORDER BY n", as: Int64)
      db.exec("WITH c(x) AS (SELECT 2) DELETE FROM t WHERE n IN (SELECT x FROM c)")
      assert_equal [1_i64, 3_i64], db.query_all("SELECT n FROM t ORDER BY n", as: Int64)
    end
  end

  def test_cte_shadows_real_table
    with_mem_db do |db|
      setup_tables(db)
      assert_equal [99_i64], db.query_all("WITH t(x) AS (SELECT 99) SELECT x FROM t", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64], db.query_all("SELECT n FROM t ORDER BY n", as: Int64)
    end
  end

  def test_multiple_statements_still_rejected
    with_mem_db do |db|
      setup_tables(db)
      assert_raises_matching(DB::Error, /single statement/) do
        db.query_all("SELECT n FROM t; SELECT n FROM t", as: Int64)
      end
    end
  end
end
