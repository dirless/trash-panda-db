require "./spec_helper"

class SqlArithmeticOperatorsTest < TPDBTest
  def test_adds_two_integers
    with_mem_db do |db|
      assert_equal 5_i64, db.query_one("SELECT 2 + 3", as: Int64)
    end
  end

  def test_subtracts_integers
    with_mem_db do |db|
      assert_equal 6_i64, db.query_one("SELECT 10 - 4", as: Int64)
    end
  end

  def test_multiplies_integers
    with_mem_db do |db|
      assert_equal 21_i64, db.query_one("SELECT 3 * 7", as: Int64)
    end
  end

  def test_divides_integers_truncating
    with_mem_db do |db|
      assert_equal 3_i64, db.query_one("SELECT 10 / 3", as: Int64)
    end
  end

  def test_handles_operator_precedence_before
    with_mem_db do |db|
      assert_equal 14_i64, db.query_one("SELECT 2 + 3 * 4", as: Int64)
    end
  end

  def test_handles_parentheses
    with_mem_db do |db|
      assert_equal 20_i64, db.query_one("SELECT (2 + 3) * 4", as: Int64)
    end
  end

  def test_supports_arithmetic_in_where_clause
    with_mem_db do |db|
      db.exec "CREATE TABLE nums (n INTEGER)"
      db.exec "INSERT INTO nums VALUES (5)"
      db.exec "INSERT INTO nums VALUES (10)"
      result = db.query_one("SELECT n FROM nums WHERE n > 3 + 4", as: Int64)
      assert_equal 10_i64, result
    end
  end

  def test_supports_instr_1_the_registration_port_query
    with_mem_db do |db|
      db.exec "CREATE TABLE customers (name TEXT)"
      db.exec "INSERT INTO customers VALUES ('abcdef-5000')"
      db.exec "INSERT INTO customers VALUES ('ghijkl-5001')"
      db.exec "INSERT INTO customers VALUES ('mnopqr-5002')"
      max_port = db.scalar(
        "SELECT MAX(CAST(SUBSTR(name, INSTR(name, '-') + 1) AS INTEGER)) FROM customers " \
        "WHERE CAST(SUBSTR(name, INSTR(name, '-') + 1) AS INTEGER) >= 5000"
      )
      assert_equal 5002_i64, max_port
    end
  end

  def test_handles_unary_minus
    with_mem_db do |db|
      assert_equal -5_i64, db.query_one("SELECT -5", as: Int64)
    end
  end

  def test_handles_float_arithmetic
    with_mem_db do |db|
      result = db.query_one("SELECT 1.5 + 2.5", as: Float64)
      assert_equal 4.0, result
    end
  end
end

