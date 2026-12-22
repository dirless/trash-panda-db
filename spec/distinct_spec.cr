require "./spec_helper"

class SelectDistinctTest < TPDBTest
  def test_deduplicates_rows_from_a_full_table_scan
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, color TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'red')"
      db.exec "INSERT INTO t VALUES (2, 'blue')"
      db.exec "INSERT INTO t VALUES (3, 'red')"
      db.exec "INSERT INTO t VALUES (4, 'blue')"
      db.exec "INSERT INTO t VALUES (5, 'green')"

      rows = db.query_all("SELECT DISTINCT color FROM t", as: String)
      assert_equal ["blue", "green", "red"], rows.sort
    end
  end

  def test_returns_all_rows_when_all_are_already_unique
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'a')"
      db.exec "INSERT INTO t VALUES (2, 'b')"
      db.exec "INSERT INTO t VALUES (3, 'c')"

      rows = db.query_all("SELECT DISTINCT v FROM t", as: String)
      assert_equal ["a", "b", "c"], rows.sort
    end
  end

  def test_deduplicates_multi_column_projections
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'x', 'y')"
      db.exec "INSERT INTO t VALUES (2, 'x', 'y')"
      db.exec "INSERT INTO t VALUES (3, 'x', 'z')"

      rows = db.query_all("SELECT DISTINCT a, b FROM t", as: {String, String})
      assert_equal 2, rows.size
      assert_includes(rows, {"x", "y"})
      assert_includes(rows, {"x", "z"})
    end
  end

  def test_works_with_where_clause
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, dept TEXT, name TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'eng', 'alice')"
      db.exec "INSERT INTO t VALUES (2, 'eng', 'bob')"
      db.exec "INSERT INTO t VALUES (3, 'eng', 'alice')"
      db.exec "INSERT INTO t VALUES (4, 'hr', 'carol')"

      rows = db.query_all("SELECT DISTINCT name FROM t WHERE dept = 'eng'", as: String)
      assert_equal ["alice", "bob"], rows.sort
    end
  end

  def test_works_with_order_by
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'b')"
      db.exec "INSERT INTO t VALUES (2, 'a')"
      db.exec "INSERT INTO t VALUES (3, 'b')"
      db.exec "INSERT INTO t VALUES (4, 'c')"

      rows = db.query_all("SELECT DISTINCT v FROM t ORDER BY v ASC", as: String)
      assert_equal ["a", "b", "c"], rows
    end
  end

  def test_works_with_limit
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'a')"
      db.exec "INSERT INTO t VALUES (2, 'b')"
      db.exec "INSERT INTO t VALUES (3, 'a')"
      db.exec "INSERT INTO t VALUES (4, 'c')"
      db.exec "INSERT INTO t VALUES (5, 'b')"

      rows = db.query_all("SELECT DISTINCT v FROM t ORDER BY v ASC LIMIT 2", as: String)
      assert_equal ["a", "b"], rows
    end
  end

  def test_handles_null_values_two_nulls_count_as_one_distinct_value
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (1, NULL)"
      db.exec "INSERT INTO t VALUES (2, NULL)"
      db.exec "INSERT INTO t VALUES (3, 'x')"

      rows = db.query_all("SELECT DISTINCT v FROM t", as: String?)
      assert_equal 2, rows.size
      assert_includes rows, nil
      assert_includes rows, "x"
    end
  end

  def test_is_equivalent_to_select_without_distinct_when_all_rows_are_unique
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      5.times { |i| db.exec "INSERT INTO t VALUES (?, ?)", i + 1, i + 1 }

      plain = db.query_all("SELECT v FROM t ORDER BY v", as: Int64)
      distinct = db.query_all("SELECT DISTINCT v FROM t ORDER BY v", as: Int64)
      assert_equal plain, distinct
    end
  end
end

