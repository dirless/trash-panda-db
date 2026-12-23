require "./spec_helper"

class GroupByHavingBasicGroupByTest < TPDBTest
  def test_groups_rows_and_applies_aggregate
    with_mem_db do |db|
      db.exec "CREATE TABLE orders (id INTEGER PRIMARY KEY, category TEXT, amount INTEGER)"
      db.exec "INSERT INTO orders (id, category, amount) VALUES (1, 'A', 100)"
      db.exec "INSERT INTO orders (id, category, amount) VALUES (2, 'A', 200)"
      db.exec "INSERT INTO orders (id, category, amount) VALUES (3, 'B', 50)"

      totals = Hash(String, Int64).new
      db.query("SELECT category, SUM(amount) FROM orders GROUP BY category") do |rs|
        rs.each { totals[rs.read(String)] = rs.read(Int64) }
      end
      assert_equal 300_i64, totals["A"]
      assert_equal 50_i64, totals["B"]
    end
  end

  def test_count_per_group
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g TEXT)"
      db.exec "INSERT INTO t (id, g) VALUES (1, 'x')"
      db.exec "INSERT INTO t (id, g) VALUES (2, 'x')"
      db.exec "INSERT INTO t (id, g) VALUES (3, 'y')"

      counts = Hash(String, Int64).new
      db.query("SELECT g, COUNT(*) FROM t GROUP BY g") do |rs|
        rs.each { counts[rs.read(String)] = rs.read(Int64) }
      end
      assert_equal 2_i64, counts["x"]
      assert_equal 1_i64, counts["y"]
    end
  end

  def test_max_and_min_per_group
    with_mem_db do |db|
      db.exec "CREATE TABLE scores (id INTEGER PRIMARY KEY, player TEXT, score INTEGER)"
      db.exec "INSERT INTO scores (id, player, score) VALUES (1, 'Alice', 80)"
      db.exec "INSERT INTO scores (id, player, score) VALUES (2, 'Alice', 95)"
      db.exec "INSERT INTO scores (id, player, score) VALUES (3, 'Bob', 70)"
      db.exec "INSERT INTO scores (id, player, score) VALUES (4, 'Bob', 90)"

      maxes = Hash(String, Int64).new
      db.query("SELECT player, MAX(score) FROM scores GROUP BY player") do |rs|
        rs.each { maxes[rs.read(String)] = rs.read(Int64) }
      end
      assert_equal 95_i64, maxes["Alice"]
      assert_equal 90_i64, maxes["Bob"]

      mins = Hash(String, Int64).new
      db.query("SELECT player, MIN(score) FROM scores GROUP BY player") do |rs|
        rs.each { mins[rs.read(String)] = rs.read(Int64) }
      end
      assert_equal 80_i64, mins["Alice"]
      assert_equal 70_i64, mins["Bob"]
    end
  end

  def test_max_and_min_over_three_values_per_group
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g TEXT, v INTEGER)"
      db.exec "INSERT INTO t (id, g, v) VALUES (1, 'a', 5)"
      db.exec "INSERT INTO t (id, g, v) VALUES (2, 'a', 7)"
      db.exec "INSERT INTO t (id, g, v) VALUES (3, 'a', 9)"
      assert_equal 9_i64, db.scalar("SELECT MAX(v) FROM t GROUP BY g").as(Int64)
      assert_equal 5_i64, db.scalar("SELECT MIN(v) FROM t GROUP BY g").as(Int64)
    end
  end

  def test_avg_per_group
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g TEXT, v INTEGER)"
      db.exec "INSERT INTO t (id, g, v) VALUES (1, 'a', 10)"
      db.exec "INSERT INTO t (id, g, v) VALUES (2, 'a', 20)"
      db.exec "INSERT INTO t (id, g, v) VALUES (3, 'b', 30)"

      avgs = Hash(String, Float64).new
      db.query("SELECT g, AVG(v) FROM t GROUP BY g") do |rs|
        rs.each { avgs[rs.read(String)] = rs.read(Float64) }
      end
      assert_equal 15.0, avgs["a"]
      assert_equal 30.0, avgs["b"]
    end
  end

  def test_group_by_single_table_produces_correct_row_count
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, cat TEXT)"
      5.times { |i| db.exec "INSERT INTO t (id, cat) VALUES (?, ?)", i + 1, (i % 2 == 0 ? "even" : "odd") }

      count = db.scalar("SELECT COUNT(*) FROM (SELECT cat, COUNT(*) FROM t GROUP BY cat) AS sub").as(Int64)
      assert_equal 2_i64, count
    end
  end
end

class GroupByHavingHavingTest < TPDBTest
  def test_having_filters_groups_by_aggregate_condition
    with_mem_db do |db|
      db.exec "CREATE TABLE orders (id INTEGER PRIMARY KEY, category TEXT, amount INTEGER)"
      db.exec "INSERT INTO orders (id, category, amount) VALUES (1, 'A', 100)"
      db.exec "INSERT INTO orders (id, category, amount) VALUES (2, 'A', 200)"
      db.exec "INSERT INTO orders (id, category, amount) VALUES (3, 'B', 50)"
      db.exec "INSERT INTO orders (id, category, amount) VALUES (4, 'C', 10)"
      db.exec "INSERT INTO orders (id, category, amount) VALUES (5, 'C', 20)"

      cats = [] of String
      db.query("SELECT category FROM orders GROUP BY category HAVING SUM(amount) > 100") do |rs|
        rs.each { cats << rs.read(String) }
      end
      assert_equal ["A"], cats.sort
    end
  end

  def test_having_count_2
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g TEXT)"
      db.exec "INSERT INTO t (id, g) VALUES (1, 'x')"
      db.exec "INSERT INTO t (id, g) VALUES (2, 'x')"
      db.exec "INSERT INTO t (id, g) VALUES (3, 'y')"

      count = db.scalar("SELECT COUNT(*) FROM (SELECT g FROM t GROUP BY g HAVING COUNT(*) >= 2) AS s").as(Int64)
      assert_equal 1_i64, count
    end
  end
end

class GroupByHavingGroupByWithWhereTest < TPDBTest
  def test_where_filters_before_group_by
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g TEXT, v INTEGER)"
      db.exec "INSERT INTO t (id, g, v) VALUES (1, 'a', 5)"
      db.exec "INSERT INTO t (id, g, v) VALUES (2, 'a', 15)"
      db.exec "INSERT INTO t (id, g, v) VALUES (3, 'b', 5)"
      db.exec "INSERT INTO t (id, g, v) VALUES (4, 'b', 25)"

      totals = Hash(String, Int64).new
      db.query("SELECT g, SUM(v) FROM t WHERE v > 10 GROUP BY g") do |rs|
        rs.each { totals[rs.read(String)] = rs.read(Int64) }
      end
      assert_equal 15_i64, totals["a"]?
      assert_equal 25_i64, totals["b"]?
      totals.has_key?("a") || totals.has_key?("b") # at least one group
      assert_equal 2, totals.size
    end
  end
end

class GroupByHavingCanonicalKeyTest < TPDBTest
  def test_groups_integer_and_real_equal
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g BLOB, v INTEGER)"
      db.exec "INSERT INTO t (id, g, v) VALUES (1, 1, 10)"
      db.exec "INSERT INTO t (id, g, v) VALUES (2, 1.0, 20)"
      db.exec "INSERT INTO t (id, g, v) VALUES (3, 2, 5)"

      count = db.scalar("SELECT COUNT(*) FROM (SELECT g, COUNT(*) FROM t GROUP BY g) AS sub").as(Int64)
      assert_equal 2_i64, count
      rows = db.query_all("SELECT COUNT(*) FROM t WHERE g = 1 GROUP BY g", as: Int64)
      assert_equal [2_i64], rows
    end
  end

  def test_text_one_distinct_from_integer_one
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g BLOB, v INTEGER)"
      db.exec "INSERT INTO t (id, g, v) VALUES (1, 1, 10)"
      db.exec "INSERT INTO t (id, g, v) VALUES (2, '1', 20)"

      count = db.scalar("SELECT COUNT(*) FROM (SELECT g, COUNT(*) FROM t GROUP BY g) AS sub").as(Int64)
      assert_equal 2_i64, count
    end
  end

  def test_nulls_group_together
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g BLOB, v INTEGER)"
      db.exec "INSERT INTO t (id, g, v) VALUES (1, NULL, 10)"
      db.exec "INSERT INTO t (id, g, v) VALUES (2, NULL, 20)"
      db.exec "INSERT INTO t (id, g, v) VALUES (3, 'x', 5)"

      rows = db.query_all("SELECT COUNT(*) FROM t GROUP BY g", as: Int64)
      assert_equal [1_i64, 2_i64], rows.sort
    end
  end
end

class GroupByHavingGroupByOnJoinTest < TPDBTest
  def test_group_by_on_joined_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER, amount INTEGER)"
      db.exec "INSERT INTO users (id, name) VALUES (1, 'Alice')"
      db.exec "INSERT INTO users (id, name) VALUES (2, 'Bob')"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (1, 1, 100)"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (2, 1, 50)"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (3, 2, 200)"

      totals = Hash(String, Int64).new
      db.query("SELECT users.name, SUM(orders.amount) FROM users JOIN orders ON users.id = orders.user_id GROUP BY users.name") do |rs|
        rs.each { totals[rs.read(String)] = rs.read(Int64) }
      end
      assert_equal 150_i64, totals["Alice"]
      assert_equal 200_i64, totals["Bob"]
    end
  end
end
