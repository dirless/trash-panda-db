require "./spec_helper"

class InsertValueCountTest < TPDBTest
  def test_full_row_insert_with_too_many_values_raises
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      assert_raises_matching(DB::Error, /3 values for 2 columns/) do
        db.exec "INSERT INTO t VALUES (1, 'a', 'extra')"
      end
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_full_row_insert_with_too_few_values_raises
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT DEFAULT 'dflt')"
      assert_raises_matching(DB::Error, /1 values for 2 columns/) do
        db.exec "INSERT INTO t VALUES (1)"
      end
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_explicit_column_list_with_too_many_values_raises
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT, w TEXT)"
      assert_raises_matching(DB::Error, /3 values for 2 columns/) do
        db.exec "INSERT INTO t (id, v) VALUES (1, 'a', 'extra')"
      end
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_explicit_column_list_with_too_few_values_raises_db_error_not_index_error
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT, w TEXT)"
      assert_raises_matching(DB::Error, /1 values for 2 columns/) do
        db.exec "INSERT INTO t (id, v) VALUES (1)"
      end
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_mismatched_second_values_row_raises_and_inserts_nothing
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      assert_raises_matching(DB::Error, /1 values for 2 columns/) do
        db.exec "INSERT INTO t VALUES (1, 'a'), (2)"
      end
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_mismatched_second_values_row_with_column_list_raises_and_inserts_nothing
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT, w TEXT)"
      assert_raises_matching(DB::Error, /3 values for 2 columns/) do
        db.exec "INSERT INTO t (id, v) VALUES (1, 'a'), (2, 'b', 'extra')"
      end
      assert_equal 0_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_matching_value_counts_still_insert
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT, w TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'a', 'b')"
      db.exec "INSERT INTO t (v, w) VALUES ('c', 'd'), ('e', 'f')"
      assert_equal 3_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end
end
