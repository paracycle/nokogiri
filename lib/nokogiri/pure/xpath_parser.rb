# frozen_string_literal: true

module Nokogiri
  module Pure
    # ZJIT-friendly W3C XPath 1.0 lexer, parser, optimizer, and bounded AST cache.
    # All AST nodes use two shape-stable classes (Expr and Step) with integer opcodes
    # so ZJIT compiles evaluator dispatch without polymorphic shapes or method guards.
    class XPathParser
      # --- Expression Opcodes ---
      OP_PATH        = 0  # a: steps (Array<Step>), b: absolute (bool)
      OP_FILTER_PATH = 1  # a: base_expr, b: preds (Array<Expr> or nil), c: steps (Array<Step> or nil)
      OP_UNION       = 2  # a: left, b: right
      OP_OR          = 3  # a: left, b: right
      OP_AND         = 4  # a: left, b: right
      OP_EQ          = 5  # a: left, b: right
      OP_NEQ         = 6  # a: left, b: right
      OP_LT          = 7  # a: left, b: right
      OP_LE          = 8  # a: left, b: right
      OP_GT          = 9  # a: left, b: right
      OP_GE          = 10 # a: left, b: right
      OP_ADD         = 11 # a: left, b: right
      OP_SUB         = 12 # a: left, b: right
      OP_MUL         = 13 # a: left, b: right
      OP_DIV         = 14 # a: left, b: right
      OP_MOD         = 15 # a: left, b: right
      OP_NEG         = 16 # a: expr
      OP_LITERAL     = 17 # a: String
      OP_NUMBER      = 18 # a: Float
      OP_VAR         = 19 # a: prefix (String|nil), b: local (String)
      OP_FUNC        = 20 # a: func_id (Fixnum >= 0 for core/builtin, -1 for custom), b: args (Array<Expr>), c: prefix, d: local

      # --- Core & Builtin Function IDs ---
      FN_CUSTOM               = -1
      FN_LAST                 = 0
      FN_POSITION             = 1
      FN_COUNT                = 2
      FN_ID                   = 3
      FN_LOCAL_NAME           = 4
      FN_NAMESPACE_URI        = 5
      FN_NAME                 = 6
      FN_STRING               = 7
      FN_CONCAT               = 8
      FN_STARTS_WITH          = 9
      FN_CONTAINS             = 10
      FN_SUBSTRING_BEFORE     = 11
      FN_SUBSTRING_AFTER      = 12
      FN_SUBSTRING            = 13
      FN_STRING_LENGTH        = 14
      FN_NORMALIZE_SPACE      = 15
      FN_TRANSLATE            = 16
      FN_BOOLEAN              = 17
      FN_NOT                  = 18
      FN_TRUE                 = 19
      FN_FALSE                = 20
      FN_LANG                 = 21
      FN_NUMBER               = 22
      FN_SUM                  = 23
      FN_FLOOR                = 24
      FN_CEILING              = 25
      FN_ROUND                = 26
      FN_NOKOGIRI_CSS_CLASS   = 27
      FN_NOKOGIRI_LOCAL_IS    = 28

      CORE_FUNCTIONS = {
        "last"             => FN_LAST,
        "position"         => FN_POSITION,
        "count"            => FN_COUNT,
        "id"               => FN_ID,
        "local-name"       => FN_LOCAL_NAME,
        "namespace-uri"    => FN_NAMESPACE_URI,
        "name"             => FN_NAME,
        "string"           => FN_STRING,
        "concat"           => FN_CONCAT,
        "starts-with"      => FN_STARTS_WITH,
        "contains"         => FN_CONTAINS,
        "substring-before" => FN_SUBSTRING_BEFORE,
        "substring-after"  => FN_SUBSTRING_AFTER,
        "substring"        => FN_SUBSTRING,
        "string-length"    => FN_STRING_LENGTH,
        "normalize-space"  => FN_NORMALIZE_SPACE,
        "translate"        => FN_TRANSLATE,
        "boolean"          => FN_BOOLEAN,
        "not"              => FN_NOT,
        "true"             => FN_TRUE,
        "false"            => FN_FALSE,
        "lang"             => FN_LANG,
        "number"           => FN_NUMBER,
        "sum"              => FN_SUM,
        "floor"            => FN_FLOOR,
        "ceiling"          => FN_CEILING,
        "round"            => FN_ROUND,
      }.freeze

      # --- Axis Opcodes ---
      AXIS_CHILD                 = 0
      AXIS_DESCENDANT            = 1
      AXIS_DESCENDANT_OR_SELF    = 2
      AXIS_PARENT                = 3
      AXIS_ANCESTOR              = 4
      AXIS_ANCESTOR_OR_SELF      = 5
      AXIS_FOLLOWING_SIBLING     = 6
      AXIS_PRECEDING_SIBLING     = 7
      AXIS_FOLLOWING             = 8
      AXIS_PRECEDING             = 9
      AXIS_ATTRIBUTE             = 10
      AXIS_NAMESPACE             = 11
      AXIS_SELF                  = 12
      # Fused optimization axes (preserving exact W3C semantics):
      AXIS_DESCENDANT_CHILD      = 13 # //tag[positional_pred]: child::tag[preds] per descendant-or-self element
      AXIS_DESCENDANT_SELF_ATTR  = 14 # //@attr: attribute::attr on self & all descendants
      AXIS_DESCENDANT_SELF_NS    = 15 # //namespace::*: namespace::* on self & all descendants

      AXIS_NAMES = {
        "child"              => AXIS_CHILD,
        "descendant"         => AXIS_DESCENDANT,
        "descendant-or-self" => AXIS_DESCENDANT_OR_SELF,
        "parent"             => AXIS_PARENT,
        "ancestor"           => AXIS_ANCESTOR,
        "ancestor-or-self"   => AXIS_ANCESTOR_OR_SELF,
        "following-sibling"  => AXIS_FOLLOWING_SIBLING,
        "preceding-sibling"  => AXIS_PRECEDING_SIBLING,
        "following"          => AXIS_FOLLOWING,
        "preceding"          => AXIS_PRECEDING,
        "attribute"          => AXIS_ATTRIBUTE,
        "namespace"          => AXIS_NAMESPACE,
        "self"               => AXIS_SELF,
      }.freeze

      # --- Node Test Opcodes ---
      TEST_ANY_NODE        = 0 # node()
      TEST_ANY_PRINCIPAL   = 1 # *
      TEST_NAME            = 2 # local or prefix:local
      TEST_PREFIX_WILDCARD = 3 # prefix:*
      TEST_WILDCARD_LOCAL  = 4 # *:local
      TEST_TEXT            = 5 # text()
      TEST_COMMENT         = 6 # comment()
      TEST_PI              = 7 # processing-instruction() or processing-instruction('target')

      # --- Fast Predicate Tags ---
      FAST_NONE        = 0
      FAST_ATTR_EQ     = 1 # [@name = 'lit']
      FAST_ATTR_NEQ    = 2 # [@name != 'lit']
      FAST_ATTR_EXISTS = 3 # [@name]
      FAST_POS_1       = 4 # [1]
      FAST_POS_N       = 5 # [N]
      FAST_LAST        = 6 # [last()]
      FAST_ATTR_EQ_VAR = 7 # [@name = $var]
      FAST_GENERAL     = 8

      # Shape-stable AST expression node (fixed 5 ivars)
      class Expr
        attr_reader :op, :a, :b, :c, :d

        def initialize(op, a = nil, b = nil, c = nil, d = nil)
          @op = op
          @a  = a
          @b  = b
          @c  = c
          @d  = d
        end
      end

      # Shape-stable location path step (fixed 16 ivars)
      class Step
        attr_reader :axis, :test_type, :prefix, :local, :local_len, :local_b0, :preds
        attr_reader :fast_kind, :fast_name, :fast_name_len, :fast_name_b0, :fast_val, :fast_num
        attr_reader :is_positional, :uses_last, :is_reverse

        def initialize(axis, test_type, prefix, local, preds)
          @axis          = axis
          @test_type     = test_type
          # Fstrings make identity checks on parsed namespace and local names cheap.
          @prefix        = prefix ? -prefix : nil
          @local         = local ? -local : nil
          @local_len     = @local ? @local.bytesize : 0
          @local_b0      = (@local && @local_len > 0) ? @local.getbyte(0) : -1
          @preds         = preds
          @fast_kind     = FAST_NONE
          @fast_name     = nil
          @fast_name_len = 0
          @fast_name_b0  = -1
          @fast_val      = nil
          @fast_num      = 0
          @is_positional = false
          @uses_last     = false
          @is_reverse    = (axis == AXIS_ANCESTOR || axis == AXIS_ANCESTOR_OR_SELF ||
                            axis == AXIS_PRECEDING_SIBLING || axis == AXIS_PRECEDING)
          _analyze_predicates
        end

        def _with_axis(new_axis)
          Step.new(new_axis, @test_type, @prefix, @local, @preds)
        end

        private

        def _analyze_predicates
          preds = @preds
          return if preds.nil? || preds.empty?

          # Determine if any predicate can depend on position()/last() or evaluate to a Number
          i = 0
          len = preds.length
          while i < len
            @is_positional = true if XPathParser.expr_may_be_positional?(preds[i])
            @uses_last = true if XPathParser.expr_uses_last?(preds[i])
            i += 1
          end

          if len == 1
            p0 = preds[0]
            op = p0.op
            if op == OP_NUMBER
              n = p0.a
              if n == 1.0
                @fast_kind = FAST_POS_1
                return
              elsif n > 0.0 && n == n.floor && n < 1_000_000_000.0
                @fast_kind = FAST_POS_N
                @fast_num = n.to_i
                return
              end
            elsif op == OP_FUNC && p0.a == FN_LAST && p0.b.empty?
              @fast_kind = FAST_LAST
              return
            elsif op == OP_PATH && !p0.b && p0.a.length == 1
              st = p0.a[0]
              if st.axis == AXIS_ATTRIBUTE && st.test_type == TEST_NAME && st.prefix.nil? &&
                  (st.preds.nil? || st.preds.empty?)
                @fast_kind     = FAST_ATTR_EXISTS
                @fast_name     = st.local
                @fast_name_len = @fast_name.bytesize
                @fast_name_b0  = @fast_name_len > 0 ? @fast_name.getbyte(0) : -1
                return
              end
            elsif op == OP_EQ || op == OP_NEQ
              lhs = p0.a
              rhs = p0.b
              # Check [@attr = 'lit'] or ['lit' = @attr] or [@attr = $var]
              if lhs.op == OP_PATH && !lhs.b && lhs.a.length == 1
                st = lhs.a[0]
                if st.axis == AXIS_ATTRIBUTE && st.test_type == TEST_NAME && st.prefix.nil? &&
                    (st.preds.nil? || st.preds.empty?)
                  if rhs.op == OP_LITERAL
                    @fast_kind     = (op == OP_EQ) ? FAST_ATTR_EQ : FAST_ATTR_NEQ
                    @fast_name     = st.local
                    @fast_name_len = @fast_name.bytesize
                    @fast_name_b0  = @fast_name_len > 0 ? @fast_name.getbyte(0) : -1
                    @fast_val      = rhs.a
                    return
                  elsif op == OP_EQ && rhs.op == OP_VAR && rhs.a.nil?
                    @fast_kind     = FAST_ATTR_EQ_VAR
                    @fast_name     = st.local
                    @fast_name_len = @fast_name.bytesize
                    @fast_name_b0  = @fast_name_len > 0 ? @fast_name.getbyte(0) : -1
                    @fast_val      = rhs.b
                    return
                  end
                end
              elsif rhs.op == OP_PATH && !rhs.b && rhs.a.length == 1 && lhs.op == OP_LITERAL
                st = rhs.a[0]
                if st.axis == AXIS_ATTRIBUTE && st.test_type == TEST_NAME && st.prefix.nil? &&
                    (st.preds.nil? || st.preds.empty?)
                  @fast_kind     = (op == OP_EQ) ? FAST_ATTR_EQ : FAST_ATTR_NEQ
                  @fast_name     = st.local
                  @fast_name_len = @fast_name.bytesize
                  @fast_name_b0  = @fast_name_len > 0 ? @fast_name.getbyte(0) : -1
                  @fast_val      = lhs.a
                  return
                end
              end
            end
          end

          @fast_kind = FAST_GENERAL
        end
      end

      # --- Lexer Token Kinds (Fixnums) ---
      TOK_EOF        = 0
      TOK_LPAREN     = 1
      TOK_RPAREN     = 2
      TOK_LBRACKET   = 3
      TOK_RBRACKET   = 4
      TOK_DOT        = 5
      TOK_DOTDOT     = 6
      TOK_AT         = 7
      TOK_COMMA      = 8
      TOK_DCOLON     = 9
      TOK_SLASH      = 10
      TOK_DSLASH     = 11
      TOK_PIPE       = 12
      TOK_PLUS       = 13
      TOK_MINUS      = 14
      TOK_EQ         = 15
      TOK_NEQ        = 16
      TOK_LT         = 17
      TOK_LE         = 18
      TOK_GT         = 19
      TOK_GE         = 20
      TOK_MUL        = 21
      TOK_AND        = 22
      TOK_OR         = 23
      TOK_MOD        = 24
      TOK_DIV        = 25
      TOK_LITERAL    = 26
      TOK_NUMBER     = 27
      TOK_VAR        = 28 # val: [prefix, local]
      TOK_NAME       = 29 # val: [prefix, local] (may be *, prefix:*, *:local, prefix:local, local)
      TOK_FUNC       = 30 # val: [prefix, local]
      TOK_NODETYPE   = 31 # val: "node" | "text" | "comment" | "processing-instruction"
      TOK_AXIS       = 32 # val: axis_id (Fixnum)

      MASK_WS         = 1
      MASK_DIGIT      = 2
      MASK_NAME_START = 4
      MASK_NAME_CHAR  = 8

      CHAR_TABLE = begin
        t = Array.new(256, 0)
        [9, 10, 13, 32].each { |b| t[b] |= MASK_WS }
        (48..57).each { |b| t[b] |= MASK_DIGIT | MASK_NAME_CHAR }
        (65..90).each { |b| t[b] |= MASK_NAME_START | MASK_NAME_CHAR }
        (97..122).each { |b| t[b] |= MASK_NAME_START | MASK_NAME_CHAR }
        t[95] |= MASK_NAME_START | MASK_NAME_CHAR # '_'
        t[45] |= MASK_NAME_CHAR                   # '-'
        t[46] |= MASK_NAME_CHAR                   # '.'
        (128..255).each { |b| t[b] |= MASK_NAME_START | MASK_NAME_CHAR }
        t.freeze
      end

      CACHE_LIMIT         = 1024
      MAX_RECURSION_DEPTH = 5000

      class << self
        def parse(expr_str)
          cache = Thread.current[:nokogiri_xpath_parser_cache] || (Thread.current[:nokogiri_xpath_parser_cache] = {})
          cached = cache[expr_str]
          return cached if cached

          ast = new(expr_str).parse
          cache.clear if cache.size >= CACHE_LIMIT
          cache[expr_str.frozen? ? expr_str : -expr_str] = ast
          ast
        end

        def clear_cache
          cache = Thread.current[:nokogiri_xpath_parser_cache]
          cache.clear if cache
        end

        # Conservative static check: can this predicate depend on position()/last() or return a Number?
        def expr_may_be_positional?(expr)
          op = expr.op
          if op == OP_NUMBER || op == OP_ADD || op == OP_SUB || op == OP_MUL ||
              op == OP_DIV || op == OP_MOD || op == OP_NEG || op == OP_VAR
            true
          elsif op == OP_LITERAL || op == OP_PATH || op == OP_UNION
            false # Paths/unions are NodeSets; their truthiness is never a Number.
          elsif op == OP_FILTER_PATH
            # If steps present, it's a NodeSet; otherwise base could be a number.
            expr.c ? false : expr_may_be_positional?(expr.a)
          elsif op == OP_OR || op == OP_AND || op == OP_EQ || op == OP_NEQ ||
              op == OP_LT || op == OP_LE || op == OP_GT || op == OP_GE
            expr_uses_pos_or_last?(expr.a) || expr_uses_pos_or_last?(expr.b)
          elsif op == OP_FUNC
            fid = expr.a
            if fid == FN_POSITION || fid == FN_LAST || fid == FN_CUSTOM ||
                fid == FN_NUMBER || fid == FN_COUNT || fid == FN_SUM ||
                fid == FN_FLOOR || fid == FN_CEILING || fid == FN_ROUND || fid == FN_STRING_LENGTH
              return true
            end
            args = expr.b
            i = 0
            len = args.length
            while i < len
              return true if expr_uses_pos_or_last?(args[i])
              i += 1
            end
            false
          else
            true
          end
        end

        def expr_uses_last?(expr)
          while expr
            op = expr.op
            if op == OP_FUNC
              fid = expr.a
              return true if fid == FN_LAST || fid == FN_CUSTOM
              args = expr.b
              i = 0
              len = args.length
              while i < len
                return true if expr_uses_last?(args[i])
                i += 1
              end
              return false
            elsif op == OP_OR || op == OP_AND || op == OP_EQ || op == OP_NEQ ||
                op == OP_LT || op == OP_LE || op == OP_GT || op == OP_GE ||
                op == OP_ADD || op == OP_SUB || op == OP_MUL || op == OP_DIV || op == OP_MOD || op == OP_UNION
              return true if expr_uses_last?(expr.b)
              expr = expr.a
            elsif op == OP_NEG || op == OP_FILTER_PATH
              expr = expr.a
            else
              return false
            end
          end
          false
        end

        def expr_uses_pos_or_last?(expr)
          while expr
            op = expr.op
            if op == OP_FUNC
              fid = expr.a
              return true if fid == FN_POSITION || fid == FN_LAST || fid == FN_CUSTOM
              args = expr.b
              i = 0
              len = args.length
              while i < len
                return true if expr_uses_pos_or_last?(args[i])
                i += 1
              end
              return false
            elsif op == OP_OR || op == OP_AND || op == OP_EQ || op == OP_NEQ ||
                op == OP_LT || op == OP_LE || op == OP_GT || op == OP_GE ||
                op == OP_ADD || op == OP_SUB || op == OP_MUL || op == OP_DIV || op == OP_MOD || op == OP_UNION
              return true if expr_uses_pos_or_last?(expr.b)
              expr = expr.a
            elsif op == OP_NEG || op == OP_FILTER_PATH
              expr = expr.a
            else
              return false
            end
          end
          false
        end
      end

      def initialize(src)
        @src      = src
        @len      = src.bytesize
        @pos      = 0
        @tok_kind = TOK_EOF
        @tok_val  = nil
        @prev_tok = TOK_EOF
        @depth    = 0
      end

      def parse
        next_token
        if @tok_kind == TOK_EOF
          syntax_error!("Empty XPath expression")
        end
        ast = parse_or_expr
        if @tok_kind != TOK_EOF
          syntax_error!("Invalid expression: unexpected token")
        end
        ast
      end

      private

      def syntax_error!(msg)
        raise Nokogiri::XML::XPath::SyntaxError.new(msg, str1: @src)
      end

      def recursion_limit_error!
        raise Nokogiri::XML::XPath::SyntaxError.new(
          "Recursion limit exceeded",
          domain: 12,
          code: 1226,
          level: 2,
          str1: @src,
        )
      end

      # Per W3C XPath 1.0 Section 3.7:
      # If there is a preceding token and it is NOT @, ::, (, [, , or an Operator,
      # then '*' is MultiplyOperator and NCName may be an OperatorName (and, or, mod, div).
      def prev_allows_operator?
        p = @prev_tok
        return false if p == TOK_EOF || p == TOK_AT || p == TOK_DCOLON ||
                        p == TOK_LPAREN || p == TOK_LBRACKET || p == TOK_COMMA ||
                        p == TOK_SLASH || p == TOK_DSLASH || p == TOK_PIPE ||
                        p == TOK_PLUS || p == TOK_MINUS || p == TOK_EQ || p == TOK_NEQ ||
                        p == TOK_LT || p == TOK_LE || p == TOK_GT || p == TOK_GE ||
                        p == TOK_MUL || p == TOK_AND || p == TOK_OR || p == TOK_MOD || p == TOK_DIV
        true
      end

      def next_token
        @prev_tok = @tok_kind
        src = @src
        len = @len
        pos = @pos
        tbl = CHAR_TABLE

        # Skip whitespace
        while pos < len && (tbl[src.getbyte(pos)] & MASK_WS) != 0
          pos += 1
        end

        if pos >= len
          @pos = pos
          @tok_kind = TOK_EOF
          @tok_val = nil
          return TOK_EOF
        end

        b = src.getbyte(pos)
        case b
        when 40 # '('
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_LPAREN
        when 41 # ')'
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_RPAREN
        when 91 # '['
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_LBRACKET
        when 93 # ']'
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_RBRACKET
        when 64 # '@'
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_AT
        when 44 # ','
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_COMMA
        when 124 # '|'
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_PIPE
        when 43 # '+'
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_PLUS
        when 45 # '-'
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_MINUS
        when 61 # '='
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_EQ
        when 33 # '!'
          if pos + 1 < len && src.getbyte(pos + 1) == 61
            @pos = pos + 2
            @tok_val = nil
            return @tok_kind = TOK_NEQ
          end
          syntax_error!("Invalid predicate or operator '!'")
        when 60 # '<'
          if pos + 1 < len && src.getbyte(pos + 1) == 61
            @pos = pos + 2
            @tok_val = nil
            return @tok_kind = TOK_LE
          end
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_LT
        when 62 # '>'
          if pos + 1 < len && src.getbyte(pos + 1) == 61
            @pos = pos + 2
            @tok_val = nil
            return @tok_kind = TOK_GE
          end
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_GT
        when 47 # '/'
          if pos + 1 < len && src.getbyte(pos + 1) == 47
            @pos = pos + 2
            @tok_val = nil
            return @tok_kind = TOK_DSLASH
          end
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_SLASH
        when 58 # ':'
          if pos + 1 < len && src.getbyte(pos + 1) == 58
            @pos = pos + 2
            @tok_val = nil
            return @tok_kind = TOK_DCOLON
          end
          syntax_error!("Unexpected ':'")
        when 46 # '.'
          if pos + 1 < len
            b1 = src.getbyte(pos + 1)
            if b1 == 46 # '..'
              @pos = pos + 2
              @tok_val = nil
              return @tok_kind = TOK_DOTDOT
            elsif (tbl[b1] & MASK_DIGIT) != 0
              p = pos + 2
              while p < len && (tbl[src.getbyte(p)] & MASK_DIGIT) != 0
                p += 1
              end
              p = scan_number_exponent(src, p, len)
              @pos = p
              @tok_val = src.byteslice(pos, p - pos).to_f
              return @tok_kind = TOK_NUMBER
            end
          end
          @pos = pos + 1
          @tok_val = nil
          return @tok_kind = TOK_DOT
        when 42 # '*'
          if prev_allows_operator?
            @pos = pos + 1
            @tok_val = nil
            return @tok_kind = TOK_MUL
          end
          # Check wildcard namespace *:localname
          if pos + 1 < len && src.getbyte(pos + 1) == 58 && pos + 2 < len &&
              (tbl[src.getbyte(pos + 2)] & MASK_NAME_START) != 0
            p = pos + 3
            while p < len && (tbl[src.getbyte(p)] & MASK_NAME_CHAR) != 0
              p += 1
            end
            @pos = p
            @tok_val = ["*", src.byteslice(pos + 2, p - (pos + 2))]
            return @tok_kind = TOK_NAME
          end
          @pos = pos + 1
          @tok_val = [nil, "*"]
          return @tok_kind = TOK_NAME
        when 34, 39 # '"' or "'"
          quote = b
          close = src.byteindex(quote == 34 ? '"' : "'", pos + 1)
          syntax_error!("Unterminated string literal") unless close
          @pos = close + 1
          @tok_val = src.byteslice(pos + 1, close - pos - 1)
          return @tok_kind = TOK_LITERAL
        when 36 # '$' variable reference
          p = pos + 1
          syntax_error!("Expected variable name after '$'") unless p < len && (tbl[src.getbyte(p)] & MASK_NAME_START) != 0
          p = _scan_ncname_end(src, p, len, tbl)
          first = src.byteslice(pos + 1, p - pos - 1)
          if p < len && src.getbyte(p) == 58 && (p + 1 >= len || src.getbyte(p + 1) != 58)
            p2 = p + 1
            syntax_error!("Expected local name after '$#{first}:'") unless p2 < len && (tbl[src.getbyte(p2)] & MASK_NAME_START) != 0
            p3 = _scan_ncname_end(src, p2, len, tbl)
            @pos = p3
            @tok_val = [first, src.byteslice(p2, p3 - p2)]
          else
            @pos = p
            @tok_val = [nil, first]
          end
          return @tok_kind = TOK_VAR
        end

        # Number literal: digits ('.' digits?)?
        if (tbl[b] & MASK_DIGIT) != 0
          p = pos + 1
          while p < len && (tbl[src.getbyte(p)] & MASK_DIGIT) != 0
            p += 1
          end
          if p < len && src.getbyte(p) == 46
            p += 1
            while p < len && (tbl[src.getbyte(p)] & MASK_DIGIT) != 0
              p += 1
            end
          end
          p = scan_number_exponent(src, p, len)
          @pos = p
          @tok_val = src.byteslice(pos, p - pos).to_f
          return @tok_kind = TOK_NUMBER
        end

        # NCName / QName / OperatorName / AxisName / NodeType / FunctionName
        if (tbl[b] & MASK_NAME_START) != 0
          p = _scan_ncname_end(src, pos, len, tbl)
          first = src.byteslice(pos, p - pos)

          # Check if operator name (and, or, mod, div) when preceding token allows operator
          if prev_allows_operator?
            case first
            when "and"
              @pos = p; @tok_val = nil; return @tok_kind = TOK_AND
            when "or"
              @pos = p; @tok_val = nil; return @tok_kind = TOK_OR
            when "mod"
              @pos = p; @tok_val = nil; return @tok_kind = TOK_MOD
            when "div"
              @pos = p; @tok_val = nil; return @tok_kind = TOK_DIV
            end
          end

          # Peek past whitespace to check for '::' or '('
          # First check immediate ':' (not '::') for QName prefix:local or prefix:*
          if p < len && src.getbyte(p) == 58
            if p + 1 < len && src.getbyte(p + 1) == 58
              # AxisName ::
              axis_id = AXIS_NAMES[first]
              syntax_error!("Invalid axis name '#{first}'") unless axis_id
              @pos = p
              @tok_val = axis_id
              return @tok_kind = TOK_AXIS
            else
              p2 = p + 1
              if p2 < len && src.getbyte(p2) == 42 # prefix:*
                @pos = p2 + 1
                @tok_val = [first, "*"]
                return @tok_kind = TOK_NAME
              elsif p2 < len && (tbl[src.getbyte(p2)] & MASK_NAME_START) != 0
                p3 = _scan_ncname_end(src, p2, len, tbl)
                local = src.byteslice(p2, p3 - p2)
                # Peek past ws for '(' -> prefixed FunctionName
                ws = p3
                while ws < len && (tbl[src.getbyte(ws)] & MASK_WS) != 0
                  ws += 1
                end
                @pos = p3
                @tok_val = [first, local]
                if ws < len && src.getbyte(ws) == 40
                  return @tok_kind = TOK_FUNC
                end
                return @tok_kind = TOK_NAME
              else
                syntax_error!("Invalid QName after '#{first}:'")
              end
            end
          end

          # Peek past whitespace for '::' or '('
          ws = p
          while ws < len && (tbl[src.getbyte(ws)] & MASK_WS) != 0
            ws += 1
          end
          if ws + 1 < len && src.getbyte(ws) == 58 && src.getbyte(ws + 1) == 58
            axis_id = AXIS_NAMES[first]
            syntax_error!("Invalid axis name '#{first}'") unless axis_id
            @pos = ws
            @tok_val = axis_id
            return @tok_kind = TOK_AXIS
          elsif ws < len && src.getbyte(ws) == 40
            @pos = p
            if first == "node" || first == "text" || first == "comment" || first == "processing-instruction"
              @tok_val = first
              return @tok_kind = TOK_NODETYPE
            end
            @tok_val = [nil, first]
            return @tok_kind = TOK_FUNC
          end

          @pos = p
          @tok_val = [nil, first]
          return @tok_kind = TOK_NAME
        end

        syntax_error!("Unexpected character '#{src.byteslice(pos, 1)}' at position #{pos}")
      end

      def scan_number_exponent(src, pos, len)
        return pos if pos >= len

        marker = src.getbyte(pos)
        return pos unless marker == 69 || marker == 101

        p = pos + 1
        if p < len && (src.getbyte(p) == 43 || src.getbyte(p) == 45)
          p += 1
        end
        digit_start = p
        p += 1 while p < len && (src.getbyte(p) >= 48 && src.getbyte(p) <= 57)
        p == digit_start ? pos : p
      end

      def _scan_ncname_end(src, pos, len, tbl)
        p = pos + 1
        while p < len && (tbl[src.getbyte(p)] & MASK_NAME_CHAR) != 0
          p += 1
        end
        p
      end

      # --- Recursive Descent Parser ---

      def parse_or_expr
        d = @depth
        recursion_limit_error! if d >= MAX_RECURSION_DEPTH
        @depth = d + 10
        left = parse_and_expr
        chain = 0
        while @tok_kind == TOK_OR
          chain += 1
          recursion_limit_error! if d + chain >= MAX_RECURSION_DEPTH - 1
          next_token
          left = Expr.new(OP_OR, left, parse_and_expr)
        end
        @depth = d
        left
      end

      def parse_and_expr
        left = parse_equality_expr
        chain = 0
        while @tok_kind == TOK_AND
          chain += 1
          recursion_limit_error! if (@depth - 10) + chain >= MAX_RECURSION_DEPTH - 1
          next_token
          left = Expr.new(OP_AND, left, parse_equality_expr)
        end
        left
      end

      def parse_equality_expr
        left = parse_relational_expr
        chain = 0
        while true
          if @tok_kind == TOK_EQ
            chain += 1
            recursion_limit_error! if (@depth - 10) + chain >= MAX_RECURSION_DEPTH - 1
            next_token
            left = Expr.new(OP_EQ, left, parse_relational_expr)
          elsif @tok_kind == TOK_NEQ
            chain += 1
            recursion_limit_error! if (@depth - 10) + chain >= MAX_RECURSION_DEPTH - 1
            next_token
            left = Expr.new(OP_NEQ, left, parse_relational_expr)
          else
            break
          end
        end
        left
      end

      def parse_relational_expr
        left = parse_additive_expr
        chain = 0
        while true
          case @tok_kind
          when TOK_LT
            chain += 1
            recursion_limit_error! if (@depth - 10) + chain >= MAX_RECURSION_DEPTH - 1
            next_token
            left = Expr.new(OP_LT, left, parse_additive_expr)
          when TOK_LE
            chain += 1
            recursion_limit_error! if (@depth - 10) + chain >= MAX_RECURSION_DEPTH - 1
            next_token
            left = Expr.new(OP_LE, left, parse_additive_expr)
          when TOK_GT
            chain += 1
            recursion_limit_error! if (@depth - 10) + chain >= MAX_RECURSION_DEPTH - 1
            next_token
            left = Expr.new(OP_GT, left, parse_additive_expr)
          when TOK_GE
            chain += 1
            recursion_limit_error! if (@depth - 10) + chain >= MAX_RECURSION_DEPTH - 1
            next_token
            left = Expr.new(OP_GE, left, parse_additive_expr)
          else
            break
          end
        end
        left
      end

      def parse_additive_expr
        left = parse_multiplicative_expr
        chain = 0
        while true
          if @tok_kind == TOK_PLUS
            chain += 1
            recursion_limit_error! if (@depth - 10) + chain >= MAX_RECURSION_DEPTH - 1
            next_token
            left = Expr.new(OP_ADD, left, parse_multiplicative_expr)
          elsif @tok_kind == TOK_MINUS
            chain += 1
            recursion_limit_error! if (@depth - 10) + chain >= MAX_RECURSION_DEPTH - 1
            next_token
            left = Expr.new(OP_SUB, left, parse_multiplicative_expr)
          else
            break
          end
        end
        left
      end

      def parse_multiplicative_expr
        left = parse_unary_expr
        chain = 0
        while true
          case @tok_kind
          when TOK_MUL
            chain += 1
            recursion_limit_error! if (@depth - 10) + chain >= MAX_RECURSION_DEPTH - 1
            next_token
            left = Expr.new(OP_MUL, left, parse_unary_expr)
          when TOK_DIV
            chain += 1
            recursion_limit_error! if (@depth - 10) + chain >= MAX_RECURSION_DEPTH - 1
            next_token
            left = Expr.new(OP_DIV, left, parse_unary_expr)
          when TOK_MOD
            chain += 1
            recursion_limit_error! if (@depth - 10) + chain >= MAX_RECURSION_DEPTH - 1
            next_token
            left = Expr.new(OP_MOD, left, parse_unary_expr)
          else
            break
          end
        end
        left
      end

      def parse_unary_expr
        if @tok_kind == TOK_MINUS
          neg_count = 0
          while @tok_kind == TOK_MINUS
            neg_count += 1
            next_token
          end
          e = Expr.new(OP_NEG, parse_union_expr)
          neg_count.even? ? Expr.new(OP_NEG, e) : e
        else
          parse_union_expr
        end
      end

      def parse_union_expr
        left = parse_path_expr
        chain = 0
        while @tok_kind == TOK_PIPE
          chain += 1
          recursion_limit_error! if (@depth - 10) + chain >= MAX_RECURSION_DEPTH - 1
          next_token
          left = Expr.new(OP_UNION, left, parse_path_expr)
        end
        left
      end

      def parse_path_expr
        k = @tok_kind
        # PrimaryExpr starts with: $var, (, Literal, Number, FunctionCall
        if k == TOK_VAR || k == TOK_LPAREN || k == TOK_LITERAL || k == TOK_NUMBER || k == TOK_FUNC
          base = parse_primary_expr
          preds = nil
          while @tok_kind == TOK_LBRACKET
            (preds ||= []) << parse_predicate
          end

          steps = nil
          if @tok_kind == TOK_SLASH
            next_token
            steps = parse_relative_location_path_steps
          elsif @tok_kind == TOK_DSLASH
            next_token
            steps = [Step.new(AXIS_DESCENDANT_OR_SELF, TEST_ANY_NODE, nil, nil, nil)]
            parse_relative_location_path_steps(steps)
            steps = _optimize_steps(steps, false)
          end

          if preds || steps
            return Expr.new(OP_FILTER_PATH, base, preds, steps)
          end
          return base
        end

        parse_location_path
      end

      def parse_primary_expr
        case @tok_kind
        when TOK_VAR
          v = @tok_val
          next_token
          Expr.new(OP_VAR, v[0], v[1])
        when TOK_LPAREN
          next_token
          e = parse_or_expr
          syntax_error!("Expected ')'") unless @tok_kind == TOK_RPAREN
          next_token
          e
        when TOK_LITERAL
          v = @tok_val
          next_token
          Expr.new(OP_LITERAL, v)
        when TOK_NUMBER
          v = @tok_val
          next_token
          Expr.new(OP_NUMBER, v)
        when TOK_FUNC
          fn = @tok_val
          prefix = fn[0]
          local = fn[1]
          next_token
          syntax_error!("Expected '(' after function name") unless @tok_kind == TOK_LPAREN
          next_token
          args = []
          unless @tok_kind == TOK_RPAREN
            args << parse_or_expr
            while @tok_kind == TOK_COMMA
              next_token
              args << parse_or_expr
            end
          end
          syntax_error!("Expected ')' after function arguments") unless @tok_kind == TOK_RPAREN
          next_token

          fid = if prefix.nil?
            CORE_FUNCTIONS[local] || FN_CUSTOM
          elsif prefix == "nokogiri-builtin"
            if local == "css-class"
              FN_NOKOGIRI_CSS_CLASS
            elsif local == "local-name-is"
              FN_NOKOGIRI_LOCAL_IS
            else
              FN_CUSTOM
            end
          else
            FN_CUSTOM
          end
          Expr.new(OP_FUNC, fid, args, prefix, local)
        else
          syntax_error!("Expected primary expression")
        end
      end

      def parse_location_path
        if @tok_kind == TOK_SLASH
          next_token
          if step_start?(@tok_kind)
            steps = parse_relative_location_path_steps
            steps = _optimize_steps(steps, true)
            Expr.new(OP_PATH, steps, true)
          else
            Expr.new(OP_PATH, [], true) # Bare "/"
          end
        elsif @tok_kind == TOK_DSLASH
          next_token
          steps = [Step.new(AXIS_DESCENDANT_OR_SELF, TEST_ANY_NODE, nil, nil, nil)]
          parse_relative_location_path_steps(steps)
          steps = _optimize_steps(steps, true)
          Expr.new(OP_PATH, steps, true)
        else
          steps = parse_relative_location_path_steps
          steps = _optimize_steps(steps, false)
          Expr.new(OP_PATH, steps, false)
        end
      end

      def step_start?(k)
        k == TOK_DOT || k == TOK_DOTDOT || k == TOK_AT || k == TOK_AXIS ||
          k == TOK_NAME || k == TOK_NODETYPE
      end

      def parse_relative_location_path_steps(steps = [])
        steps << parse_step
        while true
          if @tok_kind == TOK_SLASH
            next_token
            steps << parse_step
          elsif @tok_kind == TOK_DSLASH
            next_token
            steps << Step.new(AXIS_DESCENDANT_OR_SELF, TEST_ANY_NODE, nil, nil, nil)
            steps << parse_step
          else
            break
          end
        end
        steps
      end

      def parse_step
        if @tok_kind == TOK_DOT
          next_token
          preds = parse_predicates
          return Step.new(AXIS_SELF, TEST_ANY_NODE, nil, nil, preds)
        elsif @tok_kind == TOK_DOTDOT
          next_token
          preds = parse_predicates
          return Step.new(AXIS_PARENT, TEST_ANY_NODE, nil, nil, preds)
        end

        axis = AXIS_CHILD
        if @tok_kind == TOK_AT
          axis = AXIS_ATTRIBUTE
          next_token
        elsif @tok_kind == TOK_AXIS
          axis = @tok_val
          next_token
          syntax_error!("Expected '::' after axis name") unless @tok_kind == TOK_DCOLON
          next_token
        end

        # NodeTest
        test_type = TEST_ANY_NODE
        prefix = nil
        local = nil

        if @tok_kind == TOK_NAME
          v = @tok_val
          prefix = v[0]
          local = v[1]
          next_token
          if prefix.nil? && local == "*"
            test_type = TEST_ANY_PRINCIPAL
          elsif local == "*"
            test_type = TEST_PREFIX_WILDCARD
          elsif prefix == "*"
            test_type = TEST_WILDCARD_LOCAL
            prefix = nil
          else
            test_type = TEST_NAME
          end
        elsif @tok_kind == TOK_NODETYPE
          nt = @tok_val
          next_token
          syntax_error!("Expected '(' after #{nt}") unless @tok_kind == TOK_LPAREN
          next_token
          case nt
          when "node"
            test_type = TEST_ANY_NODE
          when "text"
            test_type = TEST_TEXT
          when "comment"
            test_type = TEST_COMMENT
          when "processing-instruction"
            test_type = TEST_PI
            if @tok_kind == TOK_LITERAL
              local = @tok_val
              next_token
            end
          end
          syntax_error!("Expected ')' after #{nt}(") unless @tok_kind == TOK_RPAREN
          next_token
        else
          syntax_error!("Expected node test in step")
        end

        preds = parse_predicates
        Step.new(axis, test_type, prefix, local, preds)
      end

      def parse_predicates
        return nil unless @tok_kind == TOK_LBRACKET

        preds = []
        while @tok_kind == TOK_LBRACKET
          preds << parse_predicate
        end
        preds
      end

      def parse_predicate
        next_token # consume '['
        e = parse_or_expr
        syntax_error!("Expected ']'") unless @tok_kind == TOK_RBRACKET
        next_token
        e
      end

      # Fold //step (descendant-or-self::node() + next_step) and leading ./step (self::node() + next_step)
      # while preserving 100% exact W3C XPath 1.0 semantics.
      def _optimize_steps(steps, absolute)
        out = []
        i = 0
        len = steps.length

        # Drop redundant leading self::node() (from ./foo or .//foo) if there are following steps and no predicates
        if !absolute && len > 1
          s0 = steps[0]
          if s0.axis == AXIS_SELF && s0.test_type == TEST_ANY_NODE && s0.fast_kind == FAST_NONE
            i = 1
          end
        end

        while i < len
          s = steps[i]
          if s.axis == AXIS_DESCENDANT_OR_SELF && s.test_type == TEST_ANY_NODE &&
              s.fast_kind == FAST_NONE && i + 1 < len
            nxt = steps[i + 1]
            if nxt.axis == AXIS_CHILD
              if nxt.is_positional
                out << nxt._with_axis(AXIS_DESCENDANT_CHILD)
              else
                out << nxt._with_axis(AXIS_DESCENDANT)
              end
              i += 2
              next
            elsif nxt.axis == AXIS_ATTRIBUTE && !nxt.is_positional
              out << nxt._with_axis(AXIS_DESCENDANT_SELF_ATTR)
              i += 2
              next
            elsif nxt.axis == AXIS_NAMESPACE && !nxt.is_positional
              out << nxt._with_axis(AXIS_DESCENDANT_SELF_NS)
              i += 2
              next
            end
          end
          out << s
          i += 1
        end
        out
      end
    end
  end
end
