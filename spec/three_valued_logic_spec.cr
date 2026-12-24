require "./spec_helper"

class ThreeValuedLogicTest < TPDBTest
  private def scalar_value(db, sql : String) : TrashPandaDB::SQL::Value
    db.scalar(sql)
  rescue
    v = nil.as(TrashPandaDB::SQL::Value)
    db.query(sql) { |rs| rs.each { v = rs.read(TrashPandaDB::SQL::Value) } }
    v
  end

  private def assert_null(db, sql : String)
    assert_nil scalar_value(db, sql), sql
  end

  private def assert_bool(db, sql : String, expected : Bool)
    v = scalar_value(db, sql)
    got = v.is_a?(Bool) ? v : (v.is_a?(Int64) ? v != 0 : nil)
    assert_equal expected, got, "#{sql} => #{v.inspect}"
  end

  def test_comparisons_with_null_are_null
    with_mem_db do |db|
      [
        "SELECT NULL = NULL",
        "SELECT NULL != NULL",
        "SELECT NULL <> NULL",
        "SELECT NULL = 1",
        "SELECT 1 = NULL",
        "SELECT NULL != 1",
        "SELECT 1 != NULL",
        "SELECT NULL < 1",
        "SELECT NULL <= 1",
        "SELECT NULL > 1",
        "SELECT NULL >= 1",
        "SELECT 1 < NULL",
        "SELECT 1 <= NULL",
        "SELECT 1 > NULL",
        "SELECT 1 >= NULL",
        "SELECT NULL < NULL",
        "SELECT NULL >= NULL",
        "SELECT 'a' = NULL",
        "SELECT NULL = 'a'",
        "SELECT NULL < 'a'",
      ].each { |sql| assert_null db, sql }
    end
  end

  def test_comparisons_without_null_unchanged
    with_mem_db do |db|
      assert_bool db, "SELECT 1 = 1", true
      assert_bool db, "SELECT 1 = 2", false
      assert_bool db, "SELECT 1 != 2", true
      assert_bool db, "SELECT 1 < 2", true
      assert_bool db, "SELECT 2 <= 1", false
      assert_bool db, "SELECT 'a' = 'a'", true
    end
  end

  def test_is_null_is_only_null_comparison_returning_bool
    with_mem_db do |db|
      assert_bool db, "SELECT NULL IS NULL", true
      assert_bool db, "SELECT NULL IS NOT NULL", false
      assert_bool db, "SELECT 1 IS NULL", false
      assert_bool db, "SELECT 1 IS NOT NULL", true
    end
  end

  def test_in_with_null
    with_mem_db do |db|
      assert_null db, "SELECT NULL IN (1, 2)"
      assert_null db, "SELECT NULL NOT IN (1, 2)"
      assert_null db, "SELECT 5 IN (1, NULL)"
      assert_null db, "SELECT 5 NOT IN (1, NULL)"
      assert_null db, "SELECT NULL IN (NULL)"
      assert_null db, "SELECT 5 IN (NULL, 1)"
      assert_bool db, "SELECT 1 IN (1, NULL)", true
      assert_bool db, "SELECT 1 NOT IN (1, NULL)", false
      assert_bool db, "SELECT 1 IN (1, 2)", true
      assert_bool db, "SELECT 5 IN (1, 2)", false
      assert_bool db, "SELECT 5 NOT IN (1, 2)", true
      assert_bool db, "SELECT 1 NOT IN (2, 3)", true
    end
  end

  def test_in_subquery_with_null
    with_mem_db do |db|
      db.exec "CREATE TABLE t (v INTEGER)"
      db.exec "INSERT INTO t VALUES (1)"
      db.exec "INSERT INTO t VALUES (NULL)"
      assert_null db, "SELECT 5 IN (SELECT v FROM t)"
      assert_null db, "SELECT 5 NOT IN (SELECT v FROM t)"
      assert_null db, "SELECT NULL IN (SELECT v FROM t)"
      assert_bool db, "SELECT 1 IN (SELECT v FROM t)", true
      assert_bool db, "SELECT 1 NOT IN (SELECT v FROM t)", false
    end
  end

  def test_in_on_column_with_null
    with_mem_db do |db|
      db.exec "CREATE TABLE t (v INTEGER)"
      db.exec "INSERT INTO t VALUES (NULL)"
      db.exec "INSERT INTO t VALUES (5)"
      rows = [] of TrashPandaDB::SQL::Value
      db.query("SELECT v IN (1, 2), v NOT IN (1, 2) FROM t") do |rs|
        rs.each { rows << rs.read(TrashPandaDB::SQL::Value); rows << rs.read(TrashPandaDB::SQL::Value) }
      end
      assert_nil rows[0]
      assert_nil rows[1]
      assert_equal false, rows[2].is_a?(Bool) ? rows[2] : false
      assert_equal true, rows[3].is_a?(Bool) ? rows[3] : false
    end
  end

  def test_between_with_null
    with_mem_db do |db|
      assert_null db, "SELECT NULL BETWEEN 1 AND 5"
      assert_null db, "SELECT NULL NOT BETWEEN 1 AND 5"
      assert_null db, "SELECT 3 BETWEEN NULL AND 5"
      assert_null db, "SELECT 3 BETWEEN 1 AND NULL"
      assert_null db, "SELECT 3 NOT BETWEEN NULL AND 5"
      assert_null db, "SELECT 3 NOT BETWEEN 1 AND NULL"
      assert_null db, "SELECT 10 BETWEEN 1 AND NULL"
      assert_null db, "SELECT 10 NOT BETWEEN 1 AND NULL"
      assert_bool db, "SELECT 0 BETWEEN 1 AND NULL", false
      assert_bool db, "SELECT 0 NOT BETWEEN 1 AND NULL", true
      assert_bool db, "SELECT 3 BETWEEN 1 AND 5", true
      assert_bool db, "SELECT 3 NOT BETWEEN 1 AND 5", false
      assert_bool db, "SELECT 0 BETWEEN 1 AND 5", false
      assert_bool db, "SELECT 0 NOT BETWEEN 1 AND 5", true
      assert_bool db, "SELECT 10 NOT BETWEEN 1 AND 5", true
    end
  end

  def test_and_or_truth_tables_with_null
    with_mem_db do |db|
      # AND: false dominates, then NULL, then true.
      assert_equal 0_i64, db.query_one("SELECT 0 AND NULL", as: Int64?)
      assert_equal 0_i64, db.query_one("SELECT NULL AND 0", as: Int64?)
      assert_equal 0_i64, db.query_one("SELECT 0 AND 0", as: Int64?)
      assert_equal 1_i64, db.query_one("SELECT 1 AND 1", as: Int64?)
      assert_nil db.query_one("SELECT 1 AND NULL", as: Int64?)
      assert_nil db.query_one("SELECT NULL AND 1", as: Int64?)
      assert_nil db.query_one("SELECT NULL AND NULL", as: Int64?)
      # OR: true dominates, then NULL, then false.
      assert_equal 1_i64, db.query_one("SELECT 1 OR NULL", as: Int64?)
      assert_equal 1_i64, db.query_one("SELECT NULL OR 1", as: Int64?)
      assert_equal 1_i64, db.query_one("SELECT 1 OR 0", as: Int64?)
      assert_equal 0_i64, db.query_one("SELECT 0 OR 0", as: Int64?)
      assert_nil db.query_one("SELECT 0 OR NULL", as: Int64?)
      assert_nil db.query_one("SELECT NULL OR 0", as: Int64?)
      assert_nil db.query_one("SELECT NULL OR NULL", as: Int64?)
      # Comparisons feeding AND/OR (BETWEEN is AND of comparisons).
      assert_equal 0_i64, db.query_one("SELECT NULL = 1 AND 0", as: Int64?)
      assert_equal 1_i64, db.query_one("SELECT NULL = 1 OR 1", as: Int64?)
      assert_nil db.query_one("SELECT NULL = 1 AND 1", as: Int64?)
      assert_nil db.query_one("SELECT NULL = 1 OR 0", as: Int64?)
    end
  end

  def test_not_with_null
    with_mem_db do |db|
      assert_null db, "SELECT NOT NULL"
      assert_null db, "SELECT NOT (NULL = 1)"
      assert_bool db, "SELECT NOT 1", false
      assert_bool db, "SELECT NOT 0", true
      assert_bool db, "SELECT NOT (1 = 1)", false
    end
  end

  def test_like_glog_regexp_with_null_still_null
    with_mem_db do |db|
      assert_null db, "SELECT NULL LIKE 'a%'"
      assert_null db, "SELECT 'a' LIKE NULL"
      assert_null db, "SELECT NULL NOT LIKE 'a%'"
      assert_null db, "SELECT NULL GLOB '*'"
      assert_null db, "SELECT NULL REGEXP 'a'"
    end
  end

  def test_case_when_null_condition_falls_through
    with_mem_db do |db|
      assert_equal "else", db.query_one("SELECT CASE WHEN NULL THEN 'x' ELSE 'else' END", as: String)
      assert_equal "else", db.query_one("SELECT CASE WHEN NULL = 1 THEN 'x' ELSE 'else' END", as: String)
      assert_equal "else", db.query_one("SELECT CASE WHEN NULL IN (1, 2) THEN 'x' ELSE 'else' END", as: String)
      assert_equal "else", db.query_one("SELECT CASE WHEN NULL BETWEEN 1 AND 5 THEN 'x' ELSE 'else' END", as: String)
      assert_equal "else", db.query_one("SELECT CASE NULL WHEN NULL THEN 'null' ELSE 'else' END", as: String)
      assert_nil db.scalar("SELECT CASE WHEN NULL THEN 'x' END")
      assert_equal "x", db.query_one("SELECT CASE WHEN 1 = 1 THEN 'x' ELSE 'else' END", as: String)
    end
  end

  def test_where_unknown_drops_row
    with_mem_db do |db|
      db.exec "CREATE TABLE t (v INTEGER)"
      db.exec "INSERT INTO t VALUES (NULL)"
      db.exec "INSERT INTO t VALUES (1)"
      db.exec "INSERT INTO t VALUES (5)"
      assert_equal [1_i64], db.query_all("SELECT v FROM t WHERE v = 1", as: Int64)
      assert_equal [5_i64], db.query_all("SELECT v FROM t WHERE v != 1", as: Int64)
      assert_equal [1_i64, 5_i64], db.query_all("SELECT v FROM t WHERE v IS NOT NULL", as: Int64)
      # NOT IN (1,NULL) is never true (5 -> NULL, NULL -> NULL, 1 -> false).
      assert_equal [] of Int64, db.query_all("SELECT v FROM t WHERE v NOT IN (1, NULL)", as: Int64)
      assert_equal [1_i64], db.query_all("SELECT v FROM t WHERE v IN (1, NULL)", as: Int64)
      assert_equal [1_i64, 5_i64], db.query_all("SELECT v FROM t WHERE v BETWEEN 0 AND 10", as: Int64)
      assert_equal [] of Int64, db.query_all("SELECT v FROM t WHERE v NOT BETWEEN 0 AND 10", as: Int64)
      assert_equal [] of Int64, db.query_all("SELECT v FROM t WHERE NULL = NULL", as: Int64)
      assert_equal [] of Int64, db.query_all("SELECT v FROM t WHERE v = NULL", as: Int64)
      # UPDATE/DELETE with unknown condition must not touch NULL row via negated predicates.
      db.exec "UPDATE t SET v = 99 WHERE v != 1"
      vals = db.query_all("SELECT v FROM t", as: Int64?)
      assert_equal [nil, 1_i64, 99_i64], vals
      db.exec "DELETE FROM t WHERE v NOT IN (1, 99)"
      assert_equal 3_i64, db.query_one("SELECT COUNT(*) FROM t", as: Int64)
      db.exec "DELETE FROM t WHERE v = 99"
      assert_equal [nil, 1_i64], db.query_all("SELECT v FROM t", as: Int64?)
    end
  end

  def test_having_unknown_drops_group
    with_mem_db do |db|
      db.exec "CREATE TABLE t (g TEXT, v INTEGER)"
      db.exec "INSERT INTO t VALUES ('a', 1)"
      db.exec "INSERT INTO t VALUES ('a', NULL)"
      db.exec "INSERT INTO t VALUES ('b', 5)"
      # MAX ignores NULL -> a:1, b:5
      assert_equal ["b"], db.query_all("SELECT g FROM t GROUP BY g HAVING MAX(v) != 1", as: String)
      # HAVING with IN containing NULL
      assert_equal [] of String, db.query_all("SELECT g FROM t GROUP BY g HAVING MAX(v) NOT IN (1, NULL)", as: String)
      assert_equal ["a", "b"], db.query_all("SELECT g FROM t GROUP BY g HAVING MAX(v) IN (1, 5, NULL)", as: String).sort
      assert_equal [] of String, db.query_all("SELECT g FROM t GROUP BY g HAVING NULL = NULL", as: String)
      assert_equal ["a", "b"], db.query_all("SELECT g FROM t GROUP BY g HAVING MAX(v) BETWEEN 0 AND 10", as: String).sort
      assert_equal [] of String, db.query_all("SELECT g FROM t GROUP BY g HAVING MAX(v) NOT BETWEEN 0 AND 10", as: String)
    end
  end

  def test_check_constraint_null_passes_false_fails
    with_mem_db do |db|
      db.exec "CREATE TABLE t (v INTEGER CHECK (v > 0))"
      db.exec "INSERT INTO t VALUES (NULL)"
      db.exec "INSERT INTO t VALUES (1)"
      assert_raises(DB::Error) { db.exec "INSERT INTO t VALUES (0)" }
      assert_raises(DB::Error) { db.exec "INSERT INTO t VALUES (-1)" }
      assert_equal 2_i64, db.query_one("SELECT COUNT(*) FROM t", as: Int64)
    end
  end

  def test_join_on_unknown_does_not_match
    with_mem_db do |db|
      db.exec "CREATE TABLE a (v INTEGER)"
      db.exec "CREATE TABLE b (v INTEGER)"
      db.exec "INSERT INTO a VALUES (NULL)"
      db.exec "INSERT INTO a VALUES (1)"
      db.exec "INSERT INTO b VALUES (NULL)"
      db.exec "INSERT INTO b VALUES (1)"
      assert_equal 1_i64, db.query_one("SELECT COUNT(*) FROM a JOIN b ON a.v = b.v", as: Int64)
      # NOT IN join predicate never true when NULL present.
      assert_equal 0_i64, db.query_one("SELECT COUNT(*) FROM a JOIN b ON a.v NOT IN (1, NULL)", as: Int64)
    end
  end

  def test_nullif_and_coalesce_unaffected
    with_mem_db do |db|
      assert_nil db.scalar("SELECT NULLIF(NULL, NULL)")
      assert_equal 1_i64, db.query_one("SELECT NULLIF(1, NULL)", as: Int64)
      assert_nil db.scalar("SELECT NULLIF(NULL, 1)")
      assert_equal 7_i64, db.query_one("SELECT COALESCE(NULL, 7)", as: Int64)
    end
  end
end

# Q-05: large constant IN lists use a hash set (still three-valued-logic
# correct); small/non-constant lists keep the linear path.
class LargeConstantInListTest < TPDBTest
  def test_large_constant_in_list_hash_path
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      50.times { |i| db.exec "INSERT INTO t VALUES (#{i + 1}, #{i})" }
      list = (0...100).map { |i| (i * 2).to_s }.join(",")
      assert_equal (0...25).map { |i| (i * 2).to_i64 }, db.query_all("SELECT v FROM t WHERE v IN (#{list}) AND v < 50 ORDER BY v", as: Int64)
      assert_equal 25, db.query_all("SELECT v FROM t WHERE v NOT IN (#{list})", as: Int64).size
      assert_equal true, db.scalar("SELECT 42 IN (1, NULL, #{list})")
      assert_nil db.scalar("SELECT 500 IN (1, NULL, #{list})")
      assert_equal false, db.scalar("SELECT 500 IN (#{list})")
    end
  end

  def test_large_constant_in_list_text_members
    with_mem_db do |db|
      db.exec "CREATE TABLE s (x TEXT)"
      db.exec "INSERT INTO s VALUES ('t3')"
      db.exec "INSERT INTO s VALUES ('nope')"
      texts = (0...20).map { |i| "'t#{i}'" }.join(",")
      assert_equal ["t3"], db.query_all("SELECT x FROM s WHERE x IN (#{texts})", as: String)
    end
  end
end

# Q-05 (cache): the constant-IN hash set is cached on the InExpr node
# (built once, at first evaluation) rather than rebuilt per row.
class LargeConstantInListCacheTest < TPDBTest
  def test_in_expr_const_set_defaults_empty
    list = (0...20).map { |i| i.to_s }.join(",")
    expr = TrashPandaDB::SQL::Parser.new(
      TrashPandaDB::SQL::Lexer.new("1 IN (#{list})").tokenize).parse_expr_public
    assert expr.is_a?(TrashPandaDB::SQL::AST::InExpr)
    in_expr = expr.as(TrashPandaDB::SQL::AST::InExpr)
    assert_nil in_expr.const_set
    assert_equal false, in_expr.const_set_has_null
  end

  def test_cached_set_stays_correct_across_rows
    list = (0...100).map { |i| (i * 3).to_s }.join(",")
    with_mem_db do |db|
      db.exec "CREATE TABLE t (v INTEGER)"
      db.exec "INSERT INTO t VALUES (0)"
      db.exec "INSERT INTO t VALUES (3)"
      db.exec "INSERT INTO t VALUES (297)"
      db.exec "INSERT INTO t VALUES (298)"
      # Repeated scans reuse the cached set; results must not drift.
      3.times do
        assert_equal [0_i64, 3_i64, 297_i64],
          db.query_all("SELECT v FROM t WHERE v IN (#{list}) ORDER BY v", as: Int64)
      end
      assert_equal 1, db.query_all("SELECT v FROM t WHERE v NOT IN (#{list})", as: Int64).size
    end
  end
end
