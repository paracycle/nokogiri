# frozen_string_literal: true

module Nokogiri
  module CSS
    # Pure-Ruby recursive-descent CSS selector parser producing the exact
    # Nokogiri::CSS::Node AST expected by upstream tests and XPathVisitor,
    # plus Selectors Level 4 extensions (:is, :where, :not selector lists,
    # :nth-child(an+b of S), and case-insensitive attribute flags).
    class Parser # :nodoc:
      class << self
        def unescape_css_identifier(identifier)
          return identifier unless identifier.byteindex("\\")

          identifier.gsub(/\\(?:([^0-9a-fA-F])|([0-9a-fA-F]{1,6})(?:\r\n|[ \t\n\r\f])?)/) do
            $1 || unescape_css_code_point($2)
          end
        end

        def unescape_css_string(str)
          return str unless str.byteindex("\\")

          str.gsub(/\\(?:(\r\n|[^0-9a-fA-F])|([0-9a-fA-F]{1,6})(?:\r\n|[ \t\n\r\f])?)/) do
            if $1 == "\n" || $1 == "\r\n" || $1 == "\r" || $1 == "\f"
              ""
            else
              $1 || unescape_css_code_point($2)
            end
          end
        end

        # https://www.w3.org/TR/css-syntax-3/#consume-escaped-code-point
        def unescape_css_code_point(hex)
          code_point = hex.hex
          if code_point == 0 || (code_point >= 0xD800 && code_point <= 0xDFFF) || code_point > 0x10FFFF
            "\u{FFFD}"
          else
            [code_point].pack("U")
          end
        end
      end

      def initialize
        @tokenizer = Tokenizer.new
        @cur = nil
        @prev = nil
        @saw_nth_ws = false
      end

      def parse(string)
        @tokenizer.scan_setup(string)
        @prev = nil
        @saw_nth_ws = false
        @cur = @tokenizer.next_token
        result = parse_selector_list(allow_eof: true)
        if @cur
          raise SyntaxError, "unexpected '#{@cur[1]}' after '#{@prev}'"
        end
        result
      end

      def next_token
        @tokenizer.next_token
      end

      def xpath_for(selector, visitor)
        parse(selector).map do |ast|
          ast.to_xpath(visitor)
        end
      end

      def on_error(_error_token_id, error_value, value_stack)
        after = value_stack.compact.last
        raise SyntaxError, "unexpected '#{error_value}' after '#{after}'"
      end

      private

      def advance
        tok = @cur
        @prev = tok ? tok[1] : @prev
        @cur = @tokenizer.next_token
        tok
      end

      def unexpected!
        val = @cur ? @cur[1] : "$"
        raise SyntaxError, "unexpected '#{val}' after '#{@prev}'"
      end

      def unescape_css_element_name(identifier)
        name = Parser.unescape_css_identifier(identifier)
        raise SyntaxError, "Invalid element name '#{identifier}'" if name == "*"
        name
      end

      def combinator_type(sym)
        case sym
        when :PLUS then :DIRECT_ADJACENT_SELECTOR
        when :GREATER then :CHILD_SELECTOR
        when :TILDE then :FOLLOWING_SELECTOR
        when :DOUBLESLASH then :DESCENDANT_SELECTOR
        when :SLASH then :CHILD_SELECTOR
        end
      end

      def parse_selector_list(allow_eof: false)
        list = []
        advance if @cur && @cur[0] == :S

        first = parse_one_selector
        list << first

        while @cur && @cur[0] == :COMMA
          advance
          advance if @cur && @cur[0] == :S
          list << parse_one_selector
        end

        list
      end

      def parse_one_selector
        unexpected! unless @cur

        if (comb = combinator_type(@cur[0]))
          advance
          rhs = parse_simple_selector_1toN
          return Node.new(comb, [nil, rhs])
        end

        parse_simple_selector_1toN
      end

      # Right-associative chain matching parser.y:
      # simple_selector_1toN:
      #   simple_selector combinator simple_selector_1toN
      # | simple_selector S simple_selector_1toN
      # | simple_selector
      def parse_simple_selector_1toN
        left = parse_simple_selector
        return left unless @cur

        sym = @cur[0]
        if (comb = combinator_type(sym))
          advance
          right = parse_simple_selector_1toN
          Node.new(comb, [left, right])
        elsif sym == :S
          advance
          # If :S is followed by RPAREN (e.g. inside :is(a )) or COMMA, do not treat as descendant
          if @cur.nil? || @cur[0] == :RPAREN || @cur[0] == :COMMA
            # Upstream rejects trailing :S at top-level EOF, so check:
            if @cur.nil?
              raise SyntaxError, "unexpected '$' after ' '"
            end
            return left
          end
          right = parse_simple_selector_1toN
          Node.new(:DESCENDANT_SELECTOR, [left, right])
        else
          left
        end
      end

      def parse_simple_selector
        unexpected! unless @cur
        sym = @cur[0]

        if sym == "@"
          # xpath_attribute: '@' IDENT
          advance
          unexpected! unless @cur && @cur[0] == :IDENT
          ident = advance[1]
          return Node.new(:ATTRIB_NAME, [Parser.unescape_css_identifier(ident)])
        end

        if sym == :FUNCTION || sym == :HAS
          fn = parse_function
          if @cur && (@cur[0] == ":" || @cur[0] == :LSQUARE)
            cond = (@cur[0] == ":") ? parse_pseudo : parse_attrib
            return Node.new(:CONDITIONAL_SELECTOR, [fn, cond])
          end
          return fn
        end

        if sym == :IDENT || sym == "*" || sym == "|"
          el = parse_element_name
          hcap = parse_hcap_0toN
          return hcap ? Node.new(:CONDITIONAL_SELECTOR, [el, hcap]) : el
        end

        if hcap_start?(sym)
          hcap = parse_hcap_1toN
          return Node.new(:CONDITIONAL_SELECTOR, [Node.new(:ELEMENT_NAME, ["*"]), hcap])
        end

        unexpected!
      end

      def parse_element_name
        sym = @cur[0]
        if sym == "*"
          advance
          if @cur && @cur[0] == "|"
            # *|ident or *|*
            advance
            if @cur && @cur[0] == :IDENT
              return Node.new(:ELEMENT_NAME, ["*", unescape_css_element_name(advance[1])])
            elsif @cur && @cur[0] == "*"
              advance
              return Node.new(:ELEMENT_NAME, ["*", "*"])
            end
            unexpected!
          end
          return Node.new(:ELEMENT_NAME, ["*"])
        elsif sym == "|"
          advance
          unexpected! unless @cur && @cur[0] == :IDENT
          return Node.new(:ELEMENT_NAME, [nil, unescape_css_element_name(advance[1])])
        elsif sym == :IDENT
          first_ident = advance[1]
          if @cur && @cur[0] == "|"
            advance
            unexpected! unless @cur && @cur[0] == :IDENT
            second_ident = advance[1]
            return Node.new(:ELEMENT_NAME, [unescape_css_element_name(first_ident), unescape_css_element_name(second_ident)])
          end
          return Node.new(:ELEMENT_NAME, [unescape_css_element_name(first_ident)])
        end

        unexpected!
      end

      def hcap_start?(sym)
        sym == :HASH || sym == "." || sym == :LSQUARE || sym == ":" || sym == :NOT
      end

      def parse_hcap_0toN
        return nil unless @cur && hcap_start?(@cur[0])

        parse_hcap_1toN
      end

      # Right-associative matching parser.y
      def parse_hcap_1toN
        first = parse_single_hcap
        if @cur && hcap_start?(@cur[0])
          rest = parse_hcap_1toN
          Node.new(:COMBINATOR, [first, rest])
        else
          first
        end
      end

      def parse_single_hcap
        case @cur[0]
        when :HASH
          Node.new(:ID, [Parser.unescape_css_identifier(advance[1])])
        when "."
          advance
          unexpected! unless @cur && @cur[0] == :IDENT
          Node.new(:CLASS_CONDITION, [Parser.unescape_css_identifier(advance[1])])
        when :LSQUARE
          parse_attrib
        when ":"
          parse_pseudo
        when :NOT
          parse_negation
        else
          unexpected!
        end
      end

      def parse_attrib
        advance # :LSQUARE
        unexpected! unless @cur

        if @cur[0] == :NUMBER
          num = advance[1]
          unexpected! unless @cur && @cur[0] == :RSQUARE
          advance
          return Node.new(:PSEUDO_CLASS, [Node.new(:FUNCTION, ["nth-child(", num])])
        end

        lhs = if @cur[0] == :FUNCTION
          parse_function
        else
          parse_attrib_name
        end

        vals = parse_attrib_val_0or1
        unexpected! unless @cur && @cur[0] == :RSQUARE
        advance

        if vals
          Node.new(:ATTRIBUTE_CONDITION, [lhs] + vals)
        else
          Node.new(:ATTRIBUTE_CONDITION, [lhs])
        end
      end

      def parse_attrib_name
        unexpected! unless @cur
        sym = @cur[0]
        if sym == "@"
          advance
          unexpected! unless @cur && @cur[0] == :IDENT
          return Node.new(:ATTRIB_NAME, [Parser.unescape_css_identifier(advance[1])])
        elsif sym == "|"
          advance
          unexpected! unless @cur && @cur[0] == :IDENT
          return Node.new(:ATTRIB_NAME, [Parser.unescape_css_identifier(advance[1])])
        elsif sym == :IDENT
          first_ident = advance[1]
          if @cur && @cur[0] == "|"
            advance
            unexpected! unless @cur && @cur[0] == :IDENT
            second_ident = advance[1]
            return Node.new(:ATTRIB_NAME, [Parser.unescape_css_identifier(first_ident), Parser.unescape_css_identifier(second_ident)])
          end
          return Node.new(:ATTRIB_NAME, [Parser.unescape_css_identifier(first_ident)])
        end
        unexpected!
      end

      def parse_attrib_val_0or1
        return nil unless @cur

        op = case @cur[0]
        when :EQUAL then :equal
        when :PREFIXMATCH then :prefix_match
        when :SUFFIXMATCH then :suffix_match
        when :SUBSTRINGMATCH then :substring_match
        when :NOT_EQUAL then :not_equal
        when :INCLUDES then :includes
        when :DASHMATCH then :dash_match
        else return nil
        end
        advance

        unexpected! unless @cur
        val = case @cur[0]
        when :IDENT
          Parser.unescape_css_identifier(advance[1])
        when :STRING
          raw = advance[1]
          Parser.unescape_css_string(raw.byteslice(1, raw.bytesize - 2))
        when :NUMBER
          advance[1]
        else
          unexpected!
        end

        # Optional Selectors Level 4 case-sensitivity flag: [attr="val" i] or [attr="val" s]
        if @cur && @cur[0] == :S
          advance
          if @cur && @cur[0] == :IDENT && (@cur[1] == "i" || @cur[1] == "I" || @cur[1] == "s" || @cur[1] == "S")
            flag = advance[1].downcase
            return [op, val, flag == "i" ? :case_insensitive : :case_sensitive]
          end
        end

        [op, val]
      end

      def parse_pseudo
        advance # ':'
        unexpected! unless @cur

        if @cur[0] == :FUNCTION || @cur[0] == :HAS
          fn = parse_function
          Node.new(:PSEUDO_CLASS, [fn])
        elsif @cur[0] == :IDENT
          Node.new(:PSEUDO_CLASS, [advance[1]])
        elsif @cur[0] == ":"
          # Double-colon pseudo-element ::first-line etc.
          advance
          unexpected! unless @cur && @cur[0] == :IDENT
          Node.new(:PSEUDO_CLASS, [advance[1]])
        else
          unexpected!
        end
      end

      def parse_negation
        advance # :NOT (":not(")
        advance if @cur && @cur[0] == :S
        unexpected! unless @cur

        first = parse_negation_arg
        if @cur && @cur[0] == :COMMA
          list = [first]
          while @cur && @cur[0] == :COMMA
            advance
            advance if @cur && @cur[0] == :S
            list << parse_negation_arg
          end
          unexpected! unless @cur && @cur[0] == :RPAREN
          advance
          return Node.new(:NOT, list)
        end

        unexpected! unless @cur && @cur[0] == :RPAREN
        advance
        Node.new(:NOT, [first])
      end

      def parse_negation_arg
        if hcap_start?(@cur[0])
          hcap = parse_hcap_1toN
          if @cur && combinator_type(@cur[0])
            lhs = Node.new(:CONDITIONAL_SELECTOR, [Node.new(:ELEMENT_NAME, ["*"]), hcap])
            comb = combinator_type(advance[0])
            right = parse_simple_selector_1toN
            return Node.new(comb, [lhs, right])
          elsif @cur && @cur[0] == :S
            advance
            if @cur && @cur[0] != :RPAREN && @cur[0] != :COMMA
              lhs = Node.new(:CONDITIONAL_SELECTOR, [Node.new(:ELEMENT_NAME, ["*"]), hcap])
              right = parse_simple_selector_1toN
              return Node.new(:DESCENDANT_SELECTOR, [lhs, right])
            end
          end
          return hcap
        end
        parse_one_selector
      end

      def parse_function
        fn_tok = advance
        fn_name = fn_tok[1].strip

        if fn_tok[0] == :HAS || fn_name == "is(" || fn_name == "where("
          selectors = parse_selector_list
          unexpected! unless @cur && @cur[0] == :RPAREN
          advance
          return Node.new(:FUNCTION, [fn_name] + selectors)
        end

        if @cur && @cur[0] == :RPAREN
          advance
          return Node.new(:FUNCTION, [fn_name])
        end

        # Check for nth-child / nth-last-child / nth-of-type / nth-last-of-type / nth
        if nth_function_name?(fn_name)
          arg = parse_nth_or_expr
          of_sel = nil
          if (fn_name == "nth-child(" || fn_name == "nth-last-child(")
            saw_s = false
            if @cur && @cur[0] == :S
              saw_s = true
              advance
            elsif @saw_nth_ws
              saw_s = true
              @saw_nth_ws = false
            end
            if saw_s && @cur && @cur[0] == :IDENT && @cur[1].casecmp?("of")
              advance
              advance if @cur && @cur[0] == :S
              of_sel = Node.new(:OF, parse_selector_list)
            end
          end
          unexpected! unless @cur && @cur[0] == :RPAREN
          advance
          vals = [fn_name, arg]
          vals << of_sel if of_sel
          return Node.new(:FUNCTION, vals)
        end

        args = parse_expr_list
        unexpected! unless @cur && @cur[0] == :RPAREN
        advance
        Node.new(:FUNCTION, [fn_name] + args)
      end

      def nth_function_name?(name)
        name == "nth-child(" || name == "nth-last-child(" ||
          name == "nth-of-type(" || name == "nth-last-of-type(" || name == "nth("
      end

      def parse_nth_or_expr
        unexpected! unless @cur
        sym = @cur[0]

        if sym == :NUMBER
          num = advance[1]
          if @cur && @cur[0] == :IDENT
            ident = advance[1].downcase
            if ident == "n"
              if @cur && @cur[0] == :PLUS
                advance
                unexpected! unless @cur && @cur[0] == :NUMBER
                return Node.new(:NTH, [num, "n", "+", advance[1]])
              elsif @cur && @cur[0] == :S
                advance
                if @cur && (@cur[0] == "-" || (@cur[0] == :NUMBER && @cur[1].start_with?("-")))
                  if @cur[0] == "-"
                    advance
                    advance if @cur && @cur[0] == :S
                    unexpected! unless @cur && @cur[0] == :NUMBER
                    return Node.new(:NTH, [num, "n", "-", advance[1]])
                  else
                    b_str = advance[1]
                    return Node.new(:NTH, [num, "n", "-", b_str.byteslice(1, b_str.bytesize - 1)])
                  end
                end
                @saw_nth_ws = true
                return Node.new(:NTH, [num, "n", "+", "0"])
              else
                return Node.new(:NTH, [num, "n", "+", "0"])
              end
            elsif ident.start_with?("n-")
              b_str = ident.byteslice(2, ident.bytesize - 2)
              raise SyntaxError, "parse error on IDENT '#{ident}'" unless /\A\d+\z/.match?(b_str)
              return Node.new(:NTH, [num, "n", "-", b_str])
            else
              raise SyntaxError, "parse error on IDENT '#{ident}'"
            end
          end
          return num
        elsif sym == :IDENT
          raw = advance[1]
          down = raw.downcase
          case down
          when "even"
            return Node.new(:NTH, ["2", "n", "+", "0"])
          when "odd"
            return Node.new(:NTH, ["2", "n", "+", "1"])
          when "n"
            if @cur && @cur[0] == :PLUS
              advance
              unexpected! unless @cur && @cur[0] == :NUMBER
              return Node.new(:NTH, ["1", "n", "+", advance[1]])
            end
            return Node.new(:NTH, ["1", "n", "+", "0"])
          when "-n"
            if @cur && @cur[0] == :PLUS
              advance
              unexpected! unless @cur && @cur[0] == :NUMBER
              return Node.new(:NTH, ["-1", "n", "+", advance[1]])
            end
            return Node.new(:NTH, ["-1", "n", "+", "0"])
          else
            if (m = /\A(-?)n-(\d+)\z/.match(down))
              return Node.new(:NTH, ["#{m[1]}1", "n", "-", m[2]])
            end
            return raw
          end
        elsif sym == :PLUS
          advance
          unexpected! unless @cur && @cur[0] == :NUMBER
          return advance[1]
        end

        unexpected!
      end

      def parse_expr_list
        args = [parse_expr_atom]
        while @cur && @cur[0] == :COMMA
          advance
          args << parse_expr_atom
        end
        args
      end

      def parse_expr_atom
        unexpected! unless @cur
        case @cur[0]
        when :NUMBER
          advance[1]
        when :STRING
          advance[1]
        when :IDENT
          raw = advance[1]
          case raw.downcase
          when "even" then Node.new(:NTH, ["2", "n", "+", "0"])
          when "odd"  then Node.new(:NTH, ["2", "n", "+", "1"])
          when "n"    then Node.new(:NTH, ["1", "n", "+", "0"])
          when /\A(-?)n-(\d+)\z/
            Node.new(:NTH, ["#{$1}1", "n", "-", $2])
          else
            raw
          end
        when "@"
          advance
          unexpected! unless @cur && @cur[0] == :IDENT
          Node.new(:ATTRIB_NAME, [Parser.unescape_css_identifier(advance[1])])
        else
          unexpected!
        end
      end
    end
  end
end
