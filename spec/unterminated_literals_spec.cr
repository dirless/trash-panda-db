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
