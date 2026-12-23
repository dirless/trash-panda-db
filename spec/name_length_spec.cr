require "./spec_helper"

class NameLengthValidationTest < TPDBTest
  private def long_name(length : Int32) : String
    "a" * length
  end

  def test_table_name_exactly_255_bytes_is_valid
    with_mem_db do |db|
      name = long_name(255)
      db.exec "CREATE TABLE #{name} (id INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO #{name} (id) VALUES (1)"
      assert_equal 1, db.query_one "SELECT id FROM #{name}", as: Int32
    end
  end

  def test_table_name_256_bytes_is_rejected
    with_mem_db do |db|
      name = long_name(256)
      assert_raises_matching DB::Error, /table name too long \(256 bytes, maximum is 255 bytes\)/ do
        db.exec "CREATE TABLE #{name} (id INTEGER PRIMARY KEY)"
      end
    end
  end

  def test_column_name_boundaries
    with_mem_db do |db|
      ok = long_name(255)
      db.exec "CREATE TABLE t_ok (#{ok} INTEGER PRIMARY KEY)"
      db.exec "INSERT INTO t_ok (#{ok}) VALUES (1)"
      assert_equal 1, db.query_one "SELECT #{ok} FROM t_ok", as: Int32

      bad = long_name(256)
      assert_raises_matching DB::Error, /column name too long \(256 bytes/ do
        db.exec "CREATE TABLE t_bad (#{bad} INTEGER PRIMARY KEY)"
      end
    end
  end

  def test_multibyte_name_is_measured_in_bytes_not_characters
    with_mem_db do |db|
      # 128 copies of a 2-byte character are 256 bytes but only 128 chars.
      name = "é" * 128
      assert_equal 256, name.bytesize
      assert_raises_matching DB::Error, /table name too long \(256 bytes/ do
        db.exec "CREATE TABLE \"#{name}\" (id INTEGER PRIMARY KEY)"
      end
      ok = "é" * 127
      db.exec "CREATE TABLE \"#{ok}\" (id INTEGER PRIMARY KEY)"
    end
  end

  def test_index_name_boundaries
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      ok = long_name(255)
      db.exec "CREATE INDEX #{ok} ON t (v)"
      bad = long_name(256)
      assert_raises_matching DB::Error, /index name too long \(256 bytes/ do
        db.exec "CREATE INDEX #{bad} ON t (v)"
      end
    end
  end

  def test_column_type_over_255_bytes_is_rejected
    with_mem_db do |db|
      type = long_name(256).upcase
      assert_raises_matching DB::Error, /column type too long \(256 bytes/ do
        db.exec "CREATE TABLE t (v #{type})"
      end
    end
  end

  def test_implicit_unique_index_name_over_255_bytes_is_rejected
    with_mem_db do |db|
      tbl = long_name(250)
      # _uq_ (4) + 250 + _ + 1-char column = 256 bytes.
      assert_raises_matching DB::Error, /index name too long \(256 bytes/ do
        db.exec "CREATE TABLE #{tbl} (v TEXT UNIQUE)"
      end
    end
  end

  def test_references_names_over_255_bytes_are_rejected
    with_mem_db do |db|
      ref_tbl = long_name(256)
      assert_raises_matching DB::Error, /referenced table name too long/ do
        db.exec "CREATE TABLE t (v INTEGER REFERENCES #{ref_tbl} (id))"
      end
      ref_col = long_name(256)
      assert_raises_matching DB::Error, /referenced column name too long/ do
        db.exec "CREATE TABLE t2 (v INTEGER REFERENCES other (#{ref_col}))"
      end
    end
  end

  def test_alter_add_column_name_boundaries
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      ok = long_name(255)
      db.exec "ALTER TABLE t ADD COLUMN #{ok} TEXT"
      bad = long_name(256)
      assert_raises_matching DB::Error, /column name too long \(256 bytes/ do
        db.exec "ALTER TABLE t ADD COLUMN #{bad} TEXT"
      end
    end
  end

  def test_alter_rename_column_boundaries
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      ok = long_name(255)
      db.exec "ALTER TABLE t RENAME COLUMN v TO #{ok}"
      bad = long_name(256)
      assert_raises_matching DB::Error, /column name too long \(256 bytes/ do
        db.exec "ALTER TABLE t RENAME COLUMN id TO #{bad}"
      end
    end
  end

  def test_alter_rename_table_boundaries
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      ok = long_name(255)
      db.exec "ALTER TABLE t RENAME TO #{ok}"
      bad = long_name(256)
      assert_raises_matching DB::Error, /table name too long \(256 bytes/ do
        db.exec "ALTER TABLE #{ok} RENAME TO #{bad}"
      end
    end
  end
end
