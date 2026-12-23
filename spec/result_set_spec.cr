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

