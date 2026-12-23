require "./spec_helper"

class NegativeLexingTest < TPDBTest
  def test_minus_is_always_operator_not_part_of_literal
    with_mem_db do |db|
      assert_equal 4_i64, db.query_one("SELECT 5-1", as: Int64)
      assert_equal 4_i64, db.query_one("SELECT 5 -1", as: Int64)
      assert_equal 4_i64, db.query_one("SELECT 5- 1", as: Int64)
      assert_equal 4_i64, db.query_one("SELECT 5 - 1", as: Int64)
      assert_equal 7_i64, db.query_one("SELECT 10-2-1", as: Int64)
      assert_equal(-5_i64, db.query_one("SELECT 5*-1", as: Int64))
      assert_equal 6_i64, db.query_one("SELECT 5 - -1", as: Int64)
      assert_equal 5_i64, db.query_one("SELECT - -5", as: Int64)
      assert_equal 4_i64, db.query_one("SELECT 5+-1", as: Int64)
    end
  end

  def test_unspaced_subtraction_with_columns
    with_mem_db do |db|
      db.exec "CREATE TABLE t (a INTEGER, b INTEGER)"
      db.exec "INSERT INTO t VALUES (10, 1), (20, 2)"
      assert_equal [9_i64, 19_i64], db.query_all("SELECT a-1 FROM t ORDER BY a", as: Int64)
      assert_equal [9_i64, 19_i64], db.query_all("SELECT a -1 FROM t ORDER BY a", as: Int64)
      assert_equal [9_i64, 18_i64], db.query_all("SELECT a-b FROM t ORDER BY a", as: Int64)
      assert_equal [10_i64], db.query_all("SELECT a FROM t WHERE a-1 = 9", as: Int64)
    end
  end

  def test_unary_minus_everywhere
    with_mem_db do |db|
      db.exec "CREATE TABLE t (v INTEGER)"
      db.exec "INSERT INTO t VALUES (-7), (3)"
      assert_equal(-7_i64, db.query_one("SELECT -7", as: Int64))
      assert_equal(-7_i64, db.query_one("SELECT - 7", as: Int64))
      assert_equal [7_i64, -3_i64], db.query_all("SELECT -v FROM t ORDER BY v", as: Int64)
      assert_equal [-7_i64], db.query_all("SELECT v FROM t WHERE v = -7", as: Int64)
      assert_equal [-7_i64], db.query_all("SELECT v FROM t WHERE v < -1 ORDER BY v", as: Int64)
      assert_equal 5_i64, db.query_one("SELECT abs(-5)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CASE WHEN -1 THEN 1 ELSE 2 END", as: Int64)
      assert_equal [-7_i64], db.query_all("SELECT v FROM t WHERE v IN (-7, 99) ORDER BY v", as: Int64)
      assert_equal [-7_i64, 3_i64], db.query_all("SELECT v FROM t WHERE v BETWEEN -10 AND 5 ORDER BY v", as: Int64)
      db.exec "INSERT INTO t VALUES (-7)"
      # duplicate -7s now present; just check the -7 rows exist via count
      assert_equal 2_i64, db.query_one("SELECT count(*) FROM t WHERE v = -7", as: Int64)
    end
  end

  def test_negative_values_and_defaults
    with_mem_db do |db|
      db.exec "CREATE TABLE t (v INTEGER)"
      db.exec "INSERT INTO t VALUES (-7), (-1), (0)"
      assert_equal [-7_i64, -1_i64], db.query_all("SELECT v FROM t WHERE v < 0 ORDER BY v", as: Int64)
      db.exec "UPDATE t SET v = v-1 WHERE v = -7"
      assert_equal [-8_i64], db.query_all("SELECT v FROM t WHERE v = -8", as: Int64)
    end
  end

  def test_int64_min_literal
    with_mem_db do |db|
      assert_equal Int64::MIN, db.query_one("SELECT -9223372036854775808", as: Int64)
      assert_equal Int64::MIN, db.query_one("SELECT - 9223372036854775808", as: Int64)
      assert_equal Int64::MIN, db.query_one("SELECT -9223372036854775808 + 0", as: Int64)
      assert_equal(-9223372036854775807_i64, db.query_one("SELECT -9223372036854775808 - -1", as: Int64))
    end
  end

  def test_positive_int64_overflow_literal_becomes_real_not_crash
    with_mem_db do |db|
      assert_equal 9223372036854775808.0, db.query_one("SELECT 9223372036854775808", as: Float64)
      assert_equal 92233720368547758080.0, db.query_one("SELECT 92233720368547758080", as: Float64)
      assert_equal(-92233720368547758080.0, db.query_one("SELECT -92233720368547758080", as: Float64))
      assert_equal "-9223372036854775808", db.query_one("SELECT CAST(-9223372036854775808 AS TEXT)", as: String)
    end
  end

  def test_unary_minus_over_int64_min_falls_back_to_real
    with_mem_db do |db|
      assert_equal 9223372036854775808.0, db.query_one("SELECT - -9223372036854775808", as: Float64)
    end
  end

  def test_limit_and_offset_negative
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      (1..5).each { |i| db.exec "INSERT INTO t VALUES (#{i})" }
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT -1", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT -9223372036854775808", as: Int64)
      assert_equal [3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT -1 OFFSET 2", as: Int64)
      assert_equal [] of Int64,
        db.query_all("SELECT n FROM t ORDER BY n LIMIT 1-1", as: Int64)
    end
  end

  def test_window_frame_signed_bounds_do_not_crash_parser
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      (1..3).each { |i| db.exec "INSERT INTO t VALUES (#{i})" }
      # Negative frame offsets are accepted by the parser (sign folded in);
      # SQLite itself rejects them at runtime, so only assert no parse crash
      # on the token level by expecting a DB::Error or a result, not a crash.
      begin
        db.query_all("SELECT ROW_NUMBER() OVER (ORDER BY n ROWS BETWEEN -1 PRECEDING AND CURRENT ROW) FROM t", as: Int64)
      rescue DB::Error
        # acceptable: runtime rejection
      end
    end
  end
end
