require "./spec_helper"

# Q-02 / GitHub #216: per-statement materialization budget across
# joins, CTE materialization (recursive + non-recursive) and
# INSERT..SELECT.  Budgets are lowered via PRAGMA so the tests stay
# tiny; defaults are 1M rows / 256 MB (see Database constants).
class MaterializationBudgetTest < TPDBTest
  private def seed_cross(db, n : Int32 = 40)
    db.exec("CREATE TABLE a (x INTEGER)")
    db.exec("CREATE TABLE b (y INTEGER)")
    db.exec("CREATE TABLE dst (p INTEGER, q INTEGER)")
    n.times { |i| db.exec("INSERT INTO a VALUES (?)", i) }
    n.times { |i| db.exec("INSERT INTO b VALUES (?)", i) }
  end

  def test_cartesian_join_over_budget_errors_not_ooms
    with_mem_db do |db|
      seed_cross(db) # 40 x 40 = 1600 joined rows
      db.exec("PRAGMA max_materialized_rows = 100")
      assert_raises_matching(DB::Error, /join.*exceeded maximum materialized rows/) do
        db.query_all("SELECT a.x, b.y FROM a CROSS JOIN b", as: Int64)
      end
      # A LIMIT-capped prefix scan still truncates instead of erroring.
      assert_equal [0_i64, 0_i64, 0_i64, 0_i64, 0_i64],
        db.query_all("SELECT a.x FROM a CROSS JOIN b LIMIT 5", as: Int64)
    end
  end

  def test_multiplicative_recursive_cte_capped_by_total_rows
    with_mem_db do |db|
      db.exec("PRAGMA max_materialized_rows = 100")
      # Each iteration squares the working set (1, 2, 4, 8, ... rows per
      # iteration joined against itself); without a total-row cap this
      # doubles to OOM around iteration 30.  The budget must trip first.
      assert_raises_matching(DB::Error, /recursive CTE.*exceeded maximum materialized rows/) do
        db.query_all("WITH RECURSIVE r(x) AS (SELECT 1 UNION ALL SELECT a.x FROM r a CROSS JOIN r b) SELECT COUNT(*) FROM r", as: Int64)
      end
    end
  end

  def test_nonrecursive_cte_over_budget_errors
    with_mem_db do |db|
      seed_cross(db)
      db.exec("PRAGMA max_materialized_rows = 10")
      assert_raises_matching(DB::Error, /CTE.*exceeded maximum materialized rows/) do
        db.query_all("WITH c(x) AS (SELECT x FROM a) SELECT x FROM c", as: Int64)
      end
    end
  end

  def test_insert_select_cross_join_bounded_and_atomic
    with_mem_db do |db|
      seed_cross(db) # 1600-row cross product
      db.exec("PRAGMA max_materialized_rows = 100")
      assert_raises_matching(DB::Error, /exceeded/) do
        db.exec("INSERT INTO dst SELECT a.x, b.y FROM a CROSS JOIN b")
      end
      # Statement atomicity: nothing was written.
      assert_equal 0_i64, db.query_one("SELECT COUNT(*) FROM dst", as: Int64)
      # Restoring a generous budget lets the same statement succeed.
      db.exec("PRAGMA max_materialized_rows = 100000")
      db.exec("INSERT INTO dst SELECT a.x, b.y FROM a CROSS JOIN b")
      assert_equal 1600_i64, db.query_one("SELECT COUNT(*) FROM dst", as: Int64)
    end
  end

  def test_under_budget_queries_unaffected
    with_mem_db do |db|
      seed_cross(db) # defaults: 1M rows / 256 MB
      assert_equal 1600_i64, db.query_one("SELECT COUNT(*) FROM a CROSS JOIN b", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt WHERE x < 5) SELECT x FROM cnt", as: Int64)
      db.exec("INSERT INTO dst SELECT a.x, b.y FROM a CROSS JOIN b")
      assert_equal 1600_i64, db.query_one("SELECT COUNT(*) FROM dst", as: Int64)
    end
  end

  # S-07 (#245): statement_timeout bounds wall-clock mutex hold time for
  # queries the Q-02 charge sites never see (plain single-table scans).
  # A 1 ms deadline over a recursive CTE that would run far longer must
  # trip "statement timeout"; 0 disables and the same query completes.
  def test_statement_timeout_trips_and_zero_disables
    with_mem_db do |db|
      db.exec("PRAGMA statement_timeout = 1")
      assert_equal 1_i64, db.query_one("PRAGMA statement_timeout", as: Int64)
      assert_raises_matching(DB::Error, /statement timeout/) do
        db.query_all(
          "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt WHERE x < 100000) SELECT x FROM cnt",
          as: Int64)
      end
      db.exec("PRAGMA statement_timeout = 0")
      assert_equal [1_i64, 2_i64, 3_i64],
        db.query_all(
          "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt WHERE x < 3) SELECT x FROM cnt",
          as: Int64)
      assert_raises_matching(DB::Error, /statement_timeout/) do
        db.exec("PRAGMA statement_timeout = -1")
      end
    end
  end

  def test_byte_budget_and_pragma_round_trip
    with_mem_db do |db|
      seed_cross(db, 5)
      # Defaults are readable back through the PRAGMAs.
      assert_equal 1_000_000_i64, db.query_one("PRAGMA max_materialized_rows", as: Int64)
      assert_equal 256_000_000_i64, db.query_one("PRAGMA max_materialized_bytes", as: Int64)
      db.exec("PRAGMA max_materialized_bytes = 500")
      assert_equal 500_i64, db.query_one("PRAGMA max_materialized_bytes", as: Int64)
      assert_raises_matching(DB::Error, /exceeded maximum materialized bytes/) do
        db.query_all("SELECT a.x, b.y FROM a CROSS JOIN b", as: Int64)
      end
      # Negative values are rejected, like other range-checked PRAGMAs.
      assert_raises_matching(DB::Error, /max_materialized_rows/) do
        db.exec("PRAGMA max_materialized_rows = -1")
      end
    end
  end
end
