require "./spec_helper"

# Tests that validate the exact SQL patterns emitted by Granite ORM's SQLite adapter.
# Granite uses double-quoted identifiers, `?` placeholders, LAST_INSERT_ROWID(),
# and VARCHAR for timestamp columns.
#
# Reference: amberframework/granite src/adapter/sqlite.cr and src/adapter/base.cr

class GraniteOrmCompatibilitySchemaCreationTest < TPDBTest
  def test_handles_granite
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "users" (
          "id"         INTEGER NOT NULL,
          "name"       VARCHAR,
          "email"      VARCHAR,
          "created_at" VARCHAR,
          "updated_at" VARCHAR,
          PRIMARY KEY ("id")
        )
      SQL
      assert_equal 0, db.scalar(%|SELECT COUNT(*) FROM "users"|)
    end
  end

  def test_handles_auto_int64_column_type_integer_not_null_no_explicit_pk_constraint
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "posts" (
          "id"    INTEGER NOT NULL,
          "title" VARCHAR,
          PRIMARY KEY ("id")
        )
      SQL
      db.exec %|INSERT INTO "posts" ("title") VALUES (?)|, "Hello"
      db.exec %|INSERT INTO "posts" ("title") VALUES (?)|, "World"
      assert_equal 2, db.scalar(%|SELECT MAX("id") FROM "posts"|)
    end
  end
end

class GraniteOrmCompatibilityInsertTest < TPDBTest
  def test_inserts_a_row_and_returns_last_insert_rowid
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "users" (
          "id" INTEGER NOT NULL PRIMARY KEY,
          "name" VARCHAR,
          "email" VARCHAR,
          "created_at" VARCHAR,
          "updated_at" VARCHAR
        )
      SQL

      now = Time.utc.to_s
      db.exec(
        %|INSERT INTO "users" ("name", "email", "created_at", "updated_at") VALUES (?, ?, ?, ?)|,
        "Alice", "alice@example.com", now, now
      )
      last_id = db.scalar("SELECT LAST_INSERT_ROWID()").as?(Int64)
      assert_equal 1, last_id
    end
  end

  def test_last_insert_rowid_increments_correctly_across_multiple_inserts
    with_db do |db|
      db.exec "CREATE TABLE IF NOT EXISTS \"t\" (\"id\" INTEGER NOT NULL PRIMARY KEY, \"val\" VARCHAR)"
      db.exec %|INSERT INTO "t" ("val") VALUES (?)|, "a"
      db.exec %|INSERT INTO "t" ("val") VALUES (?)|, "b"
      db.exec %|INSERT INTO "t" ("val") VALUES (?)|, "c"
      assert_equal 3, db.scalar("SELECT LAST_INSERT_ROWID()").as?(Int64)
    end
  end

  def test_insert_or_replace_granite_import_with_update_on_duplicate
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "users" (
          "id" INTEGER NOT NULL PRIMARY KEY,
          "name" VARCHAR,
          "email" VARCHAR
        )
      SQL
      db.exec %|INSERT INTO "users" ("id", "name", "email") VALUES (?, ?, ?)|, 1, "Alice", "a@example.com"
      db.exec %|INSERT OR REPLACE INTO "users" ("id", "name", "email") VALUES (?, ?, ?), (?, ?, ?), (?, ?, ?)|,
        1, "AliceV2", "av2@example.com",
        2, "Bob", "bob@example.com",
        3, "Charlie", "charlie@example.com"

      assert_equal "AliceV2", db.scalar(%|SELECT "name" FROM "users" WHERE "id" = ?|, 1)
      assert_equal 3, db.scalar(%|SELECT COUNT(*) FROM "users"|)
    end
  end

  def test_insert_or_ignore_granite_import_with_ignore_on_duplicate
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "users" (
          "id" INTEGER NOT NULL PRIMARY KEY,
          "name" VARCHAR
        )
      SQL
      db.exec %|INSERT INTO "users" ("id", "name") VALUES (?, ?)|, 1, "Alice"
      db.exec %|INSERT OR IGNORE INTO "users" ("id", "name") VALUES (?, ?)|, 1, "AliceV2"
      assert_equal "Alice", db.scalar(%|SELECT "name" FROM "users" WHERE "id" = ?|, 1)
    end
  end
end

class GraniteOrmCompatibilitySelectTest < TPDBTest
  def test_select_with_double_quoted_table_and_column_names
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "users" (
          "id" INTEGER NOT NULL PRIMARY KEY,
          "name" VARCHAR,
          "email" VARCHAR
        )
      SQL
      db.exec %|INSERT INTO "users" ("id", "name", "email") VALUES (?, ?, ?)|, 1, "Alice", "alice@example.com"

      db.query(%|SELECT "users"."id", "users"."name", "users"."email" FROM "users"|) do |rs|
        assert rs.move_next
        assert_equal 1_i64, rs.read(Int64)
        assert_equal "Alice", rs.read(String)
        assert_equal "alice@example.com", rs.read(String)
      end
    end
  end

  def test_select_with_where_using_double_quoted_column_name
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "users" (
          "id" INTEGER NOT NULL PRIMARY KEY,
          "name" VARCHAR
        )
      SQL
      db.exec %|INSERT INTO "users" ("id", "name") VALUES (?, ?)|, 1, "Alice"
      db.exec %|INSERT INTO "users" ("id", "name") VALUES (?, ?)|, 2, "Bob"

      assert_equal "Alice", db.scalar(%|SELECT "name" FROM "users" WHERE "users"."id"=?|, 1)
    end
  end

  def test_select_with_order_by_limit_offset_granite_all_pagination
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "users" (
          "id" INTEGER NOT NULL PRIMARY KEY,
          "name" VARCHAR
        )
      SQL
      (1..10).each { |i| db.exec %|INSERT INTO "users" ("id", "name") VALUES (?, ?)|, i, "User#{i}" }

      ids = [] of Int64
      db.query(%|SELECT "users"."id" FROM "users" ORDER BY "id" ASC LIMIT ? OFFSET ?|, 3, 4) do |rs|
        rs.each { ids << rs.read(Int64) }
      end
      assert_equal [5_i64, 6_i64, 7_i64], ids
    end
  end

  def test_select_count_granite_count
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "users" ("id" INTEGER NOT NULL PRIMARY KEY, "name" VARCHAR)
      SQL
      3.times { |i| db.exec %|INSERT INTO "users" ("id", "name") VALUES (?, ?)|, i + 1, "U#{i}" }
      assert_equal 3, db.scalar(%|SELECT COUNT(*) FROM "users"|)
    end
  end

  def test_select_count_with_where_granite_count_with_clause
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "users" ("id" INTEGER NOT NULL PRIMARY KEY, "name" VARCHAR)
      SQL
      db.exec %|INSERT INTO "users" ("id", "name") VALUES (?, ?)|, 1, "Alice"
      db.exec %|INSERT INTO "users" ("id", "name") VALUES (?, ?)|, 2, "Bob"
      db.exec %|INSERT INTO "users" ("id", "name") VALUES (?, ?)|, 3, "Alice"
      assert_equal 2, db.scalar(%|SELECT COUNT(*) FROM "users" WHERE "name" = ?|, "Alice")
    end
  end

  def test_select_exists_select_1_granite_exists
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "users" ("id" INTEGER NOT NULL PRIMARY KEY, "name" VARCHAR)
      SQL
      db.exec %|INSERT INTO "users" ("id", "name") VALUES (?, ?)|, 1, "Alice"
      existing = db.query_one?(
        %|SELECT EXISTS(SELECT 1 FROM "users" WHERE "id" = ?)|,
        1, as: Bool
      )
      assert existing

      missing = db.query_one?(
        %|SELECT EXISTS(SELECT 1 FROM "users" WHERE "id" = ?)|,
        999, as: Bool
      )
      refute missing
    end
  end
end

class GraniteOrmCompatibilityUpdateTest < TPDBTest
  def test_updates_via_granite
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "users" (
          "id" INTEGER NOT NULL PRIMARY KEY,
          "name" VARCHAR,
          "email" VARCHAR,
          "updated_at" VARCHAR
        )
      SQL
      now = Time.utc.to_s
      db.exec %|INSERT INTO "users" ("id", "name", "email", "updated_at") VALUES (?, ?, ?, ?)|,
        1, "Alice", "old@example.com", now

      new_time = (Time.utc + 1.second).to_s
      db.exec %|UPDATE "users" SET "name"=?, "email"=?, "updated_at"=? WHERE "id"=?|,
        "Alicia", "new@example.com", new_time, 1

      db.query(%|SELECT "name", "email" FROM "users" WHERE "id" = ?|, 1) do |rs|
        rs.move_next
        assert_equal "Alicia", rs.read(String)
        assert_equal "new@example.com", rs.read(String)
      end
    end
  end
end

class GraniteOrmCompatibilityDeleteTest < TPDBTest
  def test_deletes_via_granite
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "users" ("id" INTEGER NOT NULL PRIMARY KEY, "name" VARCHAR)
      SQL
      db.exec %|INSERT INTO "users" ("id", "name") VALUES (?, ?)|, 1, "Alice"
      db.exec %|DELETE FROM "users" WHERE "id"=?|, 1
      assert_equal 0, db.scalar(%|SELECT COUNT(*) FROM "users"|)
    end
  end
end

class GraniteOrmCompatibilityTimestampRoundTripTest < TPDBTest
  def test_granite_stores_timestamps_as_varchar_round_trips_correctly
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "events" (
          "id"         INTEGER NOT NULL PRIMARY KEY,
          "created_at" VARCHAR,
          "updated_at" VARCHAR
        )
      SQL
      t = Time.utc(2025, 3, 14, 9, 26, 53)
      db.exec %|INSERT INTO "events" ("id", "created_at", "updated_at") VALUES (?, ?, ?)|,
        1, t.to_s, t.to_s

      raw = db.scalar(%|SELECT "created_at" FROM "events" WHERE "id" = ?|, 1).as?(String)
      assert_equal t.to_s, raw
    end
  end
end

class GraniteOrmCompatibilityMultiRowBatchImportTest < TPDBTest
  def test_insert_or_replace_with_multiple_value_tuples_granite_import
    with_db do |db|
      db.exec <<-SQL
        CREATE TABLE IF NOT EXISTS "users" (
          "id" INTEGER NOT NULL PRIMARY KEY,
          "name" VARCHAR,
          "email" VARCHAR
        )
      SQL

      db.exec(
        %|INSERT OR REPLACE INTO "users" ("id", "name", "email") VALUES (?, ?, ?),(?, ?, ?),(?, ?, ?)|,
        1, "Alice", "a@example.com",
        2, "Bob", "b@example.com",
        3, "Charlie", "c@example.com"
      )
      assert_equal 3, db.scalar(%|SELECT COUNT(*) FROM "users"|)
      assert_equal "Bob", db.scalar(%|SELECT "name" FROM "users" WHERE "id" = ?|, 2)
    end
  end
end
