require "./spec_helper"

class SqlCompoundSelectTest < TPDBTest
  private def setup_tables(db)
    db.exec("CREATE TABLE t (n INTEGER)")
    db.exec("INSERT INTO t VALUES (1), (2), (3)")
    db.exec("CREATE TABLE u (n INTEGER)")
    db.exec("INSERT INTO u VALUES (2), (4)")
  end

  def test_union_all_keeps_duplicates
    with_mem_db do |db|
      setup_tables(db)
      assert_equal [1_i64, 2_i64, 3_i64, 2_i64, 4_i64], db.query_all("SELECT n FROM t UNION ALL SELECT n FROM u", as: Int64)
    end
  end

  def test_union_dedups_with_nulls_equal
    with_mem_db do |db|
      db.exec("CREATE TABLE t (n INTEGER)")
      db.exec("INSERT INTO t VALUES (1), (NULL), (2)")
      assert_equal [1_i64, 2_i64], db.query_all("SELECT n FROM t WHERE n IS NOT NULL UNION SELECT n FROM t WHERE n > 1 ORDER BY 1", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT COUNT(*) FROM (SELECT n FROM t UNION SELECT n FROM t WHERE n IS NULL) WHERE n IS NULL", as: Int64)
    end
  end

  def test_union_numeric_canonical
    with_mem_db do |db|
      assert_equal [1_i64], db.query_all("SELECT 1 UNION SELECT 1.0", as: Int64)
    end
  end

  def test_intersect
    with_mem_db do |db|
      setup_tables(db)
      assert_equal [2_i64], db.query_all("SELECT n FROM t INTERSECT SELECT n FROM u", as: Int64)
    end
  end

  def test_except
    with_mem_db do |db|
      setup_tables(db)
      assert_equal [1_i64, 3_i64], db.query_all("SELECT n FROM t EXCEPT SELECT n FROM u ORDER BY 1", as: Int64)
    end
  end

  def test_column_count_mismatch_raises
    with_mem_db do |db|
      setup_tables(db)
      assert_raises_matching(DB::Error, /same number of result columns/) do
        db.query_all("SELECT n FROM t UNION SELECT n, n FROM t", as: Int64)
      end
    end
  end

  def test_trailing_order_by_and_limit
    with_mem_db do |db|
      setup_tables(db)
      assert_equal [4_i64, 3_i64], db.query_all("SELECT n FROM t UNION ALL SELECT n FROM u ORDER BY 1 DESC LIMIT 2", as: Int64)
      assert_equal [3_i64, 2_i64], db.query_all("SELECT n FROM t UNION ALL SELECT n FROM u ORDER BY n DESC LIMIT 1, 2", as: Int64)
    end
  end

  def test_chained_compounds_left_associative
    with_mem_db do |db|
      assert_equal [1_i64, 1_i64], db.query_all("SELECT 1 UNION SELECT 1 UNION ALL SELECT 1", as: Int64)
      assert_equal [1_i64], db.query_all("SELECT 1 UNION ALL SELECT 2 EXCEPT SELECT 2", as: Int64)
    end
  end

  def test_compound_in_subquery_and_from
    with_mem_db do |db|
      setup_tables(db)
      assert_equal [2_i64, 3_i64], db.query_all("SELECT n FROM t WHERE n IN (SELECT n FROM u UNION ALL SELECT 3) ORDER BY n", as: Int64)
      assert_equal [1_i64, 2_i64, 2_i64, 3_i64, 4_i64], db.query_all("SELECT n FROM (SELECT n FROM t UNION ALL SELECT n FROM u) ORDER BY n", as: Int64)
    end
  end

  def test_compound_scalar_subquery
    with_mem_db do |db|
      setup_tables(db)
      assert_equal 3_i64, db.query_one("SELECT (SELECT MAX(n) FROM t UNION ALL SELECT 1)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT (SELECT 1 UNION ALL SELECT 2)", as: Int64)
    end
  end

  def test_insert_into_select_compound
    with_mem_db do |db|
      setup_tables(db)
      db.exec("CREATE TABLE v (n INTEGER)")
      db.exec("INSERT INTO v SELECT n FROM t UNION ALL SELECT 99")
      assert_equal [1_i64, 2_i64, 3_i64, 99_i64], db.query_all("SELECT n FROM v ORDER BY n", as: Int64)
    end
  end
end
