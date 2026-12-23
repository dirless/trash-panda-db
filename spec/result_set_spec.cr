require "./spec_helper"

class TrashPandaDBResultSetTest < TPDBTest
  def test_reads_integer_data_types
    with_db do |db|
      db.exec "CREATE TABLE test_table (test_int integer)"
      db.exec "INSERT INTO test_table (test_int) values (?)", 42
      db.query("SELECT test_int FROM test_table") do |rs|
        rs.each do
          assert_equal 42, rs.read
        end
      end
    end
  end

  def test_reads_string_data_types
    with_db do |db|
      db.exec "CREATE TABLE test_table (test_text text)"
      db.exec "INSERT INTO test_table (test_text) values (?), (?)", "abc", "123"
      db.query("SELECT test_text FROM test_table") do |rs|
        rs.each do
          assert_match /abc|123/, rs.read
        end
      end
    end
  end

  def test_reads_time_data_types
    with_db do |db|
      db.exec "CREATE TABLE test_table (test_date datetime)"
      timestamp = Time.utc
      db.exec "INSERT INTO test_table (test_date) values (current_timestamp)"
      db.query("SELECT test_date FROM test_table") do |rs|
        rs.each do
          assert (rs.read(Time) - timestamp).abs <= 1.second
        end
      end
    end
  end

  def test_nullable_numeric_reads_reject_type_mismatches
    with_db do |db|
      db.exec "CREATE TABLE vals (v TEXT)"
      db.exec "INSERT INTO vals VALUES ('not-an-int')"
      db.query("SELECT v FROM vals") do |rs|
        assert rs.move_next
        assert_raises(DB::ColumnTypeMismatchError) { rs.read(Int64?) }
      end
      db.query("SELECT v FROM vals") do |rs|
        assert rs.move_next
        assert_raises(DB::ColumnTypeMismatchError) { rs.read(Float64?) }
      end
      db.exec "INSERT INTO vals VALUES (NULL)"
      db.query("SELECT v FROM vals WHERE v IS NULL") do |rs|
        assert rs.move_next
        assert_nil rs.read(Int64?)
      end
    end
  end

  def test_reads_time_stored_in_text_fields_too
    with_db do |db|
      db.exec "CREATE TABLE test_table (test_date text)"
      timestamp = Time.utc
      db.exec "INSERT INTO test_table (test_date) values (?)", timestamp.to_s TrashPandaDB::DATE_FORMAT_SUBSECOND
      db.exec "INSERT INTO test_table (test_date) values (?)", timestamp.to_s TrashPandaDB::DATE_FORMAT_SECOND
      db.exec "INSERT INTO test_table (test_date) values (current_timestamp)"
      db.query("SELECT test_date FROM test_table") do |rs|
        rs.each do
          assert (rs.read(Time) - timestamp).abs <= 1.second
        end
      end
    end
  end
end


class TrashPandaDBResultSetBoolAndTimeTest < TPDBTest
  def test_read_bool_accepts_sql_bool_and_integer_values
    with_mem_db do |db|
      db.exec "CREATE TABLE flags (id INTEGER PRIMARY KEY, v INTEGER)"
      db.exec "INSERT INTO flags VALUES (1, 1)"
      db.exec "INSERT INTO flags VALUES (2, 0)"
      db.exec "INSERT INTO flags VALUES (3, NULL)"
      vals = [] of Bool
      db.query("SELECT v FROM flags WHERE id <= 2 ORDER BY id") do |rs|
        rs.each { vals << rs.read(Bool) }
      end
      assert_equal [true, false], vals

      db.query("SELECT 1 IN (1)") do |rs|
        assert rs.move_next
        assert_equal true, rs.read(Bool)
      end
      db.query("SELECT 1 IN (2)") do |rs|
        assert rs.move_next
        assert_equal false, rs.read(Bool)
      end

      db.query("SELECT v FROM flags WHERE id = 3") do |rs|
        assert rs.move_next
        assert_nil rs.read(Bool?)
      end
    end
  end

  def test_read_bool_raises_on_incompatible_type
    with_mem_db do |db|
      db.exec "CREATE TABLE txt (v TEXT)"
      db.exec "INSERT INTO txt VALUES ('nope')"
      db.query("SELECT v FROM txt") do |rs|
        assert rs.move_next
        assert_raises(DB::ColumnTypeMismatchError) { rs.read(Bool) }
      end
    end
  end

  def test_parse_time_accepts_rfc3339_with_subseconds_and_numeric_offset
    with_mem_db do |db|
      db.query("SELECT '2024-01-02T03:04:05.123+02:00'") do |rs|
        assert rs.move_next
        t = rs.read(Time)
        assert_equal 2024, t.year
        assert_equal 7200, t.offset
      end
    end
  end

  def test_parse_time_accepts_space_separated_second_offset
    with_mem_db do |db|
      ["2024-01-02 03:04:05 +02:00", "2024-01-02 03:04:05+02:00",
       "2024-01-02 03:04:05.123+02:00", "2024-01-02 03:04:05 -05:00"].each do |text|
        db.query("SELECT ?", text) do |rs|
          assert rs.move_next
          t = rs.read(Time)
          assert_equal 2024, t.year
        end
      end
    end
  end

  def test_read_out_of_bounds_row_returns_nil_instead_of_raising
    with_mem_db do |db|
      db.query("SELECT 1") do |rs|
        assert_nil rs.read
        assert rs.move_next
        assert_equal 1_i64, rs.read(Int64)
        refute rs.move_next
        assert_nil rs.read
      end
    end
  end
end
