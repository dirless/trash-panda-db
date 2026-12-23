require "./spec_helper"

TX_DB = "./test_txn.tpdb"

private def cleanup_tx
  File.delete(TX_DB) rescue nil
  File.delete("#{TX_DB}-wal") rescue nil
end

class TransactionsBasicCommitAndRollbackTest < TPDBTest
  def test_committed_inserts_are_visible_after_commit
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.transaction do |tx|
        tx.connection.exec "INSERT INTO t (v) VALUES (?)", "hello"
      end
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_rolled_back_inserts_are_not_visible
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.transaction do |tx|
        tx.connection.exec "INSERT INTO t (v) VALUES (?)", "hello"
        tx.rollback
      end
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_committed_updates_are_visible_after_commit
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES (?)", "old"
      db.transaction do |tx|
        tx.connection.exec "UPDATE t SET v = ? WHERE v = ?", "new", "old"
      end
      assert_equal "new", db.scalar("SELECT v FROM t")
    end
  end

  def test_rolled_back_updates_are_not_visible
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES (?)", "old"
      db.transaction do |tx|
        tx.connection.exec "UPDATE t SET v = ? WHERE v = ?", "new", "old"
        tx.rollback
      end
      assert_equal "old", db.scalar("SELECT v FROM t")
    end
  end

  def test_committed_deletes_are_visible_after_commit
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES (?)", "gone"
      db.transaction do |tx|
        tx.connection.exec "DELETE FROM t WHERE v = ?", "gone"
      end
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_rolled_back_drop_does_not_hand_its_pages_to_later_allocations
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      50.times { |i| db.exec "INSERT INTO t VALUES (?, ?)", i + 1, "row#{i}" }

      db.transaction do |tx|
        tx.connection.exec "DROP TABLE t"
        tx.rollback
      end

      # Force enough allocations (a split/new table) that a stale free-list
      # head pointing at t's rolled-back pages would be handed out and
      # overwrite the restored table.
      db.exec "CREATE TABLE u (id INTEGER PRIMARY KEY, v TEXT)"
      200.times { |i| db.exec "INSERT INTO u VALUES (?, ?)", i + 1, "x" * 100 }

      assert_equal 50_i64, db.scalar("SELECT COUNT(*) FROM t")
      assert_equal "row49", db.scalar("SELECT v FROM t WHERE id = 50")
    end
  end

  def test_rolled_back_deletes_are_not_visible
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES (?)", "kept"
      db.transaction do |tx|
        tx.connection.exec "DELETE FROM t WHERE v = ?", "kept"
        tx.rollback
      end
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end
end

class TransactionsReadYourOwnWritesWithinATransactionTest < TPDBTest
  def test_sees_inserted_rows_within_the_same_transaction
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.transaction do |tx|
        conn = tx.connection
        conn.exec "INSERT INTO t (v) VALUES (?)", "a"
        conn.exec "INSERT INTO t (v) VALUES (?)", "b"
        count = conn.scalar("SELECT COUNT(*) FROM t").as(Int64)
        assert_equal 2_i64, count
      end
    end
  end

  def test_sees_updated_rows_within_the_same_transaction
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES (?)", "before"
      db.transaction do |tx|
        conn = tx.connection
        conn.exec "UPDATE t SET v = ? WHERE v = ?", "after", "before"
        val = conn.scalar("SELECT v FROM t").as(String)
        assert_equal "after", val
      end
    end
  end

  def test_sees_deleted_rows_gone_within_the_same_transaction
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES (?)", "remove_me"
      db.transaction do |tx|
        conn = tx.connection
        conn.exec "DELETE FROM t WHERE v = ?", "remove_me"
        count = conn.scalar("SELECT COUNT(*) FROM t").as(Int64)
        assert_equal 0_i64, count
      end
    end
  end
end

class TransactionsSavepointsTest < TPDBTest
  def test_nested_savepoint_commit_keeps_changes
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.transaction do |tx|
        conn = tx.connection
        conn.exec "INSERT INTO t (v) VALUES (?)", "outer"
        conn.exec "SAVEPOINT sp1"
        conn.exec "INSERT INTO t (v) VALUES (?)", "inner"
        conn.exec "RELEASE SAVEPOINT sp1"
        count = conn.scalar("SELECT COUNT(*) FROM t").as(Int64)
        assert_equal 2_i64, count
      end
      assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_savepoint_rollback_discards_only_the_nested_changes
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.transaction do |tx|
        conn = tx.connection
        conn.exec "INSERT INTO t (v) VALUES (?)", "outer"
        conn.exec "SAVEPOINT sp1"
        conn.exec "INSERT INTO t (v) VALUES (?)", "inner"
        conn.exec "ROLLBACK TO sp1"
        count = conn.scalar("SELECT COUNT(*) FROM t").as(Int64)
        assert_equal 1_i64, count
      end
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end
end

class TransactionsSavepointNamesTest < TPDBTest
  private def values(db)
    result = [] of String
    db.query("SELECT v FROM t ORDER BY id") do |rs|
      rs.each { result << rs.read(String) }
    end
    result
  end

  def test_release_outer_savepoint_removes_inner_and_keeps_outer_tx
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.transaction do |tx|
        conn = tx.connection
        conn.exec "INSERT INTO t (v) VALUES ('A')"
        conn.exec "SAVEPOINT sp1"
        conn.exec "INSERT INTO t (v) VALUES ('B')"
        conn.exec "SAVEPOINT sp2"
        conn.exec "INSERT INTO t (v) VALUES ('C')"
        conn.exec "RELEASE SAVEPOINT sp1"
        assert_equal %w[A B C], values(conn)
        assert_raises DB::Error do
          conn.exec "ROLLBACK TO sp2"
        end
        assert_raises DB::Error do
          conn.exec "ROLLBACK TO sp1"
        end
      end
      assert_equal %w[A B C], values(db)
    end
  end

  def test_rollback_to_middle_savepoint_then_continue
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.transaction do |tx|
        conn = tx.connection
        conn.exec "INSERT INTO t (v) VALUES ('A')"
        conn.exec "SAVEPOINT sp1"
        conn.exec "INSERT INTO t (v) VALUES ('B')"
        conn.exec "SAVEPOINT sp2"
        conn.exec "INSERT INTO t (v) VALUES ('C')"
        conn.exec "ROLLBACK TO sp1"
        assert_equal %w[A], values(conn)
        conn.exec "INSERT INTO t (v) VALUES ('D')"
        assert_equal %w[A D], values(conn)
        assert_raises DB::Error do
          conn.exec "ROLLBACK TO sp2"
        end
        conn.exec "ROLLBACK TO sp1"
        assert_equal %w[A], values(conn)
        conn.exec "RELEASE SAVEPOINT sp1"
      end
      assert_equal %w[A], values(db)
    end
  end

  def test_unknown_savepoint_names_raise_for_release_and_rollback_to
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.transaction do |tx|
        conn = tx.connection
        conn.exec "SAVEPOINT sp1"
        assert_raises DB::Error do
          conn.exec "RELEASE SAVEPOINT nope"
        end
        assert_raises DB::Error do
          conn.exec "ROLLBACK TO nope"
        end
        conn.exec "RELEASE SAVEPOINT sp1"
      end
    end
  end

  def test_duplicate_savepoint_names_shadow_older_frame
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.transaction do |tx|
        conn = tx.connection
        conn.exec "INSERT INTO t (v) VALUES ('A')"
        conn.exec "SAVEPOINT sp"
        conn.exec "INSERT INTO t (v) VALUES ('B')"
        conn.exec "SAVEPOINT sp"
        conn.exec "INSERT INTO t (v) VALUES ('C')"
        conn.exec "ROLLBACK TO sp"
        assert_equal %w[A B], values(conn)
        conn.exec "RELEASE SAVEPOINT sp"
        assert_equal %w[A B], values(conn)
        conn.exec "ROLLBACK TO sp"
        assert_equal %w[A], values(conn)
        conn.exec "RELEASE SAVEPOINT sp"
      end
      assert_equal %w[A], values(db)
    end
  end

  def test_rollback_after_release_of_same_name_raises
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.transaction do |tx|
        conn = tx.connection
        conn.exec "SAVEPOINT sp1"
        conn.exec "RELEASE SAVEPOINT sp1"
        assert_raises DB::Error do
          conn.exec "ROLLBACK TO sp1"
        end
      end
    end
  end

  def test_failed_statement_inside_savepoint_rolls_back_only_that_statement
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT UNIQUE)"
      db.transaction do |tx|
        conn = tx.connection
        conn.exec "INSERT INTO t (v) VALUES ('A')"
        conn.exec "SAVEPOINT s1"
        conn.exec "INSERT INTO t (v) VALUES ('B')"
        assert_raises DB::Error do
          conn.exec "INSERT INTO t (v) VALUES ('B')"
        end
        assert_equal %w[A B], values(conn)
        conn.exec "ROLLBACK TO s1"
        assert_equal %w[A], values(conn)
        conn.exec "RELEASE SAVEPOINT s1"
      end
      assert_equal %w[A], values(db)
    end
  end

  def test_savepoint_without_begin_releases_without_committing_outer_tx
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES ('base')"
      db.exec "SAVEPOINT sp1"
      db.exec "INSERT INTO t (v) VALUES ('B')"
      db.exec "SAVEPOINT sp2"
      db.exec "INSERT INTO t (v) VALUES ('C')"
      db.exec "ROLLBACK TO sp1"
      assert_equal %w[base], values(db)
      db.exec "RELEASE SAVEPOINT sp1"
    end
  end
end

class TransactionsPersistenceTest < TPDBTest
  def test_committed_transaction_data_survives_reopen
    cleanup_tx
    DB.open "trashpanda:#{TX_DB}" do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.transaction do |tx|
        tx.connection.exec "INSERT INTO t (v) VALUES (?)", "persisted"
      end
    end

    DB.open "trashpanda:#{TX_DB}" do |db|
      val = db.scalar("SELECT v FROM t").as(String)
      assert_equal "persisted", val
    end
  ensure
    cleanup_tx
  end

  def test_rolled_back_transaction_data_does_not_survive_reopen
    cleanup_tx
    DB.open "trashpanda:#{TX_DB}" do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES (?)", "committed"
      db.transaction do |tx|
        tx.connection.exec "INSERT INTO t (v) VALUES (?)", "ephemeral"
        tx.rollback
      end
    end

    DB.open "trashpanda:#{TX_DB}" do |db|
      count = db.scalar("SELECT COUNT(*) FROM t").as(Int64)
      assert_equal 1_i64, count
      val = db.scalar("SELECT v FROM t").as(String)
      assert_equal "committed", val
    end
  ensure
    cleanup_tx
  end
end

class TransactionStrayRollbackTest < TPDBTest
  def test_stray_rollback_raises_and_does_not_break_later_transaction
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES ('kept')"
      assert_raises_matching DB::Error, /cannot rollback - no transaction is active/ do
        db.exec "ROLLBACK"
      end
      assert_raises_matching DB::Error, /cannot commit - no transaction is active/ do
        db.exec "COMMIT"
      end
      db.exec "BEGIN"
      db.exec "DELETE FROM t"
      db.exec "ROLLBACK"
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t").as(Int64)
    end
  end

  def test_stray_release_and_rollback_to_do_not_break_later_transaction
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES ('kept')"
      assert_raises DB::Error do
        db.exec "RELEASE SAVEPOINT nope"
      end
      assert_raises DB::Error do
        db.exec "ROLLBACK TO nope"
      end
      db.exec "BEGIN"
      db.exec "DELETE FROM t"
      db.exec "ROLLBACK"
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t").as(Int64)
    end
  end
end

class TransactionsConnectionDepthTest < TPDBTest
  def test_commit_resets_depth_after_nested_savepoints
    with_cnn do |conn|
      conn.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      conn.transaction do |tx|
        tx.connection.exec "INSERT INTO t (v) VALUES ('a')"
        nested = tx.begin_transaction
        nested.connection.exec "INSERT INTO t (v) VALUES ('b')"
        nested.commit
      end
      c = conn.as(TrashPandaDB::Connection)
      refute c.in_transaction?
      assert_equal 2_i64, conn.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_rollback_to_savepoint_keeps_named_savepoint_active
    with_cnn do |conn|
      c = conn.as(TrashPandaDB::Connection)
      conn.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      conn.exec "INSERT INTO t (v) VALUES ('a')"
      c.perform_create_savepoint("sp1")
      conn.exec "INSERT INTO t (v) VALUES ('b')"
      c.perform_rollback_savepoint("sp1")
      assert c.in_transaction?
      assert_equal 1_i64, conn.scalar("SELECT COUNT(*) FROM t")
      c.perform_release_savepoint("sp1")
      refute c.in_transaction?
    end
  end

  def test_release_outer_savepoint_clears_nested_depth
    with_cnn do |conn|
      c = conn.as(TrashPandaDB::Connection)
      conn.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      c.perform_create_savepoint("sp1")
      c.perform_create_savepoint("sp2")
      assert c.in_transaction?
      c.perform_release_savepoint("sp1")
      refute c.in_transaction?
    end
  end
end

class TransactionsCloseRollsBackTest < TPDBTest
  def test_closing_a_connection_mid_transaction_rolls_it_back
    with_db "#{DB_FILENAME}?max_pool_size=2" do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      conn = db.checkout
      c = conn.as(TrashPandaDB::Connection)
      c.perform_begin_transaction
      conn.exec "INSERT INTO t (v) VALUES ('uncommitted')"
      assert c.in_transaction?
      conn.close
      refute c.in_transaction?
      # The shared SQL::Database is no longer locked to the closed connection.
      db.exec "INSERT INTO t (v) VALUES ('committed')"
      rows = db.query_all "SELECT v FROM t ORDER BY id", as: String
      assert_equal ["committed"], rows
    end
  end
end

class TransactionsCloseRawBeginTest < TPDBTest
  def test_closing_a_connection_after_raw_begin_rolls_it_back
    with_db "#{DB_FILENAME}?max_pool_size=2" do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      conn = db.checkout
      conn.exec "BEGIN"
      conn.exec "INSERT INTO t (v) VALUES ('uncommitted')"
      conn.close
      db.exec "INSERT INTO t (v) VALUES ('committed')"
      rows = db.query_all "SELECT v FROM t ORDER BY id", as: String
      assert_equal ["committed"], rows
    end
  end
end
