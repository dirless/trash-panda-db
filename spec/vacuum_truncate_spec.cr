require "./spec_helper"

private def vac_path
  "./test_vacuum_truncate.tpdb"
end

private def cleanup_vac
  File.delete(vac_path) rescue nil
  File.delete("#{vac_path}-wal") rescue nil
  File.delete("#{vac_path}.vacuum-tmp") rescue nil
  File.delete("#{vac_path}.vacuum-tmp-wal") rescue nil
end

class TruncatingVacuumFileBackedTest < TPDBTest
  def setup
    cleanup_vac
  end

  def teardown
    cleanup_vac
  end

  def test_shrinks_the_file_on_disk_after_deleting_most_rows
    size_before = 0_i64
    size_after = 0_i64
    big = "x" * 3000

    DB.open "trashpanda:#{vac_path}" do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      200.times { |i| db.exec "INSERT INTO t (id, v) VALUES (?, ?)", i + 1, big }
      db.exec "DELETE FROM t WHERE id <= 190"

      size_before = File.size(vac_path)
      db.exec "VACUUM"
      size_after = File.size(vac_path)

      assert_equal 10_i64, db.scalar("SELECT COUNT(*) FROM t")
      assert_equal big, db.scalar("SELECT v FROM t WHERE id = 200")
    end

    assert size_after < size_before
  end

  def test_leaves_no_leftover_tmp_files_after_a_normal_vacuum
    DB.open "trashpanda:#{vac_path}" do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "INSERT INTO t (id, v) VALUES (1, 'a')"
      db.exec "VACUUM"
    end

    refute File.exists?("#{vac_path}.vacuum-tmp")
    refute File.exists?("#{vac_path}.vacuum-tmp-wal")
  end

  def test_preserves_data_and_indexes_after_a_cold_reopen_following_vacuum
    DB.open "trashpanda:#{vac_path}" do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      db.exec "CREATE INDEX idx_v ON t(v)"
      50.times { |i| db.exec "INSERT INTO t (id, v) VALUES (?, ?)", i + 1, "val#{i + 1}" }
      db.exec "DELETE FROM t WHERE id <= 40"
      db.exec "VACUUM"
    end

    DB.open "trashpanda:#{vac_path}" do |db|
      assert_equal 10_i64, db.scalar("SELECT COUNT(*) FROM t")
      assert_equal 45_i64, db.query_one("SELECT id FROM t WHERE v = ?", "val45", as: Int64)
      rows = db.query_all "EXPLAIN SELECT * FROM t WHERE v = 'val45'", as: String
      assert rows.any? { |r| r.downcase.includes?("index") }
    end
  end

  def test_keeps_the_original_data_intact_if_a_stale_vacuum_tmp_is_left_from_a_simulated_crash
    DB.open "trashpanda:#{vac_path}" do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      30.times { |i| db.exec "INSERT INTO t (id, v) VALUES (?, ?)", i + 1, "v#{i + 1}" }
    end

    # Simulate a crash that happened mid-VACUUM, after the tmp file was
    # created but before it got renamed into place.
    File.write("#{vac_path}.vacuum-tmp", "garbage-partial-rebuild")
    File.write("#{vac_path}.vacuum-tmp-wal", "garbage-wal")

    DB.open "trashpanda:#{vac_path}" do |db|
      refute File.exists?("#{vac_path}.vacuum-tmp")
      refute File.exists?("#{vac_path}.vacuum-tmp-wal")
      assert_equal 30_i64, db.scalar("SELECT COUNT(*) FROM t")
      assert_equal "v15", db.scalar("SELECT v FROM t WHERE id = 15")
    end
  end

  def test_in_memory_vacuum_still_works_without_a_file_existing_behavior
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      10.times { |i| db.exec "INSERT INTO t (id, v) VALUES (?, ?)", i + 1, "v#{i + 1}" }
      db.exec "DELETE FROM t WHERE id <= 5"
      db.exec "VACUUM"
      assert_equal 5_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end
end

