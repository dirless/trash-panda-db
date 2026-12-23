require "./spec_helper"

private def sql_db_of(db : DB::Database) : SQL::Database
  cnn = db.checkout
  (cnn.as(TrashPandaDB::Connection)).sql_db
ensure
  cnn.release if cnn
end

class ExplainTest < TPDBTest
  def test_returns_a_plan_string_for_a_full_scan
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      rows = db.query_all "EXPLAIN SELECT * FROM t", as: String
      assert_equal 1, rows.size
      assert_includes rows.first, "scan"
    end
  end

  def test_shows_pk_lookup_when_where_is_on_pk
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      rows = db.query_all "EXPLAIN SELECT * FROM t WHERE id = 1", as: String
      assert_includes rows.first.downcase, "pk lookup"
    end
  end

  def test_shows_index_scan_when_a_secondary_index_is_used
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE INDEX idx_v ON t(v)"
      rows = db.query_all "EXPLAIN SELECT * FROM t WHERE v = 'hello'", as: String
      assert rows.any? { |r| r.downcase.includes?("index") }
    end
  end

  def test_explain_query_plan_is_accepted_as_an_alias
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      rows = db.query_all "EXPLAIN QUERY PLAN SELECT * FROM t", as: String
      assert rows.size > 0
    end
  end

  def test_explain_estimate_tracks_live_rows_without_scanning
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      1000.times { |i| db.exec "INSERT INTO t (id, v) VALUES (?, ?)", i + 1, "val#{i + 1}" }
      db.exec "DELETE FROM t WHERE id <= 400"
      rows = db.query_all "EXPLAIN SELECT * FROM t", as: String
      assert_includes rows.first, "~600 rows"
      refute_includes rows.first, "~1000 rows"
    end
  end

  def test_explain_estimate_survives_reopen
    delete_db_files(DB_FILENAME)
    DB.open "trashpanda:#{DB_FILENAME}" do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      10.times { |i| db.exec "INSERT INTO t (id, v) VALUES (?, ?)", i + 1, "val#{i + 1}" }
      db.exec "DELETE FROM t WHERE id <= 4"
    end
    DB.open "trashpanda:#{DB_FILENAME}" do |db|
      rows = db.query_all "EXPLAIN SELECT * FROM t", as: String
      assert_includes rows.first, "~6 rows"
    end
  ensure
    delete_db_files(DB_FILENAME)
  end
end

class MetricsCountersTest < TPDBTest
  def test_queries_total_increments_per_execute_call
    with_mem_db do |db|
      sdb = sql_db_of(db)
      before = sdb.queries_total
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO t (id) VALUES (1)"
      db.scalar "SELECT COUNT(*) FROM t"
      assert_equal before + 3, sdb.queries_total
    end
  end

  def test_writes_total_counts_only_dml_ddl
    with_mem_db do |db|
      sdb = sql_db_of(db)
      before = sdb.writes_total
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO t (id) VALUES (1)"
      db.scalar "SELECT COUNT(*) FROM t"
      assert_equal before + 2, sdb.writes_total
    end
  end

  def test_slow_queries_total_increments_when_threshold_is_zero
    with_mem_db do |db|
      sdb = sql_db_of(db)
      before = sdb.slow_queries_total
      ENV["TPDB_SLOW_QUERY_MS"] = "0"
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      assert sdb.slow_queries_total > before
    ensure
      ENV.delete("TPDB_SLOW_QUERY_MS")
    end
  end

  def test_slow_queries_total_does_not_increment_for_fast_queries_with_high_threshold
    with_mem_db do |db|
      sdb = sql_db_of(db)
      ENV["TPDB_SLOW_QUERY_MS"] = "999999"
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.scalar "SELECT 1"
      assert_equal 0, sdb.slow_queries_total
    ensure
      ENV.delete("TPDB_SLOW_QUERY_MS")
    end
  end
end

