require "./spec_helper"

class SqlCompletenessItem18InSubqueryTest < TPDBTest
  def test_selects_rows_where_column_in_subquery
    with_mem_db do |db|
      db.exec "CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT, active INTEGER)"
      db.exec "CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER, amount INTEGER)"
      db.exec "INSERT INTO customers (name, active) VALUES ('Alice', 1)"
      db.exec "INSERT INTO customers (name, active) VALUES ('Bob', 0)"
      db.exec "INSERT INTO customers (name, active) VALUES ('Carol', 1)"
      db.exec "INSERT INTO orders (customer_id, amount) VALUES (1, 100)"
      db.exec "INSERT INTO orders (customer_id, amount) VALUES (3, 200)"

      names = db.query_all(
        "SELECT name FROM customers WHERE id IN (SELECT customer_id FROM orders)",
        as: String
      ).sort
      assert_equal ["Alice", "Carol"], names
    end
  end

  def test_supports_not_in_subquery
    with_mem_db do |db|
      db.exec "CREATE TABLE all_ids (id INTEGER PRIMARY KEY)"
      db.exec "CREATE TABLE used_ids (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO all_ids (id) VALUES (1)"
      db.exec "INSERT INTO all_ids (id) VALUES (2)"
      db.exec "INSERT INTO all_ids (id) VALUES (3)"
      db.exec "INSERT INTO used_ids (id) VALUES (2)"

      ids = db.query_all(
        "SELECT id FROM all_ids WHERE id NOT IN (SELECT id FROM used_ids)",
        as: Int64
      ).sort
      assert_equal [1_i64, 3_i64], ids
    end
  end

  def test_supports_in_literal_list
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, val TEXT)"
      db.exec "INSERT INTO t (val) VALUES ('a')"
      db.exec "INSERT INTO t (val) VALUES ('b')"
      db.exec "INSERT INTO t (val) VALUES ('c')"

      vals = db.query_all "SELECT val FROM t WHERE val IN ('a', 'c')", as: String
      assert_equal ["a", "c"], vals.sort
    end
  end

  def test_supports_not_in_literal_list
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)"
      [1, 2, 3, 4, 5].each { |i| db.exec "INSERT INTO t (n) VALUES (#{i})" }

      result = db.query_all "SELECT n FROM t WHERE n NOT IN (2, 4)", as: Int32
      assert_equal [1, 3, 5], result.sort
    end
  end

  def test_in_with_subquery_that_returns_empty_set_matches_nothing
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "CREATE TABLE empty (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO t (id) VALUES (1)"
      db.exec "INSERT INTO t (id) VALUES (2)"

      ids = db.query_all "SELECT id FROM t WHERE id IN (SELECT id FROM empty)", as: Int64
      assert_empty ids
    end
  end

  def test_not_in_with_empty_subquery_matches_all_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "CREATE TABLE empty (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO t (id) VALUES (1)"
      db.exec "INSERT INTO t (id) VALUES (2)"

      ids = db.query_all "SELECT id FROM t WHERE id NOT IN (SELECT id FROM empty)", as: Int64
      assert_equal [1_i64, 2_i64], ids.sort
    end
  end

  def test_works_in_where_of_a_join
    with_mem_db do |db|
      db.exec "CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT, category_id INTEGER)"
      db.exec "CREATE TABLE featured_categories (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO products (name, category_id) VALUES ('Foo', 1)"
      db.exec "INSERT INTO products (name, category_id) VALUES ('Bar', 2)"
      db.exec "INSERT INTO products (name, category_id) VALUES ('Baz', 1)"
      db.exec "INSERT INTO featured_categories (id) VALUES (1)"

      names = db.query_all(
        "SELECT name FROM products WHERE category_id IN (SELECT id FROM featured_categories)",
        as: String
      ).sort
      assert_equal ["Baz", "Foo"], names
    end
  end
end

class SqlCompletenessItem18UpdateFromTest < TPDBTest
  def test_updates_rows_using_a_join_with_another_table
    with_mem_db do |db|
      db.exec "CREATE TABLE orders (id INTEGER PRIMARY KEY, status TEXT)"
      db.exec "CREATE TABLE shipments (order_id INTEGER, dispatched INTEGER)"
      db.exec "INSERT INTO orders (status) VALUES ('pending')"
      db.exec "INSERT INTO orders (status) VALUES ('pending')"
      db.exec "INSERT INTO orders (status) VALUES ('pending')"
      db.exec "INSERT INTO shipments (order_id, dispatched) VALUES (1, 1)"
      db.exec "INSERT INTO shipments (order_id, dispatched) VALUES (3, 1)"

      db.exec "UPDATE orders SET status = 'shipped' FROM shipments WHERE orders.id = shipments.order_id AND shipments.dispatched = 1"

      rows = db.query_all "SELECT id, status FROM orders ORDER BY id", as: {Int64, String}
      assert_equal [{1_i64, "shipped"}, {2_i64, "pending"}, {3_i64, "shipped"}], rows
    end
  end

  def test_plain_update_still_works_no_regression
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (1)"
      db.exec "INSERT INTO t (v) VALUES (2)"
      db.exec "UPDATE t SET v = 99 WHERE id = 1"
      vals = db.query_all "SELECT v FROM t ORDER BY id", as: Int32
      assert_equal [99, 2], vals
    end
  end
end

class SqlCompletenessItem18DeleteUsingTest < TPDBTest
  def test_deletes_rows_matched_by_a_join
    with_mem_db do |db|
      db.exec "CREATE TABLE sessions (id INTEGER PRIMARY KEY, user_id INTEGER)"
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, banned INTEGER)"
      db.exec "INSERT INTO sessions (user_id) VALUES (1)"
      db.exec "INSERT INTO sessions (user_id) VALUES (2)"
      db.exec "INSERT INTO sessions (user_id) VALUES (3)"
      db.exec "INSERT INTO users (id, banned) VALUES (1, 0)"
      db.exec "INSERT INTO users (id, banned) VALUES (2, 1)"
      db.exec "INSERT INTO users (id, banned) VALUES (3, 0)"

      db.exec "DELETE FROM sessions USING users WHERE sessions.user_id = users.id AND users.banned = 1"

      remaining = db.query_all "SELECT user_id FROM sessions ORDER BY user_id", as: Int64
      assert_equal [1_i64, 3_i64], remaining
    end
  end

  def test_plain_delete_still_works_no_regression
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (1)"
      db.exec "INSERT INTO t (v) VALUES (2)"
      db.exec "DELETE FROM t WHERE id = 1"
      vals = db.query_all "SELECT v FROM t", as: Int32
      assert_equal [2], vals
    end
  end
end

class SqlCompletenessItem18ReturningInsertReturningTest < TPDBTest
  def test_returns_inserted_row_columns
    with_mem_db do |db|
      db.exec "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)"
      rows = db.query_all "INSERT INTO items (name) VALUES ('foo') RETURNING id, name", as: {Int64, String}
      assert_equal [{1_i64, "foo"}], rows
    end
  end

  def test_returns_from_inserted_row
    with_mem_db do |db|
      db.exec "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT, score INTEGER)"
      db.exec "INSERT INTO items (name, score) VALUES ('bar', 42)"
      rows = db.query_all "INSERT INTO items (name, score) VALUES ('baz', 99) RETURNING *", as: {Int64, String, Int32}
      assert_equal [{2_i64, "baz", 99}], rows
    end
  end

  def test_returns_multiple_inserted_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      rows = db.query_all(
        "INSERT INTO t (v) VALUES ('a'), ('b'), ('c') RETURNING id, v",
        as: {Int64, String}
      )
      assert_equal [{1_i64, "a"}, {2_i64, "b"}, {3_i64, "c"}], rows
    end
  end

  def test_returns_id_only
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      id = db.query_one "INSERT INTO t (name) VALUES ('hello') RETURNING id", as: Int64
      assert_equal 1_i64, id
    end
  end
end

class SqlCompletenessItem18ReturningUpdateReturningTest < TPDBTest
  def test_returns_updated_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (1)"
      db.exec "INSERT INTO t (v) VALUES (2)"
      db.exec "INSERT INTO t (v) VALUES (3)"

      rows = db.query_all "UPDATE t SET v = 99 WHERE id <= 2 RETURNING id, v", as: {Int64, Int32}
      assert_equal [{1_i64, 99}, {2_i64, 99}], rows.sort_by(&.first)
    end
  end

  def test_returns_from_updated_row
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t (name) VALUES ('old')"
      rows = db.query_all "UPDATE t SET name = 'new' WHERE id = 1 RETURNING *", as: {Int64, String}
      assert_equal [{1_i64, "new"}], rows
    end
  end
end

class SqlCompletenessItem18ReturningDeleteReturningTest < TPDBTest
  def test_returns_deleted_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES ('keep')"
      db.exec "INSERT INTO t (v) VALUES ('delete_me')"
      db.exec "INSERT INTO t (v) VALUES ('also_keep')"

      rows = db.query_all "DELETE FROM t WHERE v = 'delete_me' RETURNING id, v", as: {Int64, String}
      assert_equal [{2_i64, "delete_me"}], rows
      count = db.query_one "SELECT COUNT(*) FROM t", as: Int64
      assert_equal 2_i64, count
    end
  end

  def test_returns_from_deleted_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)"
      db.exec "INSERT INTO t (n) VALUES (1)"
      db.exec "INSERT INTO t (n) VALUES (2)"
      rows = db.query_all "DELETE FROM t RETURNING *", as: {Int64, Int32}
      assert_equal 2, rows.size
      assert_equal 0_i64, db.query_one("SELECT COUNT(*) FROM t", as: Int64)
    end
  end
end

class SqlCompletenessItem18CombinedScenariosTest < TPDBTest
  def test_in_subquery_returning_together
    with_mem_db do |db|
      db.exec "CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT, active INTEGER)"
      db.exec "CREATE TABLE to_deactivate (product_id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO products (name, active) VALUES ('A', 1)"
      db.exec "INSERT INTO products (name, active) VALUES ('B', 1)"
      db.exec "INSERT INTO products (name, active) VALUES ('C', 1)"
      db.exec "INSERT INTO to_deactivate (product_id) VALUES (2)"

      rows = db.query_all(
        "UPDATE products SET active = 0 WHERE id IN (SELECT product_id FROM to_deactivate) RETURNING id, name",
        as: {Int64, String}
      )
      assert_equal [{2_i64, "B"}], rows
    end
  end
end
