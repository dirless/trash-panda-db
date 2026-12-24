module TrashPandaDB::SQL
  # Q-06: truncate attacker SQL embedded in error messages / the
  # slow-query log to ~200 chars and strip control characters, so a huge
  # or ANSI/newline-laden statement cannot flood logs or leak in full to
  # clients. A trailing "..." marks truncation. Defined here (lexer.cr
  # is required before database.cr) so both can use it.
  def self.truncate_sql_for_log(sql : String) : String
    cleaned = String.build do |io|
      sql.each_char do |c|
        io << c unless c.control?
      end
    end
    return cleaned if cleaned.size <= 200
    "#{cleaned[0, 200]}..."
  end

  enum TokenKind
    # Literals
    IntLit; FloatLit; StrLit; HexBlob
    # Names (quoted or bare identifier)
    Ident; QuotedIdent
    # Symbols
    Star; LParen; RParen; Comma; Dot; Eq; Ne; Lt; Gt; Le; Ge; Question; Semicolon; Pipe; Bar; Amp; Tilde; Shl; Shr; Plus; Minus; Slash; Percent
    # Keywords
    KwAnd; KwAs; KwAsc; KwBegin; KwBetween; KwBy; KwCommit; KwCreate; KwCross
    KwAlter
    KwDelete; KwDesc; KwDistinct; KwDrop; KwFrom; KwGroup; KwHaving; KwIf; KwIgnore; KwIndex; KwInner
    KwIn; KwInsert; KwInto; KwIs; KwJoin; KwKey; KwLeft; KwRight; KwFull; KwLimit; KwNot
    KwNull; KwOffset; KwOn; KwOr; KwOrder; KwOuter; KwPrimary
    KwLike; KwGlob; KwRegexp; KwEscape; KwTrue; KwFalse; KwCase; KwWhen; KwThen; KwElse; KwEnd
    KwRelease; KwReplace; KwRollback; KwSavepoint; KwSelect; KwSet
    KwTable; KwTo; KwUpdate; KwVacuum; KwValues; KwWhere
    KwUnion; KwIntersect; KwExcept; KwWith; KwAll
    Eof
  end

  struct Token
    getter kind : TokenKind
    getter value : String

    def initialize(@kind : TokenKind, @value : String); end
  end

  class Lexer
    KEYWORDS = {
      "ALTER"     => TokenKind::KwAlter,
      "AND"       => TokenKind::KwAnd,
      "AS"        => TokenKind::KwAs,
      "ASC"       => TokenKind::KwAsc,
      "BEGIN"     => TokenKind::KwBegin,
      "BY"        => TokenKind::KwBy,
      "COMMIT"    => TokenKind::KwCommit,
      "CREATE"    => TokenKind::KwCreate,
      "DELETE"    => TokenKind::KwDelete,
      "DESC"      => TokenKind::KwDesc,
      "DISTINCT"  => TokenKind::KwDistinct,
      "DROP"      => TokenKind::KwDrop,
      "CROSS"     => TokenKind::KwCross,
      "BETWEEN"   => TokenKind::KwBetween,
      "FROM"      => TokenKind::KwFrom,
      "GROUP"     => TokenKind::KwGroup,
      "HAVING"    => TokenKind::KwHaving,
      "IF"        => TokenKind::KwIf,
      "IGNORE"    => TokenKind::KwIgnore,
      "INDEX"     => TokenKind::KwIndex,
      "INNER"     => TokenKind::KwInner,
      "IN"        => TokenKind::KwIn,
      "INSERT"    => TokenKind::KwInsert,
      "INTO"      => TokenKind::KwInto,
      "IS"        => TokenKind::KwIs,
      "JOIN"      => TokenKind::KwJoin,
      "KEY"       => TokenKind::KwKey,
      "LEFT"      => TokenKind::KwLeft,
      "RIGHT"     => TokenKind::KwRight,
      "FULL"      => TokenKind::KwFull,
      "LIKE"      => TokenKind::KwLike,
      "LIMIT"     => TokenKind::KwLimit,
      "NOT"       => TokenKind::KwNot,
      "NULL"      => TokenKind::KwNull,
      "OFFSET"    => TokenKind::KwOffset,
      "ON"        => TokenKind::KwOn,
      "OR"        => TokenKind::KwOr,
      "ORDER"     => TokenKind::KwOrder,
      "OUTER"     => TokenKind::KwOuter,
      "PRIMARY"   => TokenKind::KwPrimary,
      "REGEXP"    => TokenKind::KwRegexp,
      "RELEASE"   => TokenKind::KwRelease,
      "REPLACE"   => TokenKind::KwReplace,
      "ROLLBACK"  => TokenKind::KwRollback,
      "SAVEPOINT" => TokenKind::KwSavepoint,
      "SELECT"    => TokenKind::KwSelect,
      "SET"       => TokenKind::KwSet,
      "TABLE"     => TokenKind::KwTable,
      "TO"        => TokenKind::KwTo,
      "UPDATE"    => TokenKind::KwUpdate,
      "VACUUM"    => TokenKind::KwVacuum,
      "CASE"      => TokenKind::KwCase,
      "WHEN"      => TokenKind::KwWhen,
      "THEN"      => TokenKind::KwThen,
      "ELSE"      => TokenKind::KwElse,
      "END"       => TokenKind::KwEnd,
      "ESCAPE"    => TokenKind::KwEscape,
      "GLOB"      => TokenKind::KwGlob,
      "TRUE"      => TokenKind::KwTrue,
      "FALSE"     => TokenKind::KwFalse,
      "VALUES"    => TokenKind::KwValues,
      "WHERE"     => TokenKind::KwWhere,
      "UNION"     => TokenKind::KwUnion,
      "INTERSECT" => TokenKind::KwIntersect,
      "EXCEPT"    => TokenKind::KwExcept,
      "WITH"      => TokenKind::KwWith,
      "ALL"       => TokenKind::KwAll,
    }

    def initialize(@sql : String)
      @pos = 0
    end

    # Q-06: SQL embedded in error messages is truncated to ~200 chars and
    # stripped of control characters (newlines/ANSI escapes in attacker
    # SQL must not flood or forge log lines / client errors). Shared with
    # Database's slow-query log via SQL.truncate_sql_for_log.
    def self.truncate_for_error(sql : String) : String
      SQL.truncate_sql_for_log(sql)
    end

    private def sql_preview : String
      SQL.truncate_sql_for_log(@sql)
    end

    def tokenize : Array(Token)
      tokens = Array(Token).new
      loop do
        skip_ws
        break if @pos >= @sql.size
        tok = scan_one
        tokens << tok
        break if tok.kind == TokenKind::Eof
      end
      tokens << Token.new(TokenKind::Eof, "") unless tokens.last?.try(&.kind) == TokenKind::Eof
      tokens
    end

    private def skip_ws : Nil
      while @pos < @sql.size
        c = @sql[@pos]
        if c == ' ' || c == '\t' || c == '\n' || c == '\r'
          @pos += 1
        elsif c == '-' && @pos + 1 < @sql.size && @sql[@pos + 1] == '-'
          @pos += 2
          while @pos < @sql.size && @sql[@pos] != '\n'
            @pos += 1
          end
        elsif c == '/' && @pos + 1 < @sql.size && @sql[@pos + 1] == '*'
          start = @pos
          @pos += 2
          closed = false
          while @pos + 1 < @sql.size
            if @sql[@pos] == '*' && @sql[@pos + 1] == '/'
              @pos += 2
              closed = true
              break
            end
            @pos += 1
          end
          raise DB::Error.new("unterminated block comment at pos #{start} in: #{sql_preview}") unless closed
        else
          break
        end
      end
    end

    private def scan_one : Token
      return Token.new(TokenKind::Eof, "") if @pos >= @sql.size
      c = @sql[@pos]

      return scan_quoted_ident if c == '"'
      return scan_hex_blob      if (c == 'X' || c == 'x') && @pos + 1 < @sql.size && @sql[@pos + 1] == '\''
      return scan_string_lit   if c == '\''
      return scan_number       if c.ascii_number? || (c == '.' && @pos + 1 < @sql.size && @sql[@pos + 1].ascii_number?)

      # '+'/'-' are always operator tokens; a following number is scanned on
      # its own and the parser folds unary minus (parse_unary). Folding the
      # sign into the number token here makes `5-1` lex as `5`, `-1`, which
      # silently drops the subtraction in contexts without an operator loop.

      case c
      when '+' then @pos += 1; Token.new(TokenKind::Plus, "+")
      when '-' then @pos += 1; Token.new(TokenKind::Minus, "-")
      when '/' then @pos += 1; Token.new(TokenKind::Slash, "/")
      when '%' then @pos += 1; Token.new(TokenKind::Percent, "%")
      when '*' then @pos += 1; Token.new(TokenKind::Star, "*")
      when '(' then @pos += 1; Token.new(TokenKind::LParen, "(")
      when ')' then @pos += 1; Token.new(TokenKind::RParen, ")")
      when ',' then @pos += 1; Token.new(TokenKind::Comma, ",")
      when '.' then @pos += 1; Token.new(TokenKind::Dot, ".")
      when '?' then @pos += 1; Token.new(TokenKind::Question, "?")
      when ';' then @pos += 1; Token.new(TokenKind::Semicolon, ";")
      when '='
        @pos += 1
        Token.new(TokenKind::Eq, "=")
      when '!'
        raise DB::Error.new("unexpected '!' at pos #{@pos}") if @pos + 1 >= @sql.size || @sql[@pos + 1] != '='
        @pos += 2
        Token.new(TokenKind::Ne, "!=")
      when '<'
        if @pos + 1 < @sql.size
          case @sql[@pos + 1]
          when '=' then @pos += 2; Token.new(TokenKind::Le, "<=")
          when '>' then @pos += 2; Token.new(TokenKind::Ne, "<>")
          when '<' then @pos += 2; Token.new(TokenKind::Shl, "<<")
          else          @pos += 1; Token.new(TokenKind::Lt, "<")
          end
        else
          @pos += 1; Token.new(TokenKind::Lt, "<")
        end
      when '>'
        if @pos + 1 < @sql.size && @sql[@pos + 1] == '='
          @pos += 2; Token.new(TokenKind::Ge, ">=")
        elsif @pos + 1 < @sql.size && @sql[@pos + 1] == '>'
          @pos += 2; Token.new(TokenKind::Shr, ">>")
        else
          @pos += 1; Token.new(TokenKind::Gt, ">")
        end
      when '|'
        if @pos + 1 < @sql.size && @sql[@pos + 1] == '|'
          @pos += 2; Token.new(TokenKind::Pipe, "||")
        else
          @pos += 1; Token.new(TokenKind::Bar, "|")
        end
      when '&' then @pos += 1; Token.new(TokenKind::Amp, "&")
      when '~' then @pos += 1; Token.new(TokenKind::Tilde, "~")
      else
        return scan_ident if c.ascii_letter? || c == '_'
        raise DB::Error.new("unexpected character '#{c}' (#{c.ord}) at pos #{@pos} in: #{sql_preview}")
      end
    end

    private def scan_quoted_ident : Token
      start_pos = @pos
      @pos += 1  # skip "
      buf = String::Builder.new
      loop do
        raise DB::Error.new("unterminated quoted identifier at pos #{start_pos} in: #{sql_preview}") if @pos >= @sql.size
        c = @sql[@pos]
        if c == '"'
          if @pos + 1 < @sql.size && @sql[@pos + 1] == '"'
            buf << '"'
            @pos += 2
          else
            @pos += 1
            break
          end
        else
          buf << c
          @pos += 1
        end
      end
      Token.new(TokenKind::QuotedIdent, buf.to_s)
    end

    private def scan_hex_blob : Token
      start_pos = @pos
      @pos += 2  # skip X'
      start = @pos
      while @pos < @sql.size && @sql[@pos] != '\''
        @pos += 1
      end
      if @pos >= @sql.size
        raise DB::Error.new("unterminated blob literal at pos #{start_pos} in: #{sql_preview}")
      end
      hex = @sql[start...@pos]
      @pos += 1  # skip closing '
      raise DB::Error.new("odd number of digits in blob literal at pos #{start_pos} in: #{sql_preview}") if hex.size.odd?
      begin
        bytes = hex.hexbytes
      rescue ArgumentError
        raise DB::Error.new("invalid hex digit in blob literal at pos #{start_pos} in: #{sql_preview}")
      end
      Token.new(TokenKind::HexBlob, String.new(bytes))
    end

    private def scan_string_lit : Token
      start_pos = @pos
      @pos += 1  # skip '
      buf = String::Builder.new
      closed = false
      while @pos < @sql.size
        c = @sql[@pos]
        if c == '\''
          if @pos + 1 < @sql.size && @sql[@pos + 1] == '\''
            buf << '\''
            @pos += 2
          else
            @pos += 1
            closed = true
            break
          end
        else
          buf << c
          @pos += 1
        end
      end
      raise DB::Error.new("unterminated string literal at pos #{start_pos} in: #{sql_preview}") unless closed
      Token.new(TokenKind::StrLit, buf.to_s)
    end

    private def scan_number : Token
      start = @pos
      @pos += 1 if @pos < @sql.size && (@sql[@pos] == '+' || @sql[@pos] == '-')
      while @pos < @sql.size && @sql[@pos].ascii_number?
        @pos += 1
      end
      if @pos < @sql.size && @sql[@pos] == '.'
        @pos += 1
        while @pos < @sql.size && @sql[@pos].ascii_number?
          @pos += 1
        end
      end
      if @pos < @sql.size && (@sql[@pos] == 'e' || @sql[@pos] == 'E')
        j = @pos + 1
        j += 1 if j < @sql.size && (@sql[j] == '+' || @sql[j] == '-')
        k = j
        while k < @sql.size && @sql[k].ascii_number?
          k += 1
        end
        @pos = k if k > j
      end
      text = @sql[start...@pos]
      if text.includes?('.') || text.includes?('e') || text.includes?('E')
        Token.new(TokenKind::FloatLit, text)
      else
        Token.new(TokenKind::IntLit, text)
      end
    end

    private def scan_ident : Token
      start = @pos
      while @pos < @sql.size && (@sql[@pos].ascii_alphanumeric? || @sql[@pos] == '_')
        @pos += 1
      end
      text = @sql[start...@pos]
      kind = KEYWORDS[text.upcase]? || TokenKind::Ident
      Token.new(kind, text)
    end
  end
end
