require "./spec_helper"

class LimitNegativeTest < TPDBTest
  def test_negative_limit_means_no_limit
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      (1..5).each { |i| db.exec "INSERT INTO t VALUES (#{i})" }
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT -1", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT -100", as: Int64)
      assert_equal [3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT -1 OFFSET 2", as: Int64)
      assert_equal [2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT -2 OFFSET 1", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT -9223372036854775808", as: Int64)
    end
  end

  def test_negative_limit_on_every_execution_path
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      db.exec "CREATE TABLE u (n INTEGER)"
      (1..5).each { |i| db.exec "INSERT INTO t VALUES (#{i})"; db.exec "INSERT INTO u VALUES (#{i})" }
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t JOIN u ON t.n = u.n ORDER BY t.n LIMIT -1", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT DISTINCT n FROM t ORDER BY n LIMIT -1", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n, COUNT(*) FROM t GROUP BY n ORDER BY n LIMIT -1", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT * FROM (SELECT n FROM t) ORDER BY n LIMIT -1", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM (SELECT n, ROW_NUMBER() OVER (ORDER BY n) rn FROM t) LIMIT -1", as: Int64)
      assert_equal [2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT 1, -1", as: Int64)
      assert_equal [1_i64, 2_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT -1, 2", as: Int64)
    end
  end

  def test_negative_offset_is_treated_as_zero
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      (1..5).each { |i| db.exec "INSERT INTO t VALUES (#{i})" }
      assert_equal [1_i64, 2_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT 2 OFFSET -1", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT 3 OFFSET -100", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT -1 OFFSET -1", as: Int64)
    end
  end

  def test_limit_bounds_do_not_overflow
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      (1..5).each { |i| db.exec "INSERT INTO t VALUES (#{i})" }
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT 9223372036854775807", as: Int64)
      assert_equal [] of Int64,
        db.query_all("SELECT n FROM t ORDER BY n LIMIT 2 OFFSET 9223372036854775807", as: Int64)
      assert_equal [] of Int64,
        db.query_all("SELECT n FROM t ORDER BY n LIMIT 2 OFFSET 5", as: Int64)
      assert_equal [] of Int64,
        db.query_all("SELECT n FROM t ORDER BY n LIMIT 0", as: Int64)
    end
  end

  def test_numeric_text_and_integral_real_limits_are_accepted
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      (1..5).each { |i| db.exec "INSERT INTO t VALUES (#{i})" }
      assert_equal [1_i64, 2_i64], db.query_all("SELECT n FROM t ORDER BY n LIMIT '2'", as: Int64)
      assert_equal [1_i64, 2_i64], db.query_all("SELECT n FROM t ORDER BY n LIMIT ' 2 '", as: Int64)
      assert_equal [1_i64, 2_i64], db.query_all("SELECT n FROM t ORDER BY n LIMIT '+2'", as: Int64)
      assert_equal [1_i64, 2_i64], db.query_all("SELECT n FROM t ORDER BY n LIMIT '2.0'", as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT '-1'", as: Int64)
      assert_equal [1_i64, 2_i64], db.query_all("SELECT n FROM t ORDER BY n LIMIT 2.0", as: Int64)
      assert_equal [1_i64, 2_i64], db.query_all("SELECT n FROM t ORDER BY n LIMIT ? OFFSET ?", 2, 0, as: Int64)
      assert_equal [3_i64, 4_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT ? OFFSET ?", 2, 2, as: Int64)
      assert_equal [1_i64, 2_i64, 3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT ?", -1, as: Int64)
      assert_equal [3_i64, 4_i64, 5_i64],
        db.query_all("SELECT n FROM t ORDER BY n LIMIT ? OFFSET ?", -1, 2, as: Int64)
    end
  end

  def test_bad_limit_and_offset_types_raise_db_error
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      (1..3).each { |i| db.exec "INSERT INTO t VALUES (#{i})" }
      [
        "SELECT n FROM t LIMIT 'abc'",
        "SELECT n FROM t LIMIT '2abc'",
        "SELECT n FROM t LIMIT ''",
        "SELECT n FROM t LIMIT ' '",
        "SELECT n FROM t LIMIT 2.9",
        "SELECT n FROM t LIMIT NULL",
        "SELECT n FROM t LIMIT x'32'",
        "SELECT n FROM t LIMIT '1e30'",
        "SELECT n FROM t LIMIT '99999999999999999999999'",
        "SELECT n FROM t LIMIT 9223372036854775808.0",
        "SELECT n FROM t LIMIT 2 OFFSET 'abc'",
        "SELECT n FROM t LIMIT 2 OFFSET NULL",
        "SELECT n FROM t LIMIT 2 OFFSET 1.9",
        "SELECT n FROM t LIMIT 2 OFFSET x'31'",
      ].each do |q|
        assert_raises_matching(DB::Error, /datatype mismatch/) { db.query_all(q, as: Int64) }
      end
    end
  end

  def test_bad_limit_via_bound_parameter_raises_db_error
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      db.exec "INSERT INTO t VALUES (1)"
      assert_raises_matching(DB::Error, /datatype mismatch/) do
        db.query_all("SELECT n FROM t LIMIT ?", "abc", as: Int64)
      end
      assert_raises_matching(DB::Error, /datatype mismatch/) do
        db.query_all("SELECT n FROM t LIMIT ?", 2.9, as: Int64)
      end
    end
  end
end
