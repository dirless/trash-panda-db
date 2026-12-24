module TrashPandaDB::SQL
  class Parser
    # Recursion budget shared by the expression-precedence chains, unary
    # prefixes (NOT / - / + / ~), parenthesised expressions, function and
    # CASE nesting, IN lists / subqueries, and nested SELECT / WITH /
    # FROM-subquery nesting (Q-01).  Each nesting level is charged once
    # here, whichever descent path reaches it, so a statement such as
    # ~20 KB of '(' cannot recurse until the process aborts with a stack
    # overflow: past the bound the parser raises DB::Error instead.
    #
    # 500 mirrors SQLite's SQLITE_MAX_EXPR_DEPTH headroom (default 1000)
    # with a safety margin for the shallow stacks this engine runs on: a
    # request fiber's stack overflows at roughly 750 nested scalar
    # subqueries and 1000 nested FROM subqueries, so 1000 would still
    # crash there.  Legitimately nested statements use a handful of
    # levels; even generated SQL stays far below 500.
    MAX_DEPTH = 500

    def initialize(@tokens : Array(Token))
      @pos = 0
      @param_idx = 0
      @depth = 0
    end

    # Charges one level of syntactic nesting, raising once the budget is
    # spent.  Always paired with leave_depth in an ensure block.
    private def enter_depth : Nil
      @depth += 1
      if @depth > MAX_DEPTH
        @depth -= 1
        raise DB::Error.new("statement nested too deeply (maximum depth #{MAX_DEPTH} exceeded)")
      end
      nil
    end

    private def leave_depth : Nil
      @depth -= 1
      nil
    end

    def parse : AST::Stmt
      stmt = parse_stmt
      while peek.kind == TokenKind::Semicolon
        consume(TokenKind::Semicolon)
      end
      unless peek.kind == TokenKind::Eof
        raise DB::Error.new("unexpected trailing token '#{peek.value}' (#{peek.kind}) after statement; only a single statement is allowed")
      end
      stmt
    end

    private def parse_stmt : AST::Stmt
      case peek.kind
      when TokenKind::KwWith     then parse_with
      when TokenKind::KwCreate   then parse_create
      when TokenKind::KwAlter    then parse_alter
      when TokenKind::KwInsert   then parse_insert
      when TokenKind::KwSelect   then parse_select
      when TokenKind::KwUpdate   then parse_update
      when TokenKind::KwDelete   then parse_delete
      when TokenKind::KwDrop     then parse_drop
      when TokenKind::KwVacuum   then advance; AST::Vacuum.new
      when TokenKind::KwBegin
        advance
        if peek.kind == TokenKind::Ident && {"IMMEDIATE", "DEFERRED", "EXCLUSIVE"}.includes?(peek.value.upcase)
          advance
        end
        advance if peek.kind == TokenKind::Ident && peek.value.upcase == "TRANSACTION"
        AST::Begin.new
      when TokenKind::KwCommit
        advance
        advance if peek.kind == TokenKind::Ident && peek.value.upcase == "TRANSACTION"
        AST::Commit.new
      when TokenKind::KwRollback then parse_rollback
      when TokenKind::KwSavepoint    then parse_savepoint
      when TokenKind::KwRelease      then parse_release_savepoint
      when TokenKind::Ident
        case peek.value.upcase
        when "PRAGMA"
          advance # consume PRAGMA
          return parse_pragma
        when "EXPLAIN"
          advance  # consume EXPLAIN
          # optional QUERY PLAN
          if peek.kind == TokenKind::Ident && peek.value.upcase == "QUERY"
            advance
            advance if peek.kind == TokenKind::Ident && peek.value.upcase == "PLAN"
          end
          sel = parse_select_or_with
          return AST::Explain.new(sel)
        end
        raise DB::Error.new("unexpected token '#{peek.value}' (#{peek.kind})")
      else
        raise DB::Error.new("unexpected token '#{peek.value}' (#{peek.kind})")
      end
    end

    # PRAGMA <name>; PRAGMA <name> = <value>; PRAGMA <name>(<value>); PRAGMA <name> = '<value>'
    private def parse_with : AST::With
      enter_depth
      begin
        parse_with_body
      ensure
        leave_depth
      end
    end

    private def parse_with_body : AST::With
      consume(TokenKind::KwWith)
      recursive = false
      if peek.kind == TokenKind::Ident && peek.value.upcase == "RECURSIVE"
        advance
        recursive = true
      end
      ctes = Array(AST::CteDef).new
      loop do
        name = consume_ident
        cols = [] of String
        if peek.kind == TokenKind::LParen
          advance
          cols << consume_ident
          while peek.kind == TokenKind::Comma
            advance
            cols << consume_ident
          end
          consume(TokenKind::RParen)
        end
        expect_ident("AS")
        consume(TokenKind::LParen)
        query = parse_select
        consume(TokenKind::RParen)
        ctes << AST::CteDef.new(name, cols, query)
        break if peek.kind != TokenKind::Comma
        advance
      end
      inner = case peek.kind
              when TokenKind::KwSelect then parse_select
              when TokenKind::KwInsert then parse_insert
              when TokenKind::KwUpdate then parse_update
              when TokenKind::KwDelete then parse_delete
              else raise DB::Error.new("expected SELECT, INSERT, UPDATE or DELETE after WITH clause, got '#{peek.value}'")
              end
      AST::With.new(ctes, recursive, inner)
    end

    private def parse_pragma : AST::Pragma
      raise DB::Error.new("expected pragma name after PRAGMA") unless peek.kind == TokenKind::Ident || peek.kind == TokenKind::QuotedIdent
      name = consume_ident.downcase
      arg : String? = nil
      if peek.kind == TokenKind::Eq
        advance
        arg = pragma_value
      elsif peek.kind == TokenKind::LParen
        advance
        arg = pragma_value unless peek.kind == TokenKind::RParen
        consume(TokenKind::RParen)
      end
      unless peek.kind == TokenKind::Semicolon || peek.kind == TokenKind::Eof
        raise DB::Error.new("unexpected token '#{peek.value}' in PRAGMA statement")
      end
      AST::Pragma.new(name, arg)
    end

    private def pragma_value : String
      case peek.kind
      when TokenKind::StrLit then v = peek.value; advance; v
      when TokenKind::IntLit, TokenKind::FloatLit then v = peek.value; advance; v
      when TokenKind::Minus
        advance
        v = "-" + peek.value; advance; v
      else
        v = consume_ident; v
      end
    end

    # ── CREATE TABLE / CREATE INDEX ───────────────────────────────────────────

    private def parse_create : AST::Stmt
      consume(TokenKind::KwCreate)
      unique = false
      if peek.kind == TokenKind::Ident && peek.value.upcase == "UNIQUE"
        advance
        unique = true
      end
      if peek.kind == TokenKind::KwIndex
        advance
        parse_create_index(unique)
      else
        raise DB::Error.new("expected INDEX or TABLE after CREATE#{unique ? " UNIQUE" : ""}") if unique
        expect_ident("TABLE")
        parse_create_table_body
      end
    end

    private def parse_create_table_body : AST::CreateTable
      if_not_exists = false
      if peek.kind == TokenKind::KwIf
        advance
        expect_ident("NOT")
        expect_ident("EXISTS")
        if_not_exists = true
      end
      tbl = consume_ident
      consume(TokenKind::LParen)

      col_defs = Array(AST::ColDef).new
      table_pk = Array(String).new

      loop do
        if peek.kind == TokenKind::KwPrimary
          # table-level PRIMARY KEY(col, ...)
          advance
          consume_kw(TokenKind::KwKey)
          consume(TokenKind::LParen)
          table_pk << consume_ident
          while peek.kind == TokenKind::Comma
            advance
            table_pk << consume_ident
          end
          consume(TokenKind::RParen)
        else
          col_defs << parse_col_def
        end
        break if peek.kind != TokenKind::Comma
        advance
        break if peek.kind == TokenKind::RParen
      end

      consume(TokenKind::RParen)
      AST::CreateTable.new(tbl, if_not_exists, col_defs, table_pk)
    end

    private def parse_col_def : AST::ColDef
      name = consume_ident
      type_str = consume_ident  # VARCHAR, INTEGER, TEXT, BLOB, REAL, etc.
      # absorb any extra type tokens (e.g., "VARCHAR(255)")
      if peek.kind == TokenKind::LParen
        advance
        while peek.kind != TokenKind::RParen && peek.kind != TokenKind::Eof
          advance
        end
        consume(TokenKind::RParen)
      end

      not_null = false
      pk = false
      unique = false
      autoincrement = false
      default_expr : AST::Expr? = nil
      check_expr : AST::Expr? = nil
      references : Tuple(String, String?)? = nil

      loop do
        case peek.kind
        when TokenKind::KwNull
          advance
        when TokenKind::KwNot
          advance
          consume_kw(TokenKind::KwNull)
          not_null = true
        when TokenKind::KwPrimary
          advance
          consume_kw(TokenKind::KwKey)
          pk = true
        when TokenKind::Ident
          case peek.value.upcase
          when "DEFAULT"
            advance
            default_expr = parse_expr
          when "CHECK"
            advance
            raise DB::Error.new("expected '(' after CHECK") unless peek.kind == TokenKind::LParen
            advance
            check_expr = parse_expr
            consume(TokenKind::RParen)
          when "REFERENCES"
            advance
            ref_tbl = consume_ident
            ref_col : String? = nil
            if peek.kind == TokenKind::LParen
              advance
              ref_col = consume_ident
              consume(TokenKind::RParen)
            end
            references = {ref_tbl, ref_col}
            # Absorb trailing referential-action clauses (stored schema
            # carries the target only; this engine has no FK enforcement).
            loop do
              case peek.kind
              when TokenKind::KwOn
                advance
                advance # DELETE/UPDATE
                consume_ident # CASCADE/RESTRICT/SET NULL/NO ACTION (absorbs first word)
                advance if peek.kind == TokenKind::Ident && {"NULL", "ACTION"}.includes?(peek.value.upcase)
              when TokenKind::Ident
                case peek.value.upcase
                when "MATCH"
                  advance; consume_ident
                when "DEFERRABLE"
                  advance
                  if peek.kind == TokenKind::Ident && peek.value.upcase == "INITIALLY"
                    advance; consume_ident
                  end
                when "INITIALLY"
                  advance; consume_ident
                else break
                end
              else break
              end
            end
          when "UNIQUE"
            advance
            unique = true
          when "AUTOINCREMENT"
            advance
            autoincrement = true
          when "COLLATE"
            advance
            consume_ident # collation name; accepted, text ordering is binary here
          else
            break
          end
        else
          break
        end
      end

      AST::ColDef.new(name, type_str, not_null, pk, unique, default_expr, check_expr, references, autoincrement)
    end

    private def skip_paren_group : Nil
      consume(TokenKind::LParen)
      depth = 1
      while depth > 0 && peek.kind != TokenKind::Eof
        depth += 1 if peek.kind == TokenKind::LParen
        depth -= 1 if peek.kind == TokenKind::RParen
        advance
      end
    end

    # ── INSERT ────────────────────────────────────────────────────────────────

    private def parse_insert : AST::Insert
      consume(TokenKind::KwInsert)

      conflict = AST::Insert::Conflict::Abort
      if peek.kind == TokenKind::KwOr
        advance
        case peek.kind
        when TokenKind::KwReplace then advance; conflict = AST::Insert::Conflict::Replace
        when TokenKind::KwIgnore  then advance; conflict = AST::Insert::Conflict::Ignore
        else raise DB::Error.new("expected REPLACE or IGNORE after INSERT OR")
        end
      end

      consume(TokenKind::KwInto)
      tbl = consume_ident

      col_names = Array(String).new
      if peek.kind == TokenKind::LParen
        advance
        col_names << consume_ident
        while peek.kind == TokenKind::Comma
          advance
          col_names << consume_ident
        end
        consume(TokenKind::RParen)
      end

      value_rows = Array(Array(AST::Expr)).new
      sel_stmt : AST::SelectStmt? = nil
      if peek.kind == TokenKind::KwSelect || peek.kind == TokenKind::KwWith
        sel_stmt = (peek.kind == TokenKind::KwWith) ? parse_select_or_with : parse_select
      else
        expect_ident("VALUES")
        loop do
          consume(TokenKind::LParen)
          row = [parse_expr]
          while peek.kind == TokenKind::Comma
            advance
            row << parse_expr
          end
          consume(TokenKind::RParen)
          value_rows << row
          break if peek.kind != TokenKind::Comma
          advance
        end
      end

      on_conflict_cols = [] of String
      on_conflict_updates = [] of Tuple(String, AST::Expr)
      on_conflict_where = nil.as(AST::Expr?)
      on_conflict_nothing = false
      if peek.kind == TokenKind::KwOn
        advance  # ON
        expect_ident("CONFLICT")
        consume(TokenKind::LParen)
        on_conflict_cols << consume_ident
        while peek.kind == TokenKind::Comma
          advance; on_conflict_cols << consume_ident
        end
        consume(TokenKind::RParen)
        expect_ident("DO")
        if peek.kind == TokenKind::Ident && peek.value.upcase == "NOTHING"
          advance
          on_conflict_nothing = true
        else
          consume(TokenKind::KwUpdate)
          consume(TokenKind::KwSet)
          loop do
            col = consume_ident
            consume(TokenKind::Eq)
            on_conflict_updates << {col, parse_expr}
            break if peek.kind != TokenKind::Comma
            advance
          end
          if peek.kind == TokenKind::KwWhere
            advance
            on_conflict_where = parse_expr
          end
        end
      end

      returning = parse_returning
      AST::Insert.new(conflict, tbl, col_names, value_rows, on_conflict_cols, on_conflict_updates, on_conflict_where, on_conflict_nothing, returning, sel_stmt)
    end

    def parse_expr_public : AST::Expr
      parse_expr
    end

    # ── SELECT ────────────────────────────────────────────────────────────────

    private def parse_select : AST::SelectStmt
      enter_depth
      begin
        parse_select_body
      ensure
        leave_depth
      end
    end

    private def parse_select_body : AST::SelectStmt
      left = parse_simple_select(no_order_limit: true)
      loop do
        op = case peek.kind
             when TokenKind::KwUnion
               advance
               if peek.kind == TokenKind::KwAll
                 advance
                 AST::CompoundOp::UnionAll
               else
                 AST::CompoundOp::Union
               end
             when TokenKind::KwIntersect then advance; AST::CompoundOp::Intersect
             when TokenKind::KwExcept    then advance; AST::CompoundOp::Except
             else break
             end
        right = parse_simple_select(no_order_limit: true)
        left = AST::CompoundSelect.new(left, op, right)
      end
      if left.is_a?(AST::CompoundSelect)
        if peek.kind == TokenKind::KwOrder || peek.kind == TokenKind::KwLimit
          order_by = parse_trailing_order_by
          limit_expr, offset_expr = parse_trailing_limit
          left = AST::CompoundSelect.new(left.left, left.op, left.right, order_by, limit_expr, offset_expr)
        end
      elsif sel = left.as?(AST::Select)
        if peek.kind == TokenKind::KwOrder || peek.kind == TokenKind::KwLimit
          order_by = parse_trailing_order_by
          limit_expr, offset_expr = parse_trailing_limit
          left = AST::Select.new(sel.sel_cols, sel.distinct, sel.from_tbl, sel.from_alias, sel.from_subquery, sel.joins, sel.where_expr, sel.group_by, sel.having_expr, order_by, limit_expr, offset_expr)
        end
      end
      left
    end

    private def parse_select_or_with : AST::SelectStmt
      return parse_select unless peek.kind == TokenKind::KwWith
      w = parse_with
      sel = w.stmt.as?(AST::SelectStmt) || raise DB::Error.new("WITH clause in subquery must end with SELECT")
      AST::WithSelect.new(w.ctes, w.recursive, sel)
    end

    private def parse_trailing_order_by : Array(AST::OrderItem)
      return [] of AST::OrderItem unless peek.kind == TokenKind::KwOrder
      left_order_by
    end

    private def left_order_by : Array(AST::OrderItem)
      advance
      consume_kw(TokenKind::KwBy)
      items = [parse_order_item]
      while peek.kind == TokenKind::Comma
        advance
        items << parse_order_item
      end
      items
    end

    private def parse_trailing_limit : Tuple(AST::Expr?, AST::Expr?)
      return {nil, nil} unless peek.kind == TokenKind::KwLimit
      advance
      limit_expr = parse_expr
      offset_expr : AST::Expr? = nil
      if peek.kind == TokenKind::Comma
        advance
        offset_expr = limit_expr
        limit_expr = parse_expr
      elsif peek.kind == TokenKind::KwOffset
        advance
        offset_expr = parse_expr
      end
      {limit_expr, offset_expr}
    end

    private def parse_simple_select(no_order_limit : Bool = false) : AST::Select
      consume(TokenKind::KwSelect)

      distinct = false
      if peek.kind == TokenKind::KwDistinct
        advance
        distinct = true
      end

      sel_cols = parse_select_cols
      from_tbl = nil
      from_alias = nil
      from_subquery = nil
      joins = Array(AST::JoinClause).new

      if peek.kind == TokenKind::KwFrom
        advance
        if peek.kind == TokenKind::LParen
          # Sub-select in FROM: (SELECT ...) AS alias
          advance
          from_subquery = (peek.kind == TokenKind::KwWith) ? parse_select_or_with : parse_select
          consume(TokenKind::RParen)
          if peek.kind == TokenKind::KwAs
            advance
            from_alias = consume_ident
          elsif peek.kind == TokenKind::Ident || peek.kind == TokenKind::QuotedIdent
            from_alias = advance.value
          end
          joins = parse_join_clauses
        else
          from_tbl = consume_ident
          from_alias = parse_table_alias
          joins = parse_join_clauses
        end
      end

      where_expr = nil
      if peek.kind == TokenKind::KwWhere
        advance
        where_expr = parse_expr
      end

      group_by = Array(AST::Expr).new
      if peek.kind == TokenKind::KwGroup
        advance
        consume_kw(TokenKind::KwBy)
        group_by << parse_expr
        while peek.kind == TokenKind::Comma
          advance
          group_by << parse_expr
        end
      end

      having_expr = nil
      if peek.kind == TokenKind::KwHaving
        advance
        having_expr = parse_expr
      end

      order_by = Array(AST::OrderItem).new
      if !no_order_limit && peek.kind == TokenKind::KwOrder
        advance
        consume_kw(TokenKind::KwBy)
        order_by << parse_order_item
        while peek.kind == TokenKind::Comma
          advance
          order_by << parse_order_item
        end
      end

      limit_expr = nil
      offset_expr = nil
      if !no_order_limit && peek.kind == TokenKind::KwLimit
        advance
        limit_expr = parse_expr
        if peek.kind == TokenKind::Comma
          # MySQL/SQLite form LIMIT offset, count == LIMIT count OFFSET offset
          advance
          offset_expr = limit_expr
          limit_expr = parse_expr
        elsif peek.kind == TokenKind::KwOffset
          advance
          offset_expr = parse_expr
        end
      end

      AST::Select.new(sel_cols, distinct, from_tbl, from_alias, from_subquery, joins, where_expr, group_by, having_expr, order_by, limit_expr, offset_expr)
    end

    private def parse_order_item : AST::OrderItem
      expr = parse_expr
      asc = true
      if peek.kind == TokenKind::KwAsc
        advance
      elsif peek.kind == TokenKind::KwDesc
        advance; asc = false
      end
      nulls_first : Bool? = nil
      if peek.kind == TokenKind::Ident && peek.value.upcase == "NULLS"
        advance
        case peek.value.upcase
        when "FIRST"
          advance; nulls_first = true
        when "LAST"
          advance; nulls_first = false
        else
          raise DB::Error.new("expected FIRST or LAST after NULLS in ORDER BY, got '#{peek.value}'")
        end
      end
      AST::OrderItem.new(expr, asc, nulls_first)
    end

    # Consumes an optional table alias (AS alias or bare identifier).
    private def parse_table_alias : String?
      if peek.kind == TokenKind::KwAs
        advance
        return consume_ident
      end
      # Only consume a plain Ident as an implicit alias — never a keyword.
      if peek.kind == TokenKind::Ident && !{"RETURNING", "CONFLICT", "USING"}.includes?(peek.value.upcase)
        return advance.value
      end
      nil
    end

    private def parse_select_cols : Array(AST::SelCol)
      cols = Array(AST::SelCol).new

      cols << parse_one_sel_col
      while peek.kind == TokenKind::Comma
        advance
        cols << parse_one_sel_col
      end
      cols
    end

    private def parse_one_sel_col : AST::SelCol
      expr = parse_sel_expr
      alias_name = nil
      if peek.kind == TokenKind::KwAs
        advance
        alias_name = consume_ident
      elsif peek.kind == TokenKind::Ident && !next_is_comma_or_from_or_end && !{"RETURNING", "CONFLICT", "USING"}.includes?(peek.value.upcase)
        # bare alias without AS
        alias_name = advance.value
      end
      AST::SelCol.new(expr, alias_name)
    end

    # Parses an expression in a SELECT column position. A leading bare or
    # qualified star is a select-list wildcard, returned directly; every
    # other primary continues through the normal precedence chain so
    # `v + 1`, `count(*) + 1`, `a || 'x'` and `v = 1` are not truncated to
    # their first identifier. The precedence chain
    # (parse_or/and/comparison/bit_or/bit_and/shift/additive/
    # multiplicative/concat/unary/primary) has no entry point seeded with an
    # already-parsed primary, so the continue_* methods below mirror each
    # level's operator loop seeded with that primary and otherwise reuse
    # the parse_* methods for right-hand operands, keeping precedence and
    # associativity identical to parse_expr everywhere else.
    private def parse_sel_expr : AST::Expr
      if peek.kind == TokenKind::Star
        advance
        return AST::Star.new
      end
      if (peek.kind == TokenKind::Ident || peek.kind == TokenKind::QuotedIdent) && star_follows_dot?
        name = peek.value
        advance
        advance
        advance
        return AST::QualifiedStar.new(name)
      end
      return parse_expr if peek.kind == TokenKind::Minus || peek.kind == TokenKind::Plus || peek.kind == TokenKind::Tilde || peek.kind == TokenKind::KwNot
      continue_sel_expr(parse_primary)
    end

    private def star_follows_dot? : Bool
      tok1 = @tokens[@pos + 1]?
      tok2 = @tokens[@pos + 2]?
      !tok1.nil? && tok1.kind == TokenKind::Dot && !tok2.nil? && tok2.kind == TokenKind::Star
    end

    # OR/AND levels seeded with `left`, mirroring parse_or/parse_and.
    # Comparison is non-looping in parse_comparison; keep that shape so a
    # chained comparison is caught by the trailing-token check in #parse.
    private def continue_sel_expr(left : AST::Expr) : AST::Expr
      left = continue_comparison(left)
      while peek.kind == TokenKind::KwAnd
        advance
        left = AST::BinOp.new(AST::BinOp::Op::And, left, parse_not)
      end
      while peek.kind == TokenKind::KwOr
        advance
        left = AST::BinOp.new(AST::BinOp::Op::Or, left, parse_and_tail)
      end
      left
    end

    private def parse_and_tail : AST::Expr
      left = parse_not
      while peek.kind == TokenKind::KwAnd
        advance
        left = AST::BinOp.new(AST::BinOp::Op::And, left, parse_not)
      end
      left
    end

    # Comparison level seeded with `left`, mirroring parse_comparison.
    private def continue_comparison(left : AST::Expr) : AST::Expr
      left = continue_below_comparison(left)
      case peek.kind
      when TokenKind::Eq
        advance; AST::BinOp.new(AST::BinOp::Op::Eq, left, parse_bit_or)
      when TokenKind::Ne
        advance; AST::BinOp.new(AST::BinOp::Op::Ne, left, parse_bit_or)
      when TokenKind::Lt
        advance; AST::BinOp.new(AST::BinOp::Op::Lt, left, parse_bit_or)
      when TokenKind::Gt
        advance; AST::BinOp.new(AST::BinOp::Op::Gt, left, parse_bit_or)
      when TokenKind::Le
        advance; AST::BinOp.new(AST::BinOp::Op::Le, left, parse_bit_or)
      when TokenKind::Ge
        advance; AST::BinOp.new(AST::BinOp::Op::Ge, left, parse_bit_or)
      when TokenKind::KwIs
        advance
        if peek.kind == TokenKind::KwNot
          advance
          consume_kw(TokenKind::KwNull)
          AST::IsNull.new(left, negated: true)
        else
          consume_kw(TokenKind::KwNull)
          AST::IsNull.new(left, negated: false)
        end
      when TokenKind::KwBetween
        advance
        lo = parse_bit_or
        consume_kw(TokenKind::KwAnd)
        hi = parse_bit_or
        AST::BinOp.new(AST::BinOp::Op::And, AST::BinOp.new(AST::BinOp::Op::Ge, left, lo), AST::BinOp.new(AST::BinOp::Op::Le, left, hi))
      when TokenKind::KwIn
        advance
        parse_in_rhs(left, negated: false)
      when TokenKind::KwLike
        advance
        pattern = parse_bit_or
        escape = nil.as(AST::Expr?)
        if peek.kind == TokenKind::KwEscape
          advance
          escape = parse_bit_or
        end
        AST::LikeExpr.new(left, pattern, negated: false, escape: escape)
      when TokenKind::KwGlob
        advance
        AST::LikeExpr.new(left, parse_bit_or, negated: false, glob: true)
      when TokenKind::KwRegexp
        advance
        AST::LikeExpr.new(left, parse_bit_or, negated: false, regexp: true)
      when TokenKind::KwNot
        saved = @pos
        advance
        if peek.kind == TokenKind::KwIn
          advance
          parse_in_rhs(left, negated: true)
        elsif peek.kind == TokenKind::KwLike
          advance
          pattern = parse_bit_or
          escape = nil.as(AST::Expr?)
          if peek.kind == TokenKind::KwEscape
            advance
            escape = parse_bit_or
          end
          AST::LikeExpr.new(left, pattern, negated: true, escape: escape)
        elsif peek.kind == TokenKind::KwGlob
          advance
          AST::LikeExpr.new(left, parse_bit_or, negated: true, glob: true)
        elsif peek.kind == TokenKind::KwRegexp
          advance
          AST::LikeExpr.new(left, parse_bit_or, negated: true, regexp: true)
        elsif peek.kind == TokenKind::KwBetween
          advance
          lo = parse_bit_or
          consume_kw(TokenKind::KwAnd)
          hi = parse_bit_or
          AST::BinOp.new(AST::BinOp::Op::Or, AST::BinOp.new(AST::BinOp::Op::Lt, left, lo), AST::BinOp.new(AST::BinOp::Op::Gt, left, hi))
        else
          @pos = saved
          left
        end
      else
        left
      end
    end

    # Bitwise/shift/additive/multiplicative/concat levels seeded with
    # `left`, mirroring parse_bit_or through parse_concat.
    private def continue_below_comparison(left : AST::Expr) : AST::Expr
      left = continue_bit_and(left)
      while peek.kind == TokenKind::Bar
        advance
        left = AST::BinOp.new(AST::BinOp::Op::BitOr, left, parse_bit_and)
      end
      left
    end

    private def continue_bit_and(left : AST::Expr) : AST::Expr
      left = continue_shift(left)
      while peek.kind == TokenKind::Amp
        advance
        left = AST::BinOp.new(AST::BinOp::Op::BitAnd, left, parse_shift)
      end
      left
    end

    private def continue_shift(left : AST::Expr) : AST::Expr
      left = continue_additive(left)
      loop do
        case peek.kind
        when TokenKind::Shl
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Shl, left, parse_additive)
        when TokenKind::Shr
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Shr, left, parse_additive)
        else
          break
        end
      end
      left
    end

    private def continue_additive(left : AST::Expr) : AST::Expr
      left = continue_multiplicative(left)
      loop do
        case peek.kind
        when TokenKind::Plus
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Add, left, parse_multiplicative)
        when TokenKind::Minus
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Sub, left, parse_multiplicative)
        else
          break
        end
      end
      left
    end

    private def continue_multiplicative(left : AST::Expr) : AST::Expr
      left = continue_concat(left)
      loop do
        case peek.kind
        when TokenKind::Star
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Mul, left, parse_concat)
        when TokenKind::Slash
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Div, left, parse_concat)
        when TokenKind::Percent
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Mod, left, parse_concat)
        else
          break
        end
      end
      left
    end

    private def continue_concat(left : AST::Expr) : AST::Expr
      while peek.kind == TokenKind::Pipe
        advance
        left = AST::BinOp.new(AST::BinOp::Op::Concat, left, parse_unary)
      end
      left
    end

    private def parse_join_clauses : Array(AST::JoinClause)
      joins = Array(AST::JoinClause).new
      loop do
        join_type = case peek.kind
        when TokenKind::KwJoin
          advance
          AST::JoinClause::Type::Inner
        when TokenKind::KwInner
          advance
          consume_kw(TokenKind::KwJoin)
          AST::JoinClause::Type::Inner
        when TokenKind::KwLeft
          advance
          advance if peek.kind == TokenKind::KwOuter
          consume_kw(TokenKind::KwJoin)
          AST::JoinClause::Type::Left
        when TokenKind::KwRight
          advance
          advance if peek.kind == TokenKind::KwOuter
          consume_kw(TokenKind::KwJoin)
          AST::JoinClause::Type::Right
        when TokenKind::KwFull
          advance
          advance if peek.kind == TokenKind::KwOuter
          consume_kw(TokenKind::KwJoin)
          AST::JoinClause::Type::Full
        when TokenKind::KwCross
          advance
          consume_kw(TokenKind::KwJoin)
          AST::JoinClause::Type::Cross
        else
          break
        end
        j_tbl = consume_ident
        j_alias = parse_table_alias
        on_expr = nil
        if peek.kind == TokenKind::KwOn
          advance
          on_expr = parse_expr
        end
        joins << AST::JoinClause.new(join_type, j_tbl, j_alias, on_expr)
      end
      joins
    end

    # ── UPDATE ────────────────────────────────────────────────────────────────

    private def parse_update : AST::Update
      consume(TokenKind::KwUpdate)
      tbl = consume_ident
      consume_kw(TokenKind::KwSet)

      assignments = Array(Tuple(String, AST::Expr)).new
      col = consume_ident
      consume(TokenKind::Eq)
      val = parse_expr
      assignments << {col, val}
      while peek.kind == TokenKind::Comma
        advance
        c2 = consume_ident
        consume(TokenKind::Eq)
        v2 = parse_expr
        assignments << {c2, v2}
      end

      from_joins = Array(AST::JoinClause).new
      if peek.kind == TokenKind::KwFrom
        advance
        j_tbl = consume_ident
        j_alias = parse_table_alias
        from_joins << AST::JoinClause.new(AST::JoinClause::Type::Inner, j_tbl, j_alias, nil)
        from_joins.concat(parse_join_clauses)
      end

      where_expr = nil
      if peek.kind == TokenKind::KwWhere
        advance
        where_expr = parse_expr
      end

      returning = parse_returning
      AST::Update.new(tbl, assignments, from_joins, where_expr, returning)
    end

    # ── DELETE ────────────────────────────────────────────────────────────────

    private def parse_delete : AST::Delete
      consume(TokenKind::KwDelete)
      consume(TokenKind::KwFrom)
      tbl = consume_ident

      using_joins = Array(AST::JoinClause).new
      if peek.kind == TokenKind::Ident && peek.value.upcase == "USING"
        advance
        j_tbl = consume_ident
        j_alias = parse_table_alias
        using_joins << AST::JoinClause.new(AST::JoinClause::Type::Inner, j_tbl, j_alias, nil)
        using_joins.concat(parse_join_clauses)
      end

      where_expr = nil
      if peek.kind == TokenKind::KwWhere
        advance
        where_expr = parse_expr
      end

      returning = parse_returning
      AST::Delete.new(tbl, using_joins, where_expr, returning)
    end

    # ── CREATE INDEX ──────────────────────────────────────────────────────────

    private def parse_create_index(unique : Bool) : AST::CreateIndex
      if_not_exists = false
      if peek.kind == TokenKind::KwIf
        advance
        expect_ident("NOT")
        expect_ident("EXISTS")
        if_not_exists = true
      end
      name = consume_ident
      consume_kw(TokenKind::KwOn)
      tbl = consume_ident
      consume(TokenKind::LParen)
      cols = [consume_ident]
      while peek.kind == TokenKind::Comma
        advance
        cols << consume_ident
      end
      consume(TokenKind::RParen)
      AST::CreateIndex.new(name, if_not_exists, tbl, cols, unique)
    end

    # ── DROP TABLE / DROP INDEX ───────────────────────────────────────────────

    private def parse_drop : AST::Stmt
      consume(TokenKind::KwDrop)
      if peek.kind == TokenKind::KwIndex
        advance
        parse_drop_index_body
      else
        consume_kw(TokenKind::KwTable)
        parse_drop_table_body
      end
    end

    private def parse_drop_table_body : AST::DropTable
      if_exists = false
      if peek.kind == TokenKind::KwIf
        advance
        expect_ident("EXISTS")
        if_exists = true
      end
      tbl = consume_ident
      AST::DropTable.new(tbl, if_exists)
    end

    private def parse_drop_index_body : AST::DropIndex
      if_exists = false
      if peek.kind == TokenKind::KwIf
        advance
        expect_ident("EXISTS")
        if_exists = true
      end
      name = consume_ident
      AST::DropIndex.new(name, if_exists)
    end

    # ── ALTER TABLE ───────────────────────────────────────────────────────────

    private def parse_alter : AST::AlterTable
      consume(TokenKind::KwAlter)
      expect_ident("TABLE")
      tbl = consume_ident
      cmd = parse_alter_cmd
      AST::AlterTable.new(tbl, cmd)
    end

    private def parse_alter_cmd : AST::AlterCmd
      if peek.kind == TokenKind::Ident && peek.value.upcase == "ADD"
        advance
        # optional COLUMN keyword
        advance if peek.kind == TokenKind::Ident && peek.value.upcase == "COLUMN"
        col_def = parse_col_def
        return AST::AlterAddColumn.new(col_def)
      end

      if peek.kind == TokenKind::KwDrop
        advance
        # optional COLUMN keyword
        advance if peek.kind == TokenKind::Ident && peek.value.upcase == "COLUMN"
        col = consume_ident
        return AST::AlterDropColumn.new(col)
      end

      if peek.kind == TokenKind::Ident && peek.value.upcase == "RENAME"
        advance
        if peek.kind == TokenKind::KwTo
          advance
          new_name = consume_ident
          return AST::AlterRenameTo.new(new_name)
        end
        # optional COLUMN keyword
        advance if peek.kind == TokenKind::Ident && peek.value.upcase == "COLUMN"
        old_col = consume_ident
        consume_kw(TokenKind::KwTo)
        new_col = consume_ident
        return AST::AlterRenameColumn.new(old_col, new_col)
      end

      raise DB::Error.new("expected ADD, DROP, or RENAME after ALTER TABLE #{peek.value}")
    end

    # ── ROLLBACK / SAVEPOINT ──────────────────────────────────────────────────

    private def parse_rollback : AST::Stmt
      consume(TokenKind::KwRollback)
      advance if peek.kind == TokenKind::Ident && peek.value.upcase == "TRANSACTION"
      if peek.kind == TokenKind::KwTo
        advance
        # optional SAVEPOINT keyword
        advance if peek.kind == TokenKind::KwSavepoint
        name = consume_ident
        return AST::RollbackTo.new(name)
      end
      AST::Rollback.new
    end

    private def parse_savepoint : AST::Savepoint
      consume(TokenKind::KwSavepoint)
      AST::Savepoint.new(consume_ident)
    end

    private def parse_release_savepoint : AST::ReleaseSavepoint
      consume(TokenKind::KwRelease)
      advance if peek.kind == TokenKind::KwSavepoint  # optional SAVEPOINT keyword
      AST::ReleaseSavepoint.new(consume_ident)
    end

    # ── Expressions ───────────────────────────────────────────────────────────

    private def parse_expr : AST::Expr
      parse_or
    end

    private def parse_or : AST::Expr
      left = parse_and
      while peek.kind == TokenKind::KwOr
        advance
        right = parse_and
        left = AST::BinOp.new(AST::BinOp::Op::Or, left, right)
      end
      left
    end

    private def parse_and : AST::Expr
      left = parse_not
      while peek.kind == TokenKind::KwAnd
        advance
        right = parse_not
        left = AST::BinOp.new(AST::BinOp::Op::And, left, right)
      end
      left
    end

    private def parse_not : AST::Expr
      if peek.kind == TokenKind::KwNot
        advance
        enter_depth
        begin
          return AST::UnaryNot.new(parse_not)
        ensure
          leave_depth
        end
      end
      parse_comparison
    end

    # ── Arithmetic (additive / multiplicative / unary) ──────────────────────

    # ── Arithmetic (bitwise / additive / multiplicative / unary) ────────────
    # SQLite ladder (low->high): OR, AND, comparisons, |, &, << >>, + -, * / %,
    # ||, unary + - ~. parse_concat sits between parse_multiplicative and
    # parse_unary so || binds tighter than comparisons and bitwise ops,
    # e.g. 'a' || 'b' = 'ab' parses as ('a' || 'b') = 'ab' and 1 | 2 || 3
    # parses as 1 | (2 || 3). Levels below comparison descend into
    # parse_concat, so LIKE/GLOB/BETWEEN operands accept concat too.

    private def parse_bit_or : AST::Expr
      left = parse_bit_and
      while peek.kind == TokenKind::Bar
        advance
        left = AST::BinOp.new(AST::BinOp::Op::BitOr, left, parse_bit_and)
      end
      left
    end

    private def parse_bit_and : AST::Expr
      left = parse_shift
      while peek.kind == TokenKind::Amp
        advance
        left = AST::BinOp.new(AST::BinOp::Op::BitAnd, left, parse_shift)
      end
      left
    end

    private def parse_shift : AST::Expr
      left = parse_additive
      loop do
        case peek.kind
        when TokenKind::Shl
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Shl, left, parse_additive)
        when TokenKind::Shr
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Shr, left, parse_additive)
        else
          break
        end
      end
      left
    end

    private def parse_additive : AST::Expr
      left = parse_multiplicative
      loop do
        case peek.kind
        when TokenKind::Plus
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Add, left, parse_multiplicative)
        when TokenKind::Minus
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Sub, left, parse_multiplicative)
        else
          break
        end
      end
      left
    end

    private def parse_multiplicative : AST::Expr
      left = parse_concat
      loop do
        case peek.kind
        when TokenKind::Star
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Mul, left, parse_concat)
        when TokenKind::Slash
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Div, left, parse_concat)
        when TokenKind::Percent
          advance
          left = AST::BinOp.new(AST::BinOp::Op::Mod, left, parse_concat)
        else
          break
        end
      end
      left
    end

    private def parse_concat : AST::Expr
      left = parse_unary
      while peek.kind == TokenKind::Pipe
        advance
        right = parse_unary
        left = AST::BinOp.new(AST::BinOp::Op::Concat, left, right)
      end
      left
    end

    private def parse_unary : AST::Expr
      case peek.kind
      when TokenKind::Minus
        advance
        if peek.kind == TokenKind::IntLit && peek.value == "9223372036854775808"
          advance
          return AST::Lit.new(Int64::MIN.as(Value))
        end
        enter_depth
        begin
          operand = parse_unary
        ensure
          leave_depth
        end
        if operand.is_a?(AST::Lit)
          val = operand.val
          neg = case val
                when Int64   then val == Int64::MIN ? nil.as(Value) : (-val).as(Value)
                when Float64 then (-val).as(Value)
                else              return AST::BinOp.new(AST::BinOp::Op::Sub, AST::Lit.new(0_i64.as(Value)), operand)
                end
          return AST::BinOp.new(AST::BinOp::Op::Sub, AST::Lit.new(0_i64.as(Value)), operand) if val.is_a?(Int64) && val == Int64::MIN
          AST::Lit.new(neg)
        else
          AST::BinOp.new(AST::BinOp::Op::Sub, AST::Lit.new(0_i64.as(Value)), operand)
        end
      when TokenKind::Plus
        advance
        enter_depth
        begin
          parse_unary
        ensure
          leave_depth
        end
      when TokenKind::Tilde
        advance
        enter_depth
        begin
          AST::BitNot.new(parse_unary)
        ensure
          leave_depth
        end
      else
        parse_primary
      end
    end

    private def parse_comparison : AST::Expr
      parse_comparison_from(parse_bit_or)
    end

    private def parse_comparison_from(left : AST::Expr) : AST::Expr
      case peek.kind
      when TokenKind::Eq
        advance; AST::BinOp.new(AST::BinOp::Op::Eq, left, parse_bit_or)
      when TokenKind::Ne
        advance; AST::BinOp.new(AST::BinOp::Op::Ne, left, parse_bit_or)
      when TokenKind::Lt
        advance; AST::BinOp.new(AST::BinOp::Op::Lt, left, parse_bit_or)
      when TokenKind::Gt
        advance; AST::BinOp.new(AST::BinOp::Op::Gt, left, parse_bit_or)
      when TokenKind::Le
        advance; AST::BinOp.new(AST::BinOp::Op::Le, left, parse_bit_or)
      when TokenKind::Ge
        advance; AST::BinOp.new(AST::BinOp::Op::Ge, left, parse_bit_or)
      when TokenKind::KwIs
        advance
        if peek.kind == TokenKind::KwNot
          advance
          consume_kw(TokenKind::KwNull)
          AST::IsNull.new(left, negated: true)
        else
          consume_kw(TokenKind::KwNull)
          AST::IsNull.new(left, negated: false)
        end
      when TokenKind::KwBetween
        advance
        lo = parse_bit_or
        consume_kw(TokenKind::KwAnd)
        hi = parse_bit_or
        AST::BinOp.new(
          AST::BinOp::Op::And,
          AST::BinOp.new(AST::BinOp::Op::Ge, left, lo),
          AST::BinOp.new(AST::BinOp::Op::Le, left, hi)
        )
      when TokenKind::KwIn
        advance
        parse_in_rhs(left, negated: false)
      when TokenKind::KwLike
        advance
        pattern = parse_bit_or
        escape = nil.as(AST::Expr?)
        if peek.kind == TokenKind::KwEscape
          advance
          escape = parse_bit_or
        end
        AST::LikeExpr.new(left, pattern, negated: false, escape: escape)
      when TokenKind::KwGlob
        advance
        AST::LikeExpr.new(left, parse_bit_or, negated: false, glob: true)
      when TokenKind::KwRegexp
        advance
        AST::LikeExpr.new(left, parse_bit_or, negated: false, regexp: true)
      when TokenKind::KwNot
        # peek ahead: if next is IN it's a NOT IN predicate
        saved = @pos
        advance  # consume NOT
        if peek.kind == TokenKind::KwIn
          advance  # consume IN
          parse_in_rhs(left, negated: true)
        elsif peek.kind == TokenKind::KwLike
          advance  # consume LIKE
          pattern = parse_bit_or
          escape = nil.as(AST::Expr?)
          if peek.kind == TokenKind::KwEscape
            advance
            escape = parse_bit_or
          end
          AST::LikeExpr.new(left, pattern, negated: true, escape: escape)
        elsif peek.kind == TokenKind::KwGlob
          advance  # consume GLOB
          AST::LikeExpr.new(left, parse_bit_or, negated: true, glob: true)
        elsif peek.kind == TokenKind::KwRegexp
          advance  # consume REGEXP
          AST::LikeExpr.new(left, parse_bit_or, negated: true, regexp: true)
        elsif peek.kind == TokenKind::KwBetween
          # NOT BETWEEN lo AND hi
          advance
          lo = parse_bit_or
          consume_kw(TokenKind::KwAnd)
          hi = parse_bit_or
          AST::BinOp.new(
            AST::BinOp::Op::Or,
            AST::BinOp.new(AST::BinOp::Op::Lt, left, lo),
            AST::BinOp.new(AST::BinOp::Op::Gt, left, hi)
          )
        else
          @pos = saved
          left
        end
      else
        left
      end
    end

    private def parse_in_rhs(left : AST::Expr, negated : Bool) : AST::InExpr
      enter_depth
      begin
        parse_in_rhs_body(left, negated)
      ensure
        leave_depth
      end
    end

    private def parse_in_rhs_body(left : AST::Expr, negated : Bool) : AST::InExpr
      consume(TokenKind::LParen)
      if peek.kind == TokenKind::KwSelect || peek.kind == TokenKind::KwWith
        sub = parse_select_or_with
        consume(TokenKind::RParen)
        return AST::InExpr.new(left, [] of AST::Expr, sub, negated)
      end
      if peek.kind == TokenKind::RParen
        consume(TokenKind::RParen)
        return AST::InExpr.new(left, [] of AST::Expr, nil, negated)
      end
      values = [parse_expr] of AST::Expr
      while peek.kind == TokenKind::Comma
        advance
        values << parse_expr
      end
      consume(TokenKind::RParen)
      AST::InExpr.new(left, values, nil, negated)
    end

    private def parse_returning : Array(AST::SelCol)?
      return nil unless peek.kind == TokenKind::Ident && peek.value.upcase == "RETURNING"
      advance
      parse_select_cols
    end

    # Keywords safe to treat as bare column references in expression position.
    # Excludes NULL, NOT, AND, OR, IS and other tokens with dedicated expression semantics.
    private def keyword_col_in_expr?(kind : TokenKind) : Bool
      case kind
      when TokenKind::KwKey, TokenKind::KwSet, TokenKind::KwTable,
           TokenKind::KwLeft, TokenKind::KwJoin, TokenKind::KwInner,
           TokenKind::KwOuter, TokenKind::KwCross, TokenKind::KwGroup,
           TokenKind::KwHaving, TokenKind::KwIndex
        true
      else
        false
      end
    end

    private def parse_primary : AST::Expr
      # Keywords that are valid as column names in expression position (e.g. a column named "key")
      if keyword_col_in_expr?(peek.kind)
        name = peek.value
        advance
        if peek.kind == TokenKind::Dot
          advance
          col = consume_ident
          return AST::ColRef.new(name, col, false)
        end
        return AST::ColRef.new(nil, name, false)
      end
      # Keywords followed by '(' are function calls (e.g. REPLACE(...), INSERT OR REPLACE as fn)
      next_tok = @tokens[@pos + 1]? || Token.new(TokenKind::Eof, "")
      if keyword_as_ident?(peek.kind) && next_tok.kind == TokenKind::LParen
        name = peek.value
        advance  # consume the keyword token
        advance  # consume '('
        return parse_fn_call_args(name)
      end
      case peek.kind
      when TokenKind::Question
        advance
        idx = @param_idx
        @param_idx += 1
        AST::Param.new(idx)
      when TokenKind::KwNull
        advance; AST::Lit.new(nil.as(Value))
      when TokenKind::KwTrue
        advance; AST::Lit.new(1_i64.as(Value))
      when TokenKind::KwFalse
        advance; AST::Lit.new(0_i64.as(Value))
      when TokenKind::KwCase
        parse_case_expr
      when TokenKind::IntLit
        tok = advance
        if tok.value == "9223372036854775808"
          AST::Lit.new(9223372036854775808.0.as(Value))
        elsif v = tok.value.to_i64?
          AST::Lit.new(v.as(Value))
        else
          AST::Lit.new((tok.value.to_f64? || Float64::INFINITY).as(Value))
        end
      when TokenKind::FloatLit
        tok = advance
        AST::Lit.new((tok.value.to_f64? || Float64::INFINITY).as(Value))
      when TokenKind::HexBlob
        tok = advance; AST::Lit.new(tok.value.to_slice.as(Value))
      when TokenKind::StrLit
        tok = advance; AST::Lit.new(tok.value.as(Value))
      when TokenKind::LParen
        advance
        enter_depth
        begin
          if peek.kind == TokenKind::KwSelect || peek.kind == TokenKind::KwWith
            # Scalar subquery: (SELECT ...) used as an expression value
            sub = parse_select_or_with
            consume(TokenKind::RParen)
            return AST::Subquery.new(sub).as(AST::Expr)
          end
          expr = parse_expr
          consume(TokenKind::RParen)
          expr
        ensure
          leave_depth
        end
      when TokenKind::Ident, TokenKind::QuotedIdent
        quoted = peek.kind == TokenKind::QuotedIdent
        name = peek.value
        advance
        if !quoted && peek.kind == TokenKind::LParen
          advance
          parse_fn_call_args(name, allow_subquery: true)
        elsif peek.kind == TokenKind::Dot
          advance
          col_quoted = peek.kind == TokenKind::QuotedIdent
          col = consume_ident
          AST::ColRef.new(name, col, col_quoted)
        else
          AST::ColRef.new(nil, name, quoted)
        end
      else
        raise DB::Error.new("unexpected token '#{peek.value}' (#{peek.kind}) while parsing expression")
      end
    end

    # ── Window function helper ────────────────────────────────────────────────

    private def parse_case_expr : AST::CaseExpr
      enter_depth
      begin
        parse_case_expr_body
      ensure
        leave_depth
      end
    end

    private def parse_case_expr_body : AST::CaseExpr
      advance # consume CASE
      operand : AST::Expr? = nil
      operand = parse_expr unless peek.kind == TokenKind::KwWhen
      whens = [] of Tuple(AST::Expr, AST::Expr)
      while peek.kind == TokenKind::KwWhen
        advance
        cond = parse_expr
        consume_kw(TokenKind::KwThen)
        whens << {cond, parse_expr}
      end
      raise DB::Error.new("CASE expression requires at least one WHEN") if whens.empty?
      else_expr : AST::Expr? = nil
      if peek.kind == TokenKind::KwElse
        advance
        else_expr = parse_expr
      end
      consume_kw(TokenKind::KwEnd)
      AST::CaseExpr.new(operand, whens, else_expr)
    end

    private def parse_fn_call_args(name : String, allow_subquery : Bool = false) : AST::Expr
      enter_depth
      begin
        parse_fn_call_args_body(name, allow_subquery)
      ensure
        leave_depth
      end
    end

    private def parse_fn_call_args_body(name : String, allow_subquery : Bool = false) : AST::Expr
      args = Array(AST::Expr).new
      if peek.kind == TokenKind::Star
        advance; args << AST::Star.new
      elsif allow_subquery && (peek.kind == TokenKind::KwSelect || peek.kind == TokenKind::KwWith)
        sub = parse_select_or_with
        consume(TokenKind::RParen)
        return AST::FnCall.new(name.upcase, [AST::Subquery.new(sub).as(AST::Expr)])
      elsif peek.kind != TokenKind::RParen
        args << parse_expr
        while peek.kind == TokenKind::Comma
          advance; args << parse_expr
        end
      end
      cast_type = name.compare("CAST", case_insensitive: true) == 0 ? consume_cast_as : nil
      consume(TokenKind::RParen)
      fn_node = maybe_window_expr(name.upcase, args)
      fn_node = AST::FnCall.new("CAST", args, cast_type) if cast_type && fn_node.is_a?(AST::FnCall)
      fn_node
    end

    private def maybe_window_expr(fn : String, args : Array(AST::Expr)) : AST::Expr
      return AST::FnCall.new(fn, args) unless peek.kind == TokenKind::Ident && peek.value.upcase == "OVER"
      advance  # consume OVER
      consume(TokenKind::LParen)

      partition_by = [] of AST::Expr
      if peek.kind == TokenKind::Ident && peek.value.upcase == "PARTITION"
        advance
        # consume BY (keyword or ident)
        advance if peek.kind == TokenKind::KwBy || (peek.kind == TokenKind::Ident && peek.value.upcase == "BY")
        partition_by << parse_expr
        while peek.kind == TokenKind::Comma
          advance
          partition_by << parse_expr
        end
      end

      order_by = [] of AST::OrderItem
      if peek.kind == TokenKind::KwOrder
        advance
        consume_kw(TokenKind::KwBy)
        order_by << parse_order_item
        while peek.kind == TokenKind::Comma
          advance
          order_by << parse_order_item
        end
      end

      frame = parse_window_frame

      consume(TokenKind::RParen)
      AST::WindowExpr.new(fn, args, partition_by, order_by, frame)
    end

    private def parse_window_frame : AST::WindowFrame?
      return nil unless peek.kind == TokenKind::Ident && {"ROWS", "RANGE", "GROUPS"}.includes?(peek.value.upcase)
      mode = case peek.value.upcase
             when "ROWS"   then AST::WindowFrame::Mode::Rows
             when "GROUPS" then AST::WindowFrame::Mode::Groups
             else               AST::WindowFrame::Mode::Range
             end
      advance

      if peek.kind == TokenKind::KwBetween
        advance
        start_bound = parse_window_frame_bound
        consume_kw(TokenKind::KwAnd)
        end_bound = parse_window_frame_bound
        return AST::WindowFrame.new(mode, start_bound, end_bound)
      end
      # Shorthand: <mode> <start> implies end is CURRENT ROW (SQL shorthand).
      if peek.kind == TokenKind::Ident && peek.value.upcase == "UNBOUNDED"
        advance
        advance if peek.kind == TokenKind::Ident && peek.value.upcase == "PRECEDING"
        start_bound = AST::WindowFrameBound.new(AST::WindowBoundType::UnboundedPreceding)
        end_bound   = AST::WindowFrameBound.new(AST::WindowBoundType::CurrentRow)
        return AST::WindowFrame.new(mode, start_bound, end_bound)
      end
      if peek.kind == TokenKind::Ident && peek.value.upcase == "CURRENT"
        advance
        advance if peek.kind == TokenKind::Ident && peek.value.upcase == "ROW"
        start_bound = AST::WindowFrameBound.new(AST::WindowBoundType::CurrentRow)
        end_bound   = AST::WindowFrameBound.new(AST::WindowBoundType::CurrentRow)
        return AST::WindowFrame.new(mode, start_bound, end_bound)
      end
      if peek.kind == TokenKind::IntLit || peek.kind == TokenKind::FloatLit ||
         peek.kind == TokenKind::Minus || peek.kind == TokenKind::Plus
        start_bound = parse_window_frame_bound
        end_bound   = AST::WindowFrameBound.new(AST::WindowBoundType::CurrentRow)
        return AST::WindowFrame.new(mode, start_bound, end_bound)
      end
      nil
    end

    private def parse_window_frame_bound : AST::WindowFrameBound
      if peek.kind == TokenKind::Ident && peek.value.upcase == "UNBOUNDED"
        advance
        if peek.kind == TokenKind::Ident && peek.value.upcase == "FOLLOWING"
          advance
          return AST::WindowFrameBound.new(AST::WindowBoundType::UnboundedFollowing)
        end
        advance if peek.kind == TokenKind::Ident && peek.value.upcase == "PRECEDING"
        return AST::WindowFrameBound.new(AST::WindowBoundType::UnboundedPreceding)
      end
      if peek.kind == TokenKind::Ident && peek.value.upcase == "CURRENT"
        advance
        advance if peek.kind == TokenKind::Ident && peek.value.upcase == "ROW"
        return AST::WindowFrameBound.new(AST::WindowBoundType::CurrentRow)
      end
      if peek.kind == TokenKind::Minus
        raise DB::Error.new("window frame offset must be non-negative")
      elsif peek.kind == TokenKind::Plus
        advance
      end
      n = if peek.kind == TokenKind::IntLit || peek.kind == TokenKind::FloatLit
            text = advance.value
            text.to_f64? || Float64::INFINITY
          else
            0.0
          end
      if peek.kind == TokenKind::Ident && peek.value.upcase == "FOLLOWING"
        advance
        return AST::WindowFrameBound.new(AST::WindowBoundType::Following, n)
      end
      advance if peek.kind == TokenKind::Ident && peek.value.upcase == "PRECEDING"
      AST::WindowFrameBound.new(AST::WindowBoundType::Preceding, n)
    end

    # ── Helpers ───────────────────────────────────────────────────────────────

    private def peek : Token
      @tokens[@pos]? || Token.new(TokenKind::Eof, "")
    end

    private def advance : Token
      tok = @tokens[@pos]
      @pos += 1
      tok
    end

    private def consume(kind : TokenKind) : Token
      tok = peek
      raise DB::Error.new("expected #{kind} got #{tok.kind} ('#{tok.value}')") unless tok.kind == kind
      advance
    end

    private def consume_kw(kind : TokenKind) : Token
      consume(kind)
    end

    # Consumes an Ident or QuotedIdent token regardless of whether it was a keyword in another context.
    private def consume_ident : String
      tok = peek
      if tok.kind == TokenKind::Ident || tok.kind == TokenKind::QuotedIdent || keyword_as_ident?(tok.kind)
        advance
        tok.value
      else
        raise DB::Error.new("expected identifier, got #{tok.kind} ('#{tok.value}')")
      end
    end

    # Allows certain keywords to appear as identifiers (e.g., table/column names
    # that happen to match a keyword like VALUES, INTEGER, VARCHAR).
    private def keyword_as_ident?(kind : TokenKind) : Bool
      case kind
      when TokenKind::KwKey, TokenKind::KwSet, TokenKind::KwTable,
           TokenKind::KwValues, TokenKind::KwFrom, TokenKind::KwWhere,
           TokenKind::KwOrder, TokenKind::KwBy, TokenKind::KwLimit,
           TokenKind::KwOffset, TokenKind::KwAsc, TokenKind::KwDesc,
           TokenKind::KwInsert, TokenKind::KwUpdate, TokenKind::KwDelete,
           TokenKind::KwSelect, TokenKind::KwCreate, TokenKind::KwAnd,
           TokenKind::KwOr, TokenKind::KwNot, TokenKind::KwNull,
           TokenKind::KwIs, TokenKind::KwAs, TokenKind::KwInto,
           TokenKind::KwPrimary, TokenKind::KwIgnore, TokenKind::KwReplace,
           TokenKind::KwRelease, TokenKind::KwSavepoint, TokenKind::KwRollback,
           TokenKind::KwCommit, TokenKind::KwBegin, TokenKind::KwTo,
           TokenKind::KwIf, TokenKind::KwOn, TokenKind::KwIndex,
           TokenKind::KwVacuum, TokenKind::KwJoin, TokenKind::KwLeft,
           TokenKind::KwRight, TokenKind::KwFull,
           TokenKind::KwInner, TokenKind::KwOuter, TokenKind::KwCross,
           TokenKind::KwBetween, TokenKind::KwGroup, TokenKind::KwHaving,
           TokenKind::KwIn, TokenKind::KwTrue, TokenKind::KwFalse,
           TokenKind::KwLike, TokenKind::KwGlob, TokenKind::KwRegexp, TokenKind::KwEscape
        true
      else
        false
      end
    end

    private def expect_ident(word : String) : Nil
      tok = peek
      if tok.kind == TokenKind::Ident && tok.value.upcase == word
        advance
      elsif keyword_as_ident?(tok.kind) && tok.value.upcase == word
        advance
      else
        raise DB::Error.new("expected '#{word}', got '#{tok.value}'")
      end
    end

    # Consumes "AS type" after the expression inside CAST(expr AS type).
    # Returns the uppercased type name, or nil if the syntax is absent.
    private def consume_cast_as : String?
      raise DB::Error.new("CAST requires AS <type>") unless peek.kind == TokenKind::KwAs
      advance
      if peek.kind == TokenKind::Ident || keyword_as_ident?(peek.kind)
        type_name = peek.value.upcase
        advance
        skip_paren_group if peek.kind == TokenKind::LParen
        type_name
      else
        raise DB::Error.new("expected type name after CAST AS")
      end
    end

    private def next_is_comma_or_from_or_end : Bool
      case peek.kind
      when TokenKind::Comma, TokenKind::KwFrom, TokenKind::KwWhere,
           TokenKind::KwOrder, TokenKind::KwLimit, TokenKind::Semicolon,
           TokenKind::KwJoin, TokenKind::KwLeft, TokenKind::KwInner,
           TokenKind::KwCross, TokenKind::KwGroup, TokenKind::KwHaving,
           TokenKind::Eof
        true
      else
        false
      end
    end
  end
end
