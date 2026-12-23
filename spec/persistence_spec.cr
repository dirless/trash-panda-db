require "./spec_helper"

PERSIST_DB = "./test_persist.tpdb"

private def open_persist_db(&block : DB::Database ->)
  DB.open "trashpanda:#{PERSIST_DB}", &block
end

private def cleanup_persist
  File.delete(PERSIST_DB) rescue nil
  File.delete("#{PERSIST_DB}-wal") rescue nil
end

class ReturningPersistenceTest < TPDBTest
  private def assert_returning_commits(prefix : String, dml : String, check_sql : String, seed : Bool = false, &)
    path = File.join(Dir.tempdir, "tpdb_returning_#{prefix}_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}.tpdb")
    pager1 = TrashPandaDB::Storage::Pager.new(path)
    pager2 : TrashPandaDB::Storage::Pager? = nil
    begin
      db1 = TrashPandaDB::SQL::Database.new(pager1)
      empty = [] of TrashPandaDB::SQL::Value
      db1.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)", empty)
      db1.execute("INSERT INTO t (v) VALUES ('seed')", empty) if seed
      qr = db1.execute(dml, empty)
      assert_equal 1, qr.as(TrashPandaDB::SQL::QueryResult).rows.size

      # Simulate a crash: read the WAL back through a fresh pager without
      # closing the first one. Uncommitted dirty frames are not replayed.
      pager2 = TrashPandaDB::Storage::Pager.new(path)
      db2 = TrashPandaDB::SQL::Database.new(pager2)
      yield db2.execute(check_sql, empty).as(TrashPandaDB::SQL::QueryResult).rows.first.first
    ensure
      pager2.try(&.close) rescue nil
      pager1.close rescue nil
      File.delete(path) rescue nil
      File.delete("#{path}-wal") rescue nil
    end
  end

  def test_dml_returning_commits_before_close
    assert_returning_commits("insert", "INSERT INTO t (v) VALUES ('returning') RETURNING id",
      "SELECT COUNT(*) FROM t") do |count|
      assert_equal 1_i64, count
    end
  end

  def test_update_returning_commits_before_close
    assert_returning_commits("update", "UPDATE t SET v = 'updated' WHERE id = 1 RETURNING v",
      "SELECT v FROM t WHERE id = 1", seed: true) do |v|
      assert_equal "updated", v
    end
  end

  def test_delete_returning_commits_before_close
    assert_returning_commits("delete", "DELETE FROM t WHERE id = 1 RETURNING v",
      "SELECT COUNT(*) FROM t", seed: true) do |count|
      assert_equal 0_i64, count
    end
  end
end

class PersistenceTest < TPDBTest
  def setup
    cleanup_persist
  end

  def teardown
    cleanup_persist
  end

  def test_saves_and_restores_table_data
    open_persist_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, age INTEGER)"
      db.exec "INSERT INTO users (name, age) VALUES (?, ?)", "Alice", 30
      db.exec "INSERT INTO users (name, age) VALUES (?, ?)", "Bob", 25
      names = db.query_all "SELECT name FROM users", as: String
      assert_equal ["Alice", "Bob"], names
    end

    open_persist_db do |db|
      names = db.query_all "SELECT name FROM users", as: String
      assert_equal ["Alice", "Bob"], names
      ages = db.query_all "SELECT age FROM users ORDER BY name", as: Int32
      assert_equal [30, 25], ages
    end
  end

  def test_preserves_autoincrement_state
    open_persist_db do |db|
      db.exec "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO items (name) VALUES (?)", "item1"
      db.exec "INSERT INTO items (name) VALUES (?)", "item2"
      db.exec "INSERT INTO items (name) VALUES (?)", "item3"
      ids = db.query_all "SELECT id FROM items ORDER BY id", as: Int64
      assert_equal [1_i64, 2_i64, 3_i64], ids
    end

    open_persist_db do |db|
      db.exec "INSERT INTO items (name) VALUES (?)", "item4"
      db.exec "INSERT INTO items (name) VALUES (?)", "item5"
      ids = db.query_all "SELECT id FROM items ORDER BY id", as: Int64
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64], ids
    end
  end

  def test_handles_multiple_tables
    open_persist_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "CREATE TABLE posts (id INTEGER PRIMARY KEY, title TEXT, user_id INTEGER)"
      db.exec "INSERT INTO users (name) VALUES (?)", "Alice"
      db.exec "INSERT INTO posts (title, user_id) VALUES (?, ?)", "First post", 1
    end

    open_persist_db do |db|
      user_name = db.query_one "SELECT name FROM users", as: String
      assert_equal "Alice", user_name
      post_title = db.query_one "SELECT title FROM posts", as: String
      assert_equal "First post", post_title
    end
  end

  def test_multi_page_catalog_schema_larger_than_4_kb_is_persisted_correctly
    # Create enough tables with long column lists to exceed one catalog page (4 KB).
    open_persist_db do |db|
      20.times do |t|
        cols = (1..15).map { |c| "col#{c} TEXT" }.join(", ")
        db.exec "CREATE TABLE tbl#{t} (id INTEGER PRIMARY KEY, #{cols})"
        db.exec "INSERT INTO tbl#{t} (id, col1) VALUES (?, ?)", 1, "value_#{t}"
      end
    end

    open_persist_db do |db|
      20.times do |t|
        val = db.query_one("SELECT col1 FROM tbl#{t} WHERE id = 1", as: String)
        assert_equal "value_#{t}", val
      end
    end
  end

  def test_indexes_are_restored_after_reopen
    open_persist_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "CREATE INDEX idx_name ON t(name)"
      db.exec "INSERT INTO t (id, name) VALUES (1, 'Alice')"
      db.exec "INSERT INTO t (id, name) VALUES (2, 'Bob')"
    end

    open_persist_db do |db|
      name = db.query_one("SELECT name FROM t WHERE name = 'Alice'", as: String)
      assert_equal "Alice", name
    end
  end
end

