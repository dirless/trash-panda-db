require "./spec_helper"

# Regression specs for HYDROGEN_REPORT SQL findings Q-01..Q-19 (issues 188..206).

private def hs_exec(db : TrashPandaDB::SQL::Database, sql : String, args : Array(TrashPandaDB::SQL::Value) = [] of TrashPandaDB::SQL::Value)
  db.execute(sql, args)
end

private def hs_rows(db : TrashPandaDB::SQL::Database, sql : String, args : Array(TrashPandaDB::SQL::Value) = [] of TrashPandaDB::SQL::Value)
  hs_exec(db, sql, args).as(TrashPandaDB::SQL::QueryResult).rows
end

private def hs_ints(db : TrashPandaDB::SQL::Database, sql : String, args : Array(TrashPandaDB::SQL::Value) = [] of TrashPandaDB::SQL::Value)
  hs_rows(db, sql, args).map { |r| r[0].as(Int64) }
end

private def hs_strs(db : TrashPandaDB::SQL::Database, sql : String, args : Array(TrashPandaDB::SQL::Value) = [] of TrashPandaDB::SQL::Value)
  hs_rows(db, sql, args).map { |r| r[0].as(String) }
end

private def hs_cleanup_db(path : String)
  File.delete(path) rescue nil
  File.delete("#{path}-wal") rescue nil
end

private def hs_collect(db, sql : String)
  cols = [] of String
  rows = [] of Array(DB::Any)
  db.query(sql) do |rs|
    cols = rs.column_names.dup
    rs.each do
      row = [] of DB::Any
      rs.column_count.times { row << rs.read }
      rows << row
    end
  end
  {cols, rows}
end

private def hs_pragma_rows(db, sql : String)
  rows = [] of Array(DB::Any)
  db.query(sql) do |rs|
    rs.each do
      r = [] of DB::Any
      rs.column_count.times { r << rs.read }
      rows << r
    end
  end
  rows
end

class HydrogenSqlTransactionFixesTest < TPDBTest
  def test_q01_rollback_to_savepoint_restores_btrees_and_catalog
    path = File.join(Dir.tempdir, "tpdb_hs_q01_#{Process.pid}.tpdb")
    hs_cleanup_db(path)
    begin
      DB.open "trashpanda:#{path}" do |db|
        db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT UNIQUE)"
        db.exec "CREATE INDEX idx_t_v ON t(v)"
        db.exec "INSERT INTO t VALUES (1, 'a')"
        db.exec "BEGIN"
        db.exec "SAVEPOINT s1"
        db.exec "CREATE TABLE u (id INTEGER PRIMARY KEY, v TEXT)"
        db.exec "INSERT INTO u VALUES (1, 'x')"
        60.times { |i| db.exec "INSERT INTO t VALUES (?, ?)", i + 2, "payload-#{i}-" + "z" * 100 }
        db.exec "ROLLBACK TO s1"
        db.exec "INSERT INTO t VALUES (2, 'b')"
        assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM t")
        assert_raises_matching(DB::Error, /no such table/) { db.scalar("SELECT COUNT(*) FROM u") }
        db.exec "COMMIT"
      end
      DB.open "trashpanda:#{path}" do |db|
        assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM t")
        assert_equal 1_i64, db.scalar("SELECT id FROM t WHERE v = 'a'")
        assert_raises_matching(DB::Error, /no such table/) { db.scalar("SELECT COUNT(*) FROM u") }
        assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "INSERT INTO t VALUES (3, 'b')" }
      end
    ensure
      hs_cleanup_db(path)
    end
  end

  def test_q02_failed_statement_does_not_leak_savepoint_frames
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "BEGIN"
      db.exec "SAVEPOINT sp"
      30.times do
        assert_raises(DB::Error) { db.exec "INSERT INTO t VALUES (1, 'a'), (1, 'b')" }
      end
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t")
      db.exec "INSERT INTO t VALUES (2, 'ok')"
      db.exec "ROLLBACK TO sp"
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t")
      db.exec "INSERT INTO t VALUES (3, 'after')"
      db.exec "COMMIT"
      assert_equal [3_i64], db.query_all("SELECT id FROM t", as: Int64)
    end
  end

  def test_q03_vacuum_refuses_active_transaction
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'committed')"
      db.exec "BEGIN"
      db.exec "INSERT INTO t VALUES (2, 'uncommitted')"
      assert_raises_matching(DB::Error, /VACUUM/) { db.exec "VACUUM" }
      db.exec "INSERT INTO t VALUES (3, 'still-active')"
      db.exec "ROLLBACK"
      assert_equal [1_i64], db.query_all("SELECT id FROM t", as: Int64)
    end
  end

  def test_q03_top_level_savepoint_release_commits_and_saves_catalog
    path = File.join(Dir.tempdir, "tpdb_hs_q03_#{Process.pid}.tpdb")
    hs_cleanup_db(path)
    begin
      DB.open "trashpanda:#{path}" do |db|
        db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
        db.exec "SAVEPOINT top"
        db.exec "CREATE TABLE u (id INTEGER PRIMARY KEY)"
        db.exec "INSERT INTO u VALUES (1)"
        db.exec "RELEASE SAVEPOINT top"
      end
      DB.open "trashpanda:#{path}" do |db|
        assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM u")
      end
    ensure
      hs_cleanup_db(path)
    end
  end

  def test_q03_top_level_savepoint_tracks_owner_fiber
    sql_db = TrashPandaDB::SQL::Database.new
    hs_exec(sql_db, "CREATE TABLE t (id INTEGER PRIMARY KEY)")
    sql_db.commit_pager
    started = Channel(Nil).new
    release = Channel(Nil).new
    finished = Channel(Exception?).new
    spawn do
      begin
        hs_exec(sql_db, "SAVEPOINT top")
        started.send(nil)
        release.receive
        hs_exec(sql_db, "INSERT INTO t VALUES (1)")
        hs_exec(sql_db, "RELEASE SAVEPOINT top")
        finished.send(nil)
      rescue ex
        finished.send(ex)
      end
    end
    started.receive
    ex = assert_raises(DB::Error) { hs_exec(sql_db, "INSERT INTO t VALUES (2)") }
    assert_match /owned by another connection/, ex.message.to_s
    release.send(nil)
    assert_nil finished.receive
    assert_equal [1_i64], hs_ints(sql_db, "SELECT id FROM t")
  end

  def test_q04_concurrent_reader_sees_only_committed_data_and_schema
    sql_db = TrashPandaDB::SQL::Database.new
    hs_exec(sql_db, "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
    hs_exec(sql_db, "INSERT INTO t VALUES (1, 'committed')")
    hs_exec(sql_db, "CREATE TABLE keep_table (id INTEGER PRIMARY KEY, v TEXT)")
    hs_exec(sql_db, "INSERT INTO keep_table VALUES (1, 'kept')")
    sql_db.commit_pager
    started = Channel(Nil).new
    release = Channel(Nil).new
    finished = Channel(Exception?).new
    spawn do
      begin
        hs_exec(sql_db, "BEGIN")
        hs_exec(sql_db, "INSERT INTO t VALUES (2, 'uncommitted')")
        hs_exec(sql_db, "CREATE TABLE unseen (x INTEGER)")
        hs_exec(sql_db, "CREATE INDEX idx_v ON t(v)")
        60.times do |i|
          hs_exec(sql_db, "INSERT INTO t VALUES (?, ?)",
            [(i + 10).to_i64.as(TrashPandaDB::SQL::Value), ("y" * 100).as(TrashPandaDB::SQL::Value)])
        end
        hs_exec(sql_db, "DROP TABLE keep_table")
        started.send(nil)
        release.receive
        hs_exec(sql_db, "ROLLBACK")
        finished.send(nil)
      rescue ex
        finished.send(ex)
      end
    end
    started.receive

    assert_equal [1_i64], hs_ints(sql_db, "SELECT COUNT(*) FROM t")
    assert_equal [1_i64], hs_ints(sql_db, "SELECT (SELECT COUNT(*) FROM t)")
    assert_equal [1_i64], hs_ints(sql_db, "SELECT COUNT(*) FROM t a JOIN t b ON a.id = b.id")
    assert_equal ["committed"], hs_strs(sql_db, "SELECT v FROM t WHERE v = 'committed'")
    assert_equal [1_i64], hs_ints(sql_db, "SELECT COUNT(*) FROM keep_table")
    assert_equal [0_i64], hs_ints(sql_db, "SELECT COUNT(*) FROM t WHERE id = 2")
    assert_raises_matching(DB::Error, /no such table/) { hs_ints(sql_db, "SELECT COUNT(*) FROM unseen") }

    release.send(nil)
    assert_nil finished.receive
    assert_equal [1_i64], hs_ints(sql_db, "SELECT COUNT(*) FROM t")
    assert_equal [1_i64], hs_ints(sql_db, "SELECT COUNT(*) FROM keep_table")
    assert_raises_matching(DB::Error, /no such table/) { hs_ints(sql_db, "SELECT COUNT(*) FROM unseen") }
  end

  def test_q05_subquery_cache_cleared_for_recursive_cte
    with_mem_db do |db|
      rows = db.query_all(
        "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT (SELECT MAX(x) FROM c) + 1 FROM c WHERE x < 3) SELECT x FROM c",
        as: Int64
      )
      assert_equal [1_i64, 2_i64, 3_i64], rows
    end
  end

  def test_q05_default_subquery_reevaluated_per_row
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER DEFAULT (SELECT COUNT(*) FROM t))"
      db.exec "INSERT INTO t (id) VALUES (1), (2)"
      assert_equal [0_i64, 1_i64], db.query_all("SELECT n FROM t ORDER BY id", as: Int64)
    end
  end

  def test_q06_not_operator_precedence
    with_mem_db do |db|
      assert_equal 0_i64, db.scalar("SELECT NOT 1 = 1")
      assert_equal 1_i64, db.scalar("SELECT NOT 0 = 1")
      assert_equal 0_i64, db.scalar("SELECT NOT 1 + 1 = 2")
      assert_equal 0_i64, db.scalar("SELECT NOT NULL IS NULL")
      assert_equal 0_i64, db.scalar("SELECT NOT 1 BETWEEN 0 AND 2")
      assert_equal 0_i64, db.scalar("SELECT NOT 0 BETWEEN 0 AND 2")
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO t VALUES (1), (2)"
      assert_equal [2_i64], db.query_all("SELECT id FROM t WHERE NOT id = 1", as: Int64)
    end
  end

  def test_q07_column_rhs_aborts_index_extraction
    with_mem_db do |db|
      db.exec "CREATE TABLE p (id INTEGER PRIMARY KEY, b INTEGER DEFAULT 9)"
      db.exec "INSERT INTO p VALUES (1, 1), (9, 9), (2, 9)"
      assert_equal [1_i64, 9_i64], db.query_all("SELECT id FROM p WHERE id = b ORDER BY id", as: Int64)

      db.exec "CREATE TABLE s (id INTEGER PRIMARY KEY, a INTEGER, b INTEGER DEFAULT 9)"
      db.exec "CREATE INDEX idx_s_a ON s(a)"
      db.exec "INSERT INTO s VALUES (1, 5, 5), (2, 10, 5), (3, 8, 7), (4, 9, 9), (5, 4, 9)"
      assert_equal [1_i64, 4_i64], db.query_all("SELECT id FROM s WHERE a = b ORDER BY id", as: Int64)
      assert_equal [2_i64, 3_i64], db.query_all("SELECT id FROM s WHERE a > b ORDER BY id", as: Int64)
      assert_equal [1_i64, 4_i64], db.query_all("SELECT id FROM s WHERE a BETWEEN b AND b ORDER BY id", as: Int64)
    end
  end

  def test_q08_unique_index_exact_verification_above_2_53
    with_mem_db do |db|
      big1 = 9007199254740992_i64
      big2 = 9007199254740993_i64
      db.exec "CREATE TABLE u (id INTEGER PRIMARY KEY, x INTEGER UNIQUE)"
      db.exec "INSERT INTO u VALUES (1, ?), (2, ?)", big1, big2
      assert_equal [big1, big2], db.query_all("SELECT x FROM u ORDER BY x", as: Int64)
      assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "INSERT INTO u VALUES (3, ?)", big1 }
      assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "INSERT INTO u VALUES (3, ?)", big2 }

      db.exec "CREATE TABLE v (id INTEGER PRIMARY KEY, x INTEGER)"
      db.exec "CREATE UNIQUE INDEX ux_v ON v(x)"
      db.exec "INSERT INTO v VALUES (1, ?), (2, 0)", big1
      db.exec "UPDATE v SET x = ? WHERE id = 2", big2
      assert_equal [big1, big2], db.query_all("SELECT x FROM v ORDER BY x", as: Int64)
      assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "UPDATE v SET x = ? WHERE id = 2", big1 }
      assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "INSERT INTO v VALUES (3, ?)", big2 }

      db.exec "INSERT INTO u VALUES (3, ?) ON CONFLICT(x) DO NOTHING", big2
      assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM u")
      db.exec "INSERT INTO u VALUES (4, ?) ON CONFLICT(x) DO UPDATE SET id = 10", big2
      assert_equal 10_i64, db.scalar("SELECT id FROM u WHERE x = ?", big2)
      assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM u")
    end
  end

  def test_q09_canonical_key_bool_and_int64_group_together
    with_mem_db do |db|
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM (SELECT DISTINCT v FROM (SELECT 1 AS v UNION ALL SELECT (1 = 1) AS v))")
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM (SELECT v, COUNT(*) FROM (SELECT 1 AS v UNION ALL SELECT (1 = 1) AS v) GROUP BY v)")
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM (SELECT 1 AS v INTERSECT SELECT (1 = 1) AS v)")
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM (SELECT 1 AS v EXCEPT SELECT (1 = 1) AS v)")
      assert_equal 4_i64, db.scalar("SELECT SUM(c) FROM (SELECT COUNT(*) OVER (PARTITION BY v) AS c FROM (SELECT 1 AS v UNION ALL SELECT (1 = 1) AS v))")
    end
  end

  def test_q10_float_int_inf_and_nan_ordering
    sql_db = TrashPandaDB::SQL::Database.new
    assert sql_db.compare_values_pub(Float64::INFINITY, 1_i64) > 0
    assert sql_db.compare_values_pub(-Float64::INFINITY, 1_i64) < 0
    assert sql_db.compare_values_pub(1_i64, Float64::INFINITY) < 0
    assert sql_db.compare_values_pub(1_i64, -Float64::INFINITY) > 0
    assert_equal 0, sql_db.compare_values_pub(Float64::NAN, Float64::NAN)
    assert sql_db.compare_values_pub(Float64::NAN, 1_i64) > 0
    assert sql_db.compare_values_pub(1_i64, Float64::NAN) < 0
    with_mem_db do |db|
      assert_equal true, db.scalar("SELECT 1e999 > 9223372036854775807")
      assert_equal true, db.scalar("SELECT -1e999 < -9223372036854775807")
      assert_equal false, db.scalar("SELECT 1e999 < 9223372036854775807")
    end
  end

  def test_q11_recursive_cte_cap_dedup_remaining_and_trailing_clauses
    with_mem_db do |db|
      db.exec "CREATE TABLE src (x INTEGER)"
      db.exec "INSERT INTO src VALUES (5), (5), (5), (7)"
      rows = db.query_all(
        "WITH RECURSIVE c(x) AS (SELECT x FROM src UNION SELECT x + 1 FROM c WHERE x < 6) SELECT x FROM c LIMIT 3",
        as: Int64
      )
      assert_equal [5_i64, 6_i64, 7_i64], rows.sort

      assert_equal [1_i64, 2_i64], db.query_all(
        "WITH RECURSIVE c1(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c1 WHERE x < 5), " \
        "c2(y) AS (SELECT 1 UNION ALL SELECT y + 1 FROM c2 WHERE y < 3) SELECT x FROM c1 LIMIT 2",
        as: Int64
      )

      assert_equal [1_i64, 2_i64, 3_i64], db.query_all(
        "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5 LIMIT 3) SELECT x FROM c",
        as: Int64
      )

      assert_equal [4_i64, 3_i64], db.query_all(
        "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5 ORDER BY x DESC LIMIT 2 OFFSET 1) SELECT x FROM c",
        as: Int64
      )
    end
  end

  def test_q12_windows_before_limit_on_subquery_cte_and_join_paths
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t VALUES (1, 10), (2, 20), (3, 30)"
      assert_equal [3_i64], db.query_all("SELECT COUNT(*) OVER () FROM (SELECT v FROM t) LIMIT 1", as: Int64)
      assert_equal [3_i64], db.query_all("WITH c AS (SELECT v FROM t) SELECT COUNT(*) OVER () FROM c LIMIT 1", as: Int64)
      assert_equal [3_i64], db.query_all("SELECT COUNT(*) OVER () FROM t a JOIN t b ON a.id = b.id LIMIT 1", as: Int64)
      rows = db.query_all(
        "SELECT v, ROW_NUMBER() OVER (ORDER BY v DESC) AS rn FROM (SELECT v FROM t) ORDER BY rn LIMIT 2",
        as: {Int64, Int64}
      )
      assert_equal [{30_i64, 1_i64}, {20_i64, 2_i64}], rows
    end
  end

  def test_q12_window_range_frames_with_nulls
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, x INTEGER)"
      db.exec "INSERT INTO t VALUES (1, NULL), (2, NULL), (3, 1), (4, 2), (5, 3)"
      counts = db.query_all(
        "SELECT COUNT(*) OVER (ORDER BY x RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) FROM t ORDER BY x NULLS FIRST",
        as: Int64
      )
      assert_equal [2_i64, 2_i64, 1_i64, 2_i64, 2_i64], counts

      counts2 = db.query_all(
        "SELECT COUNT(*) OVER (ORDER BY x RANGE BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) FROM t ORDER BY x NULLS FIRST",
        as: Int64
      )
      assert_equal [2_i64, 2_i64, 2_i64, 3_i64, 4_i64], counts2

      counts3 = db.query_all(
        "SELECT COUNT(*) OVER (ORDER BY x NULLS LAST RANGE BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) FROM t ORDER BY x NULLS LAST",
        as: Int64
      )
      assert_equal [0_i64, 1_i64, 2_i64, 5_i64, 5_i64], counts3

      counts4 = db.query_all(
        "SELECT COUNT(*) OVER (ORDER BY x NULLS LAST RANGE BETWEEN 4 FOLLOWING AND UNBOUNDED FOLLOWING) FROM t ORDER BY x NULLS LAST",
        as: Int64
      )
      assert_equal [2_i64, 2_i64, 2_i64, 2_i64, 2_i64], counts4
    end
  end

  def test_q12_window_with_group_by_and_implicit_aggregate
    with_mem_db do |db|
      db.exec "CREATE TABLE t (g TEXT, v INTEGER)"
      db.exec "INSERT INTO t VALUES ('a', 1), ('a', 2), ('b', 10)"
      rows = db.query_all(
        "SELECT g, SUM(v) AS s, ROW_NUMBER() OVER (ORDER BY SUM(v) DESC) AS rn FROM t GROUP BY g ORDER BY rn",
        as: {String, Int64, Int64}
      )
      assert_equal [{"b", 10_i64, 1_i64}, {"a", 3_i64, 2_i64}], rows
      row = db.query_one("SELECT SUM(v), ROW_NUMBER() OVER () FROM t", as: {Int64, Int64})
      assert_equal 13_i64, row[0]
      assert_equal 1_i64, row[1]
    end
  end

  def test_q12_lag_lead_offsets_and_ntile_distribution
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (1), (2), (3)"
      rows = db.query_all(
        "SELECT v, LAG(v, 0) OVER (ORDER BY v), LEAD(v, 9223372036854775807, -1) OVER (ORDER BY v), " \
        "LAG(v, -1, -1) OVER (ORDER BY v) FROM t ORDER BY v",
        as: {Int64, Int64, Int64, Int64}
      )
      assert_equal [{1_i64, 1_i64, -1_i64, 2_i64}, {2_i64, 2_i64, -1_i64, 3_i64}, {3_i64, 3_i64, -1_i64, -1_i64}], rows

      db.exec "CREATE TABLE n (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO n (v) VALUES (1), (2), (3), (4), (5)"
      buckets = db.query_all("SELECT NTILE(3) OVER (ORDER BY v) FROM n ORDER BY v", as: Int64)
      assert_equal [1_i64, 1_i64, 2_i64, 2_i64, 3_i64], buckets
      buckets10 = db.query_all("SELECT NTILE(10) OVER (ORDER BY v) FROM n ORDER BY v", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64], buckets10
      assert_raises_matching(DB::Error, /positive integer/) { db.scalar("SELECT NTILE(0) OVER (ORDER BY v) FROM n") }
    end
  end

  def test_q13_integer_primary_key_affinity_and_overflow
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (5.0, 'a')"
      assert_equal [5_i64], db.query_all("SELECT id FROM t", as: Int64)
      assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "INSERT INTO t VALUES (5.0, 'dup')" }
      assert_raises_matching(DB::Error, /datatype mismatch/) { db.exec "INSERT INTO t VALUES ('abc', 'bad')" }
      db.exec "INSERT INTO t VALUES (9223372036854775807, 'max')"
      assert_equal 9223372036854775807_i64, db.scalar("SELECT id FROM t WHERE v = 'max'")
      db.exec "INSERT INTO t (v) VALUES ('after-max')"
      assert_equal 3_i64, db.scalar("SELECT COUNT(*) FROM t")
      assert_equal 9223372036854775807_i64, db.scalar("SELECT id FROM t WHERE v = 'max'")
      db.exec "UPDATE t SET id = 6.0 WHERE v = 'a'"
      assert_equal 6_i64, db.scalar("SELECT id FROM t WHERE v = 'a'")
      assert_raises_matching(DB::Error, /datatype mismatch/) { db.exec "UPDATE t SET id = 'nope' WHERE v = 'a'" }
    end
  end

  def test_q14_column_qualification_and_star_expansion
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'a'), (2, 'b')"
      cols, rows = hs_collect(db, "SELECT t.* FROM t ORDER BY id")
      assert_equal ["id", "v"], cols
      assert_equal [1_i64, "a"], rows[0]
      assert_equal [2_i64, "b"], rows[1]

      cols2, rows2 = hs_collect(db, "SELECT *, 1 FROM t ORDER BY 1 DESC")
      assert_equal ["id", "v", "1"], cols2
      assert_equal [2_i64, "b", 1_i64], rows2[0]
      assert_equal [1_i64, "a", 1_i64], rows2[1]

      cols3, rows3 = hs_collect(db, "SELECT *, 1 FROM t GROUP BY id ORDER BY id")
      assert_equal ["id", "v", "1"], cols3
      assert_equal 2, rows3.size
      assert_equal [1_i64, "a", 1_i64], rows3[0]

      _, rows4 = hs_collect(db, "SELECT *, 1 FROM t ORDER BY 2 DESC")
      assert_equal [2_i64, "b", 1_i64], rows4[0]
      assert_equal [1_i64, "a", 1_i64], rows4[1]

      assert_raises_matching(DB::Error, /no such column/) { db.scalar("SELECT bogus.id FROM t") }
      assert_raises_matching(DB::Error, /no such column/) { db.scalar("SELECT bogus.id FROM t a JOIN t b ON a.id = b.id") }
    end
  end

  def test_q15_overflow_and_argument_errors_are_wrapped
    with_mem_db do |db|
      assert_equal 9223372036854775807_i64, db.scalar("SELECT CAST(1e99 AS INTEGER)")
      assert_equal(-9223372036854775808_i64, db.scalar("SELECT CAST(-1e99 AS INTEGER)"))
      assert_equal 0_i64, db.scalar("SELECT CAST('abc' AS INTEGER)")
      assert_equal 1_i64, db.scalar("SELECT 'abc' | 1")
      assert_nil db.scalar("SELECT date('2020-01-01', '999999999999999999999999 days')")
      assert_nil db.scalar("SELECT date('2020-01-01', '2147483647 years')")
      assert_raises_matching(DB::Error, /overflow/) { db.scalar("SELECT ABS(-9223372036854775808)") }
      assert_raises_matching(DB::Error, /datatype mismatch/) { db.scalar("SELECT 'x' LIMIT 'abc'") }
    end
  end

  def test_q16_scientific_notation_qualified_keywords_and_cast
    with_mem_db do |db|
      assert_equal 100000.0, db.scalar("SELECT 1e5").as(Float64)
      assert_equal 0.5, db.scalar("SELECT .5").as(Float64)
      assert_equal 150.0, db.scalar("SELECT 1.5e2").as(Float64)
      assert_equal 0.05, db.scalar("SELECT 5e-2").as(Float64)

      db.exec "CREATE TABLE t (col INTEGER)"
      db.exec "INSERT INTO t VALUES (42)"
      assert_equal 42_i64, db.scalar("SELECT set.col FROM t AS set")
      assert_equal 42_i64, db.scalar("SELECT key.col FROM t AS key")
      assert_equal 42_i64, db.scalar("SELECT \"t\".col FROM t")
      assert_equal 42_i64, db.scalar("SELECT t.\"col\" FROM t")

      assert_equal "abc", db.scalar("SELECT CAST('abc' AS VARCHAR(255))")
      assert_equal 1.0, db.scalar("SELECT CAST(1 AS DECIMAL(10, 2))").as(Float64)
      assert_raises_matching(DB::Error, /CAST requires AS/) { db.scalar("SELECT CAST(1)") }
    end
  end

  def test_q16_insert_select_returning_transaction_keywords_and_window_errors
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      first = db.query_all("INSERT INTO t SELECT 1, 'a' ON CONFLICT(id) DO UPDATE SET v = 'b' RETURNING id, v", as: {Int64, String})
      assert_equal [{1_i64, "a"}], first
      second = db.query_all("INSERT INTO t SELECT 1, 'a' ON CONFLICT(id) DO UPDATE SET v = 'b' RETURNING id, v", as: {Int64, String})
      assert_equal [{1_i64, "b"}], second

      db.exec "BEGIN TRANSACTION"
      db.exec "INSERT INTO t VALUES (2, 'x')"
      db.exec "ROLLBACK TRANSACTION"
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t")
      db.exec "BEGIN TRANSACTION"
      db.exec "INSERT INTO t VALUES (3, 'y')"
      db.exec "COMMIT TRANSACTION"
      assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM t")

      plan = db.query_all("EXPLAIN WITH c AS (SELECT 1 AS x) SELECT x FROM c", as: String)
      assert !plan.empty?

      assert_raises_matching(DB::Error, /non-negative/) do
        db.scalar("SELECT SUM(id) OVER (ORDER BY id ROWS BETWEEN -1 PRECEDING AND CURRENT ROW) FROM t")
      end
    end
  end

  def test_q17_three_valued_logic_and_functions
    with_mem_db do |db|
      assert_equal false, db.scalar("SELECT NULL IN ()")
      assert_equal true, db.scalar("SELECT NULL NOT IN ()")
      assert_equal false, db.scalar("SELECT 1 IN ()")

      db.exec "CREATE TABLE e (v INTEGER)"
      rows = db.query_all("SELECT ABS(v), COUNT(*) FROM e", as: {Int64?, Int64})
      assert_equal 1, rows.size
      assert_equal true, rows[0][0].nil?
      assert_equal 0_i64, rows[0][1]

      db.exec "CREATE TABLE u (id INTEGER PRIMARY KEY, v TEXT UNIQUE)"
      db.exec "INSERT INTO u VALUES (1, 'a')"
      db.exec "INSERT INTO u VALUES (2, 'a') ON CONFLICT(v) DO UPDATE SET v = EXCLUDED.v || 'b'"
      assert_equal "ab", db.scalar("SELECT v FROM u WHERE id = 1")
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM u")

      assert_equal "a", db.scalar("SELECT SUBSTR('abc', -5, 3)")
      assert_equal true, db.scalar("SELECT ? LIKE 'a%b'", "a\nb")
      assert_equal "abc", db.scalar("SELECT X'6162' || 'c'")
      assert_equal 2_i64, db.scalar("SELECT LENGTH(X'0001')")
      assert_equal "ab", db.scalar("SELECT CAST(X'6162' AS TEXT)")
      assert_equal "AB", db.scalar("SELECT UPPER(X'6162')")
      assert_equal false, db.scalar("SELECT X'6162' LIKE 'ab'")
      assert_equal "abc", db.scalar("SELECT REPLACE('abc', '', 'x')")
      assert_equal 123_i64, db.scalar("SELECT CAST('123abc' AS INTEGER)")
      assert_equal 3_i64, db.scalar("SELECT MAX(1, 2, 3)")
      assert_equal 1_i64, db.scalar("SELECT MIN(3, 2, 1)")
      assert_nil db.scalar("SELECT MAX(1, NULL, 2)")
      assert_raises_matching(DB::Error, /exactly 1 argument/) { db.scalar("SELECT SUM(1, 2)") }
      assert_raises_matching(DB::Error, /exactly 1 argument/) { db.scalar("SELECT AVG(1, 2)") }
      assert_raises_matching(DB::Error, /exactly 1 argument/) { db.scalar("SELECT SUM(v, 2) OVER () FROM e") }
      assert_raises_matching(DB::Error, /1 argument/) { db.scalar("SELECT COUNT(1, 2)") }
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) WHERE 0")
      assert_nil db.scalar("SELECT date('2020-01-01', NULL)")
      assert_nil db.scalar("SELECT datetime('2020-01-01 00:00:00', NULL)")
    end
  end

  def test_q18_insert_nulls_values_evaluation_and_fk_upsert
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT DEFAULT 'd', w INTEGER DEFAULT 7)"
      db.exec "INSERT INTO t (id, v, w) VALUES (1, NULL, NULL)"
      db.exec "INSERT INTO t (id) VALUES (2)"
      row1 = db.query_one("SELECT v, w FROM t WHERE id = 1", as: {String?, Int64?})
      assert_nil row1[0]
      assert_nil row1[1]
      row2 = db.query_one("SELECT v, w FROM t WHERE id = 2", as: {String, Int64})
      assert_equal "d", row2[0]
      assert_equal 7_i64, row2[1]

      db.exec "CREATE TABLE vals (a INTEGER, b INTEGER)"
      assert_raises(DB::Error) { db.exec "INSERT INTO vals VALUES (1, a)" }

      db.exec "CREATE TABLE parent (id INTEGER PRIMARY KEY)"
      db.exec "CREATE TABLE child (pid INTEGER REFERENCES parent(id))"
      db.exec "PRAGMA foreign_keys = ON"
      db.exec "INSERT INTO parent VALUES (1)"
      db.exec "INSERT INTO child VALUES (1)"
      assert_raises_matching(DB::Error, /FOREIGN KEY/) do
        db.exec "INSERT INTO parent VALUES (1) ON CONFLICT(id) DO UPDATE SET id = 2"
      end
      assert_equal 1_i64, db.scalar("SELECT id FROM parent")
    end
  end

  def test_q18_cte_dml_fk_self_reference_and_drop_table
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t VALUES (1, 1), (2, 2), (3, 3)"
      db.exec "WITH c AS (SELECT 2 AS id) UPDATE t SET v = 20 FROM c WHERE t.id = c.id"
      assert_equal 20_i64, db.scalar("SELECT v FROM t WHERE id = 2")
      db.exec "WITH c AS (SELECT 1 AS id) DELETE FROM t USING c WHERE t.id = c.id"
      assert_equal [2_i64, 3_i64], db.query_all("SELECT id FROM t ORDER BY id", as: Int64)

      db.exec "CREATE TABLE emp (id INTEGER PRIMARY KEY, mgr INTEGER REFERENCES emp(id))"
      db.exec "PRAGMA foreign_keys = ON"
      db.exec "INSERT INTO emp VALUES (1, NULL), (2, 1)"
      assert_raises_matching(DB::Error, /FOREIGN KEY/) { db.exec "DELETE FROM emp WHERE id = 1" }
      db.exec "DELETE FROM emp"
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM emp")

      db.exec "CREATE TABLE par (id INTEGER PRIMARY KEY)"
      db.exec "CREATE TABLE chi (pid INTEGER REFERENCES par(id))"
      db.exec "INSERT INTO par VALUES (1)"
      db.exec "INSERT INTO chi VALUES (1)"
      assert_raises_matching(DB::Error, /FOREIGN KEY/) { db.exec "DROP TABLE par" }
      db.exec "DROP TABLE chi"
      db.exec "DROP TABLE par"
    end
  end

  def test_q18_alter_add_column_unique_and_rename_indexes
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'a')"
      db.exec "ALTER TABLE t ADD COLUMN u TEXT UNIQUE"
      db.exec "INSERT INTO t VALUES (2, 'b', 'x')"
      assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "INSERT INTO t VALUES (3, 'c', 'x')" }
      assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "UPDATE t SET u = 'x' WHERE id = 1" }

      db.exec "CREATE TABLE dup (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO dup VALUES (1, 'same'), (2, 'same')"
      assert_raises_matching(DB::Error, /UNIQUE/) do
        db.exec "ALTER TABLE dup ADD COLUMN w TEXT UNIQUE DEFAULT 'same'"
      end
      assert_equal ["same", "same"], db.query_all("SELECT v FROM dup ORDER BY id", as: String)

      db.exec "CREATE TABLE old (id INTEGER PRIMARY KEY, u TEXT UNIQUE, v INTEGER)"
      db.exec "CREATE INDEX idx_old_v ON old(v)"
      db.exec "INSERT INTO old VALUES (1, 'a', 10)"
      db.exec "ALTER TABLE old RENAME TO new"
      db.exec "INSERT INTO new VALUES (2, 'b', 20)"
      assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "INSERT INTO new VALUES (3, 'a', 30)" }
      assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "UPDATE new SET u = 'b' WHERE id = 1" }
      assert_equal [10_i64, 20_i64], db.query_all("SELECT v FROM new ORDER BY v", as: Int64)

      db.exec "CREATE TABLE op (k TEXT PRIMARY KEY, v INTEGER)"
      db.exec "ALTER TABLE op RENAME TO np"
      db.exec "INSERT INTO np VALUES ('a', 1)"
      assert_raises_matching(DB::Error, /UNIQUE/) { db.exec "INSERT INTO np VALUES ('a', 2)" }
    end
  end

  def test_q18_qualified_order_by_and_cte_column_quoting
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t VALUES (1, 20), (2, 10)"
      assert_equal [10_i64, 20_i64], db.query_all("SELECT v AS x FROM t ORDER BY t.v", as: Int64)
      assert_equal [10_i64, 20_i64], db.query_all("SELECT v AS x FROM t AS a ORDER BY a.v", as: Int64)
      assert_equal [1_i64, 2_i64], db.query_all("SELECT id FROM t GROUP BY id ORDER BY t.id", as: Int64)

      db.exec "CREATE TABLE d (id INTEGER PRIMARY KEY, v TEXT DEFAULT (WITH c(\"a b\") AS (SELECT 'x') SELECT \"a b\" FROM c))"
      db.exec "INSERT INTO d (id) VALUES (1)"
      assert_equal "x", db.scalar("SELECT v FROM d WHERE id = 1")
    end
  end

  def test_q19_pragmas_duplicates_writes_total_explain_and_errors
    with_mem_db do |db|
      db.exec "CREATE TABLE cp (a INTEGER, b INTEGER, c INTEGER, PRIMARY KEY (b, c))"
      rows = hs_pragma_rows(db, "PRAGMA table_info(cp)")
      assert_equal [0_i64, 1_i64, 2_i64], rows.map { |r| r[5].as(Int64) }

      assert_raises_matching(DB::Error, /duplicate column/) { db.exec "CREATE TABLE dup (a INTEGER, a TEXT)" }

      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "CREATE INDEX idx_t_v ON t(v)"
      db.exec "INSERT INTO t VALUES (1, 1), (2, 2)"
      plan = db.query_all("EXPLAIN SELECT COUNT(*) FROM t WHERE v = 1", as: String)
      assert plan.any? { |line| line.includes?("Full scan") }

      assert_raises(DB::Error) { db.exec "SELECT !" }
      assert_raises(DB::Error) { db.exec "SELECT 'unterminated" }
      assert_raises(DB::Error) { db.exec "SELEC 1" }
    end

    sql_db = TrashPandaDB::SQL::Database.new
    hs_exec(sql_db, "CREATE TABLE t (x INTEGER)")
    before = sql_db.writes_total
    hs_exec(sql_db, "WITH c(x) AS (SELECT 1) INSERT INTO t SELECT x FROM c")
    assert_equal before + 1, sql_db.writes_total
    after_insert = sql_db.writes_total
    hs_exec(sql_db, "WITH c(x) AS (SELECT 1) SELECT x FROM c")
    assert_equal after_insert, sql_db.writes_total
  end
end
