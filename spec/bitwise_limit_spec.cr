require "./spec_helper"

class SqlBitwiseLimitTest < TPDBTest
  def test_bitwise_and_or
    with_mem_db do |db|
      assert_equal 1_i64, db.query_one("SELECT 5 & 3", as: Int64)
      assert_equal 7_i64, db.query_one("SELECT 5 | 3", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT 8 & 1", as: Int64)
      assert_equal 9_i64, db.query_one("SELECT 8 | 1", as: Int64)
      assert_equal(-1_i64, db.query_one("SELECT -1 & -1", as: Int64))
    end
  end

  def test_shifts
    with_mem_db do |db|
      assert_equal 8_i64, db.query_one("SELECT 1 << 3", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT 8 >> 3", as: Int64)
      assert_equal(-2_i64, db.query_one("SELECT -8 >> 2", as: Int64))
      assert_equal Int64::MIN, db.query_one("SELECT 1 << 63", as: Int64)
    end
  end

  def test_shift_out_of_range_counts
    with_mem_db do |db|
      assert_equal 0_i64, db.query_one("SELECT 1 << 64", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT 1 << 100", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT 1 << -1", as: Int64)
      assert_equal 8_i64, db.query_one("SELECT 8 >> -1", as: Int64)
      assert_equal 8_i64, db.query_one("SELECT 8 >> -100", as: Int64)
      assert_equal(-1_i64, db.query_one("SELECT -8 >> 64", as: Int64))
      assert_equal 0_i64, db.query_one("SELECT 8 >> 64", as: Int64)
      assert_equal(-1_i64, db.query_one("SELECT -1 >> 63", as: Int64))
    end
  end

  def test_bitwise_not
    with_mem_db do |db|
      assert_equal(-1_i64, db.query_one("SELECT ~0", as: Int64))
      assert_equal(-6_i64, db.query_one("SELECT ~5", as: Int64))
      assert_equal 5_i64, db.query_one("SELECT ~-6", as: Int64)
      assert_equal 5_i64, db.query_one("SELECT ~~5", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT ~-1", as: Int64)
    end
  end

  def test_bitwise_float_and_text_coercion
    with_mem_db do |db|
      assert_equal 1_i64, db.query_one("SELECT 5.9 & 3", as: Int64)
      assert_equal 3_i64, db.query_one("SELECT -5.9 & 3", as: Int64)
      assert_equal 7_i64, db.query_one("SELECT 5.9 | 2", as: Int64)
      assert_equal 4_i64, db.query_one("SELECT 8.0 >> 1.9", as: Int64)
      assert_equal 8_i64, db.query_one("SELECT 1 << 3.9", as: Int64)
      assert_equal(-6_i64, db.query_one("SELECT ~5.9", as: Int64))
      assert_equal 8_i64, db.query_one("SELECT '12' & 10", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT 'abc' & 1", as: Int64)
    end
  end

  def test_bitwise_null_propagates
    with_mem_db do |db|
      assert_nil db.query_one("SELECT 1 & NULL", as: Int64?)
      assert_nil db.query_one("SELECT 1 | NULL", as: Int64?)
      assert_nil db.query_one("SELECT NULL << 1", as: Int64?)
      assert_nil db.query_one("SELECT 8 >> NULL", as: Int64?)
      assert_nil db.query_one("SELECT ~NULL", as: Int64?)
    end
  end

  def test_bitwise_precedence_above_comparison_below_additive
    with_mem_db do |db|
      # additive binds tighter than shift: (1+2) << 1, 8 >> (1+1)
      assert_equal 6_i64, db.query_one("SELECT 1 + 2 << 1", as: Int64)
      assert_equal 2_i64, db.query_one("SELECT 8 >> 1 + 1", as: Int64)
      # shift tighter than &: 2 & (3 << 1) = 2 & 6 = 2
      assert_equal 2_i64, db.query_one("SELECT 2 & 3 << 1", as: Int64)
      # & tighter than |: 1 | (2 & 3) = 1 | 2 = 3
      assert_equal 3_i64, db.query_one("SELECT 1 | 2 & 3", as: Int64)
      # shift tighter than |: (1 << 2) | 1 = 5
      assert_equal 5_i64, db.query_one("SELECT 1 << 2 | 1", as: Int64)
      # multiplicative tighter than shift: 2 * (1 << 2) would be 8 if
      # shift were tighter; actually (2*1) << 2 = 8 either way, use:
      # 16 >> 1 * 2 = 16 >> 2 = 4
      assert_equal 4_i64, db.query_one("SELECT 16 >> 1 * 2", as: Int64)
      # bitwise tighter than comparison: (1 | 2) = 3 is true only under
      # SQLite precedence; 1 | (2 = 3 -> 0) would give 1
      assert_equal 1_i64, db.query_one("SELECT CAST(1 | 2 = 3 AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST(1 << 2 = 4 AS INTEGER)", as: Int64)
      # unary ~ tightest: (~1) + 2 = 0, (~1) & 3 = 2
      assert_equal 0_i64, db.query_one("SELECT ~1 + 2", as: Int64)
      assert_equal 2_i64, db.query_one("SELECT ~1 & 3", as: Int64)
      # left associativity within a level
      assert_equal 32_i64, db.query_one("SELECT 1 << 2 << 3", as: Int64)
      assert_equal 2_i64, db.query_one("SELECT 64 >> 2 >> 3", as: Int64)
    end
  end

  def test_concat_still_works_and_binds_above_bitwise_or
    with_mem_db do |db|
      assert_equal "foobar", db.query_one("SELECT 'foo' || 'bar'", as: String)
      # SQLite: || binds tighter than |, so 1 | 2 || 3 is 1 | (2 || 3)
      # = 1 | '23' with text coerced to 23.
      assert_equal 23_i64, db.query_one("SELECT 1 | 2 || 3", as: Int64)
      assert_equal "ab", db.query_one("SELECT 'a' || 'b'", as: String)
    end
  end

  def test_concat_binds_tighter_than_comparison
    with_mem_db do |db|
      assert_equal 1_i64, db.query_one("SELECT CAST('a' || 'b' = 'ab' AS INTEGER)", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT CAST('a' = 'a' || 'b' AS INTEGER)", as: Int64)
      assert_equal "afalse", db.query_one("SELECT 'a' || ('b' = 'ab')", as: String)
    end
  end

  def test_like_glob_between_operands_accept_concat
    with_mem_db do |db|
      assert_equal 1_i64, db.query_one("SELECT CAST('abc' LIKE 'a' || '%' AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST('abc' LIKE 'a' || 'b%' AS INTEGER)", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT CAST('abc' LIKE 'z' || '%' AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST('abc' GLOB 'a' || '*' AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST('b' BETWEEN 'a' || '' AND 'c' AS INTEGER)", as: Int64)
    end
  end

  def test_concat_binds_tighter_than_remaining_comparisons
    with_mem_db do |db|
      assert_equal 1_i64, db.query_one("SELECT CAST('a' || 'b' < 'c' AS INTEGER)", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT CAST('a' || 'b' <> 'ab' AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST('a' || 'b' != 'zz' AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST('a' || 'b' <= 'ab' AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST('a' || 'b' >= 'ab' AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST('a' || 'b' || 'c' = 'abc' AS INTEGER)", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT CAST('a' || 'b' IS NULL AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST('a' || 'b' IS NOT NULL AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST('a' || 'b' IN ('ab', 'x') AS INTEGER)", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT CAST('a' || 'b' NOT IN ('ab', 'x') AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST('x' NOT LIKE 'y' || '' AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST('a' NOT GLOB 'b' || '' AS INTEGER)", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT CAST('ab' NOT REGEXP 'a' || 'b' AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST(5 NOT BETWEEN 1 || 0 AND 9 AS INTEGER)", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT CAST(10 NOT BETWEEN 1 AND 2 || 0 AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST('a' || 0 BETWEEN 'a0' AND 'a9' AS INTEGER)", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT CAST('x%' LIKE 'x\\%' ESCAPE '\\' || '' AS INTEGER)", as: Int64)
    end
  end

  def test_concat_in_where_clause_binds_tighter_than_comparison
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('ab')"
      db.exec "INSERT INTO t VALUES ('a')"
      db.exec "INSERT INTO t VALUES ('abc')"
      assert_equal ["ab"], db.query_all("SELECT s FROM t WHERE s = 'a' || 'b'", as: String)
      assert_equal ["ab"], db.query_all("SELECT s FROM t WHERE 'a' || 'b' = s", as: String)
      assert_equal ["ab"], db.query_all("SELECT s FROM t WHERE s || '' = 'ab'", as: String)
    end
  end

  def test_bitwise_in_where_insert_and_aggregate
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      db.exec "INSERT INTO t VALUES (1 << 4)"
      (0..7).each { |i| db.exec "INSERT INTO t VALUES (#{i})" }
      assert_equal 16_i64, db.query_one("SELECT MAX(n) FROM t", as: Int64)
      assert_equal [1_i64, 3_i64, 5_i64, 7_i64],
        db.query_all("SELECT n FROM t WHERE n & 1 = 1 ORDER BY n", as: Int64)
      assert_equal [16_i64], db.query_all("SELECT n FROM t WHERE n >> 4 = 1", as: Int64)
      assert_equal 12_i64, db.query_one("SELECT SUM(n << 1) FROM t WHERE n <= 3", as: Int64)
    end
  end

  def test_limit_comma_form_equals_offset_count
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      (1..5).each { |i| db.exec "INSERT INTO t VALUES (#{i})" }
      assert_equal [2_i64, 3_i64], db.query_all("SELECT n FROM t ORDER BY n LIMIT 1, 2", as: Int64)
      assert_equal [3_i64, 4_i64, 5_i64], db.query_all("SELECT n FROM t ORDER BY n LIMIT 2, 3", as: Int64)
      assert_equal [1_i64, 2_i64], db.query_all("SELECT n FROM t ORDER BY n LIMIT 0, 2", as: Int64)
      assert_equal [5_i64], db.query_all("SELECT n FROM t ORDER BY n LIMIT 4, 10", as: Int64)
      assert_equal db.query_all("SELECT n FROM t ORDER BY n LIMIT 2 OFFSET 1", as: Int64),
        db.query_all("SELECT n FROM t ORDER BY n LIMIT 1, 2", as: Int64)
      assert_equal [4_i64, 3_i64], db.query_all("SELECT n FROM t ORDER BY n DESC LIMIT 1, 2", as: Int64)
    end
  end
end
