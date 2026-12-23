require "./spec_helper"

class CaseExprTest < TPDBTest
  def test_searched_case_first_match
    with_mem_db do |db|
      assert_equal "big", db.query_one("SELECT CASE WHEN 10 > 5 THEN 'big' WHEN 10 > 1 THEN 'mid' ELSE 'small' END", as: String)
    end
  end

  def test_searched_case_else
    with_mem_db do |db|
      assert_equal "small", db.query_one("SELECT CASE WHEN 1 > 5 THEN 'big' ELSE 'small' END", as: String)
    end
  end

  def test_searched_case_no_else_null
    with_mem_db do |db|
      assert_nil db.scalar("SELECT CASE WHEN 0 THEN 'x' END")
    end
  end

  def test_simple_case_matches
    with_mem_db do |db|
      assert_equal "one", db.query_one("SELECT CASE 1 WHEN 1 THEN 'one' WHEN 2 THEN 'two' ELSE 'other' END", as: String)
    end
  end

  def test_simple_case_else
    with_mem_db do |db|
      assert_equal "other", db.query_one("SELECT CASE 9 WHEN 1 THEN 'one' ELSE 'other' END", as: String)
    end
  end

  def test_simple_case_no_else_null
    with_mem_db do |db|
      assert_nil db.scalar("SELECT CASE 9 WHEN 1 THEN 'one' END")
    end
  end

  def test_simple_case_null_never_matches
    with_mem_db do |db|
      assert_equal "else", db.query_one("SELECT CASE NULL WHEN NULL THEN 'null' ELSE 'else' END", as: String)
      assert_equal "else", db.query_one("SELECT CASE 1 WHEN NULL THEN 'x' ELSE 'else' END", as: String)
    end
  end

  def test_nested_case
    with_mem_db do |db|
      sql = "SELECT CASE WHEN 1 THEN CASE WHEN 0 THEN 'a' ELSE 'b' END ELSE 'c' END"
      assert_equal "b", db.query_one(sql, as: String)
    end
  end

  def test_case_in_where
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER, label TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'a')"
      db.exec "INSERT INTO t VALUES (2, 'bb')"
      db.exec "INSERT INTO t VALUES (3, 'ccc')"
      assert_equal 2_i64, db.query_one("SELECT n FROM t WHERE CASE WHEN n > 1 THEN 1 ELSE 0 END = 1 AND n = 2", as: Int64)
    end
  end

  def test_case_in_aggregate_arg
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      db.exec "INSERT INTO t VALUES (1)"
      db.exec "INSERT INTO t VALUES (10)"
      db.exec "INSERT INTO t VALUES (100)"
      assert_equal 110_i64, db.query_one("SELECT SUM(CASE WHEN n > 5 THEN n ELSE 0 END) FROM t", as: Int64)
    end
  end

  def test_case_in_group_by_expression
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      db.exec "INSERT INTO t VALUES (1)"
      db.exec "INSERT INTO t VALUES (2)"
      db.exec "INSERT INTO t VALUES (10)"
      db.exec "INSERT INTO t VALUES (20)"
      total = db.query_one("SELECT SUM(c) FROM (SELECT COUNT(*) AS c FROM t GROUP BY CASE WHEN n > 5 THEN 'big' ELSE 'small' END) AS sub", as: Int64)
      assert_equal 4_i64, total
    end
  end

  def test_case_operand_of_add
    with_mem_db do |db|
      assert_equal 6_i64, db.query_one("SELECT CASE WHEN 1 THEN 5 ELSE 0 END + 1", as: Int64)
      assert_equal 6_i64, db.query_one("SELECT 1 + CASE WHEN 1 THEN 5 ELSE 0 END", as: Int64)
    end
  end

  def test_case_in_function_arg
    with_mem_db do |db|
      assert_equal 3_i64, db.query_one("SELECT LENGTH(CASE WHEN 1 THEN 'abc' ELSE 'x' END)", as: Int64)
    end
  end

  def test_case_with_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      db.exec "INSERT INTO t VALUES (3)"
      assert_equal "eq3", db.query_one("SELECT CASE n WHEN 3 THEN 'eq3' ELSE 'ne' END FROM t", as: String)
      assert_equal "big", db.query_one("SELECT CASE WHEN n >= 3 THEN 'big' ELSE 'small' END FROM t", as: String)
    end
  end
end
