require "./spec_helper"

# Regression specs for btree leaf-chain integrity across tables.
# The production ops.db had health_checks leaf pages linked into the nodes
# btree via leaf_next pointers, causing a scan of nodes to return
# health_check rows decoded under the nodes schema.
#
# These specs exercise the conditions that produce cross-table leaf-chain
# corruption: heavy interleaved INSERT/DELETE across multiple tables with
# wide rows that trigger btree splits.

BTREE_ISO_DB = "./test_btree_iso.tpdb"

private def cleanup_iso_db
  File.delete(BTREE_ISO_DB) rescue nil
  File.delete("#{BTREE_ISO_DB}-wal") rescue nil
end

private def open_iso_db(&block : DB::Database ->)
  cleanup_iso_db
  DB.open "trashpanda:#{BTREE_ISO_DB}", &block
ensure
  cleanup_iso_db
end

private def sql_db_of(db : DB::Database) : TrashPandaDB::SQL::Database
  cnn = db.checkout
  (cnn.as(TrashPandaDB::Connection)).sql_db
ensure
  cnn.release if cnn
end

class BTreeLeafChainIsolationTest < TPDBTest
  def test_scan_of_table_a_never_returns_rows_from_table_b
    with_mem_db do |db|
      db.exec "CREATE TABLE nodes (id INTEGER PRIMARY KEY, name TEXT NOT NULL, ip TEXT NOT NULL)"
      db.exec "CREATE TABLE health_checks (id INTEGER PRIMARY KEY, node_id INTEGER, status TEXT, response_time_ms INTEGER)"

      db.exec "INSERT INTO nodes (name, ip) VALUES ('worker-01', '10.0.0.1')"
      db.exec "INSERT INTO nodes (name, ip) VALUES ('worker-02', '10.0.0.2')"

      # Insert enough health_checks to fill multiple leaf pages
      200.times do |i|
        db.exec "INSERT INTO health_checks (node_id, status, response_time_ms) VALUES (?, 'up', ?)",
          (i % 2 + 1), i
      end

      # Now prune most health_checks — this exercises delete_from_leaf
      db.exec "DELETE FROM health_checks WHERE id > 20"

      # Insert more health_checks to trigger splits on pages that were
      # previously freed (if free-list reuse is involved)
      200.times do |i|
        db.exec "INSERT INTO health_checks (node_id, status, response_time_ms) VALUES (?, 'up', ?)",
          (i % 2 + 1), i + 1000
      end

      # Verify: nodes scan returns exactly 2 rows with correct types
      node_rows = db.query_all "SELECT id, name, ip FROM nodes", as: {Int64, String, String}
      assert_equal 2, node_rows.size
      node_rows.each do |id, name, ip|
        assert id.is_a?(Int64)
        assert name.is_a?(String)
        assert ip.is_a?(String)
        assert name.starts_with?("worker-")
      end
    end
  end

  def test_scan_returns_correct_rows_after_heavy_interleaved_insert_delete_cycles
    with_mem_db do |db|
      db.exec "CREATE TABLE small (id INTEGER PRIMARY KEY, val TEXT NOT NULL)"
      db.exec "CREATE TABLE big (id INTEGER PRIMARY KEY, payload TEXT, owner_id INTEGER)"

      # Seed the small table
      5.times { |i| db.exec "INSERT INTO small (val) VALUES (?)", "item-#{i}" }

      # Run multiple rounds: insert many rows into big, then delete most of them
      5.times do |round|
        300.times do |i|
          db.exec "INSERT INTO big (payload, owner_id) VALUES (?, ?)",
            "payload-round#{round}-#{i}-#{("x" * 50)}", i % 5
        end
        db.exec "DELETE FROM big WHERE id > ?", (round * 300 + 10)
      end

      # Verify small table is intact
      small_rows = db.query_all "SELECT id, val FROM small ORDER BY id", as: {Int64, String}
      assert_equal 5, small_rows.size
      small_rows.each_with_index do |(id, val), i|
        assert_equal "item-#{i}", val
      end

      # Verify big table only has surviving rows
      big_count = db.scalar("SELECT COUNT(*) FROM big").as(Int64)
      assert big_count > 0
      # All surviving payload values should start with "payload-"
      db.query_all("SELECT payload FROM big LIMIT 50", as: String).each do |p|
        assert p.starts_with?("payload-")
      end
    end
  end

  def test_file_backed_db_survives_restart_with_multiple_tables_and_pruning
    cleanup_iso_db

    # Phase 1: create and populate
    DB.open "trashpanda:#{BTREE_ISO_DB}" do |db|
      db.exec "CREATE TABLE nodes (id INTEGER PRIMARY KEY, name TEXT NOT NULL, ip TEXT NOT NULL)"
      db.exec "CREATE TABLE checks (id INTEGER PRIMARY KEY, node_id INTEGER, status TEXT, ms INTEGER)"

      db.exec "INSERT INTO nodes (name, ip) VALUES ('n1', '1.2.3.4')"
      db.exec "INSERT INTO nodes (name, ip) VALUES ('n2', '5.6.7.8')"

      500.times do |i|
        db.exec "INSERT INTO checks (node_id, status, ms) VALUES (?, 'up', ?)",
          (i % 2 + 1), i
      end

      # Prune
      db.exec "DELETE FROM checks WHERE id > 50"

      # Re-insert to stress free-list
      500.times do |i|
        db.exec "INSERT INTO checks (node_id, status, ms) VALUES (?, 'up', ?)",
          (i % 2 + 1), i + 5000
      end
    end

    # Phase 2: reopen and verify
    DB.open "trashpanda:#{BTREE_ISO_DB}" do |db|
      nodes = db.query_all "SELECT id, name, ip FROM nodes ORDER BY id", as: {Int64, String, String}
      assert_equal 2, nodes.size
      assert_equal ["n1", "n2"], nodes.map(&.[1])

      statuses = db.query_all "SELECT DISTINCT status FROM checks", as: String
      assert_equal ["up"], statuses
    end

    cleanup_iso_db
  end

  def test_wide_rows_causing_splits_do_not_corrupt_other_tables
    with_mem_db do |db|
      db.exec "CREATE TABLE meta (id INTEGER PRIMARY KEY, key TEXT NOT NULL, value TEXT NOT NULL)"
      db.exec "CREATE TABLE events (id INTEGER PRIMARY KEY, data TEXT NOT NULL)"

      db.exec "INSERT INTO meta (key, value) VALUES ('version', '1.0')"
      db.exec "INSERT INTO meta (key, value) VALUES ('status', 'ok')"

      # Insert wide rows into events to force many page splits
      100.times do |i|
        db.exec "INSERT INTO events (data) VALUES (?)", "event-#{i}-#{"x" * 200}"
      end

      # Delete most events to free pages
      db.exec "DELETE FROM events WHERE id > 10"

      # Re-insert to potentially reuse freed pages
      100.times do |i|
        db.exec "INSERT INTO events (data) VALUES (?)", "event-v2-#{i}-#{"y" * 200}"
      end

      # meta table should be untouched
      meta = db.query_all "SELECT key, value FROM meta ORDER BY key", as: {String, String}
      assert_equal [{"status", "ok"}, {"version", "1.0"}], meta
    end
  end

  def test_update_on_one_table_does_not_leak_rows_into_another
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY, name TEXT NOT NULL)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY, name TEXT NOT NULL)"

      3.times { |i| db.exec "INSERT INTO a (name) VALUES (?)", "a-#{i}" }
      50.times { |i| db.exec "INSERT INTO b (name) VALUES (?)", "b-#{i}-#{"z" * 100}" }

      # Update all rows in b (forces delete+insert per row)
      db.exec "UPDATE b SET name = name || '-updated'"

      # Table a should be unchanged
      a_rows = db.query_all "SELECT id, name FROM a ORDER BY id", as: {Int64, String}
      assert_equal 3, a_rows.size
      assert_equal ["a-0", "a-1", "a-2"], a_rows.map(&.[1])

      # Table b should have all 50 rows with updated names
      b_rows = db.query_all "SELECT id, name FROM b ORDER BY id", as: {Int64, String}
      assert_equal 50, b_rows.size
      b_rows.each do |id, name|
        assert_match /^b-\d+-z+-updated$/, name
      end
    end
  end

  def test_alter_table_add_column_rewriting_rows_does_not_corrupt_other_tables
    with_mem_db do |db|
      db.exec "CREATE TABLE targets (id INTEGER PRIMARY KEY, name TEXT NOT NULL)"
      db.exec "CREATE TABLE logs (id INTEGER PRIMARY KEY, msg TEXT NOT NULL)"

      db.exec "INSERT INTO targets (name) VALUES ('t1')"
      db.exec "INSERT INTO targets (name) VALUES ('t2')"

      100.times { |i| db.exec "INSERT INTO logs (msg) VALUES (?)", "log-#{i}-#{"p" * 80}" }

      # ALTER TABLE ADD COLUMN rewrites every row in targets via update = delete + insert
      db.exec "ALTER TABLE targets ADD COLUMN status TEXT DEFAULT 'active'"

      # Verify targets got the new column
      targets = db.query_all "SELECT id, name, status FROM targets ORDER BY id", as: {Int64, String, String}
      assert_equal 2, targets.size
      targets.each { |_, _, status| assert_equal "active", status }

      # Verify logs are untouched
      log_count = db.scalar("SELECT COUNT(*) FROM logs").as(Int64)
      assert_equal 100, log_count

      first_log = db.query_one("SELECT msg FROM logs WHERE id = 1", as: String)
      assert first_log.starts_with?("log-0-")
    end
  end
end

