require "./spec_helper"

class QuotedIdentifiersTest < TPDBTest
  def test_known_double_quoted_column_returns_column_value
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'Alice')"
      db.exec "INSERT INTO t VALUES (2, 'Bob')"

      assert_equal ["Alice", "Bob"], db.query_all(%(SELECT "name" FROM t ORDER BY "id"), as: String)
      assert_equal "Alice", db.scalar(%(SELECT "name" FROM t WHERE "id" = 1))
    end
  end

  def test_column_with_space_resolved_by_double_quotes
    with_mem_db do |db|
      db.exec %(CREATE TABLE t ("my col" INTEGER))
      db.exec "INSERT INTO t VALUES (7)"

      assert_equal 7_i64, db.query_one(%(SELECT "my col" FROM t), as: Int64)
    end
  end

  def test_unknown_double_quoted_column_in_select_raises_no_such_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'Alice')"

      assert_raises_matching(DB::Error, /no such column: nosuch/) do
        db.query_all(%(SELECT "nosuch" FROM t), as: String)
      end
    end
  end

  def test_unknown_double_quoted_column_in_where_raises_no_such_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'Alice')"

      assert_raises_matching(DB::Error, /no such column: nosuch/) do
        db.query_all(%(SELECT name FROM t WHERE "nosuch" = 1), as: String)
      end
    end
  end

  def test_unknown_double_quoted_qualified_column_raises_no_such_column
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t VALUES (1, 'Alice')"

      assert_raises_matching(DB::Error, /no such column/) do
        db.query_all(%(SELECT "t"."nosuch" FROM t), as: String)
      end
    end
  end

  def test_unknown_double_quoted_column_raises_even_on_empty_table
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO t VALUES (1)"

      assert_raises_matching(DB::Error, /no such column: nosuch/) do
        db.query_all(%(SELECT COUNT("nosuch") FROM t), as: Int64)
      end
    end
  end

  def test_double_quoted_no_from_keeps_literal_semantics
    with_mem_db do |db|
      assert_equal "hello", db.scalar(%(SELECT "hello"))
    end
  end
end
