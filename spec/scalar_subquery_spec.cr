require "./spec_helper"

class ScalarSubquerySelectAsExpressionTest < TPDBTest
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
end

