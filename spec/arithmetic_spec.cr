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

  def test_integer_division_truncates_toward_zero
    with_mem_db do |db|
      assert_equal(-3_i64, db.query_one("SELECT -7 / 2", as: Int64))
      assert_equal(-3_i64, db.query_one("SELECT 7 / -2", as: Int64))
      assert_equal 3_i64, db.query_one("SELECT -7 / -2", as: Int64)
      assert_equal 3_i64, db.query_one("SELECT 7 / 2", as: Int64)
      assert_equal(-3_i64, db.query_one("SELECT -10 / 3", as: Int64))
      assert_equal 0_i64, db.query_one("SELECT -5 / 10", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT 0 / 5", as: Int64)
    end
  end

  def test_integer_modulo_truncates_toward_zero
    with_mem_db do |db|
      assert_equal(-1_i64, db.query_one("SELECT -7 % 2", as: Int64))
      assert_equal 1_i64, db.query_one("SELECT 7 % -2", as: Int64)
      assert_equal(-1_i64, db.query_one("SELECT -7 % -2", as: Int64))
      assert_equal 1_i64, db.query_one("SELECT 7 % 2", as: Int64)
      assert_equal(-1_i64, db.query_one("SELECT -9223372036854775807 % 3", as: Int64))
    end
  end

  def test_integer_division_by_zero_is_null
    with_mem_db do |db|
      assert_nil db.query_one("SELECT 5 / 0", as: Int64?)
      assert_nil db.query_one("SELECT -5 / 0", as: Int64?)
      assert_nil db.query_one("SELECT 5.0 / 0", as: Float64?)
      assert_nil db.query_one("SELECT 5 / 0.0", as: Float64?)
      assert_nil db.query_one("SELECT NULL / 2", as: Int64?)
      assert_nil db.query_one("SELECT 2 / NULL", as: Int64?)
    end
  end

  def test_integer_division_exact_above_2pow53
    with_mem_db do |db|
      assert_equal 3074457345618258602_i64,
                   db.query_one("SELECT 9223372036854775807 / 3", as: Int64)
      assert_equal 1_i64,
                   db.query_one("SELECT 9223372036854775807 % 3", as: Int64)
      assert_equal(-3074457345618258602_i64,
                   db.query_one("SELECT -9223372036854775807 / 3", as: Int64))
      assert_equal(-1_i64,
                   db.query_one("SELECT -9223372036854775807 % 3", as: Int64))
      assert_equal 4503599627370496_i64,
                   db.query_one("SELECT 9007199254740992 / 2", as: Int64)
      assert_equal "3074457345618258602",
                   db.query_one("SELECT CAST(9223372036854775807 / 3 AS TEXT)", as: String)
    end
  end

  def test_integer_overflow_falls_back_to_real
    with_mem_db do |db|
      assert_equal "9.223372036854776e+18",
                   db.query_one("SELECT CAST(9223372036854775807 + 1 AS TEXT)", as: String)
      assert_equal 9.223372036854776e18,
                   db.query_one("SELECT 9223372036854775807 + 1", as: Float64)
      assert_equal "1.8446744073709552e+19",
                   db.query_one("SELECT CAST(9223372036854775807 * 2 AS TEXT)", as: String)
    end
  end

  def test_string_operands_coerced_like_sqlite
    with_mem_db do |db|
      assert_equal 1_i64, db.query_one("SELECT 'abc' + 1", as: Int64)
      assert_equal 13_i64, db.query_one("SELECT '12x' + 1", as: Int64)
      assert_equal 13_i64, db.query_one("SELECT ' 12x' + 1", as: Int64)
      assert_equal 13_i64, db.query_one("SELECT '+12' + 1", as: Int64)
      assert_equal 12_i64, db.query_one("SELECT '12' + 0", as: Int64)
      assert_equal(-11_i64, db.query_one("SELECT '-12' + 1", as: Int64))
      assert_equal 6_i64, db.query_one("SELECT '10' - '4'", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT '' + 0", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT 'abc' + 1.5", as: Int64)
      assert_in_delta 2.5, db.query_one("SELECT 'abc' + 2.5", as: Float64), 1e-9
      assert_in_delta 13.5, db.query_one("SELECT '12x' + 1.5", as: Float64), 1e-9
      assert_in_delta 1.5, db.query_one("SELECT '1.5' + 0", as: Float64), 1e-9
      assert_in_delta 1000.0, db.query_one("SELECT '1e3' + 0", as: Float64), 1e-9
      assert_equal "13", db.query_one("SELECT CAST('12x' + 1 AS TEXT)", as: String)
      assert_equal "1.5", db.query_one("SELECT CAST('1.5' + 0 AS TEXT)", as: String)
      assert_equal "0.0", db.query_one("SELECT CAST('' + 0 AS TEXT)", as: String)
    end
  end

  def test_bool_operands_coerced_like_sqlite
    with_mem_db do |db|
      assert_equal 2_i64, db.query_one("SELECT TRUE + 1", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT FALSE + 1", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT TRUE - TRUE", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT TRUE * FALSE", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT TRUE / 2", as: Int64)
      assert_equal "2", db.query_one("SELECT CAST(TRUE + 1 AS TEXT)", as: String)
      assert_in_delta 1.5, db.query_one("SELECT TRUE + 0.5", as: Float64), 1e-9
    end
  end

  def test_blob_operands_coerced_like_sqlite
    with_mem_db do |db|
      assert_equal 2_i64, db.query_one("SELECT X'31' + 1", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT X'00' + 1", as: Int64)
      assert_equal 13_i64, db.query_one("SELECT X'313278' + 1", as: Int64)
      assert_equal "2", db.query_one("SELECT CAST(X'31' + 1 AS TEXT)", as: String)
    end
  end

  def test_unary_minus_coercion
    with_mem_db do |db|
      assert_equal(-12_i64, db.query_one("SELECT -'12x'", as: Int64))
      assert_equal 0_i64, db.query_one("SELECT -'abc'", as: Int64)
      assert_equal(-1_i64, db.query_one("SELECT -TRUE", as: Int64))
      assert_equal(-1_i64, db.query_one("SELECT -X'31'", as: Int64))
      assert_in_delta(-1.5, db.query_one("SELECT -'1.5'", as: Float64), 1e-9)
    end
  end

  def test_integer_division_in_where_and_insert
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      db.exec "INSERT INTO t VALUES (-7 / 2)"
      db.exec "INSERT INTO t VALUES (7)"
      assert_equal [-3_i64], db.query_all("SELECT n FROM t WHERE n = -7 / 2", as: Int64)
      assert_equal [-3_i64], db.query_all("SELECT n FROM t WHERE n < 0", as: Int64)
      assert_equal 2_i64, db.query_one("SELECT COUNT(*) FROM t WHERE '-8x' + 0 < 0", as: Int64)
    end
  end
end

