require "./spec_helper"

class PkPointLookupsTest < TPDBTest
  def test_select_by_pk_avoids_full_scan
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      1000.times { |i| db.exec "INSERT INTO t (id, v) VALUES (?, ?)", i + 1, "val#{i + 1}" }
      row = db.query_one("SELECT v FROM t WHERE id = ?", 500, as: String)
      assert_equal "val500", row
    end
  end

  def test_update_by_pk
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'old')"
      db.exec "UPDATE t SET v = 'new' WHERE id = 1"
      assert_equal "new", db.scalar("SELECT v FROM t WHERE id = 1")
    end
  end

  def test_delete_by_pk
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'a')"
      db.exec "INSERT INTO t (id, v) VALUES (2, 'b')"
      db.exec "DELETE FROM t WHERE id = 1"
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t")
      assert_equal "b", db.scalar("SELECT v FROM t")
    end
  end

  def test_pk_lookup_returns_empty_when_key_not_found
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'a')"
      result = [] of String
      db.query("SELECT v FROM t WHERE id = ?", 99) { |rs| rs.each { result << rs.read(String) } }
      assert_empty result
    end
  end
end

class SecondaryIndexesTest < TPDBTest
  def test_create_index_and_use_for_equality_lookup
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, name TEXT)"
      db.exec "INSERT INTO users (id, email, name) VALUES (1, 'alice@x.com', 'Alice')"
      db.exec "INSERT INTO users (id, email, name) VALUES (2, 'bob@x.com', 'Bob')"
      db.exec "INSERT INTO users (id, email, name) VALUES (3, 'carol@x.com', 'Carol')"
      db.exec "CREATE INDEX idx_email ON users(email)"
      name = db.query_one("SELECT name FROM users WHERE email = ?", "bob@x.com", as: String)
      assert_equal "Bob", name
    end
  end

  def test_index_populated_from_existing_rows_at_create_index_time
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      10.times { |i| db.exec "INSERT INTO t (id, v) VALUES (?, ?)", i + 1, (i + 1) * 10 }
      db.exec "CREATE INDEX idx_v ON t(v)"
      count = db.scalar("SELECT COUNT(*) FROM t WHERE v = ?", 50_i64).as(Int64)
      assert_equal 1_i64, count
    end
  end

  def test_insert_maintains_index
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE INDEX idx_v ON t(v)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'hello')"
      db.exec "INSERT INTO t (id, v) VALUES (2, 'world')"
      name = db.query_one("SELECT id FROM t WHERE v = ?", "world", as: Int64)
      assert_equal 2_i64, name
    end
  end

  def test_update_maintains_index
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE INDEX idx_v ON t(v)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'old')"
      db.exec "UPDATE t SET v = 'new' WHERE id = 1"
      old_result = [] of Int64
      db.query("SELECT id FROM t WHERE v = ?", "old") { |rs| rs.each { old_result << rs.read(Int64) } }
      assert_empty old_result
      assert_equal 1_i64, db.query_one("SELECT id FROM t WHERE v = ?", "new", as: Int64)
    end
  end

  def test_delete_maintains_index
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE INDEX idx_v ON t(v)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'hello')"
      db.exec "DELETE FROM t WHERE id = 1"
      result = [] of String
      db.query("SELECT v FROM t WHERE v = ?", "hello") { |rs| rs.each { result << rs.read(String) } }
      assert_empty result
    end
  end

  def test_drop_index_removes_index
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE INDEX idx_v ON t(v)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'hello')"
      db.exec "DROP INDEX idx_v"
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t WHERE v = ?", "hello")
    end
  end

  def test_drop_table_drops_its_indexes
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE INDEX idx_v ON t(v)"
      db.exec "DROP TABLE t"
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE INDEX idx_v ON t(v)"
    end
  end

  def test_create_index_if_not_exists_is_idempotent
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE INDEX idx_v ON t(v)"
      db.exec "CREATE INDEX IF NOT EXISTS idx_v ON t(v)"
    end
  end
  private def seeded_indexed(db)
    db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, grp TEXT, n INTEGER, v TEXT)"
    db.exec "CREATE INDEX idx_grp ON t(grp)"
    db.exec "CREATE INDEX idx_n ON t(n)"
    10.times { |i| db.exec "INSERT INTO t (id, grp, n, v) VALUES (?, ?, ?, ?)", i + 1, i.even? ? "even" : "odd", i * 10, "v#{i + 1}" }
  end

  def test_update_by_indexed_equality
    with_mem_db do |db|
      seeded_indexed(db)
      db.exec "UPDATE t SET v = 'E' WHERE grp = 'even'"
      assert_equal 5_i64, db.scalar("SELECT COUNT(*) FROM t WHERE v = 'E'")
      assert_equal "v2", db.scalar("SELECT v FROM t WHERE id = 2")
    end
  end

  def test_delete_by_indexed_equality
    with_mem_db do |db|
      seeded_indexed(db)
      db.exec "DELETE FROM t WHERE grp = 'odd'"
      assert_equal 5_i64, db.scalar("SELECT COUNT(*) FROM t")
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t WHERE grp = 'odd'")
    end
  end

  def test_update_delete_by_indexed_range
    with_mem_db do |db|
      seeded_indexed(db)
      db.exec "UPDATE t SET v = 'hi' WHERE n > 60"
      assert_equal 3_i64, db.scalar("SELECT COUNT(*) FROM t WHERE v = 'hi'")
      db.exec "DELETE FROM t WHERE n <= 20"
      assert_equal 7_i64, db.scalar("SELECT COUNT(*) FROM t")
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t WHERE n <= 20")
    end
  end

  def test_update_delete_by_indexed_between
    with_mem_db do |db|
      seeded_indexed(db)
      db.exec "UPDATE t SET v = 'mid' WHERE n BETWEEN 20 AND 50"
      assert_equal 4_i64, db.scalar("SELECT COUNT(*) FROM t WHERE v = 'mid'")
      db.exec "DELETE FROM t WHERE n BETWEEN 20 AND 50"
      assert_equal 6_i64, db.scalar("SELECT COUNT(*) FROM t")
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t WHERE v = 'mid'")
    end
  end

  def test_update_delete_indexed_with_param
    with_mem_db do |db|
      seeded_indexed(db)
      db.exec "UPDATE t SET v = 'P' WHERE n = ?", 40_i64
      assert_equal "P", db.scalar("SELECT v FROM t WHERE id = 5")
      db.exec "DELETE FROM t WHERE n >= ?", 80_i64
      assert_equal 8_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_update_delete_nonindexed_where_still_works
    with_mem_db do |db|
      seeded_indexed(db)
      db.exec "UPDATE t SET v = 'X' WHERE v = 'v3'"
      assert_equal "X", db.scalar("SELECT v FROM t WHERE id = 3")
      db.exec "DELETE FROM t WHERE v = 'v4'"
      assert_equal 9_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_update_delete_composite_index_first_col_equality
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b INTEGER, v TEXT)"
      db.exec "CREATE INDEX idx_ab ON t(a, b)"
      db.exec "INSERT INTO t (id, a, b, v) VALUES (1, 'x', 10, 'a')"
      db.exec "INSERT INTO t (id, a, b, v) VALUES (2, 'x', 20, 'b')"
      db.exec "INSERT INTO t (id, a, b, v) VALUES (3, 'y', 30, 'c')"
      db.exec "UPDATE t SET v = 'U' WHERE a = 'x'"
      assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM t WHERE v = 'U'")
      db.exec "DELETE FROM t WHERE a = 'x'"
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t")
      assert_equal "c", db.scalar("SELECT v FROM t")
    end
  end

  def test_update_delete_indexed_returning
    with_mem_db do |db|
      seeded_indexed(db)
      ids = [] of Int64
      db.query("UPDATE t SET v = 'R' WHERE grp = 'odd' RETURNING id") { |rs| rs.each { ids << rs.read(Int64) } }
      assert_equal [2_i64, 4, 6, 8, 10], ids
      ids = [] of Int64
      db.query("DELETE FROM t WHERE n < 30 RETURNING id") { |rs| rs.each { ids << rs.read(Int64) } }
      assert_equal [1_i64, 2, 3], ids
    end
  end
end

class NotNullEnforcementTest < TPDBTest
  def test_insert_rejects_null_for_not_null_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT NOT NULL)"
      assert_raises_matching(DB::Error, /NOT NULL constraint failed/) do
        db.exec "INSERT INTO t (id, v) VALUES (1, NULL)"
      end
    end
  end

  def test_insert_allows_null_for_nullable_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (id) VALUES (1)"
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_update_rejects_null_for_not_null_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT NOT NULL)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'hello')"
      assert_raises_matching(DB::Error, /NOT NULL constraint failed/) do
        db.exec "UPDATE t SET v = NULL WHERE id = 1"
      end
    end
  end
end

class UniqueIndexEnforcementTest < TPDBTest
  def test_create_unique_index_raises_on_duplicate_existing_values
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'dup')"
      db.exec "INSERT INTO t (id, v) VALUES (2, 'dup')"
      assert_raises_matching(DB::Error, /UNIQUE constraint failed/) do
        db.exec "CREATE UNIQUE INDEX idx ON t(v)"
      end
    end
  end

  def test_insert_raises_on_unique_violation
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE UNIQUE INDEX idx ON t(v)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'alice')"
      assert_raises_matching(DB::Error, /UNIQUE constraint failed/) do
        db.exec "INSERT INTO t (id, v) VALUES (2, 'alice')"
      end
    end
  end

  def test_insert_allows_distinct_values
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE UNIQUE INDEX idx ON t(v)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'alice')"
      db.exec "INSERT INTO t (id, v) VALUES (2, 'bob')"
      assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_update_raises_on_unique_violation
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE UNIQUE INDEX idx ON t(v)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'alice')"
      db.exec "INSERT INTO t (id, v) VALUES (2, 'bob')"
      assert_raises_matching(DB::Error, /UNIQUE constraint failed/) do
        db.exec "UPDATE t SET v = 'alice' WHERE id = 2"
      end
    end
  end

  def test_update_to_same_value_is_idempotent
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE UNIQUE INDEX idx ON t(v)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'alice')"
      db.exec "UPDATE t SET v = 'alice' WHERE id = 1"
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end
end

class IndexRangeScansTest < TPDBTest
  def test_where_col_val_uses_index
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)"
      db.exec "CREATE INDEX idx ON t(n)"
      10.times { |i| db.exec "INSERT INTO t (id, n) VALUES (?, ?)", i + 1, (i + 1) * 10 }
      count = db.scalar("SELECT COUNT(*) FROM t WHERE n >= ?", 50_i64).as(Int64)
      assert_equal 6_i64, count
    end
  end

  def test_where_col_val_uses_index_2
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)"
      db.exec "CREATE INDEX idx ON t(n)"
      10.times { |i| db.exec "INSERT INTO t (id, n) VALUES (?, ?)", i + 1, (i + 1) * 10 }
      count = db.scalar("SELECT COUNT(*) FROM t WHERE n > ?", 50_i64).as(Int64)
      assert_equal 5_i64, count
    end
  end

  def test_where_col_val_uses_index_3
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)"
      db.exec "CREATE INDEX idx ON t(n)"
      10.times { |i| db.exec "INSERT INTO t (id, n) VALUES (?, ?)", i + 1, (i + 1) * 10 }
      count = db.scalar("SELECT COUNT(*) FROM t WHERE n <= ?", 50_i64).as(Int64)
      assert_equal 5_i64, count
    end
  end

  def test_where_col_val_uses_index_4
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)"
      db.exec "CREATE INDEX idx ON t(n)"
      10.times { |i| db.exec "INSERT INTO t (id, n) VALUES (?, ?)", i + 1, (i + 1) * 10 }
      count = db.scalar("SELECT COUNT(*) FROM t WHERE n < ?", 50_i64).as(Int64)
      assert_equal 4_i64, count
    end
  end

  def test_range_scan_on_text_index
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, s TEXT)"
      db.exec "CREATE INDEX idx ON t(s)"
      ["apple", "banana", "cherry", "date", "elderberry"].each_with_index do |s, i|
        db.exec "INSERT INTO t (id, s) VALUES (?, ?)", i + 1, s
      end
      results = [] of String
      db.query("SELECT s FROM t WHERE s >= ?", "cherry") { |rs| rs.each { results << rs.read(String) } }
      assert_equal ["cherry", "date", "elderberry"], results.sort
    end
  end
end

class BetweenTest < TPDBTest
  def test_between_on_an_indexed_integer_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)"
      db.exec "CREATE INDEX idx ON t(n)"
      10.times { |i| db.exec "INSERT INTO t (id, n) VALUES (?, ?)", i + 1, (i + 1) * 10 }
      count = db.scalar("SELECT COUNT(*) FROM t WHERE n BETWEEN 30 AND 70").as(Int64)
      assert_equal 5_i64, count
    end
  end

  def test_between_inclusive_on_both_ends
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)"
      5.times { |i| db.exec "INSERT INTO t (id, n) VALUES (?, ?)", i + 1, i + 1 }
      count = db.scalar("SELECT COUNT(*) FROM t WHERE n BETWEEN 2 AND 4").as(Int64)
      assert_equal 3_i64, count
    end
  end

  def test_between_on_text_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, s TEXT)"
      db.exec "CREATE INDEX idx ON t(s)"
      ["apple", "banana", "cherry", "date"].each_with_index do |s, i|
        db.exec "INSERT INTO t (id, s) VALUES (?, ?)", i + 1, s
      end
      results = [] of String
      db.query("SELECT s FROM t WHERE s BETWEEN 'banana' AND 'cherry'") { |rs| rs.each { results << rs.read(String) } }
      assert_equal ["banana", "cherry"], results.sort
    end
  end

  def test_between_without_index_also_works
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER)"
      5.times { |i| db.exec "INSERT INTO t (id, n) VALUES (?, ?)", i + 1, i * 5 }
      count = db.scalar("SELECT COUNT(*) FROM t WHERE n BETWEEN 5 AND 15").as(Int64)
      assert_equal 3_i64, count
    end
  end
end

class MultiColumnIndexesTest < TPDBTest
  def test_create_index_on_two_columns_and_lookup_by_first_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b INTEGER)"
      db.exec "CREATE INDEX idx ON t(a, b)"
      db.exec "INSERT INTO t (id, a, b) VALUES (1, 'x', 10)"
      db.exec "INSERT INTO t (id, a, b) VALUES (2, 'x', 20)"
      db.exec "INSERT INTO t (id, a, b) VALUES (3, 'y', 30)"

      count = db.scalar("SELECT COUNT(*) FROM t WHERE a = 'x'").as(Int64)
      assert_equal 2_i64, count
    end
  end

  def test_multi_column_index_is_maintained_on_insert_delete_update
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b INTEGER)"
      db.exec "CREATE INDEX idx ON t(a, b)"
      db.exec "INSERT INTO t (id, a, b) VALUES (1, 'x', 10)"
      db.exec "INSERT INTO t (id, a, b) VALUES (2, 'x', 20)"

      db.exec "DELETE FROM t WHERE id = 1"
      count = db.scalar("SELECT COUNT(*) FROM t WHERE a = 'x'").as(Int64)
      assert_equal 1_i64, count

      db.exec "UPDATE t SET a = 'z' WHERE id = 2"
      count = db.scalar("SELECT COUNT(*) FROM t WHERE a = 'x'").as(Int64)
      assert_equal 0_i64, count
      count = db.scalar("SELECT COUNT(*) FROM t WHERE a = 'z'").as(Int64)
      assert_equal 1_i64, count
    end
  end

  def test_unique_multi_column_index_rejects_duplicates_on_first_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b INTEGER)"
      db.exec "CREATE UNIQUE INDEX idx ON t(a, b)"
      db.exec "INSERT INTO t (id, a, b) VALUES (1, 'x', 10)"
      assert_raises_matching(DB::Error, /UNIQUE constraint failed/) do
        db.exec "INSERT INTO t (id, a, b) VALUES (2, 'x', 10)"
      end
    end
  end

  def test_vacuum_preserves_multi_column_index
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b INTEGER)"
      db.exec "CREATE INDEX idx ON t(a, b)"
      db.exec "INSERT INTO t (id, a, b) VALUES (1, 'x', 10)"
      db.exec "INSERT INTO t (id, a, b) VALUES (2, 'y', 20)"
      db.exec "VACUUM"
      count = db.scalar("SELECT COUNT(*) FROM t WHERE a = 'x'").as(Int64)
      assert_equal 1_i64, count
    end
  end
end

class VacuumTest < TPDBTest
  def test_vacuum_runs_without_error_and_preserves_data
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      10.times { |i| db.exec "INSERT INTO t (id, v) VALUES (?, ?)", i + 1, "v#{i + 1}" }
      db.exec "DELETE FROM t WHERE id <= 5"
      db.exec "VACUUM"
      assert_equal 5_i64, db.scalar("SELECT COUNT(*) FROM t")
      assert_equal "v10", db.scalar("SELECT v FROM t WHERE id = 10")
    end
  end

  def test_vacuum_with_indexes_preserves_data
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE INDEX idx_v ON t(v)"
      5.times { |i| db.exec "INSERT INTO t (id, v) VALUES (?, ?)", i + 1, "val#{i + 1}" }
      db.exec "VACUUM"
      assert_equal "val3", db.query_one("SELECT v FROM t WHERE v = ?", "val3", as: String)
    end
  end
end

