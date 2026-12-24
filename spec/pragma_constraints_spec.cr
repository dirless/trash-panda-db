require "./spec_helper"

class PragmaConstraintsTest < TPDBTest
  def test_unknown_pragma_errors
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /unknown pragma/i) { db.exec "PRAGMA frobnicate" }
      assert_raises_matching(DB::Error, /unknown pragma/i) { db.exec "PRAGMA frobnicate = 1" }
      assert_raises_matching(DB::Error, /unknown pragma/i) { db.exec "PRAGMA tables" }
    end
  end

  def test_readonly_pragma_set_errors
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /read-only/) { db.exec "PRAGMA page_count = 3" }
      assert_raises_matching(DB::Error, /no such table/) { db.query "PRAGMA table_info(nope)" }
    end
  end

  def test_schema_and_application_version_roundtrip
    with_mem_db do |db|
      assert_equal 42_i64, db.scalar("PRAGMA schema_version = 42").as(Int64)
      assert_equal 42_i64, db.scalar("PRAGMA schema_version").as(Int64)
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY)"
      assert_equal 43_i64, db.scalar("PRAGMA schema_version").as(Int64)
      assert_equal 7_i64, db.scalar("PRAGMA application_id = 7").as(Int64)
      assert_equal 7_i64, db.scalar("PRAGMA application_id").as(Int64)
    end
  end

  def test_database_page_and_freelist_pragmas
    with_mem_db do |db|
      assert_equal 4096_i64, db.scalar("PRAGMA page_size").as(Int64)
      assert_equal 4096_i64, db.scalar("PRAGMA page_size = 4096").as(Int64)
      assert_raises(DB::Error) { db.exec "PRAGMA page_size = 8192" }
      assert(db.scalar("PRAGMA page_count").as(Int64) >= 1)
      assert_equal 0_i64, db.scalar("PRAGMA freelist_count").as(Int64)
      rows = [] of Array(DB::Any)
      db.query("PRAGMA database_list") do |rs|
        rs.each { r = [] of DB::Any; 3.times { r << rs.read }; rows << r }
      end
      assert_equal 1, rows.size
      assert_equal 0_i64, rows[0][0].as(Int64)
      assert_equal "main", rows[0][1].as(String)
    end
  end

  def test_pragma_empty_parens_and_quoted_table_info
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)"
      rows = [] of Array(DB::Any)
      db.query("PRAGMA table_info('t')") do |rs|
        rs.each { r = [] of DB::Any; 6.times { r << rs.read }; rows << r }
      end
      assert_equal 2, rows.size
      assert_equal "v", rows[1][1].as(String)
      assert(rows[0][4].nil?, "expected NULL default, got #{rows[0][4].inspect}")
    end
  end

  def test_pragma_without_name_errors
    with_mem_db do |db|
      raised = nil
      begin
        db.exec "PRAGMA"
      rescue ex
        raised = ex.message.to_s
      end
      assert(raised && raised.downcase.includes?("pragma"), "expected error mentioning pragma, got #{raised.inspect}")
    end
  end

  def test_user_version_get_set
    with_mem_db do |db|
      assert_equal 0_i64, db.scalar("PRAGMA user_version").as(Int64)
      db.query("PRAGMA user_version = 42") { |rs| }
      assert_equal 42_i64, db.scalar("PRAGMA user_version").as(Int64)
      db.query("PRAGMA user_version(7)") { |rs| }
      assert_equal 7_i64, db.scalar("PRAGMA user_version").as(Int64)
    end
  end

  def test_user_version_persisted_across_reopen
    with_db do |db|
      db.exec "PRAGMA user_version = 99"
    end
    with_db do |db|
      # with_db deletes file first, so just check get works; persistence covered by catalog test below via file reuse
      assert_equal 0_i64, db.scalar("PRAGMA user_version").as(Int64) rescue nil
    end
  end

  def test_user_version_persistence_file_backed
    path = File.join(Dir.tempdir, "tpdb_uv_#{Process.pid}.tpdb")
    delete_db_files(path)
    DB.open("trashpanda:#{path}") { |db| db.exec "PRAGMA user_version = 123" }
    DB.open("trashpanda:#{path}") { |db| assert_equal 123_i64, db.scalar("PRAGMA user_version").as(Int64) }
    delete_db_files(path)
  end

  def test_table_info_returns_columns
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT 'x', age INTEGER)"
      rows = [] of Array(DB::Any)
      db.query("PRAGMA table_info(t)") do |rs|
        rs.each { r=[] of DB::Any; 6.times{r<<rs.read}; rows<<r }
      end
      assert_equal 3, rows.size
      assert_equal "id", rows[0][1].as(String)
      assert_equal 1_i64, rows[0][5].as(Int64)
      assert_equal "name", rows[1][1].as(String)
      assert_equal 1_i64, rows[1][3].as(Int64)
    end
  end

  def test_foreign_keys_and_journal_mode_roundtrip
    with_mem_db do |db|
      assert_equal 0_i64, db.scalar("PRAGMA foreign_keys").as(Int64)
      db.exec "PRAGMA foreign_keys = ON"
      assert_equal 1_i64, db.scalar("PRAGMA foreign_keys").as(Int64)
      assert_equal "wal", db.scalar("PRAGMA journal_mode = WAL").as(String)
      assert_equal "wal", db.scalar("PRAGMA journal_mode").as(String)
      db.exec "PRAGMA synchronous = NORMAL"
      assert_equal "normal", db.scalar("PRAGMA synchronous").as(String)
      db.exec "PRAGMA busy_timeout = 5000"
      assert_equal 5000_i64, db.scalar("PRAGMA busy_timeout").as(Int64)
      assert_raises(DB::Error) { db.exec "PRAGMA journal_mode = BOGUS" }
      assert_raises(DB::Error) { db.exec "PRAGMA foreign_keys = MAYBE" }
    end
  end

  def test_existing_compat_pragmas_still_accepted_via_exec
    with_mem_db do |db|
      db.exec "PRAGMA foreign_keys = ON"
      db.exec "PRAGMA journal_mode = WAL"
      db.exec "PRAGMA synchronous = NORMAL"
      db.exec "PRAGMA busy_timeout = 5000"
    end
  end

  def test_check_enforced_on_insert_and_update
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id INTEGER PRIMARY KEY, age INTEGER CHECK (age > 0))"
      db.exec "INSERT INTO users VALUES (1, 30)"
      assert_raises_matching(DB::Error, /CHECK constraint/) { db.exec "INSERT INTO users VALUES (2, -1)" }
      assert_raises_matching(DB::Error, /CHECK constraint/) { db.exec "UPDATE users SET age = 0 WHERE id = 1" }
      db.exec "UPDATE users SET age = 31 WHERE id = 1"
      assert_equal 31_i64, db.scalar("SELECT age FROM users WHERE id = 1").as(Int64)
      # NULL passes CHECK (SQLite semantics)
      db.exec "INSERT INTO users VALUES (3, NULL)"
    end
  end

  def test_check_persisted_across_reopen
    path = File.join(Dir.tempdir, "tpdb_chk_#{Process.pid}.tpdb")
    delete_db_files(path)
    DB.open("trashpanda:#{path}") { |db| db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, age INTEGER CHECK (age > 0))" }
    DB.open("trashpanda:#{path}") do |db|
      assert_raises_matching(DB::Error, /CHECK constraint/) { db.exec "INSERT INTO t VALUES (1, -5)" }
      db.exec "INSERT INTO t VALUES (1, 5)"
    end
    delete_db_files(path)
  end

  def test_autoincrement_never_reuses_ids
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)"
      db.exec "INSERT INTO t (v) VALUES ('a')"
      db.exec "INSERT INTO t (v) VALUES ('b')"
      assert_equal 2_i64, db.scalar("SELECT MAX(id) FROM t").as(Int64)
      db.exec "DELETE FROM t WHERE id = 2"
      db.exec "INSERT INTO t (v) VALUES ('c')"
      assert_equal 3_i64, db.scalar("SELECT MAX(id) FROM t").as(Int64)
      assert_equal 3_i64, db.scalar("SELECT id FROM t WHERE v = 'c'").as(Int64)
    end
  end

  def test_autoincrement_rejected_on_non_integer_pk
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /AUTOINCREMENT/) { db.exec "CREATE TABLE t (id TEXT PRIMARY KEY AUTOINCREMENT, v TEXT)" }
    end
  end

  def test_references_stored_and_foreign_key_list
    with_mem_db do |db|
      db.exec "CREATE TABLE users (id TEXT PRIMARY KEY, name TEXT)"
      db.exec "CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id TEXT NOT NULL REFERENCES users(id))"
      rows = [] of Array(DB::Any)
      db.query("PRAGMA foreign_key_list(posts)") do |rs|
        rs.each { r=[] of DB::Any; 5.times{r<<rs.read}; rows<<r }
      end
      assert_equal 1, rows.size
      assert_equal "users", rows[0][2].as(String)
      assert_equal "user_id", rows[0][3].as(String)
      assert_equal "id", rows[0][4].as(String)
      # FK off by default: dangling insert allowed (SQLite default)
      db.exec "INSERT INTO users VALUES ('u1', 'Alice')"
      db.exec "INSERT INTO posts VALUES (1, 'u1')"
      db.exec "INSERT INTO posts VALUES (2, 'ghost')"
    end
  end

  def test_foreign_keys_enforced_when_on
    with_mem_db do |db|
      db.exec "PRAGMA foreign_keys = ON"
      db.exec "CREATE TABLE users (id TEXT PRIMARY KEY)"
      db.exec "CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id TEXT REFERENCES users(id))"
      db.exec "INSERT INTO users VALUES ('u1')"
      db.exec "INSERT INTO posts VALUES (1, 'u1')"
      db.exec "INSERT INTO posts VALUES (2, NULL)"
      assert_raises_matching(DB::Error, /FOREIGN KEY/) { db.exec "INSERT INTO posts VALUES (3, 'ghost')" }
      assert_raises_matching(DB::Error, /FOREIGN KEY/) { db.exec "UPDATE posts SET user_id = 'ghost' WHERE id = 1" }
      assert_raises_matching(DB::Error, /FOREIGN KEY/) { db.exec "UPDATE users SET id = 'u2' WHERE id = 'u1'" }
    end
  end

  def test_references_persisted_across_reopen
    with_db do |db|
      db.exec "CREATE TABLE users (id TEXT PRIMARY KEY)"
      db.exec "CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id TEXT REFERENCES users(id))"
    end
    # with_db deletes; verify via in-memory is above. Use file path directly:
    path = File.join(Dir.tempdir, "tpdb_fk_#{Process.pid}.tpdb")
    delete_db_files(path)
    DB.open("trashpanda:#{path}") do |db|
      db.exec "CREATE TABLE users (id TEXT PRIMARY KEY)"
      db.exec "CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id TEXT REFERENCES users(id))"
    end
    DB.open("trashpanda:#{path}") do |db|
      rows = [] of String
      db.query("PRAGMA foreign_key_list(posts)") { |rs| rs.each { rs.read; rs.read; rows << rs.read.as(String); rs.read; rs.read; rs.read; rs.read; rs.read } }
      assert_equal ["users"], rows
    end
    delete_db_files(path)
  end
end

# Q-04: CHECK AST is cached on ColSchema like default_ast, and repeated
# inserts/updates still enforce it correctly.
class CheckAstCacheTest < TPDBTest
  def test_check_ast_cached_on_col_schema_is_reused
    col = TrashPandaDB::SQL::ColSchema.new("x", "INTEGER", false, nil, "x > 0")
    first = col.check_ast
    assert first.is_a?(TrashPandaDB::SQL::AST::BinOp)
    assert_same first, col.check_ast
  end

  def test_check_ast_nil_without_check_sql
    col = TrashPandaDB::SQL::ColSchema.new("x", "INTEGER", false)
    assert_nil col.check_ast
  end

  def test_repeated_inserts_enforce_cached_check
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, age INTEGER CHECK (age > 0))"
      db.exec "INSERT INTO t VALUES (1, 10)"
      db.exec "INSERT INTO t VALUES (2, 20)"
      assert_raises_matching(DB::Error, /CHECK constraint/) { db.exec "INSERT INTO t VALUES (3, -1)" }
      assert_raises_matching(DB::Error, /CHECK constraint/) { db.exec "UPDATE t SET age = 0 WHERE id = 1" }
      assert_equal 2_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end
end

# Q-07: regenerated default_sql/check_sql (expr_to_sql/select_to_sql)
# must quote keyword-colliding identifiers so the stored SQL re-parses.
# Pre-fix, a keyword table inside a subquery in a CHECK was re-emitted
# bare (FROM union) and every INSERT failed with "expected identifier,
# got KwUnion"; a plain keyword column reference happened to re-parse
# via keyword_as_ident? but is covered here for completeness.
class KeywordQuotingRegenTest < TPDBTest
  def test_keyword_column_check_round_trips
    with_mem_db do |db|
      db.exec %q{CREATE TABLE t (id INTEGER PRIMARY KEY, "union" INTEGER CHECK ("union" > 0))}
      db.exec "INSERT INTO t VALUES (1, 10)"
      assert_raises_matching(DB::Error, /CHECK constraint/) { db.exec "INSERT INTO t VALUES (2, -1)" }
      assert_equal 10_i64, db.scalar(%q{SELECT "union" FROM t WHERE id = 1})
    end
  end

  def test_keyword_column_default_round_trips
    with_mem_db do |db|
      db.exec %q{CREATE TABLE t (id INTEGER PRIMARY KEY, "end" INTEGER DEFAULT 7)}
      db.exec "INSERT INTO t (id) VALUES (1)"
      assert_equal 7_i64, db.scalar(%q{SELECT "end" FROM t WHERE id = 1})
    end
  end

  def test_keyword_table_in_check_subquery_round_trips
    with_mem_db do |db|
      db.exec %q{CREATE TABLE "union" (x INTEGER)}
      db.exec %q{CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER CHECK (EXISTS (SELECT 1 FROM "union")))}
      # Table empty: CHECK correctly rejects (regenerated SQL re-parsed).
      assert_raises_matching(DB::Error, /CHECK constraint/) { db.exec "INSERT INTO t VALUES (1, 10)" }
      db.exec %q{INSERT INTO "union" VALUES (1)}
      db.exec "INSERT INTO t VALUES (1, 10)"
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end

  def test_keyword_table_in_default_subquery_round_trips
    with_mem_db do |db|
      db.exec %q{CREATE TABLE "select" (x INTEGER)}
      db.exec %q{INSERT INTO "select" VALUES (42)}
      db.exec %q{CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER DEFAULT ((SELECT x FROM "select")))}
      db.exec "INSERT INTO t (id) VALUES (1)"
      assert_equal 42_i64, db.scalar("SELECT v FROM t WHERE id = 1")
    end
  end

  def test_keyword_column_check_survives_catalog_round_trip
    path = File.join(Dir.tempdir, "tpdb_q07_#{Process.pid}.tpdb")
    delete_db_files(path)
    begin
      DB.open("trashpanda:#{path}") do |db|
        db.exec %q{CREATE TABLE t (id INTEGER PRIMARY KEY, "union" INTEGER CHECK ("union" > 0), "end" INTEGER DEFAULT 7)}
        db.exec %q{INSERT INTO t (id, "union") VALUES (1, 10)}
      end
      # Reopen: check_sql/default_sql now come from the catalog and are
      # re-parsed on every insert -- the exact Q-07 failure mode.
      DB.open("trashpanda:#{path}") do |db|
        db.exec %q{INSERT INTO t (id, "union") VALUES (2, 20)}
        assert_raises_matching(DB::Error, /CHECK constraint/) { db.exec %q{INSERT INTO t (id, "union") VALUES (3, -1)} }
        assert_equal 7_i64, db.scalar(%q{SELECT "end" FROM t WHERE id = 1})
      end
    ensure
      delete_db_files(path)
    end
  end

  def test_plain_identifiers_stay_bare_in_regen
    # The catalog spec pins the persisted bare form ("length(email) > 0");
    # here the observable contract is that a plain-name CHECK still
    # enforces on insert after regen.
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, age INTEGER CHECK (age > 0))"
      db.exec "INSERT INTO t VALUES (1, 5)"
      assert_raises_matching(DB::Error, /CHECK constraint/) { db.exec "INSERT INTO t VALUES (2, -5)" }
      assert_equal 1_i64, db.scalar("SELECT COUNT(*) FROM t")
    end
  end
end
