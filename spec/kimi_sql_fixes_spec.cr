require "./spec_helper"

# Regression specs for Kimi report SQL findings H-13, H-19..H-26, M-16..M-26, C-06/H-14.
class KimiSqlFixesTest < TPDBTest
  def test_h19_update_integer_pk_moves_row
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'a')"
      db.exec "UPDATE t SET id = 2 WHERE id = 1"
      assert_equal ["a"], db.query_all("SELECT v FROM t WHERE id = 2", as: String)
      db.exec "INSERT INTO t VALUES (1, 'b')"
      assert_equal 2, db.query_all("SELECT id FROM t ORDER BY id", as: Int64).size
    end
  end

  def test_h20_text_and_composite_pk_enforced
    with_mem_db do |db|
      db.exec "CREATE TABLE tp (k TEXT PRIMARY KEY, v INT)"
      db.exec "INSERT INTO tp VALUES ('a', 1)"
      assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "INSERT INTO tp VALUES ('a', 2)" }
      db.exec "CREATE TABLE cp (a INT, b INT, PRIMARY KEY (a, b))"
      db.exec "INSERT INTO cp VALUES (1, 1)"
      db.exec "INSERT INTO cp VALUES (1, 2)"
      assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "INSERT INTO cp VALUES (1, 1)" }
      db.exec "CREATE TABLE ti (k TEXT PRIMARY KEY, v INT)"
      db.exec "INSERT INTO ti SELECT 'x', 1"
      db.exec "INSERT INTO ti SELECT 'y', 2"
      assert_equal 2, db.query_all("SELECT k FROM ti ORDER BY k", as: String).size
    end
  end

  def test_h20_composite_pk_survives_reopen
    path = File.join(Dir.tempdir, "tpdb_kimi_composite_pk_#{Process.pid}.tpdb")
    File.delete(path) rescue nil
    File.delete("#{path}-wal") rescue nil
    begin
      DB.open "trashpanda:#{path}" do |db|
        db.exec "CREATE TABLE cp (a INT, b INT, PRIMARY KEY (a, b))"
        db.exec "INSERT INTO cp VALUES (1, 2)"
        assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "INSERT INTO cp VALUES (1, 2)" }
      end
      DB.open "trashpanda:#{path}" do |db|
        assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM cp")
        assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "INSERT INTO cp VALUES (1, 2)" }
        db.exec "INSERT INTO cp VALUES (1, 3)"
        assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM cp")
      end
    ensure
      File.delete(path) rescue nil
      File.delete("#{path}-wal") rescue nil
    end
  end

  def test_h21_replace_secondary_and_pk_cleanup
    with_mem_db do |db|
      db.exec "CREATE TABLE r (id INTEGER PRIMARY KEY, email TEXT UNIQUE, v INT)"
      db.exec "INSERT INTO r VALUES (1, 'e1', 1), (2, 'e2', 2)"
      db.exec "INSERT OR REPLACE INTO r VALUES (3, 'e1', 3)"
      assert_equal [2_i64, 3_i64], db.query_all("SELECT id FROM r ORDER BY id", as: Int64)
      db.exec "INSERT OR REPLACE INTO r VALUES (2, 'e9', 9)"
      db.exec "INSERT INTO r VALUES (4, 'e2', 4)"
      assert_equal [2_i64, 3_i64, 4_i64], db.query_all("SELECT id FROM r ORDER BY id", as: Int64)
    end
  end

  def test_h22_composite_range_boundaries
    with_mem_db do |db|
      db.exec "CREATE TABLE c (a INT, b INT)"
      db.exec "CREATE INDEX ci ON c (a, b)"
      db.exec "INSERT INTO c VALUES (1, 10), (2, 20), (3, 30)"
      assert_equal [1_i64, 2_i64], db.query_all("SELECT a FROM c WHERE a <= 2 ORDER BY a", as: Int64)
      assert_equal [1_i64, 2_i64], db.query_all("SELECT a FROM c WHERE a BETWEEN 1 AND 2 ORDER BY a", as: Int64)
      db.exec "DELETE FROM c WHERE a <= 2"
      assert_equal [3_i64], db.query_all("SELECT a FROM c", as: Int64)
    end
  end

  def test_h23_h19_upsert_not_null_where_and_pk_change
    with_mem_db do |db|
      db.exec "CREATE TABLE nn (id INTEGER PRIMARY KEY, v TEXT NOT NULL)"
      db.exec "INSERT INTO nn VALUES (1, 'x')"
      assert_raises_matching(DB::Error, /NOT NULL/) do
        db.exec "INSERT INTO nn VALUES (1, 'y') ON CONFLICT(id) DO UPDATE SET v = NULL"
      end
      db.exec "INSERT INTO nn VALUES (1, 'z') ON CONFLICT(id) DO UPDATE SET v = 'changed' WHERE 0"
      assert_equal ["x"], db.query_all("SELECT v FROM nn", as: String)
      db.exec "INSERT INTO nn VALUES (1, 'z') ON CONFLICT(id) DO UPDATE SET id = 5"
      assert_equal [5_i64], db.query_all("SELECT id FROM nn", as: Int64)
    end
  end

  def test_h24_recursive_union_all_and_limit_error
    with_mem_db do |db|
      rows = db.query_all("WITH RECURSIVE c(x) AS (SELECT 0 UNION ALL SELECT x+1 FROM c WHERE x < 2) SELECT x FROM c", as: Int64)
      assert_equal [0_i64, 1_i64, 2_i64], rows
      rows2 = db.query_all("WITH RECURSIVE c(x) AS (SELECT 0 UNION SELECT x+1 FROM c WHERE x < 3) SELECT x FROM c", as: Int64)
      assert_equal [0_i64, 1_i64, 2_i64, 3_i64], rows2
      assert_raises_matching(DB::Error, /recursive CTE/) do
        db.query_all("WITH RECURSIVE c(x) AS (SELECT 0 UNION ALL SELECT x+1 FROM c WHERE x < 10005) SELECT COUNT(*) FROM c", as: Int64)
      end
    end
  end

  def test_h25_exact_numeric_and_union
    with_mem_db do |db|
      rows = db.query_all("SELECT 9007199254740992 UNION SELECT 9007199254740993 ORDER BY 1", as: Int64)
      assert_equal [9007199254740992_i64, 9007199254740993_i64], rows
      assert_equal false, db.scalar("SELECT 9007199254740993 = 9007199254740992.0")
      assert_equal true, db.scalar("SELECT 2.5 < 3")
      assert_equal true, db.scalar("SELECT 2.5 > 2")
    end
  end

  def test_h13_index_strict_range_and_signed_zero
    with_mem_db do |db|
      db.exec "CREATE TABLE n (v REAL)"
      db.exec "CREATE INDEX ni ON n (v)"
      db.exec "INSERT INTO n VALUES (9007199254740992)"
      db.exec "INSERT INTO n VALUES (9007199254740993)"
      assert_equal [9007199254740993_i64], db.query_all("SELECT v FROM n WHERE v > 9007199254740992", as: Int64)
      assert_equal [9007199254740992_i64], db.query_all("SELECT v FROM n WHERE v < 9007199254740993", as: Int64)
      db.exec "CREATE TABLE z (v REAL)"
      db.exec "CREATE INDEX zi ON z (v)"
      db.exec "INSERT INTO z VALUES (-0.0)"
      assert_equal 1, db.query_all("SELECT v FROM z WHERE v = 0.0", as: Float64).size
    end
  end

  def test_h26_rename_nonleading_index_column
    with_mem_db do |db|
      db.exec "CREATE TABLE rn (a INT, b INT)"
      db.exec "CREATE INDEX rni ON rn (a, b)"
      db.exec "INSERT INTO rn VALUES (1, 10)"
      db.exec "ALTER TABLE rn RENAME COLUMN b TO c"
      db.exec "INSERT INTO rn VALUES (2, 20)"
      assert_equal [20_i64], db.query_all("SELECT c FROM rn WHERE a = 2", as: Int64)
      assert_equal [1_i64, 2_i64], db.query_all("SELECT a FROM rn WHERE a <= 2 ORDER BY a", as: Int64)
    end
  end

  def test_m16_no_from_pipeline
    with_mem_db do |db|
      assert_equal [] of Int64, db.query_all("SELECT 1 LIMIT 0", as: Int64)
      assert_equal [] of Int64, db.query_all("SELECT 1 WHERE 0", as: Int64)
      assert_equal 1_i64, db.scalar("SELECT COUNT(*)")
      assert_equal 1_i64, db.scalar("SELECT ROW_NUMBER() OVER ()")
    end
  end

  def test_m17_wildcard_ordinal_order_by_and_m18_implicit_limit
    with_mem_db do |db|
      db.exec "CREATE TABLE o (a INT, b INT)"
      db.exec "INSERT INTO o VALUES (1, 2), (2, 1)"
      rows = db.query_all("SELECT * FROM o ORDER BY 2", as: {Int64, Int64})
      assert_equal [{2_i64, 1_i64}, {1_i64, 2_i64}], rows
      db.exec "CREATE TABLE cnt (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO cnt VALUES (1)"
      assert_equal [] of Int64, db.query_all("SELECT COUNT(*) FROM cnt LIMIT 0", as: Int64)
    end
  end

  def test_m20_m21_arity
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /columns/) { db.query_all("WITH c(a,b) AS (SELECT 1) SELECT * FROM c", as: Int64) }
      assert_raises_matching(DB::Error, /columns/) { db.query_all("SELECT (SELECT 1,2)", as: Int64) }
      assert_raises_matching(DB::Error, /columns/) { db.query_all("SELECT 1 IN (SELECT 1,2)", as: Int64) }
    end
  end

  def test_m22_m23_nested_window_and_lag_default
    with_mem_db do |db|
      db.exec "CREATE TABLE w (x INT)"
      db.exec "INSERT INTO w VALUES (10), (20)"
      assert_equal [2_i64, 3_i64], db.query_all("SELECT ROW_NUMBER() OVER (ORDER BY x) + 1 FROM w ORDER BY x", as: Int64)
      assert_equal [10_i64, 10_i64], db.query_all("SELECT LAG(x, 1, x) OVER (ORDER BY x) FROM w ORDER BY x", as: Int64)
    end
  end

  def test_m24_unary_not_and_m25_check_and_m26_arity
    with_mem_db do |db|
      assert_equal 1_i64, db.scalar("SELECT NOT 'abc'")
      assert_nil db.scalar("SELECT NOT NULL")
      assert_equal 1_i64, db.scalar("SELECT NOT 0")
      db.exec "CREATE TABLE ck (v INT CHECK (0))"
      assert_raises_matching(DB::Error, /CHECK/) { db.exec "INSERT INTO ck VALUES (NULL)" }
      assert_raises_matching(DB::Error, /NULLIF/) { db.query_all("SELECT NULLIF(1)", as: Int64) }
    end
  end

  def test_m27_outer_limit_bounds_recursive_cte
    with_mem_db do |db|
      assert_equal [1_i64, 2_i64, 3_i64], db.query_all(
        "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt) SELECT x FROM cnt LIMIT 3", as: Int64)
      assert_equal [3_i64, 4_i64], db.query_all(
        "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt) SELECT x FROM cnt LIMIT 2 OFFSET 2", as: Int64)
      # Non-prefix outer queries keep the bounded-recursion error.
      assert_raises_matching(DB::Error, /recursive CTE/) do
        db.query_all("WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt) SELECT COUNT(*) FROM cnt", as: Int64)
      end
    end
  end

  def test_m28_running_window_aggregates_match_reference
    with_mem_db do |db|
      db.exec "CREATE TABLE w (x INT)"
      db.exec "INSERT INTO w VALUES (1), (2), (3), (4), (5)"
      # Default RANGE frame with ORDER BY (running aggregate) and the
      # UNBOUNDED..UNBOUNDED frame exercise the incremental path.
      sums = db.query_all("SELECT SUM(x) OVER (ORDER BY x) FROM w ORDER BY x", as: Int64)
      assert_equal [1_i64, 3_i64, 6_i64, 10_i64, 15_i64], sums
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT COUNT(x) OVER (ORDER BY x) FROM w ORDER BY x", as: Int64)
      totals = db.query_all("SELECT SUM(x) OVER (ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) FROM w ORDER BY x", as: Int64)
      assert_equal [15_i64, 15_i64, 15_i64, 15_i64, 15_i64], totals
      maxes = db.query_all("SELECT MAX(x) OVER (ORDER BY x) FROM w ORDER BY x", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64], maxes
      # A sliding frame still goes through the exact per-frame path.
      sliding = db.query_all("SELECT SUM(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) FROM w ORDER BY x", as: Int64)
      assert_equal [1_i64, 3_i64, 5_i64, 7_i64, 9_i64], sliding
      # Peers share a RANGE CURRENT ROW frame end in the default frame.
      db.exec "CREATE TABLE wp (x INT, v INT)"
      db.exec "INSERT INTO wp VALUES (1, 10), (2, 20), (2, 30), (3, 40)"
      peer_sums = db.query_all("SELECT SUM(v) OVER (ORDER BY x) FROM wp ORDER BY x, v", as: Int64)
      assert_equal [10_i64, 60_i64, 60_i64, 100_i64], peer_sums
    end
  end

  def test_m29_join_limit_short_circuits_final_step
    with_mem_db do |db|
      db.exec "CREATE TABLE a (x INT)"
      db.exec "CREATE TABLE b (y INT)"
      db.exec "INSERT INTO a VALUES (1), (2), (3)"
      db.exec "INSERT INTO b VALUES (10), (20), (30)"
      rows = db.query_all("SELECT a.x, b.y FROM a CROSS JOIN b LIMIT 2", as: {Int64, Int64})
      assert_equal [{1_i64, 10_i64}, {1_i64, 20_i64}], rows
      assert_equal [] of Int64, db.query_all("SELECT a.x FROM a CROSS JOIN b LIMIT 0", as: Int64)
      off = db.query_all("SELECT a.x, b.y FROM a CROSS JOIN b LIMIT 2 OFFSET 4", as: {Int64, Int64})
      assert_equal [{2_i64, 20_i64}, {2_i64, 30_i64}], off
      # LEFT JOIN with LIMIT keeps its NULL-extension prefix shape.
      left_rows = db.query_all("SELECT a.x, b.y FROM a LEFT JOIN b ON b.y = a.x + 100 LIMIT 2", as: {Int64, Int64?})
      assert_equal 2, left_rows.size
      assert_equal 1_i64, left_rows[0][0]
    end
  end

  def test_c06_h14_tx_owner_and_pragma_rollback
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "BEGIN"
      db.exec "INSERT INTO t VALUES (1)"
      db.exec "PRAGMA foreign_keys = ON"
      other_err = ""
      spawn do
        begin
          db.exec "INSERT INTO t VALUES (2)"
        rescue e
          other_err = e.message || ""
        end
      end
      sleep 0.2.seconds
      assert_match(/another connection/, other_err)
      db.exec "ROLLBACK"
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t")
      assert_equal 0_i64, db.scalar("PRAGMA foreign_keys")
    end
  end
end
