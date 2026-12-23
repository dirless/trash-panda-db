require "./spec_helper"

class DbPoolTest < TPDBTest
  def test_should_write_from_multiple_connections
    channel = Channel(Nil).new
    fibers = 5
    max_n = 50
    with_db "#{DB_FILENAME}?max_pool_size=#{fibers}" do |db|
      db.exec "create table numbers (n integer, fiber integer)"

      fibers.times do |f|
        spawn do
          (1..max_n).each do |n|
            db.exec "insert into numbers (n, fiber) values (?, ?)", n, f
            sleep 10.milliseconds
          end
          channel.send nil
        end
      end

      fibers.times { channel.receive }

      # all numbers were inserted
      s = fibers * max_n * (max_n + 1) // 2
      assert_equal s, db.scalar("select sum(n) from numbers")

      # numbers were not inserted one fiber at a time
      rows = db.query_all "select n, fiber from numbers", as: {Int32, Int32}
      refute_equal rows.map(&.[1]).sort, rows.map(&.[1])
    end
  end

  def test_sequential_queries_reuse_single_connection
    with_db "#{DB_FILENAME}?max_pool_size=1" do |db|
      assert_equal 1, db.scalar("SELECT 1")
      assert_equal 2, db.scalar("SELECT 2")
    end
  end
end

# C-06 residual: pooled connections share one SQL::Database, so a second
# connection must not be able to BEGIN over, COMMIT, or ROLLBACK another
# connection's managed transaction. The first connection's commit must
# settle only its own work; the second connection's attempt to transact
# while the first is open must raise (instead of nesting and having its
# commit clear both frames).
class DbPoolTransactionIsolationTest < TPDBTest
  def test_second_connection_cannot_transact_over_another_connections_transaction
    with_db "#{DB_FILENAME}?max_pool_size=2" do |db|
      db.exec "CREATE TABLE items (n INTEGER)"

      db.transaction do |tx1|
        tx1.connection.exec "INSERT INTO items VALUES (1)"
        # A second, simultaneously checked-out connection tries to begin
        # its own transaction and commit: both must be refused while the
        # first transaction is open. (db.transaction on this pool would
        # block on checkout in a single-fiber test, so check out the
        # second connection explicitly.)
        conn2 = db.checkout
        begin
          assert_raises_matching(DB::Error, /another connection/) do
            conn2.transaction { |tx2| tx2.connection.exec "INSERT INTO items VALUES (2)" }
          end
        ensure
          conn2.release
        end
        tx1.connection.exec "INSERT INTO items VALUES (3)"
      end

      # Only the owner transaction's rows committed.
      rows = db.query_all "SELECT n FROM items ORDER BY n", as: {Int32}
      assert_equal [1, 3], rows
    end
  end

  def test_owner_commit_and_rollback_still_work_sequentially
    with_db "#{DB_FILENAME}?max_pool_size=2" do |db|
      db.exec "CREATE TABLE items (n INTEGER)"
      db.transaction { |tx| tx.connection.exec "INSERT INTO items VALUES (1)" }
      begin
        db.transaction do |tx|
          tx.connection.exec "INSERT INTO items VALUES (2)"
          raise "boom"
        end
      rescue
      end
      rows = db.query_all "SELECT n FROM items ORDER BY n", as: {Int32}
      assert_equal [1], rows
    end
  end
end


class DbPoolPagerReopenTest < TPDBTest
  def test_sequential_queries_work_when_idle_pool_size_is_zero
    with_db "#{DB_FILENAME}?max_idle_pool_size=0" do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'one')"
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t")
      db.exec "INSERT INTO t VALUES (2, 'two')"
      assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM t")
      assert_equal "one", db.scalar("SELECT v FROM t WHERE id = 1")
    end
  end

  def test_in_memory_data_survives_when_idle_connection_is_closed
    DB.open "trashpanda::memory:?max_idle_pool_size=0" do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'kept')"
      assert_equal "kept", db.scalar("SELECT v FROM t WHERE id = 1")
    end
  end
end
