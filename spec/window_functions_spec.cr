require "./spec_helper"

private def setup_scores(db : DB::Database)
  db.exec "CREATE TABLE scores (id INTEGER PRIMARY KEY, player TEXT, dept TEXT, score INTEGER)"
  [
    {"Alice",   "eng",  90},
    {"Bob",     "eng",  85},
    {"Carol",   "eng",  90},
    {"Dave",    "sales", 70},
    {"Eve",     "sales", 80},
    {"Frank",   "sales", 75},
  ].each_with_index do |(player, dept, score), i|
    db.exec "INSERT INTO scores (player, dept, score) VALUES (?, ?, ?)", player, dept, score
  end
end

class WindowFunctionsPartitionCanonicalKeyTest < TPDBTest
  def test_partition_groups_integer_and_real_equal
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g BLOB, v INTEGER)"
      db.exec "INSERT INTO t (id, g, v) VALUES (1, 1, 10)"
      db.exec "INSERT INTO t (id, g, v) VALUES (2, 1.0, 20)"
      db.exec "INSERT INTO t (id, g, v) VALUES (3, 2, 5)"
      rows = db.query_all(
        "SELECT v, ROW_NUMBER() OVER (PARTITION BY g ORDER BY v) AS rn FROM t ORDER BY v",
        as: {Int32, Int64}
      )
      assert_equal [{5, 1_i64}, {10, 1_i64}, {20, 2_i64}], rows
    end
  end
end

class WindowFunctionsRowNumberTest < TPDBTest
  def test_assigns_sequential_numbers_globally
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      [10, 30, 20].each_with_index { |v, i| db.exec "INSERT INTO t (v) VALUES (?)", v }
      rows = db.query_all "SELECT v, ROW_NUMBER() OVER (ORDER BY v) AS rn FROM t ORDER BY v", as: {Int32, Int64}
      assert_equal [{10, 1_i64}, {20, 2_i64}, {30, 3_i64}], rows
    end
  end

  def test_assigns_sequential_numbers_per_partition
    with_mem_db do |db|
      setup_scores(db)
      rows = db.query_all(
        "SELECT player, dept, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY score DESC) AS rn FROM scores ORDER BY dept, rn",
        as: {String, String, Int64}
      )
      eng_rows   = rows.select { |_, d, _| d == "eng" }.map { |p, _, rn| {p, rn} }
      sales_rows = rows.select { |_, d, _| d == "sales" }.map { |p, _, rn| {p, rn} }

      eng_rns = eng_rows.map(&.last)
      assert_equal [1_i64, 2_i64, 3_i64], eng_rns

      sales_rns = sales_rows.map(&.last)
      assert_equal [1_i64, 2_i64, 3_i64], sales_rns
    end
  end

  def test_works_with_no_partition_by_or_order_by_arbitrary_order_all_unique
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      3.times { |i| db.exec "INSERT INTO t (id) VALUES (?)", i + 1 }
      rows = db.query_all "SELECT ROW_NUMBER() OVER () AS rn FROM t", as: Int64
      assert_equal [1_i64, 2_i64, 3_i64], rows.sort
    end
  end
end

class WindowFunctionsRankTest < TPDBTest
  def test_assigns_same_rank_to_ties_gaps_after
    with_mem_db do |db|
      setup_scores(db)
      rows = db.query_all(
        "SELECT player, score, RANK() OVER (PARTITION BY dept ORDER BY score DESC) AS rnk FROM scores WHERE dept = 'eng' ORDER BY score DESC",
        as: {String, Int32, Int64}
      )
      # Alice and Carol both have 90 → rank 1; Bob has 85 → rank 3
      ranks = rows.map { |_, _, r| r }
      assert_equal 1_i64, ranks[0]
      assert_equal 1_i64, ranks[1]
      assert_equal 3_i64, ranks[2]
    end
  end
end

class WindowFunctionsDenseRankTest < TPDBTest
  def test_assigns_same_rank_to_ties_no_gaps
    with_mem_db do |db|
      setup_scores(db)
      rows = db.query_all(
        "SELECT player, score, DENSE_RANK() OVER (PARTITION BY dept ORDER BY score DESC) AS dr FROM scores WHERE dept = 'eng' ORDER BY score DESC",
        as: {String, Int32, Int64}
      )
      # Alice and Carol both score 90 → dense_rank 1; Bob has 85 → dense_rank 2
      dr_vals = rows.map { |_, _, dr| dr }
      assert_equal 1_i64, dr_vals[0]
      assert_equal 1_i64, dr_vals[1]
      assert_equal 2_i64, dr_vals[2]
    end
  end
end

class WindowFunctionsLagTest < TPDBTest
  def test_returns_value_from_previous_row
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      [1, 2, 3, 4].each { |v| db.exec "INSERT INTO t (v) VALUES (?)", v }
      rows = db.query_all "SELECT v, LAG(v, 1) OVER (ORDER BY v) AS prev FROM t ORDER BY v", as: {Int32, Int32?}
      assert_equal [{1, nil}, {2, 1}, {3, 2}, {4, 3}], rows
    end
  end

  def test_uses_default_value_when_out_of_range
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      [10, 20].each { |v| db.exec "INSERT INTO t (v) VALUES (?)", v }
      rows = db.query_all "SELECT v, LAG(v, 1, 0) OVER (ORDER BY v) AS prev FROM t ORDER BY v", as: {Int32, Int32}
      assert_equal [{10, 0}, {20, 10}], rows
    end
  end

  def test_works_per_partition
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, grp TEXT, v INTEGER)"
      [{"a", 1}, {"a", 2}, {"b", 10}, {"b", 20}].each { |g, v| db.exec "INSERT INTO t (grp, v) VALUES (?, ?)", g, v }
      rows = db.query_all(
        "SELECT grp, v, LAG(v, 1) OVER (PARTITION BY grp ORDER BY v) AS prev FROM t ORDER BY grp, v",
        as: {String, Int32, Int32?}
      )
      assert_equal [{"a", 1, nil}, {"a", 2, 1}, {"b", 10, nil}, {"b", 20, 10}], rows
    end
  end
end

class WindowFunctionsLeadTest < TPDBTest
  def test_returns_value_from_next_row
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      [1, 2, 3, 4].each { |v| db.exec "INSERT INTO t (v) VALUES (?)", v }
      rows = db.query_all "SELECT v, LEAD(v, 1) OVER (ORDER BY v) AS nxt FROM t ORDER BY v", as: {Int32, Int32?}
      assert_equal [{1, 2}, {2, 3}, {3, 4}, {4, nil}], rows
    end
  end
end

class WindowFunctionsSumOverTest < TPDBTest
  def test_computes_whole_partition_sum_no_order_by
    with_mem_db do |db|
      setup_scores(db)
      rows = db.query_all(
        "SELECT player, dept, SUM(score) OVER (PARTITION BY dept) AS dept_total FROM scores ORDER BY dept, player",
        as: {String, String, Int64}
      )
      eng_totals = rows.select { |_, d, _| d == "eng" }.map(&.last)
      eng_totals.each { |t| assert_equal 265_i64, t }  # 90+85+90

      sales_totals = rows.select { |_, d, _| d == "sales" }.map(&.last)
      sales_totals.each { |t| assert_equal 225_i64, t }  # 70+80+75
    end
  end

  def test_computes_running_sum_with_order_by
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      [1, 2, 3, 4].each { |v| db.exec "INSERT INTO t (v) VALUES (?)", v }
      rows = db.query_all "SELECT v, SUM(v) OVER (ORDER BY v) AS running FROM t ORDER BY v", as: {Int32, Int64}
      assert_equal [{1, 1_i64}, {2, 3_i64}, {3, 6_i64}, {4, 10_i64}], rows
    end
  end

  def test_sum_over_without_partition_or_order_by_sums_everything
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      [10, 20, 30].each { |v| db.exec "INSERT INTO t (v) VALUES (?)", v }
      rows = db.query_all "SELECT v, SUM(v) OVER () AS total FROM t ORDER BY v", as: {Int32, Int64}
      rows.each { |_, total| assert_equal 60_i64, total }
    end
  end
end

class WindowFunctionsAvgOverTest < TPDBTest
  def test_computes_partition_average
    with_mem_db do |db|
      setup_scores(db)
      rows = db.query_all(
        "SELECT player, dept, AVG(score) OVER (PARTITION BY dept) AS dept_avg FROM scores WHERE dept = 'eng' ORDER BY player",
        as: {String, String, Float64}
      )
      rows.each { |_, _, avg| assert_in_delta 265.0 / 3, avg, 0.001 }
    end
  end
end

class WindowFunctionsCountOverTest < TPDBTest
  def test_counts_rows_in_partition
    with_mem_db do |db|
      setup_scores(db)
      rows = db.query_all(
        "SELECT player, dept, COUNT(score) OVER (PARTITION BY dept) AS cnt FROM scores ORDER BY dept, player",
        as: {String, String, Int64}
      )
      eng_cnts = rows.select { |_, d, _| d == "eng" }.map(&.last)
      eng_cnts.each { |c| assert_equal 3_i64, c }
      sales_cnts = rows.select { |_, d, _| d == "sales" }.map(&.last)
      sales_cnts.each { |c| assert_equal 3_i64, c }
    end
  end
end

class WindowFunctionsMinMaxOverTest < TPDBTest
  def test_returns_partition_min_and_max
    with_mem_db do |db|
      setup_scores(db)
      rows = db.query_all(
        "SELECT dept, MIN(score) OVER (PARTITION BY dept) AS mn, MAX(score) OVER (PARTITION BY dept) AS mx FROM scores WHERE dept = 'eng' ORDER BY id",
        as: {String, Int32, Int32}
      )
      rows.each do |_, mn, mx|
        assert_equal 85, mn
        assert_equal 90, mx
      end
    end
  end
end

class WindowFunctionsFirstValueLastValueTest < TPDBTest
  def test_returns_first_value_of_sorted_partition
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, grp TEXT, v INTEGER)"
      [{"a", 3}, {"a", 1}, {"a", 2}].each { |g, v| db.exec "INSERT INTO t (grp, v) VALUES (?, ?)", g, v }
      rows = db.query_all(
        "SELECT v, FIRST_VALUE(v) OVER (PARTITION BY grp ORDER BY v) AS fv FROM t ORDER BY v",
        as: {Int32, Int32}
      )
      rows.each { |_, fv| assert_equal 1, fv }
    end
  end

  def test_returns_last_value_of_sorted_partition
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, grp TEXT, v INTEGER)"
      [{"a", 3}, {"a", 1}, {"a", 2}].each { |g, v| db.exec "INSERT INTO t (grp, v) VALUES (?, ?)", g, v }
      rows = db.query_all(
        "SELECT v, LAST_VALUE(v) OVER (PARTITION BY grp ORDER BY v ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS lv FROM t ORDER BY v",
        as: {Int32, Int32}
      )
      rows.each { |_, lv| assert_equal 3, lv }
    end
  end

  def test_last_value_default_frame_is_current_row_peer
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      [3, 1, 2].each { |v| db.exec "INSERT INTO t (v) VALUES (?)", v }
      rows = db.query_all(
        "SELECT v, LAST_VALUE(v) OVER (ORDER BY v) AS lv FROM t ORDER BY v",
        as: {Int32, Int32}
      )
      assert_equal [{1, 1}, {2, 2}, {3, 3}], rows
    end
  end
end

class WindowFunctionsNtileTest < TPDBTest
  def test_divides_rows_into_n_buckets
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      [1, 2, 3, 4, 5, 6].each { |v| db.exec "INSERT INTO t (v) VALUES (?)", v }
      rows = db.query_all "SELECT v, NTILE(3) OVER (ORDER BY v) AS bucket FROM t ORDER BY v", as: {Int32, Int64}
      buckets = rows.map(&.last)
      assert_equal [1_i64, 1_i64, 2_i64, 2_i64, 3_i64, 3_i64], buckets
    end
  end
end

class WindowFunctionsMultipleWindowFunctionsInOneQueryTest < TPDBTest
  def test_computes_several_window_exprs_simultaneously
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      [10, 20, 30].each { |v| db.exec "INSERT INTO t (v) VALUES (?)", v }
      rows = db.query_all(
        "SELECT v, ROW_NUMBER() OVER (ORDER BY v) AS rn, SUM(v) OVER () AS total FROM t ORDER BY v",
        as: {Int32, Int64, Int64}
      )
      assert_equal [{10, 1_i64, 60_i64}, {20, 2_i64, 60_i64}, {30, 3_i64, 60_i64}], rows
    end
  end
end

class WindowFunctionsFrameClauseTest < TPDBTest
  def test_rows_between_unbounded_preceding_and_current_row_running_sum
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      [1, 2, 3].each { |v| db.exec "INSERT INTO t (v) VALUES (?)", v }
      rows = db.query_all(
        "SELECT v, SUM(v) OVER (ORDER BY v ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS rs FROM t ORDER BY v",
        as: {Int32, Int64}
      )
      assert_equal [{1, 1_i64}, {2, 3_i64}, {3, 6_i64}], rows
    end
  end

  def test_rows_between_unbounded_preceding_and_unbounded_following_whole_partition
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      [1, 2, 3].each { |v| db.exec "INSERT INTO t (v) VALUES (?)", v }
      rows = db.query_all(
        "SELECT v, SUM(v) OVER (ORDER BY v ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS total FROM t ORDER BY v",
        as: {Int32, Int64}
      )
      rows.each { |_, total| assert_equal 6_i64, total }
    end
  end
end

class WindowFunctionsFrameOffsetsTest < TPDBTest
  def test_rows_sliding_sum
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, x INTEGER)"
      [1, 2, 3, 4].each { |v| db.exec "INSERT INTO t (x) VALUES (?)", v }
      rows = db.query_all(
        "SELECT x, SUM(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS s FROM t ORDER BY x",
        as: {Int32, Int64}
      )
      assert_equal [{1, 1_i64}, {2, 3_i64}, {3, 5_i64}, {4, 7_i64}], rows
    end
  end

  def test_rows_shorthand_and_following
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, x INTEGER)"
      [10, 20, 30].each { |v| db.exec "INSERT INTO t (x) VALUES (?)", v }
      rows = db.query_all(
        "SELECT x, SUM(x) OVER (ORDER BY x ROWS 1 PRECEDING) AS s FROM t ORDER BY x",
        as: {Int32, Int64}
      )
      assert_equal [{10, 10_i64}, {20, 30_i64}, {30, 50_i64}], rows
      rows = db.query_all(
        "SELECT x, SUM(x) OVER (ORDER BY x ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING) AS s FROM t ORDER BY x",
        as: {Int32, Int64}
      )
      assert_equal [{10, 30_i64}, {20, 50_i64}, {30, 30_i64}], rows
      rows = db.query_all(
        "SELECT x, SUM(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS s FROM t ORDER BY x",
        as: {Int32, Int64}
      )
      assert_equal [{10, 30_i64}, {20, 60_i64}, {30, 50_i64}], rows
    end
  end

  def test_rows_first_last_value_and_count_avg_min_max
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, x INTEGER)"
      [1, 2, 3, 4].each { |v| db.exec "INSERT INTO t (x) VALUES (?)", v }
      rows = db.query_all(
        "SELECT x, FIRST_VALUE(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS fv, " \
        "LAST_VALUE(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS lv, " \
        "COUNT(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS c, " \
        "MIN(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS mn, " \
        "MAX(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS mx FROM t ORDER BY x",
        as: {Int32, Int32, Int32, Int64, Int32, Int32}
      )
      assert_equal [{1, 1, 1, 1_i64, 1, 1}, {2, 1, 2, 2_i64, 1, 2}, {3, 2, 3, 2_i64, 2, 3}, {4, 3, 4, 2_i64, 3, 4}], rows
      avg = db.query_all(
        "SELECT AVG(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS a FROM t ORDER BY x",
        as: Float64
      )
      assert_in_delta 1.0, avg[0], 0.001
      assert_in_delta 1.5, avg[1], 0.001
      assert_in_delta 2.5, avg[2], 0.001
      assert_in_delta 3.5, avg[3], 0.001
    end
  end

  def test_rows_empty_frame
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, x INTEGER)"
      [1, 2, 3].each { |v| db.exec "INSERT INTO t (x) VALUES (?)", v }
      rows = db.query_all(
        "SELECT x, SUM(x) OVER (ORDER BY x ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING) AS s, " \
        "COUNT(*) OVER (ORDER BY x ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING) AS c FROM t ORDER BY x",
        as: {Int32, Int64?, Int64}
      )
      assert_equal [{1, 5_i64, 2_i64}, {2, 3_i64, 1_i64}, {3, nil, 0_i64}], rows
    end
  end

  def test_range_offset_with_ties_and_desc
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, x INTEGER)"
      [1, 2, 2, 4].each { |v| db.exec "INSERT INTO t (x) VALUES (?)", v }
      rows = db.query_all(
        "SELECT x, SUM(x) OVER (ORDER BY x RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) AS s FROM t ORDER BY x",
        as: {Int32, Int64}
      )
      assert_equal [{1, 1_i64}, {2, 5_i64}, {2, 5_i64}, {4, 4_i64}], rows
      rows = db.query_all(
        "SELECT x, SUM(x) OVER (ORDER BY x DESC RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) AS s FROM t ORDER BY x DESC",
        as: {Int32, Int64}
      )
      assert_equal [{4, 4_i64}, {2, 4_i64}, {2, 4_i64}, {1, 5_i64}], rows
    end
  end

  def test_range_float_offset_and_default_peer_running_sum
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, x REAL)"
      [1.0, 1.5, 3.0].each { |v| db.exec "INSERT INTO t (x) VALUES (?)", v }
      rows = db.query_all(
        "SELECT x, SUM(x) OVER (ORDER BY x RANGE BETWEEN 1.0 PRECEDING AND CURRENT ROW) AS s FROM t ORDER BY x",
        as: {Float64, Float64}
      )
      assert_in_delta 1.0, rows[0][1], 0.001
      assert_in_delta 2.5, rows[1][1], 0.001
      assert_in_delta 3.0, rows[2][1], 0.001
      db.exec "CREATE TABLE u (id INTEGER PRIMARY KEY, x INTEGER)"
      [2, 2, 3].each { |v| db.exec "INSERT INTO u (x) VALUES (?)", v }
      rows2 = db.query_all(
        "SELECT x, SUM(x) OVER (ORDER BY x) AS s FROM u ORDER BY x",
        as: {Int32, Int64}
      )
      assert_equal [{2, 4_i64}, {2, 4_i64}, {3, 7_i64}], rows2
    end
  end

  def test_groups_frame
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, x INTEGER)"
      [1, 2, 2, 4, 4, 4].each { |v| db.exec "INSERT INTO t (x) VALUES (?)", v }
      rows = db.query_all(
        "SELECT x, SUM(x) OVER (ORDER BY x GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW) AS s FROM t ORDER BY x",
        as: {Int32, Int64}
      )
      assert_equal [{1, 1_i64}, {2, 5_i64}, {2, 5_i64}, {4, 16_i64}, {4, 16_i64}, {4, 16_i64}], rows
    end
  end

  def test_per_partition_frame_and_float_sum_type
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g TEXT, x REAL)"
      [{"a", 1.5}, {"a", 2.5}, {"b", 10.0}].each { |g, v| db.exec "INSERT INTO t (g, x) VALUES (?, ?)", g, v }
      rows = db.query_all(
        "SELECT g, x, SUM(x) OVER (PARTITION BY g ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS s FROM t ORDER BY g, x",
        as: {String, Float64, Float64}
      )
      assert_equal "a", rows[0][0]
      assert_in_delta 4.0, rows[1][2], 0.001
      assert_in_delta 10.0, rows[2][2], 0.001
    end
  end
end
