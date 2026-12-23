require "./spec_helper"

DIRLESS_DB = "./test_dirless.tpdb"

private def open_dirless_db(&block : DB::Database ->)
  DB.open "trashpanda:#{DIRLESS_DB}", &block
end

private def cleanup_dirless
  File.delete(DIRLESS_DB) rescue nil
  File.delete("#{DIRLESS_DB}-wal") rescue nil
end

class DirlessBackendCompatibilityTest < TPDBTest
  def setup
    cleanup_dirless
  end

  def teardown
    cleanup_dirless
  end

  def test_pragma_statements_are_accepted_as_no_ops
    DB.open("trashpanda::memory:") do |db|
      db.exec "PRAGMA foreign_keys = ON"
      db.exec "PRAGMA journal_mode = WAL"
      db.exec "PRAGMA synchronous = NORMAL"
      db.exec "PRAGMA busy_timeout = 5000"
    end
  end

  def test_begin_immediate_deferred_exclusive_are_accepted
    DB.open("trashpanda::memory:") do |db|
      db.exec "BEGIN IMMEDIATE"
      db.exec "ROLLBACK"
      db.exec "BEGIN DEFERRED"
      db.exec "ROLLBACK"
      db.exec "BEGIN EXCLUSIVE"
      db.exec "ROLLBACK"
    end
  end

  def test_string_concatenation_works
    DB.open("trashpanda::memory:") do |db|
      v = db.scalar("SELECT 'hello' || ' ' || 'world'").as(String)
      assert_equal "hello world", v
    end
  end

  def test_concat_with_parameters_works
    DB.open("trashpanda::memory:") do |db|
      v = db.scalar("SELECT '-' || ? || ' seconds'", 30_i64).as(String)
      assert_equal "-30 seconds", v
    end
  end

  def test_strftime
    DB.open("trashpanda::memory:") do |db|
      v = db.scalar("SELECT strftime('%Y-%m-%dT%H:%M:%SZ', 'now')").as(String)
      assert_match /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/, v
    end
  end

  def test_datetime
    DB.open("trashpanda::memory:") do |db|
      v = db.scalar("SELECT DATETIME('now')").as(String)
      assert_match /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$/, v
    end
  end

  def test_datetime_with_modifier_subtracts_seconds
    DB.open("trashpanda::memory:") do |db|
      v = db.scalar("SELECT DATETIME('now', '-30 seconds')").as(String)
      assert_match /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$/, v
    end
  end

  def test_datetime_with_concat_parameter_modifier_works
    DB.open("trashpanda::memory:") do |db|
      v = db.scalar("SELECT DATETIME('now', '-' || ? || ' seconds')", 30_i64).as(String)
      assert_match /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$/, v
    end
  end

  def test_coalesce_returns_first_non_null_value
    DB.open("trashpanda::memory:") do |db|
      v = db.scalar("SELECT COALESCE(NULL, NULL, 42)").as(Int64)
      assert_equal 42_i64, v
    end
  end

  def test_coalesce_max_col_fallback_on_empty_table_returns_fallback
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)"
      v = db.scalar("SELECT COALESCE(MAX(n), 1000) FROM t").as(Int64)
      assert_equal 1000_i64, v
    end
  end

  def test_coalesce_max_col_fallback_on_populated_table_returns_max
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)"
      db.exec "INSERT INTO t (id, n) VALUES (1, 5)"
      db.exec "INSERT INTO t (id, n) VALUES (2, 99)"
      db.exec "INSERT INTO t (id, n) VALUES (3, 3)"
      v = db.scalar("SELECT COALESCE(MAX(n), 0) FROM t").as(Int64)
      assert_equal 99_i64, v
    end
  end

  def test_ifnull_returns_second_arg_when_first_is_null
    DB.open("trashpanda::memory:") do |db|
      v = db.scalar("SELECT IFNULL(NULL, 'fallback')").as(String)
      assert_equal "fallback", v
    end
  end

  def test_nullif_returns_null_when_both_args_are_equal
    DB.open("trashpanda::memory:") do |db|
      v = db.scalar("SELECT NULLIF(1, 1)")
      assert_nil v
    end
  end

  def test_nullif_returns_first_arg_when_args_differ
    DB.open("trashpanda::memory:") do |db|
      v = db.scalar("SELECT NULLIF(1, 2)").as(Int64)
      assert_equal 1_i64, v
    end
  end

  def test_check_and_references_in_create_table_do_not_cause_parse_errors
    DB.open("trashpanda::memory:") do |db|
      db.exec <<-SQL
        CREATE TABLE users (
          id   TEXT PRIMARY KEY,
          name TEXT NOT NULL UNIQUE,
          age  INTEGER CHECK (age > 0)
        )
      SQL
      db.exec <<-SQL
        CREATE TABLE posts (
          id      INTEGER PRIMARY KEY,
          user_id TEXT NOT NULL REFERENCES users(id),
          title   TEXT NOT NULL
        )
      SQL
      db.exec "INSERT INTO users (id, name, age) VALUES ('u1', 'Alice', 30)"
      db.exec "INSERT INTO posts (id, user_id, title) VALUES (1, 'u1', 'Hello')"
      n = db.scalar("SELECT COUNT(*) FROM posts").as(Int64)
      assert_equal 1_i64, n
    end
  end

  def test_default
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, gecos TEXT NOT NULL DEFAULT '')"
      db.exec "INSERT INTO t (id) VALUES (1)"
      v = db.scalar("SELECT gecos FROM t WHERE id = 1").as(String)
      assert_equal "", v
    end
  end

  def test_default_with_literal_string_is_applied_on_insert
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, shell TEXT NOT NULL DEFAULT '/bin/bash')"
      db.exec "INSERT INTO t (id) VALUES (1)"
      v = db.scalar("SELECT shell FROM t WHERE id = 1").as(String)
      assert_equal "/bin/bash", v
    end
  end

  def test_default_strftime_is_applied_on_insert
    DB.open("trashpanda::memory:") do |db|
      db.exec <<-SQL
        CREATE TABLE t (
          id         INTEGER PRIMARY KEY,
          created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))
        )
      SQL
      db.exec "INSERT INTO t (id) VALUES (1)"
      v = db.scalar("SELECT created_at FROM t WHERE id = 1").as(String)
      assert_match /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/, v
    end
  end

  def test_default_is_persisted_and_restored_after_reopen
    open_dirless_db do |db|
      db.exec <<-SQL
        CREATE TABLE t (
          id   INTEGER PRIMARY KEY,
          note TEXT NOT NULL DEFAULT 'hello'
        )
      SQL
    end

    open_dirless_db do |db|
      db.exec "INSERT INTO t (id) VALUES (1)"
      v = db.scalar("SELECT note FROM t WHERE id = 1").as(String)
      assert_equal "hello", v
    end
  end

  def test_on_conflict_do_update_upserts_an_existing_row
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE settings (key TEXT, value TEXT NOT NULL)"
      db.exec "INSERT INTO settings (key, value) VALUES ('x', 'old')"
      sql = "INSERT INTO settings (key, value) VALUES ('x', 'new') ON CONFLICT (key) DO UPDATE SET value = ?"
      db.exec sql, "updated"
      v = db.scalar("SELECT value FROM settings WHERE key = 'x'").as(String)
      assert_equal "updated", v
    end
  end

  def test_on_conflict_do_update_inserts_when_no_conflict_exists
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE settings (key TEXT, value TEXT NOT NULL)"
      sql = "INSERT INTO settings (key, value) VALUES ('newkey', 'val') ON CONFLICT (key) DO UPDATE SET value = ?"
      db.exec sql, "val"
      v = db.scalar("SELECT value FROM settings WHERE key = 'newkey'").as(String)
      assert_equal "val", v
    end
  end

  def test_on_conflict_do_update_with_compound_key
    DB.open("trashpanda::memory:") do |db|
      db.exec <<-SQL
        CREATE TABLE memberships (
          user_id    TEXT NOT NULL,
          group_id   TEXT NOT NULL,
          deleted_at TEXT
        )
      SQL
      db.exec "INSERT INTO memberships (user_id, group_id, deleted_at) VALUES ('u1', 'g1', 'old')"
      db.exec <<-SQL
        INSERT INTO memberships (user_id, group_id, deleted_at)
        VALUES ('u1', 'g1', 'new')
        ON CONFLICT (user_id, group_id) DO UPDATE SET deleted_at = NULL
      SQL
      v = db.scalar("SELECT deleted_at FROM memberships WHERE user_id = 'u1' AND group_id = 'g1'")
      assert_nil v
    end
  end

  def test_insert_or_ignore_does_not_raise_on_duplicate_rowid
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'a')"
      db.exec "INSERT OR IGNORE INTO t (id, v) VALUES (1, 'b')"
      v = db.scalar("SELECT v FROM t WHERE id = 1").as(String)
      assert_equal "a", v
    end
  end

  def test_simulates_the_dirless_schema_migrations_without_errors
    DB.open("trashpanda::memory:") do |db|
      db.exec "PRAGMA foreign_keys = ON"
      db.exec "PRAGMA journal_mode = WAL"

      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS schema_migrations (
          version    INTEGER PRIMARY KEY,
          applied_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
        )
      SQL

      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS users (
          id          TEXT    PRIMARY KEY,
          username    TEXT    NOT NULL UNIQUE,
          uid         INTEGER NOT NULL UNIQUE,
          gid         INTEGER NOT NULL,
          gecos       TEXT    NOT NULL DEFAULT '',
          home        TEXT    NOT NULL,
          shell       TEXT    NOT NULL DEFAULT '/bin/bash',
          provider    TEXT    NOT NULL,
          provider_id TEXT    NOT NULL,
          created_at  TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
          updated_at  TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
          deleted_at  TEXT
        )
      SQL

      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS groups (
          id          TEXT    PRIMARY KEY,
          name        TEXT    NOT NULL UNIQUE,
          gid         INTEGER NOT NULL UNIQUE,
          provider    TEXT    NOT NULL,
          provider_id TEXT    NOT NULL,
          created_at  TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
          updated_at  TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
          deleted_at  TEXT
        )
      SQL

      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS group_memberships (
          user_id    TEXT NOT NULL REFERENCES users(id),
          group_id   TEXT NOT NULL REFERENCES groups(id),
          created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
          deleted_at TEXT,
          PRIMARY KEY (user_id, group_id)
        )
      SQL

      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS settings (
          key        TEXT PRIMARY KEY,
          value      TEXT NOT NULL,
          updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
        )
      SQL

      db.exec <<-SQL
        INSERT OR IGNORE INTO settings (key, value) VALUES
          ('uid_start',     '40000'),
          ('default_shell', '/bin/bash'),
          ('home_prefix',   '/home')
      SQL

      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS lease (
          singleton_lock INTEGER PRIMARY KEY CHECK (singleton_lock = 1),
          syncer_id      TEXT    NOT NULL,
          acquired_at    TEXT    NOT NULL,
          expires_at     TEXT    NOT NULL
        )
      SQL

      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS agent_heartbeats (
          agent_id     TEXT PRIMARY KEY,
          hostname     TEXT NOT NULL,
          last_seen_at TEXT NOT NULL
        )
      SQL

      # verify settings seeded
      count = db.scalar("SELECT COUNT(*) FROM settings").as(Int64)
      assert_equal 3_i64, count

      # verify DEFAULT from subquery
      db.exec "INSERT INTO schema_migrations (version) VALUES (1)"
      applied = db.scalar("SELECT applied_at FROM schema_migrations WHERE version = 1").as(String)
      assert_match /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/, applied
    end
  end

  def test_on_conflict_do_update_with_excluded_col_reference
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at TEXT)"
      db.exec "INSERT INTO settings (key, value) VALUES ('x', 'old')"
      sql = "INSERT INTO settings (key, value) VALUES ('x', ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value"
      db.exec sql, "new"
      v = db.scalar("SELECT value FROM settings WHERE key = 'x'").as(String)
      assert_equal "new", v
    end
  end

  def test_on_conflict_do_update_with_excluded_col_and_strftime
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at TEXT)"
      db.exec "INSERT INTO settings (key, value) VALUES ('x', 'old')"
      sql = <<-SQL
        INSERT INTO settings (key, value) VALUES ('x', ?)
        ON CONFLICT (key) DO UPDATE SET
          value = excluded.value,
          updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
      SQL
      db.exec sql, "new"
      v = db.scalar("SELECT value FROM settings WHERE key = 'x'").as(String)
      assert_equal "new", v
      v = db.scalar("SELECT updated_at FROM settings WHERE key = 'x'").as(String)
      assert_match /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/, v
    end
  end

  def test_on_conflict_do_update_where_skips_update_when_condition_is_false
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE lease (singleton_lock INTEGER PRIMARY KEY, syncer_id TEXT NOT NULL, expires_at TEXT NOT NULL)"
      db.exec "INSERT INTO lease VALUES (1, 's1', '2099-01-01T00:00:30')"
      # expires_at is in the future so condition (expires_at < now) is false — should NOT steal
      db.exec <<-SQL, "s2", "2099-01-01T00:01:00", "2000-01-01"
        INSERT INTO lease (singleton_lock, syncer_id, expires_at)
        VALUES (1, ?, ?)
        ON CONFLICT (singleton_lock) DO UPDATE SET
          syncer_id  = excluded.syncer_id,
          expires_at = excluded.expires_at
        WHERE lease.expires_at < ?
      SQL
      assert_equal "s1", db.scalar("SELECT syncer_id FROM lease WHERE singleton_lock = 1")
    end
  end

  def test_on_conflict_do_update_where_performs_update_when_condition_is_true
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE lease (singleton_lock INTEGER PRIMARY KEY, syncer_id TEXT NOT NULL, expires_at TEXT NOT NULL)"
      db.exec "INSERT INTO lease VALUES (1, 's1', '2000-01-01T00:00:30')"
      # expires_at is in the past so condition is true — should steal
      db.exec <<-SQL, "s2", "2099-01-01T00:01:00", "2024-01-01"
        INSERT INTO lease (singleton_lock, syncer_id, expires_at)
        VALUES (1, ?, ?)
        ON CONFLICT (singleton_lock) DO UPDATE SET
          syncer_id  = excluded.syncer_id,
          expires_at = excluded.expires_at
        WHERE lease.expires_at < ?
      SQL
      assert_equal "s2", db.scalar("SELECT syncer_id FROM lease WHERE singleton_lock = 1")
    end
  end

  def test_on_conflict_do_nothing_multi_row_keeps_existing_and_inserts_new
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE s (k TEXT, v TEXT)"
      db.exec "INSERT INTO s VALUES ('a', 'old'), ('b', 'oldb')"
      db.exec "INSERT INTO s (k, v) VALUES ('a', 'new'), ('c', 'newc'), ('b', 'newb') ON CONFLICT (k) DO NOTHING"
      assert_equal "old", db.scalar("SELECT v FROM s WHERE k = 'a'")
      assert_equal "oldb", db.scalar("SELECT v FROM s WHERE k = 'b'")
      assert_equal "newc", db.scalar("SELECT v FROM s WHERE k = 'c'")
      assert_equal 3_i64, db.scalar("SELECT COUNT(*) FROM s").as(Int64)
    end
  end

  def test_on_conflict_do_nothing_large_table_stays_correct
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE s (k INTEGER, v TEXT)"
      200.times { |i| db.exec "INSERT INTO s VALUES (?, ?)", i.to_i64, "old#{i}" }
      db.exec "INSERT INTO s (k, v) VALUES (199, 'new'), (200, 'added') ON CONFLICT (k) DO NOTHING"
      assert_equal "old199", db.scalar("SELECT v FROM s WHERE k = 199")
      assert_equal "added", db.scalar("SELECT v FROM s WHERE k = 200")
      assert_equal 201_i64, db.scalar("SELECT COUNT(*) FROM s").as(Int64)
    end
  end

  def test_on_conflict_null_arbiter_never_matches_and_both_rows_insert
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE s (k TEXT, v TEXT)"
      db.exec "INSERT INTO s VALUES (NULL, 'first')"
      db.exec "INSERT INTO s (k, v) VALUES (NULL, 'second') ON CONFLICT (k) DO UPDATE SET v = excluded.v"
      assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM s").as(Int64)
    end
  end

  def test_on_conflict_composite_arbiter_with_null_part_never_matches
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE m (a TEXT, b TEXT, v TEXT)"
      db.exec "INSERT INTO m VALUES ('x', NULL, 'first')"
      db.exec "INSERT INTO m (a, b, v) VALUES ('x', NULL, 'second') ON CONFLICT (a, b) DO UPDATE SET v = excluded.v"
      assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM m").as(Int64)
      vals = [] of String
      db.query("SELECT v FROM m ORDER BY v") { |rs| while rs.move_next; vals << rs.read(String); end }
      assert_equal %w[first second], vals
    end
  end

  def test_replace_still_replaces_existing_rowid
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'a')"
      db.exec "INSERT OR REPLACE INTO t VALUES (1, 'b')"
      assert_equal "b", db.scalar("SELECT v FROM t WHERE id = 1")
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t").as(Int64)
    end
  end

  def test_t_in_a_join_selects_only_that_table
    DB.open("trashpanda::memory:") do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "CREATE TABLE memberships (user_id INTEGER, group_id INTEGER)"
      db.exec "INSERT INTO users VALUES (1, 'Alice')"
      db.exec "INSERT INTO memberships VALUES (1, 99)"
      db.query("SELECT u.* FROM users u JOIN memberships m ON m.user_id = u.id WHERE m.group_id = 99") do |rs|
        rs.move_next
        assert_equal 1_i64, rs.read(Int64)
        assert_equal "Alice", rs.read(String)
      end
    end
  end
end

