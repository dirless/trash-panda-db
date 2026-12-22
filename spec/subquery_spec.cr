require "./spec_helper"

class SubSelectInFromTest < TPDBTest
  def test_select_from_a_simple_subquery
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t (id, name) VALUES (1, 'Alice')"
      db.exec "INSERT INTO t (id, name) VALUES (2, 'Bob')"

      names = [] of String
      db.query("SELECT sub.name FROM (SELECT id, name FROM t) AS sub") do |rs|
        rs.each { names << rs.read(String) }
      end
      assert_equal ["Alice", "Bob"], names.sort
    end
  end

  def test_where_on_subquery_result
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 10)"
      db.exec "INSERT INTO t (id, v) VALUES (2, 20)"
      db.exec "INSERT INTO t (id, v) VALUES (3, 30)"

      count = db.scalar("SELECT COUNT(*) FROM (SELECT id, v FROM t) AS sub WHERE sub.v > 15").as(Int64)
      assert_equal 2_i64, count
    end
  end

  def test_aggregate_on_subquery_result
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 5)"
      db.exec "INSERT INTO t (id, v) VALUES (2, 15)"
      db.exec "INSERT INTO t (id, v) VALUES (3, 25)"

      total = db.scalar("SELECT SUM(sub.v) FROM (SELECT v FROM t WHERE v > 10) AS sub").as(Int64)
      assert_equal 40_i64, total
    end
  end

  def test_subquery_can_itself_have_where
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, cat TEXT, v INTEGER)"
      db.exec "INSERT INTO t (id, cat, v) VALUES (1, 'a', 10)"
      db.exec "INSERT INTO t (id, cat, v) VALUES (2, 'a', 20)"
      db.exec "INSERT INTO t (id, cat, v) VALUES (3, 'b', 30)"

      count = db.scalar("SELECT COUNT(*) FROM (SELECT id, v FROM t WHERE cat = 'a') AS sub").as(Int64)
      assert_equal 2_i64, count
    end
  end

  def test_order_by_on_subquery_result
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 30)"
      db.exec "INSERT INTO t (id, v) VALUES (2, 10)"
      db.exec "INSERT INTO t (id, v) VALUES (3, 20)"

      vals = [] of Int64
      db.query("SELECT sub.v FROM (SELECT v FROM t) AS sub ORDER BY sub.v ASC") do |rs|
        rs.each { vals << rs.read(Int64) }
      end
      assert_equal [10_i64, 20_i64, 30_i64], vals
    end
  end

  def test_group_by_on_subquery_result
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, cat TEXT, v INTEGER)"
      db.exec "INSERT INTO t (id, cat, v) VALUES (1, 'a', 10)"
      db.exec "INSERT INTO t (id, cat, v) VALUES (2, 'a', 20)"
      db.exec "INSERT INTO t (id, cat, v) VALUES (3, 'b', 5)"

      totals = Hash(String, Int64).new
      db.query("SELECT sub.cat, SUM(sub.v) FROM (SELECT cat, v FROM t) AS sub GROUP BY sub.cat") do |rs|
        rs.each { totals[rs.read(String)] = rs.read(Int64) }
      end
      assert_equal 30_i64, totals["a"]
      assert_equal 5_i64, totals["b"]
    end
  end

  def test_unqualified_column_reference_in_outer_query
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t (id, name) VALUES (1, 'Alice')"

      name = db.query_one("SELECT name FROM (SELECT id, name FROM t) AS sub", as: String)
      assert_equal "Alice", name
    end
  end
end

