require "./spec_helper"

class SqlStringAndScalarFunctionsInstrTest < TPDBTest
  def test_returns_1_based_position_when_needle_found
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t (s) VALUES ('hello world')"
      pos = db.query_one "SELECT INSTR(s, 'world') FROM t", as: Int64
      assert_equal 7_i64, pos
    end
  end

  def test_returns_0_when_needle_not_found
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t (s) VALUES ('hello')"
      pos = db.query_one "SELECT INSTR(s, 'xyz') FROM t", as: Int64
      assert_equal 0_i64, pos
    end
  end

  def test_returns_1_when_needle_is_at_start
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t (s) VALUES ('abc')"
      pos = db.query_one "SELECT INSTR(s, 'a') FROM t", as: Int64
      assert_equal 1_i64, pos
    end
  end

  def test_returns_null_when_either_arg_is_null
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t (s) VALUES (NULL)"
      result = db.query_one "SELECT INSTR(s, 'x') FROM t", as: Int64?
      assert_nil result
    end
  end

  def test_works_with_literal_strings
    with_mem_db do |db|
      result = db.scalar "SELECT INSTR('abcdef', 'cd')"
      assert_equal 3_i64, result.as(Int64)
    end
  end
end

class SqlStringAndScalarFunctionsSubstrSubstringTest < TPDBTest
  def test_extracts_a_substring_from_position_with_length
    with_mem_db do |db|
      result = db.scalar "SELECT SUBSTR('abcdef', 2, 3)"
      assert_equal "bcd", result.as(String)
    end
  end

  def test_extracts_from_position_to_end_when_no_length_given
    with_mem_db do |db|
      result = db.scalar "SELECT SUBSTR('abcdef', 3)"
      assert_equal "cdef", result.as(String)
    end
  end

  def test_supports_substring_alias
    with_mem_db do |db|
      result = db.scalar "SELECT SUBSTRING('hello', 2, 3)"
      assert_equal "ell", result.as(String)
    end
  end

  def test_handles_negative_start_counts_from_end
    with_mem_db do |db|
      # SQLite: SUBSTR('abcdef', -2) = 'ef'
      result = db.scalar "SELECT SUBSTR('abcdef', -2)"
      assert_equal "ef", result.as(String)
    end
  end

  def test_returns_empty_string_when_start_is_past_end
    with_mem_db do |db|
      result = db.scalar "SELECT SUBSTR('abc', 10)"
      assert_equal "", result.as(String)
    end
  end

  def test_returns_null_on_null_input
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t (s) VALUES (NULL)"
      result = db.query_one "SELECT SUBSTR(s, 1, 2) FROM t", as: String?
      assert_nil result
    end
  end
end

class SqlStringAndScalarFunctionsLengthTest < TPDBTest
  def test_returns_string_length
    with_mem_db do |db|
      result = db.scalar "SELECT LENGTH('hello')"
      assert_equal 5_i64, result.as(Int64)
    end
  end

  def test_returns_0_for_empty_string
    with_mem_db do |db|
      result = db.scalar "SELECT LENGTH('')"
      assert_equal 0_i64, result.as(Int64)
    end
  end

  def test_returns_null_for_null
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t (s) VALUES (NULL)"
      result = db.query_one "SELECT LENGTH(s) FROM t", as: Int64?
      assert_nil result
    end
  end
end

class SqlStringAndScalarFunctionsUpperLowerTest < TPDBTest
  def test_upper_converts_to_uppercase
    with_mem_db do |db|
      result = db.scalar "SELECT UPPER('hello World')"
      assert_equal "HELLO WORLD", result.as(String)
    end
  end

  def test_lower_converts_to_lowercase
    with_mem_db do |db|
      result = db.scalar "SELECT LOWER('Hello WORLD')"
      assert_equal "hello world", result.as(String)
    end
  end
end

class SqlStringAndScalarFunctionsTrimLtrimRtrimTest < TPDBTest
  def test_trim_removes_surrounding_whitespace
    with_mem_db do |db|
      result = db.scalar "SELECT TRIM('  hello  ')"
      assert_equal "hello", result.as(String)
    end
  end

  def test_ltrim_removes_leading_whitespace
    with_mem_db do |db|
      result = db.scalar "SELECT LTRIM('  hello  ')"
      assert_equal "hello  ", result.as(String)
    end
  end

  def test_rtrim_removes_trailing_whitespace
    with_mem_db do |db|
      result = db.scalar "SELECT RTRIM('  hello  ')"
      assert_equal "  hello", result.as(String)
    end
  end

  def test_trim_with_chars_argument_removes_those_characters
    with_mem_db do |db|
      result = db.scalar "SELECT TRIM('xxhelloxx', 'x')"
      assert_equal "hello", result.as(String)
    end
  end
end

class SqlStringAndScalarFunctionsReplaceTest < TPDBTest
  def test_replaces_all_occurrences_of_a_substring
    with_mem_db do |db|
      result = db.scalar "SELECT REPLACE('hello world world', 'world', 'earth')"
      assert_equal "hello earth earth", result.as(String)
    end
  end

  def test_returns_original_string_when_pattern_not_found
    with_mem_db do |db|
      result = db.scalar "SELECT REPLACE('hello', 'xyz', 'abc')"
      assert_equal "hello", result.as(String)
    end
  end
end

class SqlStringAndScalarFunctionsCastTest < TPDBTest
  def test_cast_text_as_integer_converts_to_integer
    with_mem_db do |db|
      result = db.scalar "SELECT CAST('42' AS INTEGER)"
      assert_equal 42_i64, result.as(Int64)
    end
  end

  def test_cast_real_as_integer_truncates
    with_mem_db do |db|
      result = db.scalar "SELECT CAST(3.9 AS INTEGER)"
      assert_equal 3_i64, result.as(Int64)
    end
  end

  def test_cast_integer_as_real_promotes_to_float
    with_mem_db do |db|
      result = db.scalar "SELECT CAST(5 AS REAL)"
      assert_equal 5.0, result.as(Float64)
    end
  end

  def test_cast_number_as_text_converts_to_string
    with_mem_db do |db|
      result = db.scalar "SELECT CAST(123 AS TEXT)"
      assert_equal "123", result.as(String)
    end
  end
end

class SqlStringAndScalarFunctionsAbsTest < TPDBTest
  def test_returns_absolute_value_of_negative_integer
    with_mem_db do |db|
      result = db.scalar "SELECT ABS(-42)"
      assert_equal 42_i64, result.as(Int64)
    end
  end

  def test_returns_absolute_value_of_negative_float
    with_mem_db do |db|
      result = db.scalar "SELECT ABS(-3.14)"
      assert_equal 3.14, result.as(Float64)
    end
  end

  def test_passes_through_positive_values_unchanged
    with_mem_db do |db|
      result = db.scalar "SELECT ABS(7)"
      assert_equal 7_i64, result.as(Int64)
    end
  end
end

class SqlStringAndScalarFunctionsRoundTest < TPDBTest
  def test_rounds_to_nearest_integer_by_default
    with_mem_db do |db|
      result = db.scalar "SELECT ROUND(3.6)"
      assert_equal 4_i64, result.as(Int64)
    end
  end

  def test_rounds_down_correctly
    with_mem_db do |db|
      result = db.scalar "SELECT ROUND(3.4)"
      assert_equal 3_i64, result.as(Int64)
    end
  end

  def test_rounds_to_specified_decimal_places
    with_mem_db do |db|
      result = db.scalar "SELECT ROUND(3.14159, 2)"
      assert_in_delta 3.14, result.as(Float64), 1e-9
    end
  end
end

class SqlStringAndScalarFunctionsCombinedUsageTest < TPDBTest
  def test_instr_used_in_where_clause
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)"
      db.exec "INSERT INTO t (name) VALUES ('alice-5000')"
      db.exec "INSERT INTO t (name) VALUES ('bob-5001')"
      db.exec "INSERT INTO t (name) VALUES ('charlie')"

      names = db.query_all(
        "SELECT name FROM t WHERE INSTR(name, '-') > 0",
        as: String
      ).sort
      assert_equal ["alice-5000", "bob-5001"], names
    end
  end

  def test_substr_used_in_select
    with_mem_db do |db|
      db.exec "CREATE TABLE t (id INTEGER PRIMARY KEY, code TEXT)"
      db.exec "INSERT INTO t (code) VALUES ('US-NY-001')"
      db.exec "INSERT INTO t (code) VALUES ('US-CA-002')"

      states = db.query_all(
        "SELECT SUBSTR(code, 4, 2) FROM t ORDER BY code",
        as: String
      )
      assert_equal ["CA", "NY"], states
    end
  end
end

class SqlStringAndScalarFunctionsLikeTest < TPDBTest
  def test_matches_as_any_sequence_of_characters
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('aws___abc')"
      db.exec "INSERT INTO t VALUES ('dirless')"
      rows = db.query_all "SELECT s FROM t WHERE s LIKE 'aws___%'", as: String
      assert_equal ["aws___abc"], rows
    end
  end

  def test_matches_as_any_single_character
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('cat')"
      db.exec "INSERT INTO t VALUES ('bat')"
      db.exec "INSERT INTO t VALUES ('at')"
      rows = db.query_all "SELECT s FROM t WHERE s LIKE '_at'", as: String
      assert_equal ["bat", "cat"], rows.sort
    end
  end

  def test_is_case_insensitive_for_ascii_letters
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('Hello')"
      db.exec "INSERT INTO t VALUES ('WORLD')"
      rows = db.query_all "SELECT s FROM t WHERE s LIKE 'hello'", as: String
      assert_equal ["Hello"], rows
    end
  end

  def test_matches_literal_with_no_wildcards
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('foo')"
      db.exec "INSERT INTO t VALUES ('foobar')"
      rows = db.query_all "SELECT s FROM t WHERE s LIKE 'foo'", as: String
      assert_equal ["foo"], rows
    end
  end

  def test_supports_not_like
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('aws___abc')"
      db.exec "INSERT INTO t VALUES ('dirless')"
      rows = db.query_all "SELECT s FROM t WHERE s NOT LIKE 'aws___%'", as: String
      assert_equal ["dirless"], rows
    end
  end

  def test_returns_null_when_value_is_null
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES (NULL)"
      rows = db.query_all "SELECT s FROM t WHERE s LIKE '%'", as: String?
      assert_empty rows
    end
  end

  def test_works_in_update_where_clause
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('aws___abc')"
      db.exec "INSERT INTO t VALUES ('dirless')"
      db.exec "UPDATE t SET s = SUBSTR(s, 7) WHERE s LIKE 'aws___%'"
      rows = db.query_all "SELECT s FROM t ORDER BY s", as: String
      assert_equal ["abc", "dirless"], rows
    end
  end

  def test_treats_regex_metacharacters_as_literals
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('a.c')"
      db.exec "INSERT INTO t VALUES ('abc')"
      db.exec "INSERT INTO t VALUES ('a+c')"
      rows = db.query_all "SELECT s FROM t WHERE s LIKE 'a.c'", as: String
      assert_equal ["a.c"], rows
      assert_equal ["a+c"], db.query_all("SELECT s FROM t WHERE s LIKE 'a+c'", as: String)
    end
  end

  def test_matches_empty_string_against_percent
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('')"
      db.exec "INSERT INTO t VALUES ('x')"
      rows = db.query_all "SELECT s FROM t WHERE s LIKE '%'", as: String
      assert_equal ["", "x"], rows.sort
      assert_empty db.query_all("SELECT s FROM t WHERE s LIKE '_'", as: String).select { |s| s.empty? }
    end
  end

  def test_raises_db_error_for_invalid_like_pattern
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('foo')"
      oversized = "%" * 40_000
      assert_raises_matching(DB::Error, /invalid LIKE pattern/) do
        db.query_all("SELECT s FROM t WHERE s LIKE ?", oversized, as: String)
      end
    end
  end

  def test_glob_star_and_question_wildcards
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('foobar'), ('fo'), ('bar'), ('fox'), ('')"
      assert_equal ["fo", "foobar", "fox"], db.query_all("SELECT s FROM t WHERE s GLOB 'fo*'", as: String).sort
      assert_equal ["", "bar", "fo", "foobar", "fox"], db.query_all("SELECT s FROM t WHERE s GLOB '*'", as: String).sort
      assert_equal ["fox"], db.query_all("SELECT s FROM t WHERE s GLOB 'fo?'", as: String)
      assert_equal ["fox"], db.query_all("SELECT s FROM t WHERE s GLOB '?o?'", as: String).sort
      # % is literal in GLOB, not a wildcard.
      db.exec "INSERT INTO t VALUES ('fo%')"
      assert_equal ["fo%"], db.query_all("SELECT s FROM t WHERE s GLOB 'fo%'", as: String)
    end
  end

  def test_glob_is_case_sensitive
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('Alpha'), ('alpha')"
      assert_equal ["Alpha"], db.query_all("SELECT s FROM t WHERE s GLOB 'A*'", as: String)
      assert_equal ["alpha"], db.query_all("SELECT s FROM t WHERE s GLOB 'a*'", as: String)
      assert_equal ["alpha"], db.query_all("SELECT s FROM t WHERE s GLOB 'alpha'", as: String)
      assert_equal ["Alpha"], db.query_all("SELECT s FROM t WHERE s NOT GLOB 'a*'", as: String)
    end
  end

  def test_glob_character_classes_ranges_and_negation
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('a'), ('m'), ('z'), ('M'), ('1'), ('-'), (']')"
      assert_equal ["a", "m", "z"], db.query_all("SELECT s FROM t WHERE s GLOB '[a-z]'", as: String).sort
      assert_equal ["-", "1", "M", "]"], db.query_all("SELECT s FROM t WHERE s GLOB '[^a-z]'", as: String).sort
      assert_equal ["a", "m"], db.query_all("SELECT s FROM t WHERE s GLOB '[am]'", as: String).sort
      assert_equal ["-", "z"], db.query_all("SELECT s FROM t WHERE s GLOB '[z-]'", as: String).sort
      assert_equal ["]"], db.query_all("SELECT s FROM t WHERE s GLOB '[]]'", as: String)
      assert_equal ["-", "]"], db.query_all("SELECT s FROM t WHERE s GLOB '[]-]'", as: String).sort
      assert_equal ["-", "1", "M", "a", "m", "z"], db.query_all("SELECT s FROM t WHERE s GLOB '[^]]'", as: String).sort
      # Unterminated [ is a literal [.
      db.exec "INSERT INTO t VALUES ('[')"
      assert_equal ["["], db.query_all("SELECT s FROM t WHERE s GLOB '['", as: String)
    end
  end

  def test_glob_null_propagates
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES (NULL), ('x')"
      assert_equal ["x"], db.query_all("SELECT s FROM t WHERE s GLOB '*'", as: String)
      assert_empty db.query_all("SELECT s FROM t WHERE s GLOB NULL", as: String)
      assert_empty db.query_all("SELECT s FROM t WHERE NULL GLOB '*'", as: String)
    end
  end

  # Q-03: leading/trailing * must match (the old DP iterated token rows
  # ascending while the * recurrence reads the current row's next cell,
  # so '*a' and 'a*c' wrongly failed; SQLite returns 1 for all of these).
  def test_glob_star_prefix_and_infix_match
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('a'), ('aa'), ('ba'), ('foobar'), ('abc'), ('ac'), ('x')"
      assert_equal ["a", "aa", "ba"], db.query_all("SELECT s FROM t WHERE s GLOB '*a'", as: String).sort
      assert_equal ["foobar"], db.query_all("SELECT s FROM t WHERE s GLOB '*bar'", as: String)
      assert_equal ["abc"], db.query_all("SELECT s FROM t WHERE s GLOB '*abc'", as: String)
      assert_equal ["abc", "ac"], db.query_all("SELECT s FROM t WHERE s GLOB 'a*c'", as: String).sort
      assert_equal ["a", "aa", "abc", "ac", "ba", "foobar"], db.query_all("SELECT s FROM t WHERE s GLOB '*a*'", as: String).sort
      # Consecutive stars collapse to one: any string containing 'a'.
      assert_equal ["a", "aa", "abc", "ac", "ba", "foobar"], db.query_all("SELECT s FROM t WHERE s GLOB '**a**'", as: String).sort
      # ? matches exactly one char: any 2-char string ending in 'a'.
      assert_equal ["aa", "ba"], db.query_all("SELECT s FROM t WHERE s GLOB '?a'", as: String).sort
      assert_equal ["aa", "ac", "ba"], db.query_all("SELECT s FROM t WHERE s GLOB '??'", as: String).sort
    end
  end

  # Character-class patterns keep the DP path; pin its semantics incl.
  # unterminated [ as a literal, and * interacting with a class.
  def test_glob_character_class_with_star_and_unterminated
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('ax'), ('bx'), ('cx'), ('a'), ('[a'), ('['), ('ab')"
      # [ab]* : trailing * absorbs the rest, incl. nothing ('a') / 'b' ('ab').
      assert_equal ["a", "ab", "ax", "bx"], db.query_all("SELECT s FROM t WHERE s GLOB '[ab]*'", as: String).sort
      assert_equal ["ax", "bx", "cx"], db.query_all("SELECT s FROM t WHERE s GLOB '*x'", as: String).sort
      assert_equal ["ax", "bx", "cx"], db.query_all("SELECT s FROM t WHERE s GLOB '[a-c]x'", as: String).sort
      assert_equal ["cx"], db.query_all("SELECT s FROM t WHERE s GLOB '[^ab]x'", as: String)
      # '[a' is unterminated, so [ is literal and 'a' follows it.
      assert_equal ["[a"], db.query_all("SELECT s FROM t WHERE s GLOB '[a'", as: String)
      assert_equal ["["], db.query_all("SELECT s FROM t WHERE s GLOB '[[]'", as: String)
    end
  end

  # Q-03: absurd pattern/string lengths raise DB::Error immediately
  # instead of running a quadratic match (same error style as LIKE's
  # ESCAPE check and REGEXP's invalid-pattern error).
  def test_glob_oversized_pattern_and_string_raise
    with_mem_db do |db|
      long_pat = "a" * 10_001
      assert_raises_matching(DB::Error, /GLOB pattern too long/) do
        db.query_one("SELECT CAST('abc' GLOB ? AS INTEGER)", long_pat, as: Int64)
      end
      long_str = "a" * 1_000_001
      assert_raises_matching(DB::Error, /GLOB string too long/) do
        db.query_one("SELECT CAST(? GLOB 'a*' AS INTEGER)", long_str, as: Int64)
      end
      # Exactly at the caps still works (pattern is 9,999 literals + '*' = 10,000).
      assert_equal 1_i64, db.query_one("SELECT CAST(? GLOB ? AS INTEGER)", "a" * 1_000_000, "a" * 9_999 + "*", as: Int64)
    end
  end

  # Q-03 pathological case from the review: a 20k-char subject against a
  # 20k-char pattern. The pattern exceeds the 10k cap, so it errors
  # immediately; with the linear matcher the in-cap variant (9,999-char
  # pattern vs 20k-char subject, many backtracking stars) just returns
  # the correct answer. Completion within the spec's own runtime is the
  # assertion -- no wall-clock timing.
  def test_glob_pathological_lengths_complete_or_error_fast
    with_mem_db do |db|
      assert_raises_matching(DB::Error, /GLOB pattern too long/) do
        db.query_one("SELECT CAST(? GLOB ? AS INTEGER)", "a" * 20_000, "a" * 19_999 + "*", as: Int64)
      end
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t (s) VALUES (?)", "a" * 20_000
      # 'a' * 9_998 + '*b' can never match (no trailing b): forces the
      # * backtracking path over the whole 20k subject.
      backtrack_pat = "a" * 9_998 + "*b"
      assert_empty db.query_all("SELECT s FROM t WHERE s GLOB ?", backtrack_pat, as: String)
      # And the matching variant returns the row.
      assert_equal ["a" * 20_000], db.query_all("SELECT s FROM t WHERE s GLOB ?", "a" * 9_999 + "*", as: String)
      # Character-class pattern (DP path) at moderate sizes stays correct.
      assert_equal ["a" * 20_000], db.query_all("SELECT s FROM t WHERE s GLOB ?", "[a]*", as: String)
    end
  end

  # Token cache churn: more distinct bound patterns than the 128-entry
  # cache capacity must stay correct, and a repeated pattern still
  # resolves after the cache clears (mirrors the LIKE cache spec).
  def test_glob_many_distinct_bound_patterns_stay_correct
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('needle0'), ('other')"
      (0...300).each do |i|
        pat = i.zero? ? "needle*" : "nomatch#{i}*"
        rows = db.query_all("SELECT s FROM t WHERE s GLOB ?", pat, as: String)
        assert_equal(i.zero? ? ["needle0"] : [] of String, rows, "pattern #{i}")
      end
      rows = db.query_all("SELECT s FROM t WHERE s GLOB ?", "needle*", as: String)
      assert_equal ["needle0"], rows
      # Class patterns through the same cache churn.
      rows = db.query_all("SELECT s FROM t WHERE s GLOB ?", "[no]*", as: String)
      assert_equal ["needle0", "other"].sort, rows.sort
    end
  end

  def test_like_escape_escaped_percent_and_underscore
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('a%b'), ('axb'), ('a_b'), ('a\\b'), ('ab')"
      assert_equal ["a%b"], db.query_all("SELECT s FROM t WHERE s LIKE 'a\\%b' ESCAPE '\\'", as: String)
      assert_equal ["a_b"], db.query_all("SELECT s FROM t WHERE s LIKE 'a\\_b' ESCAPE '\\'", as: String)
      assert_equal ["a\\b"], db.query_all("SELECT s FROM t WHERE s LIKE 'a\\\\b' ESCAPE '\\'", as: String)
      # Unescaped %/_ still wildcards when ESCAPE is present.
      assert_equal ["a%b", "a\\b", "a_b", "ab", "axb"], db.query_all("SELECT s FROM t WHERE s LIKE 'a%b' ESCAPE '\\'", as: String).sort
      assert_equal ["a%b", "a\\b", "a_b", "axb"], db.query_all("SELECT s FROM t WHERE s LIKE 'a_b' ESCAPE '\\'", as: String).sort
    end
  end

  def test_like_escape_custom_char_and_other_char
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('a%b'), ('a!b'), ('a%bx'), ('100%'), ('100x')"
      assert_equal ["a%b"], db.query_all("SELECT s FROM t WHERE s LIKE 'a!%b' ESCAPE '!'", as: String)
      assert_equal ["100%"], db.query_all("SELECT s FROM t WHERE s LIKE '100!%' ESCAPE '!'", as: String)
      # Escape char itself escaped.
      db.exec "INSERT INTO t VALUES ('a!%b')"
      assert_equal ["a!%b", "a!b"], db.query_all("SELECT s FROM t WHERE s LIKE 'a!!%b' ESCAPE '!'", as: String).sort
      # Escape before a non-special char: escape dropped, char literal.
      db.exec "INSERT INTO t VALUES ('axb'), ('a!xb')"
      assert_equal ["axb"], db.query_all("SELECT s FROM t WHERE s LIKE 'a!xb' ESCAPE '!'", as: String)
    end
  end

  def test_like_escape_not_like_and_where
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('a%b'), ('axb')"
      assert_equal ["axb"], db.query_all("SELECT s FROM t WHERE s NOT LIKE 'a\\%b' ESCAPE '\\'", as: String)
      db.exec "UPDATE t SET s = 'hit' WHERE s LIKE 'a\\%b' ESCAPE '\\'"
      assert_equal ["axb", "hit"], db.query_all("SELECT s FROM t ORDER BY s", as: String)
    end
  end

  def test_like_escape_invalid_length_errors
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('foo')"
      assert_raises_matching(DB::Error, /ESCAPE expression must be a single character/) do
        db.query_all("SELECT s FROM t WHERE s LIKE 'f%' ESCAPE 'ab'", as: String)
      end
      assert_raises_matching(DB::Error, /ESCAPE expression must be a single character/) do
        db.query_all("SELECT s FROM t WHERE s LIKE 'f%' ESCAPE ''", as: String)
      end
    end
  end

  def test_like_escape_null_operands_propagate_null_without_error
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES (NULL), ('foo')"
      assert_equal ["foo"], db.query_all("SELECT s FROM t WHERE s LIKE 'f%' ESCAPE '\\'", as: String)
      assert_empty db.query_all("SELECT s FROM t WHERE s LIKE NULL ESCAPE '\\'", as: String)
      assert_empty db.query_all("SELECT s FROM t WHERE s LIKE 'f%' ESCAPE NULL", as: String)
      assert_empty db.query_all("SELECT s FROM t WHERE NULL LIKE 'f%' ESCAPE 'ab'", as: String)
    end
  end

  def test_like_escape_does_not_change_default_behavior
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('a\\b'), ('ab')"
      # No ESCAPE: backslash is literal, as before.
      assert_equal ["a\\b"], db.query_all("SELECT s FROM t WHERE s LIKE 'a\\b'", as: String)
    end
  end

  def test_many_distinct_bound_patterns_stay_correct
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('needle0')"
      db.exec "INSERT INTO t VALUES ('other')"
      # More distinct patterns than the compiled-pattern cache capacity:
      # results must stay correct even as the cache clears and refills.
      (0...300).each do |i|
        pat = i.zero? ? "needle%" : "nomatch#{i}%"
        rows = db.query_all("SELECT s FROM t WHERE s LIKE ?", pat, as: String)
        assert_equal(i.zero? ? ["needle0"] : [] of String, rows, "pattern #{i}")
      end
      # And a repeated pattern still resolves after the churn.
      rows = db.query_all("SELECT s FROM t WHERE s LIKE ?", "NEEDLE%", as: String)
      assert_equal ["needle0"], rows
    end
  end
end

class SqlStringAndScalarFunctionsRegexpTest < TPDBTest
  def test_matches_pcre_pattern_substring
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('foo123')"
      db.exec "INSERT INTO t VALUES ('bar')"
      rows = db.query_all "SELECT s FROM t WHERE s REGEXP '[0-9]+'", as: String
      assert_equal ["foo123"], rows
    end
  end

  def test_anchors_and_case_sensitive
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('foobar')"
      db.exec "INSERT INTO t VALUES ('barfoo')"
      assert_equal ["foobar"], db.query_all("SELECT s FROM t WHERE s REGEXP '^foo'", as: String)
      assert_empty db.query_all("SELECT s FROM t WHERE s REGEXP 'OOB'", as: String)
      assert_equal ["foobar"], db.query_all("SELECT s FROM t WHERE s REGEXP 'oob'", as: String)
      assert_equal ["barfoo"], db.query_all("SELECT s FROM t WHERE s REGEXP 'foo$'", as: String)
    end
  end

  def test_supports_not_regexp
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('foo123')"
      db.exec "INSERT INTO t VALUES ('bar')"
      rows = db.query_all "SELECT s FROM t WHERE s NOT REGEXP '[0-9]+'", as: String
      assert_equal ["bar"], rows
    end
  end

  def test_returns_null_when_either_operand_null
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES (NULL)"
      db.exec "INSERT INTO t VALUES ('foo')"
      assert_empty db.query_all("SELECT s FROM t WHERE s REGEXP '%'", as: String?)
      assert_empty db.query_all("SELECT s FROM t WHERE s REGEXP NULL", as: String?)
      assert_nil db.query_one("SELECT 'x' REGEXP NULL", as: Int64?)
      assert_nil db.query_one("SELECT NULL REGEXP 'x'", as: Int64?)
    end
  end

  def test_invalid_pattern_raises
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('foo')"
      assert_raises_matching(DB::Error, /invalid REGEXP pattern/) do
        db.query_all("SELECT s FROM t WHERE s REGEXP '['", as: String)
      end
    end
  end

  def test_regexp_function_form_and_non_text_operands
    with_mem_db do |db|
      assert_equal 1_i64, db.query_one("SELECT REGEXP('^a.c$', 'abc')", as: Int64)
      assert_equal 0_i64, db.query_one("SELECT REGEXP('^a.c$', 'abbc')", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT 12345 REGEXP '234'", as: Int64)
      assert_equal 1_i64, db.query_one("SELECT 'foo' REGEXP ?", "f.o", as: Int64)
    end
  end

  def test_in_select_list_and_group_by
    with_mem_db do |db|
      db.exec "CREATE TABLE t (s TEXT)"
      db.exec "INSERT INTO t VALUES ('a1')"
      db.exec "INSERT INTO t VALUES ('a2')"
      db.exec "INSERT INTO t VALUES ('b1')"
      assert_equal [1_i64, 1_i64, 0_i64], db.query_all("SELECT s REGEXP '^a' FROM t ORDER BY s", as: Int64)
      rows = db.query_all "SELECT s REGEXP '^a' AS m, COUNT(*) FROM t GROUP BY s REGEXP '^a' ORDER BY m", as: {Int64, Int64}
      assert_equal [{0_i64, 1_i64}, {1_i64, 2_i64}], rows
    end
  end
end
