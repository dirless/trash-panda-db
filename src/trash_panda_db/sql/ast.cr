module TrashPandaDB::SQL
  module AST
    # ── Expressions ────────────────────────────────────────────────────────────

    abstract class Expr; end

    class Lit < Expr
      getter val : Value
      def initialize(@val : Value); end
    end

    # ? placeholder — carries its 0-based positional index assigned at parse time.
    class Param < Expr
      getter idx : Int32
      def initialize(@idx : Int32); end
    end

    class ColRef < Expr
      getter tbl : String?
      getter col : String
      getter quoted : Bool
      def initialize(@tbl : String?, @col : String, @quoted : Bool = false); end
    end

    # Any function call: COUNT(*), LAST_INSERT_ROWID(), EXISTS(subquery), ...
    class FnCall < Expr
      getter fn : String       # uppercased
      getter args : Array(Expr)
      getter cast_type : String?  # non-nil only for CAST(expr AS type)
      def initialize(@fn : String, @args : Array(Expr), @cast_type : String? = nil); end
    end

    class Star < Expr; end  # bare * in SELECT list

    class QualifiedStar < Expr
      getter tbl : String
      def initialize(@tbl : String); end
    end

    class BinOp < Expr
      enum Op; Eq; Ne; Lt; Gt; Le; Ge; And; Or; Concat; Add; Sub; Mul; Div; Mod; BitAnd; BitOr; Shl; Shr; end
      getter op : Op
      getter left : Expr
      getter right : Expr
      def initialize(@op : Op, @left : Expr, @right : Expr); end
    end

    # NOT expr (logical NOT, truthiness-based)
    class UnaryNot < Expr
      getter expr : Expr
      def initialize(@expr : Expr); end
    end

    # ~expr (bitwise NOT)
    class BitNot < Expr
      getter expr : Expr
      def initialize(@expr : Expr); end
    end

    # CASE [operand] WHEN cond THEN result ... [ELSE result] END
    # operand nil = searched CASE; when non-nil = simple CASE (operand = cond).
    class CaseExpr < Expr
      getter operand : Expr?
      getter whens : Array(Tuple(Expr, Expr))
      getter else_expr : Expr?
      def initialize(@operand : Expr?, @whens : Array(Tuple(Expr, Expr)), @else_expr : Expr?); end
    end

    class IsNull < Expr
      getter expr : Expr
      getter negated : Bool  # IS NOT NULL
      def initialize(@expr : Expr, @negated : Bool); end
    end

    # expr [NOT] LIKE pattern [ESCAPE escape], expr [NOT] GLOB pattern,
    # or expr [NOT] REGEXP pattern (pattern is on the right in all three;
    # SQLite evaluates REGEXP as regexp(pattern, expr))
    class LikeExpr < Expr
      getter expr : Expr
      getter pattern : Expr
      getter negated : Bool
      getter escape : Expr?
      getter glob : Bool
      getter regexp : Bool
      def initialize(@expr : Expr, @pattern : Expr, @negated : Bool, @escape : Expr? = nil, @glob : Bool = false, @regexp : Bool = false); end
    end

    # expr [NOT] IN (val, val, ...) or expr [NOT] IN (SELECT ...)
    class InExpr < Expr
      getter expr : Expr
      getter values : Array(Expr)  # empty when subquery is set
      getter subquery : SelectStmt?
      getter negated : Bool
      # Q-05: lazily-built hash set for constant (all-Lit) value lists,
      # cached on the AST node so repeated evaluation over rows is O(1)
      # per row instead of rebuilding the set (or rescanning) each time.
      # AST nodes are parsed once and treated as immutable, so caching
      # here is safe; synthetic nodes (group/window rewrites) are built
      # fresh per evaluation and simply never hit the cache.
      property const_set : Set(String)?
      property const_set_has_null : Bool
      def initialize(@expr : Expr, @values : Array(Expr), @subquery : SelectStmt?, @negated : Bool)
        @const_set = nil.as(Set(String)?)
        @const_set_has_null = false
      end
    end

    class Subquery < Expr
      getter stmt : SelectStmt
      def initialize(@stmt : SelectStmt); end
    end

    # ── Window functions ───────────────────────────────────────────────────────

    enum WindowBoundType
      UnboundedPreceding; Preceding; CurrentRow; Following; UnboundedFollowing
    end

    struct WindowFrameBound
      getter bound_type : WindowBoundType
      getter offset : Float64
      def initialize(@bound_type : WindowBoundType, @offset : Float64 = 0.0); end
    end

    struct WindowFrame
      enum Mode; Rows; Range; Groups; end
      getter mode : Mode
      getter start_bound : WindowFrameBound
      getter end_bound : WindowFrameBound
      def initialize(@mode : Mode, @start_bound : WindowFrameBound, @end_bound : WindowFrameBound); end
    end

    struct OrderItem
      getter expr : Expr
      getter asc : Bool
      getter nulls_first : Bool?
      def initialize(@expr : Expr, @asc : Bool = true, @nulls_first : Bool? = nil); end

      def nulls_first?
        return @nulls_first if !@nulls_first.nil?
        @asc
      end
    end

    class WindowExpr < Expr
      getter fn : String
      getter fn_args : Array(Expr)
      getter partition_by : Array(Expr)
      getter order_by : Array(OrderItem)
      getter frame : WindowFrame?
      def initialize(@fn : String, @fn_args : Array(Expr), @partition_by : Array(Expr),
                     @order_by : Array(OrderItem), @frame : WindowFrame? = nil); end
    end

    # ── Statements ─────────────────────────────────────────────────────────────

    abstract class Stmt; end

    struct ColDef
      getter name : String
      getter type_str : String
      getter not_null : Bool
      getter pk : Bool
      getter unique : Bool
      getter default_expr : Expr?
      getter check_expr : Expr?
      getter references : Tuple(String, String?)?
      getter autoincrement : Bool
      def initialize(@name : String, @type_str : String, @not_null : Bool, @pk : Bool, @unique : Bool = false, @default_expr : Expr? = nil, @check_expr : Expr? = nil, @references : Tuple(String, String?)? = nil, @autoincrement : Bool = false); end
    end

    class CreateTable < Stmt
      getter tbl : String
      getter if_not_exists : Bool
      getter col_defs : Array(ColDef)
      getter table_pk : Array(String)  # column names from table-level PRIMARY KEY(...)
      def initialize(@tbl, @if_not_exists, @col_defs, @table_pk); end
    end

    class Insert < Stmt
      enum Conflict; Abort; Replace; Ignore; end
      getter conflict : Conflict
      getter tbl : String
      getter col_names : Array(String)
      getter value_rows : Array(Array(Expr))
      getter on_conflict_cols : Array(String)
      getter on_conflict_updates : Array(Tuple(String, Expr))
      getter on_conflict_where : Expr?
      getter on_conflict_nothing : Bool
      getter returning : Array(SelCol)?
      getter select_stmt : SelectStmt?
      def initialize(@conflict, @tbl, @col_names, @value_rows,
                     @on_conflict_cols = [] of String,
                     @on_conflict_updates = [] of Tuple(String, Expr),
                     @on_conflict_where = nil,
                     @on_conflict_nothing = false,
                     @returning = nil,
                     @select_stmt = nil); end
    end

    record SelCol, expr : Expr, alias_name : String?

    struct JoinClause
      enum Type; Inner; Left; Right; Full; Cross; end
      getter join_type : Type
      getter tbl : String
      getter alias_name : String?
      getter on_expr : Expr?
      def initialize(@join_type : Type, @tbl : String, @alias_name : String?, @on_expr : Expr?); end
    end

    abstract class SelectStmt < Stmt; end

    class Select < SelectStmt
      getter sel_cols : Array(SelCol)
      getter distinct : Bool
      getter from_tbl : String?
      getter from_alias : String?
      getter from_subquery : SelectStmt?
      getter joins : Array(JoinClause)
      getter where_expr : Expr?
      getter group_by : Array(Expr)
      getter having_expr : Expr?
      getter order_by : Array(OrderItem)
      getter limit_expr : Expr?
      getter offset_expr : Expr?
      def initialize(@sel_cols, @distinct, @from_tbl, @from_alias, @from_subquery, @joins, @where_expr, @group_by, @having_expr, @order_by, @limit_expr, @offset_expr); end
    end

    enum CompoundOp; Union; UnionAll; Intersect; Except; end

    class CompoundSelect < SelectStmt
      getter left : SelectStmt
      getter op : CompoundOp
      getter right : SelectStmt
      getter order_by : Array(OrderItem)
      getter limit_expr : Expr?
      getter offset_expr : Expr?
      def initialize(@left, @op, @right, @order_by = [] of OrderItem, @limit_expr = nil, @offset_expr = nil); end
    end

    struct CteDef
      getter name : String
      getter cols : Array(String)
      getter query : SelectStmt
      def initialize(@name, @cols, @query); end
    end

    class With < Stmt
      getter ctes : Array(CteDef)
      getter recursive : Bool
      getter stmt : Stmt
      def initialize(@ctes, @recursive, @stmt); end
    end

    class WithSelect < SelectStmt
      getter ctes : Array(CteDef)
      getter recursive : Bool
      getter stmt : SelectStmt
      def initialize(@ctes, @recursive, @stmt); end
    end

    class Update < Stmt
      getter tbl : String
      getter assignments : Array(Tuple(String, Expr))
      getter from_joins : Array(JoinClause)
      getter where_expr : Expr?
      getter returning : Array(SelCol)?
      def initialize(@tbl, @assignments, @from_joins, @where_expr, @returning = nil); end
    end

    class Delete < Stmt
      getter tbl : String
      getter using_joins : Array(JoinClause)
      getter where_expr : Expr?
      getter returning : Array(SelCol)?
      def initialize(@tbl, @using_joins, @where_expr, @returning = nil); end
    end

    class DropTable < Stmt
      getter tbl : String
      getter if_exists : Bool
      def initialize(@tbl, @if_exists); end
    end

    # ALTER TABLE sub-commands
    abstract class AlterCmd; end

    class AlterAddColumn < AlterCmd
      getter col_def : ColDef
      def initialize(@col_def : ColDef); end
    end

    class AlterDropColumn < AlterCmd
      getter col : String
      def initialize(@col : String); end
    end

    class AlterRenameColumn < AlterCmd
      getter old_col : String
      getter new_col : String
      def initialize(@old_col : String, @new_col : String); end
    end

    class AlterRenameTo < AlterCmd
      getter new_name : String
      def initialize(@new_name : String); end
    end

    class AlterTable < Stmt
      getter tbl : String
      getter cmd : AlterCmd
      def initialize(@tbl : String, @cmd : AlterCmd); end
    end

    class CreateIndex < Stmt
      getter name : String
      getter if_not_exists : Bool
      getter tbl : String
      getter cols : Array(String)
      getter unique : Bool
      def initialize(@name, @if_not_exists, @tbl, @cols, @unique); end
    end

    class DropIndex < Stmt
      getter name : String
      getter if_exists : Bool
      def initialize(@name, @if_exists); end
    end

    class Vacuum < Stmt; end
    class Pragma < Stmt
      getter name : String   # lowercased pragma name, e.g. "table_info"
      getter arg : String?
      def initialize(@name : String, @arg : String? = nil); end
    end

    class Explain < Stmt
      getter stmt : SelectStmt
      def initialize(@stmt : SelectStmt); end
    end

    class Begin < Stmt; end
    class Commit < Stmt; end
    class Rollback < Stmt; end

    class Savepoint < Stmt
      getter name : String
      def initialize(@name : String); end
    end

    class ReleaseSavepoint < Stmt
      getter name : String
      def initialize(@name : String); end
    end

    class RollbackTo < Stmt
      getter name : String
      def initialize(@name : String); end
    end
  end
end
