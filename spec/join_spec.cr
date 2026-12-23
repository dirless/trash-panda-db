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

class HashJoinCorrectnessTest < TPDBTest
  private def setup_ab(db)
    db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY, v TEXT)"
    db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY, a_id INTEGER, w TEXT)"
    db.exec "INSERT INTO a (id, v) VALUES (1, 'a1')"
    db.exec "INSERT INTO a (id, v) VALUES (2, 'a2')"
    db.exec "INSERT INTO a (id, v) VALUES (3, 'a3')"
    db.exec "INSERT INTO b (id, a_id, w) VALUES (10, 1, 'b10')"
    db.exec "INSERT INTO b (id, a_id, w) VALUES (11, 1, 'b11')"
    db.exec "INSERT INTO b (id, a_id, w) VALUES (12, 2, 'b12')"
    db.exec "INSERT INTO b (id, a_id, w) VALUES (13, 99, 'b99')"
    db.exec "INSERT INTO b (id, a_id, w) VALUES (14, NULL, 'bnull')"
  end

  def test_equi_inner_join_matches_nested_loop
    with_mem_db do |db|
      setup_ab(db)
      rows = [] of Tuple(String, String)
      db.query("SELECT a.v, b.w FROM a JOIN b ON a.id = b.a_id") do |rs|
        rs.each { rows << {rs.read(String), rs.read(String)} }
      end
      assert_equal [{"a1", "b10"}, {"a1", "b11"}, {"a2", "b12"}].sort, rows.sort
    end
  end

  def test_equi_left_join_null_extends_unmatched_and_null_keys
    with_mem_db do |db|
      setup_ab(db)
      rows = [] of Tuple(String, String?)
      db.query("SELECT a.v, b.w FROM a LEFT JOIN b ON a.id = b.a_id") do |rs|
        rs.each { rows << {rs.read(String), rs.read(String?)} }
      end
      assert_equal 4, rows.size
      assert_includes rows, {"a3", nil}
      assert_includes rows, {"a1", "b10"}
      refute rows.any? { |_, w| w == "bnull" }
    end
  end

  def test_equi_right_join_null_extends_unmatched_right_including_null_key
    with_mem_db do |db|
      setup_ab(db)
      rows = [] of Tuple(String?, String)
      db.query("SELECT a.v, b.w FROM a RIGHT JOIN b ON a.id = b.a_id") do |rs|
        rs.each { rows << {rs.read(String?), rs.read(String)} }
      end
      assert_equal 5, rows.size
      assert_includes rows, {nil, "b99"}
      assert_includes rows, {nil, "bnull"}
      assert_includes rows, {"a1", "b10"}
    end
  end

  def test_equi_full_join_both_sides
    with_mem_db do |db|
      setup_ab(db)
      rows = [] of Tuple(String?, String?)
      db.query("SELECT a.v, b.w FROM a FULL JOIN b ON a.id = b.a_id") do |rs|
        rs.each { rows << {rs.read(String?), rs.read(String?)} }
      end
      assert_equal 6, rows.size
      assert_includes rows, {"a3", nil}
      assert_includes rows, {nil, "b99"}
      assert_includes rows, {nil, "bnull"}
      assert_includes rows, {"a2", "b12"}
    end
  end

  def test_equi_join_reversed_operands
    with_mem_db do |db|
      setup_ab(db)
      assert_equal 3_i64, db.scalar("SELECT COUNT(*) FROM a JOIN b ON b.a_id = a.id").as(Int64)
    end
  end

  def test_composite_equi_and_extra_on_predicate
    with_mem_db do |db|
      setup_ab(db)
      assert_equal ["b11"],
        db.query_all("SELECT b.w FROM a JOIN b ON a.id = b.a_id AND b.w = 'b11'", as: String)
      count = db.scalar("SELECT COUNT(*) FROM a JOIN b ON a.id = b.a_id AND b.id > 10").as(Int64)
      assert_equal 2_i64, count
    end
  end

  def test_non_equi_on_expression_still_works
    with_mem_db do |db|
      setup_ab(db)
      # a.id < b.a_id: a1<a2 row(b12)+a? pairs: (1,2),(1,99),(2,99),(3,99) = 4
      assert_equal 4_i64, db.scalar("SELECT COUNT(*) FROM a JOIN b ON a.id < b.a_id").as(Int64)
      # a.id + 1 = b.a_id: (1->2 b12), (2->none... b.a_id=3 none), plus a_id=1 matches id 0 (none): 1 row
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM a JOIN b ON a.id + 1 = b.a_id").as(Int64)
    end
  end

  def test_text_and_real_equi_keys
    with_mem_db do |db|
      db.exec "CREATE TABLE t1 (k TEXT, v TEXT)"
      db.exec "CREATE TABLE t2 (k TEXT, w TEXT)"
      db.exec "INSERT INTO t1 (k, v) VALUES ('x', 'one')"
      db.exec "INSERT INTO t1 (k, v) VALUES ('y', 'two')"
      db.exec "INSERT INTO t2 (k, w) VALUES ('y', 'uno')"
      db.exec "INSERT INTO t2 (k, w) VALUES ('z', 'tres')"
      assert_equal "two", db.query_one("SELECT t1.v FROM t1 JOIN t2 ON t1.k = t2.k", as: String)
      db.exec "CREATE TABLE r1 (k REAL, v TEXT)"
      db.exec "CREATE TABLE r2 (k INTEGER, w TEXT)"
      db.exec "INSERT INTO r1 (k, v) VALUES (2.0, 'real')"
      db.exec "INSERT INTO r2 (k, w) VALUES (2, 'int')"
      assert_equal "real", db.query_one("SELECT r1.v FROM r1 JOIN r2 ON r1.k = r2.k", as: String)
    end
  end

  def test_self_join_equi
    with_mem_db do |db|
      db.exec "CREATE TABLE emp (id INTEGER PRIMARY KEY, mgr INTEGER, name TEXT)"
      db.exec "INSERT INTO emp (id, mgr, name) VALUES (1, NULL, 'boss')"
      db.exec "INSERT INTO emp (id, mgr, name) VALUES (2, 1, 'w1')"
      db.exec "INSERT INTO emp (id, mgr, name) VALUES (3, 1, 'w2')"
      rows = db.query_all("SELECT e1.name FROM emp e1 JOIN emp e2 ON e1.mgr = e2.id ORDER BY e1.name", as: String)
      assert_equal ["w1", "w2"], rows
    end
  end

  def test_chained_three_table_equi_join
    with_mem_db do |db|
      setup_ab(db)
      db.exec "CREATE TABLE c (id INTEGER PRIMARY KEY, b_id INTEGER, z TEXT)"
      db.exec "INSERT INTO c (id, b_id, z) VALUES (100, 10, 'c100')"
      db.exec "INSERT INTO c (id, b_id, z) VALUES (101, 12, 'c101')"
      db.exec "INSERT INTO c (id, b_id, z) VALUES (102, 77, 'c102')"
      rows = [] of String
      db.query("SELECT c.z FROM a JOIN b ON a.id = b.a_id JOIN c ON b.id = c.b_id") { |rs| rs.each { rows << rs.read(String) } }
      assert_equal ["c100", "c101"], rows.sort
    end
  end

  def test_update_from_equi_join
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "CREATE TABLE s (id INTEGER PRIMARY KEY, val INTEGER)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 0)"
      db.exec "INSERT INTO t (id, v) VALUES (2, 0)"
      db.exec "INSERT INTO t (id, v) VALUES (3, 0)"
      db.exec "INSERT INTO s (id, val) VALUES (1, 100)"
      db.exec "INSERT INTO s (id, val) VALUES (2, 200)"
      db.exec "UPDATE t SET v = s.val FROM s WHERE t.id = s.id"
      assert_equal [100, 200, 0], db.query_all("SELECT v FROM t ORDER BY id", as: Int64)
    end
  end

  def test_delete_using_equi_join
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "CREATE TABLE s (id INTEGER PRIMARY KEY, val INTEGER)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 10)"
      db.exec "INSERT INTO t (id, v) VALUES (2, 20)"
      db.exec "INSERT INTO t (id, v) VALUES (3, 30)"
      db.exec "INSERT INTO s (id, val) VALUES (1, 10)"
      db.exec "INSERT INTO s (id, val) VALUES (3, 30)"
      db.exec "DELETE FROM t USING s WHERE t.id = s.id"
      assert_equal [2_i64], db.query_all("SELECT id FROM t ORDER BY id", as: Int64)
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

# Counts BTree#scan calls per root page while enabled, so a spec can
# observe that a join scans its inner table once per execution (not once
# per outer row). Reopening with an overridden scan that delegates to the
# original via `previous_def` keeps the counting outside the engine.
module JoinScanCounter
  class_getter enabled = false
  class_getter scans = Hash(UInt32, Int32).new

  def self.reset
    @@scans.clear
    @@enabled = true
  end

  def self.stop
    @@enabled = false
  end

  def self.count_for(root_page : UInt32) : Int32
    @@scans[root_page]? || 0
  end
end

class TrashPandaDB::Storage::BTree
  def scan(& : Bytes, Bytes -> Nil) : Nil
    if JoinScanCounter.enabled
      JoinScanCounter.scans[root_page] = (JoinScanCounter.scans[root_page]? || 0) + 1
    end
    previous_def { |k, v| yield k, v }
  end
end

class JoinInnerScanCountTest < TPDBTest
  # Uses SQL::Database directly (no driver pool) so the btree table is
  # reachable: the inner table must be scanned exactly once no matter how
  # many outer rows the join probes.
  def test_inner_table_scanned_once_for_many_outer_rows
    db = TrashPandaDB::SQL::Database.new
    db.execute("CREATE TABLE outer_t (id INTEGER PRIMARY KEY, v TEXT)", [] of TrashPandaDB::SQL::Value)
    db.execute("CREATE TABLE inner_t (id INTEGER PRIMARY KEY, outer_id INTEGER, w TEXT)", [] of TrashPandaDB::SQL::Value)
    20.times do |i|
      db.execute("INSERT INTO outer_t (id, v) VALUES (?, ?)", [ (i + 1).to_i64.as(TrashPandaDB::SQL::Value), "o#{i + 1}".as(TrashPandaDB::SQL::Value) ])
      db.execute("INSERT INTO inner_t (id, outer_id, w) VALUES (?, ?, ?)", [ (i + 1).to_i64.as(TrashPandaDB::SQL::Value), (i + 1).to_i64.as(TrashPandaDB::SQL::Value), "w#{i + 1}".as(TrashPandaDB::SQL::Value) ])
    end

    btrees = db.btrees
    inner_root = btrees["inner_t"].root_page

    result = nil
    scans = 0
    begin
      JoinScanCounter.reset
      result = db.execute("SELECT COUNT(*) FROM outer_t JOIN inner_t ON outer_t.id = inner_t.outer_id", [] of TrashPandaDB::SQL::Value)
      scans = JoinScanCounter.count_for(inner_root)
    ensure
      JoinScanCounter.stop
    end

    assert_equal 20_i64, result.as(TrashPandaDB::SQL::QueryResult).rows[0][0]
    assert_equal 1, scans
  end
end
