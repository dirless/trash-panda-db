require "./spec_helper"

class ComparisonClassesTest < TPDBTest
  private def flag(sql : String) : Bool
    vals = [] of TrashPandaDB::SQL::Value
    with_mem_db do |db|
      db.query(sql) do |rs|
        rs.each { vals << rs.read(TrashPandaDB::SQL::Value) }
      end
    end
    v = vals[0]
    v.is_a?(Bool) ? v : (v.is_a?(Int64) && v == 1_i64)
  end

  def test_text_greater_than_number_by_class
    assert flag("SELECT '9' > 10")
    refute flag("SELECT '9' < 10")
    assert flag("SELECT 1 < '2'")
  end

  def test_numeric_text_equality_is_false
    refute flag("SELECT 9 = '9'")
    refute flag("SELECT 9.0 = '9'")
    assert flag("SELECT 9 != '9'")
  end

  def test_int_float_equality_unified
    assert flag("SELECT 9 = 9.0")
    assert flag("SELECT 9.0 = 9")
    refute flag("SELECT 9 = 9.5")
    assert flag("SELECT 9 < 9.5")
    assert flag("SELECT 10.0 > 9")
    refute flag("SELECT 9223372036854775807 = 9223372036854775807.0")
    assert flag("SELECT 9223372036854775807 < 9223372036854775807.0")
  end

  def test_bool_compares_as_integer
    assert flag("SELECT TRUE = 1")
    assert flag("SELECT FALSE = 0")
    assert flag("SELECT TRUE > 0")
    refute flag("SELECT TRUE = '1'")
    assert flag("SELECT TRUE < 'a'")
  end

  def test_blob_lexicographic
    assert flag("SELECT X'00' < X'FF'")
    refute flag("SELECT X'00' = X'FF'")
    assert flag("SELECT X'00FF' > X'00'")
    assert flag("SELECT X'FF' = X'FF'")
  end

  def test_blob_greater_than_text_and_numbers
    assert flag("SELECT X'00' > 'zzzz'")
    assert flag("SELECT X'00' > 999999")
    refute flag("SELECT X'00' = 'a'")
  end

  def test_order_by_mixed_classes
    with_mem_db do |db|
      db.exec "CREATE TABLE t (v BLOB)"
      db.exec "INSERT INTO t VALUES (X'FF')"
      db.exec "INSERT INTO t VALUES ('a')"
      db.exec "INSERT INTO t VALUES (10)"
      db.exec "INSERT INTO t VALUES (NULL)"
      db.exec "INSERT INTO t VALUES (2.5)"
      db.exec "INSERT INTO t VALUES ('10')"
      db.exec "INSERT INTO t VALUES (X'00')"
      db.exec "INSERT INTO t VALUES (2)"

      vals = [] of String
      db.query("SELECT v FROM t ORDER BY v ASC") do |rs|
        rs.each do
          vals << rs.read(TrashPandaDB::SQL::Value).inspect
        end
      end
      # NULL first (default ASC), then numerics 2, 2.5, 10, then TEXT
      # '10', 'a' (BINARY), then BLOBs X'00' < X'FF'.
      assert_equal 8, vals.size
      assert_equal "nil", vals[0]
      assert_equal "2", vals[1]
      assert_equal "2.5", vals[2]
      assert_equal "10", vals[3]
      assert_equal "\"10\"", vals[4]
      assert_equal "\"a\"", vals[5]
      assert(vals[6].starts_with?("Bytes[0]") || vals[6].includes?("0"), "blob order: #{vals[6]}")
      assert vals[7].includes?("255"), "blob order: #{vals[7]}"
    end
  end

  def test_min_max_across_classes
    with_mem_db do |db|
      db.exec "CREATE TABLE t (v BLOB)"
      db.exec "INSERT INTO t VALUES ('a')"
      db.exec "INSERT INTO t VALUES (5)"
      db.exec "INSERT INTO t VALUES (X'01')"
      assert_equal 5_i64, db.query_one("SELECT MIN(v) FROM t", as: Int64)
      assert_equal Bytes[1_u8], db.query_one("SELECT MAX(v) FROM t", as: Bytes)
    end
  end

  def test_null_comparisons_via_is
    assert flag("SELECT NULL IS NULL")
    refute flag("SELECT NULL IS NOT NULL")
    refute flag("SELECT 1 IS NULL")
    assert flag("SELECT 1 IS NOT NULL")
  end

  def test_case_when_numeric_text_not_equal
    with_mem_db do |db|
      assert_equal "no", db.query_one("SELECT CASE 9 WHEN '9' THEN 'yes' ELSE 'no' END", as: String)
      assert_equal "yes", db.query_one("SELECT CASE 9 WHEN 9.0 THEN 'yes' ELSE 'no' END", as: String)
    end
  end

  def test_where_column_cross_type
    with_mem_db do |db|
      db.exec "CREATE TABLE t (v BLOB)"
      db.exec "INSERT INTO t VALUES (9)"
      db.exec "INSERT INTO t VALUES ('9')"
      db.exec "INSERT INTO t VALUES (9.0)"
      n = db.query_one("SELECT COUNT(*) FROM t WHERE v = 9", as: Int64)
      assert_equal 2_i64, n
      n = db.query_one("SELECT COUNT(*) FROM t WHERE v = '9'", as: Int64)
      assert_equal 1_i64, n
    end
  end
end
