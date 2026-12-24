require "../spec_helper"

# Q-01: unbounded parser/evaluator recursion crashed the process with a
# stack overflow on a ~20 KB statement (20,000 nested parentheses).
# Nesting past the depth budget (Parser::MAX_DEPTH / Database::
# MAX_EXPR_DEPTH, both 500) must now raise DB::Error.  These tests run
# in whatever context `crystal run` gives them; a regression would
# abort the whole spec process rather than fail an assertion.
class ParserDepthTest < TPDBTest
  # The exact verified repro from the security review.
  def test_parenthesised_expression_20000_deep_raises_db_error
    with_mem_db do |db|
      sql = "SELECT " + "(" * 20_000 + "1" + ")" * 20_000
      assert_raises_matching DB::Error, /nested too deeply/ do
        db.query_one(sql, as: Int64)
      end
    end
  end

  def test_not_chain_raises_db_error
    with_mem_db do |db|
      sql = "SELECT " + "NOT " * 20_000 + "1"
      assert_raises_matching DB::Error, /nested too deeply/ do
        db.query_one(sql, as: Int64)
      end
    end
  end

  def test_bitwise_not_chain_raises_db_error
    with_mem_db do |db|
      sql = "SELECT " + "~" * 20_000 + "1"
      assert_raises_matching DB::Error, /nested too deeply/ do
        db.query_one(sql, as: Int64)
      end
    end
  end

  def test_nested_function_calls_raise_db_error
    with_mem_db do |db|
      sql = "SELECT " + "abs(" * 20_000 + "1" + ")" * 20_000
      assert_raises_matching DB::Error, /nested too deeply/ do
        db.query_one(sql, as: Int64)
      end
    end
  end

  def test_nested_case_expressions_raise_db_error
    with_mem_db do |db|
      sql = "SELECT " + "CASE WHEN 1 THEN " * 20_000 + "1" + " END" * 20_000
      assert_raises_matching DB::Error, /nested too deeply/ do
        db.query_one(sql, as: Int64)
      end
    end
  end

  def test_nested_in_subqueries_raise_db_error
    with_mem_db do |db|
      sql = "SELECT 1 WHERE 1 IN (" + "1 IN (" * 20_000 + "1" + ")" * 20_000 + ")"
      assert_raises_matching DB::Error, /nested too deeply/ do
        db.query_one(sql, as: Int64)
      end
    end
  end

  def test_nested_scalar_subqueries_raise_db_error
    with_mem_db do |db|
      sql = "1"
      20_000.times { sql = "(SELECT #{sql})" }
      assert_raises_matching DB::Error, /nested too deeply/ do
        db.query_one("SELECT #{sql}", as: Int64)
      end
    end
  end

  def test_nested_from_subqueries_raise_db_error
    with_mem_db do |db|
      sql = "SELECT x FROM (SELECT 1 AS x)"
      19_999.times { sql = "SELECT x FROM (#{sql})" }
      assert_raises_matching DB::Error, /nested too deeply/ do
        db.query_one(sql, as: Int64)
      end
    end
  end

  def test_deeply_nested_cte_raises_db_error
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x INTEGER)"
      db.exec "INSERT INTO t VALUES (1)"
      # A CTE body cannot itself start with WITH in this grammar, so
      # nest each WITH inside a FROM subquery (which accepts WITH):
      # sql_{n+1} = SELECT x FROM (WITH c AS (SELECT x FROM (<sql_n>))
      # SELECT x FROM c).  Both the WITH and the subquery nesting grow.
      sql = "SELECT x FROM t"
      5_000.times do
        sql = "SELECT x FROM (WITH c AS (SELECT x FROM (#{sql})) SELECT x FROM c)"
      end
      assert_raises_matching DB::Error, /nested too deeply/ do
        db.query_one(sql, as: Int64)
      end
    end
  end

  def test_left_deep_and_chain_raises_db_error
    # Flat `a AND a AND ...` parses iteratively, so only the
    # evaluation-side guard (eval_expr) can stop this one.
    with_mem_db do |db|
      sql = "SELECT " + Array.new(5_000, "1").join(" AND ")
      assert_raises_matching DB::Error, /nested too deeply/ do
        db.query_one(sql, as: Int64)
      end
    end
  end

  def test_left_deep_add_chain_raises_db_error
    with_mem_db do |db|
      sql = "SELECT " + Array.new(5_000, "1").join(" + ")
      assert_raises_matching DB::Error, /nested too deeply/ do
        db.query_one(sql, as: Int64)
      end
    end
  end

  def test_deep_compound_select_raises_db_error
    with_mem_db do |db|
      sql = Array.new(5_000, "SELECT 1").join(" UNION ALL ")
      assert_raises_matching DB::Error, /nested too deeply/ do
        db.query_all(sql, as: Int64)
      end
    end
  end

  def test_deeply_nested_default_raises_db_error
    # DEFAULT expressions round-trip through expr_to_sql; a deeply
    # nested one must raise DB::Error there too, not overflow.
    with_mem_db do |db|
      sql = "CREATE TABLE t (x INTEGER DEFAULT " + "(" * 20_000 + "1" + ")" * 20_000 + ")"
      assert_raises_matching DB::Error, /nested too deeply/ do
        db.exec sql
      end
    end
  end

  def test_database_usable_after_depth_error
    with_mem_db do |db|
      sql = "SELECT " + "(" * 20_000 + "1" + ")" * 20_000
      assert_raises DB::Error do
        db.query_one(sql, as: Int64)
      end
      # The failed statement must not leave depth counters wedged.
      assert_equal 1_i64, db.query_one("SELECT 1", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT " + "(" * 100 + "1" + ")" * 100, as: Int64)
    end
  end

  def test_moderately_nested_queries_still_work
    with_mem_db do |db|
      db.exec "CREATE TABLE t (x INTEGER)"
      db.exec "INSERT INTO t VALUES (7)"

      # 100 parentheses around a literal.
      assert_equal 1_i64, db.query_one("SELECT " + "(" * 100 + "1" + ")" * 100, as: Int64)

      # 100 NOTs (even count -> identity).
      assert_equal 1_i64, db.query_one("SELECT " + "NOT " * 100 + "1", as: Int64)

      # 50 nested function calls.
      assert_equal 1_i64, db.query_one("SELECT " + "abs(" * 50 + "1" + ")" * 50, as: Int64)

      # 20 nested scalar subqueries and 20 nested FROM subqueries.
      sql = "1"
      20.times { sql = "(SELECT #{sql})" }
      assert_equal 1_i64, db.query_one("SELECT #{sql}", as: Int64)

      from_sql = "SELECT x FROM t"
      20.times { from_sql = "SELECT x FROM (#{from_sql})" }
      assert_equal 7_i64, db.query_one(from_sql, as: Int64)

      # A short left-deep operator chain.
      assert_equal 100_i64, db.query_one("SELECT " + Array.new(100, "1").join(" + "), as: Int64)

      # Short nested WITHs (each inside a FROM subquery).
      cte_sql = "SELECT x FROM t"
      10.times { cte_sql = "SELECT x FROM (WITH c AS (SELECT x FROM (#{cte_sql})) SELECT x FROM c)" }
      assert_equal 7_i64, db.query_one(cte_sql, as: Int64)
    end
  end
end
