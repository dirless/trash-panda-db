require "./spec_helper"

class JoinSupportInnerJoinTest < TPDBTest
  def test_basic_inner_join_with_on_condition
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER, amount INTEGER)"
      db.exec "INSERT INTO users (id, name) VALUES (1, 'Alice')"
      db.exec "INSERT INTO users (id, name) VALUES (2, 'Bob')"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (1, 1, 100)"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (2, 1, 200)"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (3, 2, 50)"

      names = [] of String
      amounts = [] of Int64
      db.query("SELECT users.name, orders.amount FROM users JOIN orders ON users.id = orders.user_id") do |rs|
        rs.each { names << rs.read(String); amounts << rs.read(Int64) }
      end
      assert_equal ["Alice", "Alice", "Bob"], names.sort
      assert_equal [50_i64, 100_i64, 200_i64], amounts.sort
    end
  end

  def test_inner_join_excludes_non_matching_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY, a_id INTEGER, w TEXT)"
      db.exec "INSERT INTO a (id, v) VALUES (1, 'x')"
      db.exec "INSERT INTO a (id, v) VALUES (2, 'y')"  # no matching b row
      db.exec "INSERT INTO b (id, a_id, w) VALUES (1, 1, 'z')"

      count = db.scalar("SELECT COUNT(*) FROM a INNER JOIN b ON a.id = b.a_id").as(Int64)
      assert_equal 1_i64, count
    end
  end

  def test_join_with_bare_join_keyword_defaults_to_inner
    with_mem_db do |db|
      db.exec "CREATE TABLE t1 (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE TABLE t2 (id INTEGER PRIMARY KEY, t1_id INTEGER)"
      db.exec "INSERT INTO t1 (id, v) VALUES (1, 'hello')"
      db.exec "INSERT INTO t2 (id, t1_id) VALUES (10, 1)"

      v = db.query_one("SELECT t1.v FROM t1 JOIN t2 ON t1.id = t2.t1_id", as: String)
      assert_equal "hello", v
    end
  end
end

class JoinSupportLeftJoinTest < TPDBTest
  def test_left_join_includes_unmatched_left_rows_with_null_right_columns
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER)"
      db.exec "INSERT INTO users (id, name) VALUES (1, 'Alice')"
      db.exec "INSERT INTO users (id, name) VALUES (2, 'Bob')"
      db.exec "INSERT INTO orders (id, user_id) VALUES (1, 1)"

      names = [] of String
      order_ids = [] of Int64?
      db.query("SELECT users.name, orders.id FROM users LEFT JOIN orders ON users.id = orders.user_id") do |rs|
        rs.each { names << rs.read(String); order_ids << rs.read(Int64?) }
      end
      assert_equal ["Alice", "Bob"], names.sort
      assert_equal [1_i64], order_ids.compact
      assert order_ids.any?(&.nil?)
    end
  end

  def test_left_outer_join_is_synonym_for_left_join
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY, a_id INTEGER)"
      db.exec "INSERT INTO a (id) VALUES (1)"
      db.exec "INSERT INTO a (id) VALUES (2)"
      db.exec "INSERT INTO b (id, a_id) VALUES (1, 1)"

      count = db.scalar("SELECT COUNT(*) FROM a LEFT OUTER JOIN b ON a.id = b.a_id").as(Int64)
      assert_equal 2_i64, count
    end
  end
end

class JoinSupportTableAliasesTest < TPDBTest
  def test_supports_table_aliases_in_join
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER, amount INTEGER)"
      db.exec "INSERT INTO users (id, name) VALUES (1, 'Alice')"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (1, 1, 42)"

      amount = db.query_one("SELECT o.amount FROM users u JOIN orders o ON u.id = o.user_id", as: Int64)
      assert_equal 42_i64, amount
    end
  end

  def test_supports_alias_in_single_table_select
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO users (id, name) VALUES (1, 'Alice')"

      name = db.query_one("SELECT u.name FROM users u WHERE u.id = 1", as: String)
      assert_equal "Alice", name
    end
  end
end

class JoinSupportWhereOnJoinedRowsTest < TPDBTest
  def test_where_filters_joined_result
    with_mem_db do |db|
      db.exec "CREATE TABLE p (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "CREATE TABLE o (id INTEGER PRIMARY KEY, p_id INTEGER, total INTEGER)"
      db.exec "INSERT INTO p (id, name) VALUES (1, 'Alice')"
      db.exec "INSERT INTO p (id, name) VALUES (2, 'Bob')"
      db.exec "INSERT INTO o (id, p_id, total) VALUES (1, 1, 100)"
      db.exec "INSERT INTO o (id, p_id, total) VALUES (2, 2, 10)"
      db.exec "INSERT INTO o (id, p_id, total) VALUES (3, 1, 500)"

      count = db.scalar("SELECT COUNT(*) FROM p JOIN o ON p.id = o.p_id WHERE o.total > 50").as(Int64)
      assert_equal 2_i64, count
    end
  end
end

class JoinSupportSelectInJoinTest < TPDBTest
  def test_select_returns_columns_from_all_tables
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY, w TEXT)"
      db.exec "INSERT INTO a (id, v) VALUES (1, 'hello')"
      db.exec "INSERT INTO b (id, w) VALUES (1, 'world')"

      # SELECT * from a JOIN b should yield 4 columns: id, v, id, w
      count = 0
      db.query("SELECT * FROM a JOIN b ON a.id = b.id") do |rs|
        rs.each { count += 1; rs.read(Int64); rs.read(String); rs.read(Int64); rs.read(String) }
      end
      assert_equal 1, count
    end
  end
end

class JoinSupportAggregateOnJoinTest < TPDBTest
  def test_count_on_join_result
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY, a_id INTEGER)"
      3.times { |i| db.exec "INSERT INTO a (id) VALUES (?)", i + 1 }
      db.exec "INSERT INTO b (id, a_id) VALUES (1, 1)"
      db.exec "INSERT INTO b (id, a_id) VALUES (2, 1)"
      db.exec "INSERT INTO b (id, a_id) VALUES (3, 2)"

      count = db.scalar("SELECT COUNT(*) FROM a JOIN b ON a.id = b.a_id").as(Int64)
      assert_equal 3_i64, count
    end
  end
end

class AmbiguousJoinColumnTest < TPDBTest
  private def setup_tables(db)
    db.exec "CREATE TABLE j1 (c INTEGER, a TEXT)"
    db.exec "CREATE TABLE j2 (c INTEGER, b TEXT)"
    db.exec "INSERT INTO j1 (c, a) VALUES (1, 'one')"
    db.exec "INSERT INTO j2 (c, b) VALUES (1, 'uno')"
  end

  def test_ambiguous_select_raises
    with_mem_db do |db|
      setup_tables(db)
      assert_raises_matching(DB::Error, /ambiguous column name: c/) do
        db.query_all("SELECT c FROM j1 JOIN j2 ON j1.c = j2.c", as: Int64)
      end
    end
  end

  def test_ambiguous_where_raises
    with_mem_db do |db|
      setup_tables(db)
      assert_raises_matching(DB::Error, /ambiguous column name: c/) do
        db.query_all("SELECT a FROM j1 JOIN j2 ON j1.c = j2.c WHERE c = 1", as: String)
      end
    end
  end

  def test_ambiguous_order_by_raises
    with_mem_db do |db|
      setup_tables(db)
      assert_raises_matching(DB::Error, /ambiguous column name: c/) do
        db.query_all("SELECT a FROM j1 JOIN j2 ON j1.c = j2.c ORDER BY c", as: String)
      end
    end
  end

  def test_qualified_works
    with_mem_db do |db|
      setup_tables(db)
      assert_equal "one", db.query_one("SELECT j1.a FROM j1 JOIN j2 ON j1.c = j2.c WHERE j2.c = 1", as: String)
      assert_equal 1_i64, db.query_one("SELECT j2.c FROM j1 JOIN j2 ON j1.c = j2.c", as: Int64)
    end
  end

  def test_unambiguous_join_col_works
    with_mem_db do |db|
      setup_tables(db)
      assert_equal "uno", db.query_one("SELECT b FROM j1 JOIN j2 ON j1.c = j2.c", as: String)
    end
  end

  def test_self_join_ambiguous_and_qualified
    with_mem_db do |db|
      db.exec "CREATE TABLE emp (id INTEGER PRIMARY KEY, mgr INTEGER, name TEXT)"
      db.exec "INSERT INTO emp (id, mgr, name) VALUES (1, NULL, 'boss')"
      db.exec "INSERT INTO emp (id, mgr, name) VALUES (2, 1, 'worker')"
      assert_raises_matching(DB::Error, /ambiguous column name: name/) do
        db.query_all("SELECT name FROM emp e1 JOIN emp e2 ON e1.mgr = e2.id", as: String)
      end
      assert_equal "worker", db.query_one("SELECT e1.name FROM emp e1 JOIN emp e2 ON e1.mgr = e2.id", as: String)
    end
  end
end

class JoinSupportChainedJOINsTest < TPDBTest
  def test_three_table_join
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER)"
      db.exec "CREATE TABLE items (id INTEGER PRIMARY KEY, order_id INTEGER, product TEXT)"
      db.exec "INSERT INTO users (id, name) VALUES (1, 'Alice')"
      db.exec "INSERT INTO orders (id, user_id) VALUES (10, 1)"
      db.exec "INSERT INTO items (id, order_id, product) VALUES (100, 10, 'Widget')"

      product = db.query_one(
        "SELECT items.product FROM users JOIN orders ON users.id = orders.user_id JOIN items ON orders.id = items.order_id",
        as: String
      )
      assert_equal "Widget", product
    end
  end
end

class JoinSupportRightJoinTest < TPDBTest
  def test_right_join_basic
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER, amount INTEGER)"
      db.exec "INSERT INTO users (id, name) VALUES (1, 'Alice')"
      db.exec "INSERT INTO users (id, name) VALUES (2, 'Bob')"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (1, 1, 100)"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (2, 1, 200)"

      names = [] of String?
      db.query("SELECT users.name FROM users RIGHT JOIN orders ON users.id = orders.user_id") do |rs|
        rs.each { names << rs.read(String?) }
      end
      assert_equal ["Alice", "Alice"], names.sort_by(&.to_s)
    end
  end

  def test_right_join_unmatched_right_rows_get_null_left
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER, amount INTEGER)"
      db.exec "INSERT INTO users (id, name) VALUES (1, 'Alice')"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (1, 1, 100)"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (2, 99, 7)"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (3, 98, 8)"

      rows = [] of Tuple(String?, Int64?)
      db.query("SELECT users.name, orders.amount FROM users RIGHT JOIN orders ON users.id = orders.user_id") do |rs|
        rs.each { rows << {rs.read(String?), rs.read(Int64?)} }
      end
      assert_equal 3, rows.size
      assert_includes rows, {"Alice", 100_i64}
      assert_includes rows, {nil, 7_i64}
      assert_includes rows, {nil, 8_i64}
    end
  end

  def test_right_outer_join_is_synonym
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY, a_id INTEGER)"
      db.exec "INSERT INTO a (id) VALUES (1)"
      db.exec "INSERT INTO b (id, a_id) VALUES (1, 1)"
      db.exec "INSERT INTO b (id, a_id) VALUES (2, 9)"

      assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM a RIGHT OUTER JOIN b ON a.id = b.a_id").as(Int64)
    end
  end

  def test_right_join_no_on_is_cross_like
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO a (id) VALUES (1)"
      db.exec "INSERT INTO a (id) VALUES (2)"
      db.exec "INSERT INTO b (id) VALUES (10)"
      db.exec "INSERT INTO b (id) VALUES (20)"

      assert_equal 4_i64, db.scalar("SELECT COUNT(*) FROM a RIGHT JOIN b").as(Int64)
    end
  end

  def test_right_join_on_true_matches_all
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO a (id) VALUES (1)"
      db.exec "INSERT INTO b (id) VALUES (10)"
      db.exec "INSERT INTO b (id) VALUES (20)"

      assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM a RIGHT JOIN b ON TRUE").as(Int64)
    end
  end

  def test_right_join_where_applies_to_null_extended_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER, amount INTEGER)"
      db.exec "INSERT INTO users (id, name) VALUES (1, 'Alice')"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (1, 1, 100)"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (2, 99, 7)"

      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM users RIGHT JOIN orders ON users.id = orders.user_id WHERE users.id IS NULL").as(Int64)
    end
  end
end

class JoinSupportFullJoinTest < TPDBTest
  def test_full_join_both_sides_unmatched
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER, amount INTEGER)"
      db.exec "INSERT INTO users (id, name) VALUES (1, 'Alice')"
      db.exec "INSERT INTO users (id, name) VALUES (2, 'Bob')"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (1, 1, 100)"
      db.exec "INSERT INTO orders (id, user_id, amount) VALUES (2, 99, 7)"

      rows = [] of Tuple(String?, Int64?)
      db.query("SELECT users.name, orders.amount FROM users FULL JOIN orders ON users.id = orders.user_id") do |rs|
        rs.each { rows << {rs.read(String?), rs.read(Int64?)} }
      end
      assert_equal 3, rows.size
      assert_includes rows, {"Alice", 100_i64}
      assert_includes rows, {"Bob", nil}
      assert_includes rows, {nil, 7_i64}
    end
  end

  def test_full_outer_join_is_synonym
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY, a_id INTEGER)"
      db.exec "INSERT INTO a (id) VALUES (1)"
      db.exec "INSERT INTO a (id) VALUES (2)"
      db.exec "INSERT INTO b (id, a_id) VALUES (1, 1)"
      db.exec "INSERT INTO b (id, a_id) VALUES (2, 9)"

      assert_equal 3_i64, db.scalar("SELECT COUNT(*) FROM a FULL OUTER JOIN b ON a.id = b.a_id").as(Int64)
    end
  end

  def test_full_join_chained
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY, x TEXT)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY, a_id INTEGER, y TEXT)"
      db.exec "CREATE TABLE c (id INTEGER PRIMARY KEY, b_id INTEGER, z TEXT)"
      db.exec "INSERT INTO a (id, x) VALUES (1, 'a1')"
      db.exec "INSERT INTO a (id, x) VALUES (2, 'a2')"
      db.exec "INSERT INTO b (id, a_id, y) VALUES (10, 1, 'b10')"
      db.exec "INSERT INTO b (id, a_id, y) VALUES (20, 99, 'b20')"
      db.exec "INSERT INTO c (id, b_id, z) VALUES (100, 10, 'c100')"
      db.exec "INSERT INTO c (id, b_id, z) VALUES (200, 999, 'c200')"

      rows = [] of Tuple(String?, String?, String?)
      db.query("SELECT a.x, b.y, c.z FROM a FULL JOIN b ON a.id = b.a_id FULL JOIN c ON b.id = c.b_id") do |rs|
        rs.each { rows << {rs.read(String?), rs.read(String?), rs.read(String?)} }
      end
      assert_includes rows, {"a1", "b10", "c100"}
      assert_includes rows, {"a2", nil, nil}
      assert_includes rows, {nil, "b20", nil}
      assert_includes rows, {nil, nil, "c200"}
      assert_equal 4, rows.size
    end
  end

  def test_right_join_chained_null_extension_width
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY, x TEXT)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY, a_id INTEGER, y TEXT)"
      db.exec "CREATE TABLE c (id INTEGER PRIMARY KEY, b_id INTEGER, z TEXT)"
      db.exec "INSERT INTO a (id, x) VALUES (1, 'a1')"
      db.exec "INSERT INTO b (id, a_id, y) VALUES (10, 1, 'b10')"
      db.exec "INSERT INTO c (id, b_id, z) VALUES (200, 999, 'c200')"

      rows = [] of Tuple(String?, String?, String?)
      db.query("SELECT a.x, b.y, c.z FROM a JOIN b ON a.id = b.a_id RIGHT JOIN c ON b.id = c.b_id") do |rs|
        rs.each { rows << {rs.read(String?), rs.read(String?), rs.read(String?)} }
      end
      assert_equal [{nil, nil, "c200"}], rows
    end
  end
end

class AmbiguousRightFullJoinColumnTest < TPDBTest
  def test_ambiguous_still_raises_with_right_join
    with_mem_db do |db|
      db.exec "CREATE TABLE j1 (c INTEGER, a TEXT)"
      db.exec "CREATE TABLE j2 (c INTEGER, b TEXT)"
      db.exec "INSERT INTO j1 (c, a) VALUES (1, 'one')"
      db.exec "INSERT INTO j2 (c, b) VALUES (1, 'uno')"
      db.exec "INSERT INTO j2 (c, b) VALUES (9, 'nine')"
      assert_raises_matching(DB::Error, /ambiguous column name: c/) do
        db.query_all("SELECT c FROM j1 RIGHT JOIN j2 ON j1.c = j2.c", as: Int64)
      end
      assert_raises_matching(DB::Error, /ambiguous column name: c/) do
        db.query_all("SELECT a FROM j1 FULL JOIN j2 ON j1.c = j2.c WHERE c = 1", as: String)
      end
      assert_equal "one", db.query_one("SELECT j1.a FROM j1 RIGHT JOIN j2 ON j1.c = j2.c WHERE j2.c = 1", as: String)
      assert_equal "nine", db.query_one("SELECT j2.b FROM j1 FULL JOIN j2 ON j1.c = j2.c WHERE j2.c = 9", as: String)
    end
  end
end
