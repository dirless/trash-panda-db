require "./spec_helper"

class SelectExprTest < TPDBTest
  private def with_table(&block : DB::Database ->)
    with_mem_db do |db|
      db.exec "CREATE TABLE t (v INTEGER, w INTEGER, s TEXT)"
      db.exec "INSERT INTO t VALUES (10, 1, 'a'), (20, 2, 'b')"
      block.call(db)
    end
  end

  def test_column_plus_literal_in_select_list
    with_table do |db|
      assert_equal [11_i64, 21_i64], db.query_all("SELECT v + 1 FROM t ORDER BY v", as: Int64)
      assert_equal [11_i64, 21_i64], db.query_all("SELECT v+1 FROM t ORDER BY v", as: Int64)
    end
  end

  def test_select_list_arithmetic_precedence_and_unary
    with_table do |db|
      assert_equal [21_i64, 41_i64], db.query_all("SELECT v * 2 + 1 FROM t ORDER BY v", as: Int64)
      assert_equal [-10_i64, -20_i64], db.query_all("SELECT -v FROM t ORDER BY v", as: Int64)
      assert_equal [9_i64, 18_i64], db.query_all("SELECT v - w FROM t ORDER BY v", as: Int64)
    end
  end

  def test_select_list_concat_comparison_and_logic
    with_table do |db|
      assert_equal ["a1", "b2"], db.query_all("SELECT s || w FROM t ORDER BY v", as: String)
      assert_equal [10_i64], db.query_all("SELECT v FROM t WHERE v > 5 AND v < 15 ORDER BY v", as: Int64)
      vals = [] of TrashPandaDB::SQL::Value
      db.query("SELECT v = 10 FROM t ORDER BY v") { |rs| rs.each { vals << rs.read(TrashPandaDB::SQL::Value) } }
      assert_equal [true, false], vals
    end
  end

  def test_select_list_function_and_qualified_star_continue
    with_table do |db|
      assert_equal 3_i64, db.query_one("SELECT count(*) + 1 FROM t", as: Int64)
      assert_equal [11_i64, 21_i64], db.query_all("SELECT t.v + 1 FROM t ORDER BY t.v", as: Int64)
      rows = 0
      db.query("SELECT t.* FROM t") { |rs| rs.each { rows += 1 } }
      assert_equal 2, rows
      rows = 0
      db.query("SELECT * FROM t") { |rs| rs.each { rows += 1 } }
      assert_equal 2, rows
    end
  end

  def test_select_list_alias_after_expression
    with_table do |db|
      assert_equal [11_i64, 21_i64], db.query_all("SELECT v + 1 AS x FROM t ORDER BY x", as: Int64)
      assert_equal [11_i64, 21_i64], db.query_all("SELECT v+1 x FROM t ORDER BY v", as: Int64)
    end
  end

  def test_unspaced_subtraction_of_literals
    with_mem_db do |db|
      assert_equal 4_i64, db.query_one("SELECT 5-1", as: Int64)
      assert_equal 4_i64, db.query_one("SELECT 5 -1", as: Int64)
      assert_equal 7_i64, db.query_one("SELECT 10-2-1", as: Int64)
    end
  end

  def test_negative_literals_still_work_everywhere
    with_mem_db do |db|
      db.exec "CREATE TABLE t (v INTEGER)"
      db.exec "INSERT INTO t VALUES (-7)"
      assert_equal [-7_i64], db.query_all("SELECT v FROM t", as: Int64)
      assert_equal [-7_i64], db.query_all("SELECT v FROM t WHERE v = -7", as: Int64)
      assert_equal(-42_i64, db.query_one("SELECT -42", as: Int64))
      assert_equal(-7_i64, db.query_one("SELECT v FROM t ORDER BY v LIMIT -1", as: Int64))
    end
  end

  def test_trailing_statement_is_rejected_not_executed
    with_table do |db|
      ex = assert_raises_matching(DB::Error, /unexpected trailing token.*DROP|single statement/) do
        db.query_all("SELECT 1; DROP TABLE t", as: Int64)
      end
      assert ex.message.to_s.includes?("DROP")
      assert_equal 2_i64, db.query_one("SELECT count(*) FROM t", as: Int64)
    end
  end

  def test_trailing_garbage_without_semicolon_is_rejected
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /unexpected trailing token/) do
        db.query_all("SELECT 1 DROP", as: Int64)
      end
    end
  end

  def test_single_trailing_semicolons_are_accepted
    with_mem_db do |db|
      assert_equal 1_i64, db.query_one("SELECT 1;", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT 1;;", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT 1;  ", as: Int64)
    end
  end

  def test_insert_returning_expression_continues_precedence_chain
    with_mem_db do |db|
      db.exec "CREATE TABLE t (v INTEGER)"
      vals = [] of Int64
      db.query("INSERT INTO t VALUES (10) RETURNING v + 1") do |rs|
        rs.each { vals << rs.read(Int64) }
      end
      assert_equal [11_i64], vals
    end
  end
end
