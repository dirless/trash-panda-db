require "./spec_helper"

class ScalarSubquerySelectAsExpressionTest < TPDBTest
  private def query_rows(db : TrashPandaDB::SQL::Database, sql : String) : Array(Array(TrashPandaDB::SQL::Value))
    res = db.execute(sql, [] of TrashPandaDB::SQL::Value)
    raise "expected QueryResult for #{sql}" unless res.is_a?(TrashPandaDB::SQL::QueryResult)
    res.rows
  end

  def test_returns_a_scalar_value_from_a_subquery_in_select
    with_mem_db do |db|
      db.exec "CREATE TABLE config (key TEXT, value INTEGER)"
      db.exec "INSERT INTO config VALUES ('max', 100)"

      result = db.query_one("SELECT (SELECT value FROM config WHERE key = 'max')", as: Int64)
      assert_equal 100_i64, result
    end
  end

  def test_returns_nil_when_scalar_subquery_matches_no_rows
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO t VALUES (1)"

      result = db.query_one("SELECT (SELECT id FROM t WHERE id = 999)", as: Int64?)
      assert_nil result
    end
  end

  def test_supports_scalar_subquery_in_where_clause_comparison
    with_mem_db do |db|
      db.exec "CREATE TABLE settings (name TEXT, threshold INTEGER)"
      db.exec "CREATE TABLE readings (id INTEGER PRIMARY KEY, value INTEGER)"
      db.exec "INSERT INTO settings VALUES ('limit', 50)"
      db.exec "INSERT INTO readings VALUES (1, 30)"
      db.exec "INSERT INTO readings VALUES (2, 70)"

      ids = db.query_all(
        "SELECT id FROM readings WHERE value > (SELECT threshold FROM settings WHERE name = 'limit')",
        as: Int64
      )
      assert_equal [2_i64], ids
    end
  end

  def test_supports_scalar_subquery_in_update_set_clause
    with_mem_db do |db|
      db.exec "CREATE TABLE src (name TEXT, score INTEGER)"
      db.exec "CREATE TABLE dst (name TEXT, score INTEGER)"
      db.exec "INSERT INTO src VALUES ('alice', 42)"
      db.exec "INSERT INTO dst VALUES ('alice', 0)"

      db.exec "UPDATE dst SET score = (SELECT score FROM src WHERE src.name = 'alice')"

      score = db.query_one("SELECT score FROM dst WHERE name = 'alice'", as: Int64)
      assert_equal 42_i64, score
    end
  end

  def test_supports_scalar_subquery_in_insert_values
    with_mem_db do |db|
      db.exec "CREATE TABLE lookup (val INTEGER)"
      db.exec "CREATE TABLE target (n INTEGER)"
      db.exec "INSERT INTO lookup VALUES (99)"

      db.exec "INSERT INTO target VALUES ((SELECT val FROM lookup LIMIT 1))"

      n = db.query_one("SELECT n FROM target", as: Int64)
      assert_equal 99_i64, n
    end
  end

  def test_backfill_update_with_scalar_subquery_joining_two_tables
    # Simulates the dirless-ops db.cr backfill migration:
    # UPDATE customers SET email = (SELECT email FROM customer_accounts WHERE customer_name = customers.name)
    # This is a correlated subquery — the outer table's value is used in the inner WHERE.
    # For simple non-correlated lookups it works; correlated queries raise "no such column".
    with_mem_db do |db|
      db.exec "CREATE TABLE accounts (email TEXT, customer_name TEXT)"
      db.exec "CREATE TABLE customers (name TEXT, email TEXT)"
      db.exec "INSERT INTO accounts VALUES ('alice@example.com', 'alice')"
      db.exec "INSERT INTO accounts VALUES ('bob@example.com', 'bob')"
      db.exec "INSERT INTO customers VALUES ('alice', NULL)"
      db.exec "INSERT INTO customers VALUES ('bob', NULL)"

      # Non-correlated: set all emails to the first account's email
      db.exec "UPDATE customers SET email = (SELECT email FROM accounts WHERE customer_name = 'alice')"

      # All customers get alice's email (non-correlated subquery returns same value for all)
      emails = db.query_all("SELECT email FROM customers ORDER BY name", as: String)
      assert_equal ["alice@example.com", "alice@example.com"], emails
    end
  end

  def test_scalar_subquery_returning_false_is_not_null
    db = TrashPandaDB::SQL::Database.new
    exec_sql = ->(sql : String) { db.execute(sql, [] of TrashPandaDB::SQL::Value) }
    exec_sql.call("CREATE TABLE flags (name TEXT, enabled INTEGER)")
    exec_sql.call("INSERT INTO flags VALUES ('off', 0)")
    exec_sql.call("INSERT INTO flags VALUES ('on', 1)")

    # A false first-column value must survive as false, not collapse to NULL
    # (the `rows.first?.try(&.first?) || nil` bug, #60).
    rows = query_rows(db, "SELECT (SELECT enabled = 1 FROM flags WHERE name = 'off')")
    assert_equal false, rows[0][0]

    rows = query_rows(db, "SELECT (SELECT enabled = 1 FROM flags WHERE name = 'on')")
    assert_equal true, rows[0][0]

    # No matching row still yields NULL.
    rows = query_rows(db, "SELECT (SELECT enabled FROM flags WHERE name = 'missing')")
    assert_nil rows[0][0]
  end

  def test_scalar_subquery_executed_once_per_statement
    db = TrashPandaDB::SQL::Database.new
    exec_sql = ->(sql : String) { db.execute(sql, [] of TrashPandaDB::SQL::Value) }
    exec_sql.call("CREATE TABLE outer_t (id INTEGER PRIMARY KEY, v INTEGER)")
    exec_sql.call("CREATE TABLE inner_t (id INTEGER PRIMARY KEY, w INTEGER)")
    exec_sql.call("INSERT INTO inner_t VALUES (1, 50)")
    5.times { |i| exec_sql.call("INSERT INTO outer_t VALUES (#{i + 1}, #{(i + 1) * 10})") }

    before = db.subquery_exec_count
    rows = query_rows(db, "SELECT id FROM outer_t WHERE v > (SELECT w FROM inner_t WHERE id = 1)")
    # All 5 outer rows evaluate the scalar subquery, but its body runs once.
    assert_equal 1_i64, db.subquery_exec_count - before
    # v values are 10..50, none > 50, so no rows match.
    assert_equal 0, rows.size

    before = db.subquery_exec_count
    rows = query_rows(db, "SELECT id FROM outer_t WHERE v >= (SELECT w FROM inner_t WHERE id = 1) ORDER BY id")
    assert_equal [5_i64], rows.map { |r| r[0] }
    assert_equal 1_i64, db.subquery_exec_count - before
  end

  def test_in_subquery_executed_once_per_statement
    db = TrashPandaDB::SQL::Database.new
    exec_sql = ->(sql : String) { db.execute(sql, [] of TrashPandaDB::SQL::Value) }
    exec_sql.call("CREATE TABLE outer_t (id INTEGER PRIMARY KEY)")
    exec_sql.call("CREATE TABLE inner_t (id INTEGER PRIMARY KEY)")
    exec_sql.call("INSERT INTO inner_t VALUES (2)")
    exec_sql.call("INSERT INTO inner_t VALUES (4)")
    5.times { |i| exec_sql.call("INSERT INTO outer_t VALUES (#{i + 1})") }

    before = db.subquery_exec_count
    rows = query_rows(db, "SELECT id FROM outer_t WHERE id IN (SELECT id FROM inner_t) ORDER BY id")
    assert_equal [2_i64, 4_i64], rows.map { |r| r[0] }
    assert_equal 1_i64, db.subquery_exec_count - before

    # The cache is cleared per statement: the next statement re-executes.
    before = db.subquery_exec_count
    db.execute("SELECT id FROM outer_t WHERE id IN (SELECT id FROM inner_t)", [] of TrashPandaDB::SQL::Value)
    assert_equal 1_i64, db.subquery_exec_count - before
  end

  def test_exists_subquery_executed_once_per_statement
    db = TrashPandaDB::SQL::Database.new
    exec_sql = ->(sql : String) { db.execute(sql, [] of TrashPandaDB::SQL::Value) }
    exec_sql.call("CREATE TABLE outer_t (id INTEGER PRIMARY KEY)")
    exec_sql.call("CREATE TABLE inner_t (id INTEGER PRIMARY KEY)")
    exec_sql.call("INSERT INTO inner_t VALUES (1)")
    3.times { |i| exec_sql.call("INSERT INTO outer_t VALUES (#{i + 1})") }

    before = db.subquery_exec_count
    rows = query_rows(db, "SELECT id, EXISTS(SELECT 1 FROM inner_t WHERE id = 1) FROM outer_t ORDER BY id")
    assert_equal [1_i64, 2_i64, 3_i64], rows.map { |r| r[0] }
    assert_equal 1_i64, db.subquery_exec_count - before
  end

  def test_subquery_cache_cleared_between_statements_sees_new_data
    db = TrashPandaDB::SQL::Database.new
    exec_sql = ->(sql : String) { db.execute(sql, [] of TrashPandaDB::SQL::Value) }
    exec_sql.call("CREATE TABLE outer_t (id INTEGER PRIMARY KEY)")
    exec_sql.call("CREATE TABLE inner_t (id INTEGER PRIMARY KEY)")
    exec_sql.call("INSERT INTO inner_t VALUES (2)")
    exec_sql.call("INSERT INTO outer_t VALUES (1)")
    exec_sql.call("INSERT INTO outer_t VALUES (2)")
    exec_sql.call("INSERT INTO outer_t VALUES (3)")

    rows = query_rows(db, "SELECT id FROM outer_t WHERE id IN (SELECT id FROM inner_t) ORDER BY id")
    assert_equal [2_i64], rows.map { |r| r[0] }

    exec_sql.call("INSERT INTO inner_t VALUES (3)")
    rows = query_rows(db, "SELECT id FROM outer_t WHERE id IN (SELECT id FROM inner_t) ORDER BY id")
    assert_equal [2_i64, 3_i64], rows.map { |r| r[0] }
  end
end

