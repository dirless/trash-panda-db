require "./spec_helper"

# SQLite boolean contexts (WHERE, HAVING, AND/OR) cast operands to numeric:
# TEXT/BLOB go through the leading-numeric-prefix cast, so '0', 'abc' and
# X'00' are false while '12abc' is true. Issue #77.
class SqlTruthyCastTest < TPDBTest
  # [label, WHERE condition, expected truthiness]
  TRUTHY_CASES = [
    {"text '0'", "'0'", false},
    {"text '0.0'", "'0.0'", false},
    {"text 'abc'", "'abc'", false},
    {"text 'x'", "'x'", false},
    {"text '1'", "'1'", true},
    {"text '12abc'", "'12abc'", true},
    {"text ' 1 '", "' 1 '", true},
    {"text ''", "''", false},
    {"text '  '", "'  '", false},
    {"text '0e1'", "'0e1'", false},
    {"text '.5'", "'.5'", true},
    {"text '-1'", "'-1'", true},
    {"text '-0'", "'-0'", false},
    {"integer 0", "0", false},
    {"integer 1", "1", true},
    {"integer -1", "-1", true},
    {"real 0.0", "0.0", false},
    {"real -0.0", "-0.0", false},
    {"real 2.5", "2.5", true},
    {"NULL", "NULL", false},
    {"blob X'00'", "X'00'", false},
    {"blob X''", "X''", false},
    {"blob X'31' ('1')", "X'31'", true},
    {"blob X'30' ('0')", "X'30'", false},
  ]

  def test_where_literal_condition_numeric_cast
    with_mem_db do |db|
      db.exec "CREATE TABLE t (n INTEGER)"
      db.exec "INSERT INTO t VALUES (1)"
      db.exec "INSERT INTO t VALUES (2)"
      TRUTHY_CASES.each do |label, cond, expected|
        got = db.query_all("SELECT n FROM t WHERE #{cond}", as: Int64)
        assert_equal(expected ? [1_i64, 2_i64] : [] of Int64, got, "WHERE #{label} (#{cond})")
      end
    end
  end

  def test_where_text_column_numeric_cast
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      ["0", "0.0", "abc", "1", "12abc", "", " 1 "].each do |s|
        db.exec "INSERT INTO t (s) VALUES (?)", s
      end
      got = db.query_all("SELECT s FROM t WHERE s", as: String)
      assert_equal ["1", "12abc", " 1 "], got
      assert_equal 3_i64, db.query_one("SELECT COUNT(*) FROM t WHERE s", as: Int64)
      # Non-numeric strings no longer pass a bare-column WHERE.
      db.exec "UPDATE t SET s = 'x' WHERE s = 'abc'"
      assert_equal ["1", "12abc", " 1 "],
        db.query_all("SELECT s FROM t WHERE s", as: String)
      db.exec "DELETE FROM t WHERE s"
      assert_equal ["", "0", "0.0", "x"], db.query_all("SELECT s FROM t", as: String).sort
    end
  end

  def test_having_numeric_cast
    with_mem_db do |db|
      db.exec "CREATE TABLE t (g TEXT, v INTEGER)"
      db.exec "INSERT INTO t VALUES ('yes', 1)"
      db.exec "INSERT INTO t VALUES ('0', 2)"
      got = db.query_all("SELECT g FROM t GROUP BY g HAVING '12abc'", as: String)
      assert_equal ["0", "yes"], got.sort
      got = db.query_all("SELECT g FROM t GROUP BY g HAVING 'abc'", as: String)
      assert_empty got
      got = db.query_all("SELECT g FROM t GROUP BY g HAVING g", as: String)
      assert_empty got
    end
  end

  def test_join_on_and_update_delete_where_numeric_cast
    with_mem_db do |db|
      db.exec "CREATE TABLE a (n INTEGER)"
      db.exec "CREATE TABLE b (s TEXT)"
      db.exec "INSERT INTO a VALUES (1)"
      db.exec "INSERT INTO b VALUES ('x')"
      db.exec "INSERT INTO b VALUES ('2')"
      got = db.query_all("SELECT b.s FROM a JOIN b ON b.s", as: String)
      assert_equal ["2"], got
      db.exec "DELETE FROM b WHERE s"
      assert_equal ["x"], db.query_all("SELECT s FROM b", as: String)
    end
  end

  # SQLite AND/OR return 1/0/NULL (three-valued logic), numeric-casting
  # text/blob operands. NULL AND 1 is NULL, NULL AND 0 is 0.
  AND_OR_CASES = [
    {"'0' AND 1", "SELECT '0' AND 1", 0_i64},
    {"'abc' AND 1", "SELECT 'abc' AND 1", 0_i64},
    {"1 AND '0'", "SELECT 1 AND '0'", 0_i64},
    {"'1' AND '2'", "SELECT '1' AND '2'", 1_i64},
    {"'12abc' AND 1", "SELECT '12abc' AND 1", 1_i64},
    {"'' AND 1", "SELECT '' AND 1", 0_i64},
    {"X'00' AND 1", "SELECT X'00' AND 1", 0_i64},
    {"X'31' AND 1", "SELECT X'31' AND 1", 1_i64},
    {"'x' OR 0", "SELECT 'x' OR 0", 0_i64},
    {"0 OR 'x'", "SELECT 0 OR 'x'", 0_i64},
    {"'0' OR '1'", "SELECT '0' OR '1'", 1_i64},
    {"NULL AND 0", "SELECT NULL AND 0", 0_i64},
    {"0 AND NULL", "SELECT 0 AND NULL", 0_i64},
    {"NULL OR 1", "SELECT NULL OR 1", 1_i64},
    {"1 OR NULL", "SELECT 1 OR NULL", 1_i64},
    {"NULL OR 0", "SELECT NULL OR 0", nil},
    {"NULL AND 1", "SELECT NULL AND 1", nil},
    {"1 AND NULL", "SELECT 1 AND NULL", nil},
    {"NULL OR NULL", "SELECT NULL OR NULL", nil},
  ]

  def test_and_or_numeric_cast_and_three_valued_logic
    with_mem_db do |db|
      AND_OR_CASES.each do |label, sql, expected|
        got = db.query_one(sql, as: Int64?)
        if expected.nil?
          assert_nil got, label
        else
          assert_equal expected, got, label
        end
      end
    end
  end

  def test_and_or_in_where_with_text_operands
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT, n INTEGER)"
      db.exec "INSERT INTO t VALUES ('abc', 1)"
      db.exec "INSERT INTO t VALUES ('1', 2)"
      db.exec "INSERT INTO t VALUES ('0', 3)"
      assert_equal [2_i64], db.query_all("SELECT n FROM t WHERE s AND n > 0", as: Int64)
      assert_equal [2_i64, 3_i64],
        db.query_all("SELECT n FROM t WHERE s OR n = 3", as: Int64)
      # Standard three-valued logic in WHERE: NULL AND 1 / NULL OR 0 drop the row.
      db.exec "CREATE TABLE u (v INTEGER)"
      db.exec "INSERT INTO u VALUES (NULL)"
      db.exec "INSERT INTO u VALUES (1)"
      assert_equal [1_i64], db.query_all("SELECT v FROM u WHERE v AND 1", as: Int64)
      assert_equal [1_i64], db.query_all("SELECT v FROM u WHERE v OR 0", as: Int64)
    end
  end
end
