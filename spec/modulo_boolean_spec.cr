require "./spec_helper"

class SqlModuloBooleanTest < TPDBTest
  def test_true_literal_evaluates_to_one
    with_mem_db do |db|
      assert_equal 1_i64, db.query_one("SELECT TRUE", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT true", as: Int64)
    end
  end

  def test_false_literal_evaluates_to_zero
    with_mem_db do |db|
      assert_equal 0_i64, db.query_one("SELECT FALSE", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT false", as: Int64)
    end
  end

  def test_boolean_literals_in_expressions
    with_mem_db do |db|
      assert_equal 1_i64, db.query_one("SELECT TRUE + 0", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT FALSE + 0", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST(TRUE = 1 AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST(FALSE = 0 AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST(TRUE AND (FALSE = 0) AS INTEGER)", as: Int64)
    end
  end

  def test_boolean_literals_in_where_and_insert
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER, flag INTEGER)"
      db.exec "INSERT INTO t VALUES (1, TRUE)"
      db.exec "INSERT INTO t VALUES (2, FALSE)"
      assert_equal 1_i64, db.query_one("SELECT n FROM t WHERE flag = TRUE", as: Int64)
      assert_equal 2_i64, db.query_one("SELECT n FROM t WHERE flag = FALSE", as: Int64)
      assert_equal [1_i64, 2_i64], db.query_all("SELECT n FROM t WHERE TRUE", as: Int64).sort
      assert_empty db.query_all("SELECT n FROM t WHERE FALSE", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT flag FROM t WHERE n = 1", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT flag FROM t WHERE n = 2", as: Int64)
    end
  end

  def test_modulo_integers
    with_mem_db do |db|
      assert_equal 1_i64, db.query_one("SELECT 10 % 3", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT 9 % 3", as: Int64)
      assert_equal 2_i64, db.query_one("SELECT 2 % 3", as: Int64)
    end
  end

  def test_modulo_negative_operands_truncated
    with_mem_db do |db|
      assert_equal(-1_i64, db.query_one("SELECT -10 % 3", as: Int64))
      assert_equal 1_i64, db.query_one("SELECT 10 % -3", as: Int64)
      assert_equal(-1_i64, db.query_one("SELECT -10 % -3", as: Int64))
      assert_equal(-2_i64, db.query_one("SELECT -5 % 3", as: Int64))
    end
  end

  def test_modulo_by_zero_is_null
    with_mem_db do |db|
      assert_nil db.query_one("SELECT 10 % 0", as: Int64?)
      assert_nil db.query_one("SELECT 10.5 % 0", as: Float64?)
      assert_nil db.query_one("SELECT 10 % 0.0", as: Float64?)
      assert_nil db.query_one("SELECT NULL % 3", as: Int64?)
      assert_nil db.query_one("SELECT 3 % NULL", as: Int64?)
    end
  end

  def test_modulo_floats
    with_mem_db do |db|
      assert_in_delta 1.5, db.query_one("SELECT 10.5 % 3", as: Float64), 1e-9
      assert_in_delta 1.5, db.query_one("SELECT 10.5 % 3.0", as: Float64), 1e-9
      assert_in_delta(-1.5, db.query_one("SELECT -10.5 % 3.0", as: Float64), 1e-9)
      assert_in_delta 1.5, db.query_one("SELECT 10.5 % -3.0", as: Float64), 1e-9
      assert_in_delta(-1.5, db.query_one("SELECT -5.5 % 2.0", as: Float64), 1e-9)
      assert_in_delta 1.5, db.query_one("SELECT 5.5 % 2.0", as: Float64), 1e-9
    end
  end

  def test_modulo_precedence_same_as_mul_div_left_assoc
    with_mem_db do |db|
      assert_equal 4_i64, db.query_one("SELECT 2 + 10 % 4", as: Int64)
      assert_equal 4_i64, db.query_one("SELECT 10 % 4 + 2", as: Int64)
      assert_equal 2_i64, db.query_one("SELECT 2 * 10 % 6", as: Int64)
      assert_equal 8_i64, db.query_one("SELECT 10 % 6 * 2", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT 20 / 3 % 2", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT 20 % 6 / 2", as: Int64)
      assert_equal 8_i64, db.query_one("SELECT 10 - 2 % 3", as: Int64)
    end
  end

  def test_modulo_in_where_and_insert
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      db.exec "INSERT INTO t VALUES (10 % 3)"
      db.exec "INSERT INTO t VALUES (11)"
      assert_equal [1_i64, 11_i64], db.query_all("SELECT n FROM t WHERE n % 5 = 1", as: Int64).sort
    end
  end
end
