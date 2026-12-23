require "./spec_helper"

class DuplicationRefactorTest < TPDBTest
  def test_all_join_syntaxes_parse_and_run
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY, x INTEGER)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY, y INTEGER)"
      db.exec "INSERT INTO a VALUES (1, 10)"
      db.exec "INSERT INTO b VALUES (1, 20)"
      db.exec "INSERT INTO b VALUES (2, 30)"
      assert_equal 1_i64, db.query_one("SELECT COUNT(*) FROM a JOIN b ON a.id = b.id", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT COUNT(*) FROM a INNER JOIN b ON a.id = b.id", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT COUNT(*) FROM a LEFT OUTER JOIN b ON a.id = b.id", as: Int64)
      assert_equal 2_i64, db.query_one("SELECT COUNT(*) FROM a CROSS JOIN b", as: Int64)
    end
  end

  def test_update_from_and_delete_using_multiple_joins
    with_mem_db do |db|
      db.exec "CREATE TABLE a (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "CREATE TABLE b (id INTEGER PRIMARY KEY)"
      db.exec "CREATE TABLE c (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO a VALUES (1, 0), (2, 0)"
      db.exec "INSERT INTO b VALUES (1)"
      db.exec "INSERT INTO c VALUES (1)"
      db.exec "UPDATE a SET v = 9 FROM b JOIN c ON b.id = c.id WHERE a.id = b.id"
      assert_equal 9_i64, db.query_one("SELECT v FROM a WHERE id = 1", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT v FROM a WHERE id = 2", as: Int64)
      db.exec "DELETE FROM a USING b JOIN c ON b.id = c.id WHERE a.id = b.id"
      assert_equal 1_i64, db.query_one("SELECT COUNT(*) FROM a", as: Int64)
    end
  end

  def test_cast_keyword_and_ident_paths_agree
    with_mem_db do |db|
      assert_equal "42", db.query_one("SELECT CAST(42 AS TEXT)", as: String)
      assert_equal 7_i64, db.query_one("SELECT CAST('7' AS INTEGER)", as: Int64)
    end
  end

  def test_grouped_exprs_delegate_without_changing_semantics
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, g TEXT, v INTEGER)"
      db.exec "INSERT INTO t (g, v) VALUES ('a', 1), ('a', 2), ('a', NULL), ('b', 10)"
      rows = db.query_all "SELECT g, SUM(v) + 1, COUNT(*) - 1 FROM t GROUP BY g, v ORDER BY g, v", as: {String, Int64?, Int64}
      assert_nil rows[0][1]
      assert_equal 0_i64, rows[0][2]
      rows = db.query_all "SELECT g FROM t GROUP BY g HAVING COUNT(*) > 1 AND SUM(v) IS NOT NULL ORDER BY g", as: String
      assert_equal ["a"], rows
      assert_equal 4_i64, db.query_one("SELECT COUNT(*) FROM t WHERE (SELECT COUNT(*) FROM t GROUP BY g HAVING g = 'a') = 3", as: Int64)
    end
  end

  def test_select_postprocessing_consistent_across_paths
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO t (v) VALUES (3), (1), (1), (2)"
      assert_equal [1_i64, 2_i64], db.query_all("SELECT DISTINCT v FROM t ORDER BY v LIMIT 2", as: Int64)
      assert_equal [1_i64, 1_i64], db.query_all("SELECT v FROM (SELECT v FROM t) AS s ORDER BY v LIMIT 2", as: Int64)
      db.exec "CREATE TABLE u (id INTEGER PRIMARY KEY, w INTEGER)"
      db.exec "INSERT INTO u VALUES (1, 5)"
      assert_equal [3_i64, 2_i64], db.query_all("SELECT v FROM t JOIN u ON u.id = 1 ORDER BY v DESC LIMIT 2", as: Int64)
    end
  end
end
