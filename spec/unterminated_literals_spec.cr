require "./spec_helper"

class UnterminatedLiteralsTest < TPDBTest
  def test_unterminated_string_literal_raises
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /unterminated string literal at pos \d+/) do
        db.exec "SELECT 'abc"
      end
      assert_raises_matching(DB::Error, /unterminated string literal/) do
        db.exec "INSERT INTO t VALUES ('abc)"
      end
    end
  end

  def test_string_literal_with_trailing_escaped_quote_and_no_close_raises
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /unterminated string literal/) do
        db.exec "SELECT 'a''"
      end
    end
  end

  def test_valid_string_with_escaped_quote_still_works
    with_mem_db do |db|
      assert_equal "a'b", db.scalar("SELECT 'a''b'")
      assert_equal "", db.scalar("SELECT ''")
      assert_equal "'", db.scalar("SELECT ''''")
    end
  end

  def test_unterminated_quoted_identifier_raises
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /unterminated quoted identifier at pos \d+/) do
        db.exec %(SELECT "abc)
      end
      assert_raises_matching(DB::Error, /unterminated quoted identifier/) do
        db.exec %(SELECT "a"")
      end
    end
  end

  def test_quoted_identifier_with_escaped_quote_still_works
    with_mem_db do |db|
      db.exec %(CREATE TABLE t ("a""b" INTEGER))
      db.exec "INSERT INTO t VALUES (7)"
      assert_equal 7_i64, db.query_one(%(SELECT "a""b" FROM t), as: Int64)
      assert_equal "a\"b", db.scalar(%(SELECT "a""b"))
    end
  end

  def test_unterminated_blob_literal_raises
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /unterminated blob literal at pos \d+/) do
        db.exec "SELECT X'00"
      end
      assert_raises_matching(DB::Error, /unterminated blob literal/) do
        db.exec "SELECT X'"
      end
    end
  end

  def test_odd_length_blob_literal_raises
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /odd number of digits in blob literal/) do
        db.exec "SELECT X'0'"
      end
      assert_raises_matching(DB::Error, /odd number of digits in blob literal/) do
        db.exec "SELECT X'000'"
      end
    end
  end

  def test_invalid_hex_blob_literal_raises
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /invalid hex digit in blob literal/) do
        db.exec "SELECT X'GG'"
      end
    end
  end

  def test_valid_blob_literal_still_works
    with_mem_db do |db|
      assert_equal Bytes[0x00_u8], db.scalar("SELECT X'00'").as(Bytes)
      assert_equal Bytes.empty, db.scalar("SELECT X''").as(Bytes)
    end
  end

  def test_unterminated_block_comment_raises
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /unterminated block comment at pos \d+/) do
        db.exec "SELECT /* unterminated"
      end
      assert_raises_matching(DB::Error, /unterminated block comment/) do
        db.exec "SELECT /* unterminated *"
      end
    end
  end

  def test_valid_block_comment_still_works
    with_mem_db do |db|
      assert_equal 1_i64, db.scalar("SELECT /* comment */ 1")
      assert_equal 2_i64, db.scalar("SELECT /* multi\nline */ 2")
      assert_equal 3_i64, db.scalar("SELECT/**/3")
    end
  end

  def test_unterminated_literals_not_accepted_in_default_expressions
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /unterminated string literal/) do
        db.exec "CREATE TABLE t (id INTEGER, s TEXT DEFAULT 'abc)"
      end
    end
  end

  def test_lexer_raises_directly
    lex = ->(sql : String) { TrashPandaDB::SQL::Lexer.new(sql).tokenize }
    assert_raises_matching(DB::Error, /unterminated string literal at pos 0/) { lex.call("'abc") }
    assert_raises_matching(DB::Error, /unterminated quoted identifier at pos 0/) { lex.call(%("abc)) }
    assert_raises_matching(DB::Error, /unterminated blob literal at pos 0/) { lex.call("X'00") }
    assert_equal "a'b", lex.call("'a''b'").first.value
    assert_equal %(a"b), lex.call(%("a""b")).first.value
  end
end

# Q-06: lexer error messages truncate long SQL and strip control chars.
class LexerErrorTruncationTest < TPDBTest
  def test_long_sql_truncated_in_error
    long = "SELECT '" + ("a" * 1000)
    ex = assert_raises(DB::Error) { TrashPandaDB::SQL::Lexer.new(long).tokenize }
    assert ex.message.not_nil!.size < 300, "error should be truncated, got #{ex.message.not_nil!.size} chars"
    assert ex.message.not_nil!.includes?("...")
    refute ex.message.not_nil!.includes?("a" * 300)
  end

  def test_control_chars_stripped_in_error
    evil = "SELECT 'x\n\u001b[31mRED"
    ex = assert_raises(DB::Error) { TrashPandaDB::SQL::Lexer.new(evil).tokenize }
    refute ex.message.not_nil!.includes?('\n')
    refute ex.message.not_nil!.includes?("\u001b")
  end

  def test_short_sql_unchanged
    ex = assert_raises(DB::Error) { TrashPandaDB::SQL::Lexer.new("SELECT 'abc").tokenize }
    assert_match(/unterminated string literal at pos 7 in: SELECT 'abc/, ex.message.not_nil!)
  end
end

# Q-08: REGEXP/LIKE match-time errors surface as DB::Error. (The
# default Mica engine cannot be made to raise at match time from SQL,
# so the observable contract here is that invalid patterns still raise
# DB::Error -- now via the same rescued path as match failures -- and
# catastrophic-backtracking patterns complete instead of hanging.)
class RegexMatchErrorTest < TPDBTest
  def test_invalid_regexp_pattern_is_db_error
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /invalid REGEXP pattern/) do
        db.scalar("SELECT 'x' REGEXP '('")
      end
    end
  end

  def test_pathological_regexp_pattern_completes
    with_mem_db do |db|
      result = db.scalar("SELECT 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa!' REGEXP '^(a+)+$'")
      # REGEXP yields 1/0 Int64 (SQLite regexp() semantics), not Bool.
      assert_equal 0_i64, result
      assert_equal 1_i64, db.scalar("SELECT 'aaa' REGEXP '^(a+)+$'")
    end
  end

  def test_like_still_works_after_match_wrap
    with_mem_db do |db|
      assert_equal true, db.scalar("SELECT 'abc' LIKE 'a%'")
      assert_equal false, db.scalar("SELECT 'abc' LIKE 'b%'")
    end
  end
end
