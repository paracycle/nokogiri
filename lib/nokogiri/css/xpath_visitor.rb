# frozen_string_literal: true

module Nokogiri
  module CSS
    class XPathVisitor
      WILDCARD_NAMESPACES = Nokogiri.libxml2_patches.include?("0009-allow-wildcard-namespaces.patch") # :nodoc:

      XPATH_NAME = /\A(?:[A-Za-z_]|[^\x00-\x7F])(?:[A-Za-z0-9_.-]|[^\x00-\x7F])*\z/
      private_constant :XPATH_NAME

      module BuiltinsConfig
        NEVER   = :never
        ALWAYS  = :always
        OPTIMAL = :optimal
        VALUES  = [NEVER, ALWAYS, OPTIMAL].freeze
      end

      module DoctypeConfig
        XML   = :xml
        HTML4 = :html4
        HTML5 = :html5
        VALUES = [XML, HTML4, HTML5].freeze
      end

      attr_reader :builtins
      attr_reader :doctype
      attr_reader :prefix
      attr_reader :namespaces

      def initialize(
        builtins: BuiltinsConfig::NEVER,
        doctype: DoctypeConfig::XML,
        prefix: Nokogiri::XML::XPath::GLOBAL_SEARCH_PREFIX,
        namespaces: nil
      )
        unless BuiltinsConfig::VALUES.include?(builtins)
          raise(ArgumentError, "Invalid values #{builtins.inspect} for builtins: keyword parameter")
        end
        unless DoctypeConfig::VALUES.include?(doctype)
          raise(ArgumentError, "Invalid values #{doctype.inspect} for doctype: keyword parameter")
        end

        @builtins = builtins
        @doctype = doctype
        @prefix = prefix
        @namespaces = namespaces
      end

      def config
        { builtins: @builtins, doctype: @doctype, prefix: @prefix, namespaces: @namespaces }
      end

      def visit_function(node)
        fn = node.value.first
        msg = :"visit_function_#{fn.delete("(")}"
        return send(msg, node) if respond_to?(msg)

        case fn
        when /\Atext\(/
          "child::text()"
        when /\Aself\(/
          "self::#{node.value[1]}"
        when /\Aeq\(/
          "position()=#{node.value[1]}"
        when /\A(nth|nth-of-type)\(/
          if node.value[1].is_a?(Nokogiri::CSS::Node) && node.value[1].type == :NTH
            nth(node.value[1])
          else
            "position()=#{node.value[1]}"
          end
        when /\Anth-child\(/
          of_node = node.value[2]
          if of_node.is_a?(Nokogiri::CSS::Node) && of_node.type == :OF
            nth_of_selector(node.value[1], of_node, last: false)
          elsif node.value[1].is_a?(Nokogiri::CSS::Node) && node.value[1].type == :NTH
            nth(node.value[1], child: true)
          else
            "count(preceding-sibling::*)=#{node.value[1].to_i - 1}"
          end
        when /\Anth-last-of-type\(/
          if node.value[1].is_a?(Nokogiri::CSS::Node) && node.value[1].type == :NTH
            nth(node.value[1], last: true)
          else
            index = node.value[1].to_i - 1
            index == 0 ? "position()=last()" : "position()=last()-#{index}"
          end
        when /\Anth-last-child\(/
          of_node = node.value[2]
          if of_node.is_a?(Nokogiri::CSS::Node) && of_node.type == :OF
            nth_of_selector(node.value[1], of_node, last: true)
          elsif node.value[1].is_a?(Nokogiri::CSS::Node) && node.value[1].type == :NTH
            nth(node.value[1], last: true, child: true)
          else
            "count(following-sibling::*)=#{node.value[1].to_i - 1}"
          end
        when /\A(first|first-of-type)\(/
          "position()=1"
        when /\A(last|last-of-type)\(/
          "position()=last()"
        when /\Acontains\(/
          "contains(.,#{xpath_function_argument(node.value[1])})"
        when /\Agt\(/
          "position()>#{node.value[1]}"
        when /\Aonly-child\(/
          "last()=1"
        when /\Acomment\(/
          "comment()"
        when /\Ahas\(/
          clauses = node.value[1..-1].map do |sub|
            is_direct = sub.value[0].nil?
            ".#{"//" unless is_direct}#{sub.accept(self)}"
          end
          clauses.length == 1 ? clauses.first : clauses.join(" or ")
        when /\A(is|where)\(/
          clauses = node.value[1..-1].map { |sub| selector_as_self_predicate(sub) }
          clauses.length == 1 ? clauses.first : "(#{clauses.join(" or ")})"
        else
          validate_xpath_function_name(fn)
          args = ["."]
          args += node.value[1..-1].map { |arg| xpath_function_argument(arg) }
          "nokogiri:#{fn}#{args.join(",")})"
        end
      end

      def visit_not(node)
        if node.value.length == 1
          child = node.value.first
          if child.type == :ELEMENT_NAME
            "not(self::#{child.accept(self)})"
          elsif child.type == :CONDITIONAL_SELECTOR || child.type == :DESCENDANT_SELECTOR ||
              child.type == :CHILD_SELECTOR || child.type == :DIRECT_ADJACENT_SELECTOR ||
              child.type == :FOLLOWING_SELECTOR
            "not(#{selector_as_self_predicate(child)})"
          else
            "not(#{child.accept(self)})"
          end
        else
          clauses = node.value.map { |sub| selector_as_self_predicate(sub) }
          "not(#{clauses.join(" or ")})"
        end
      end

      def visit_id(node)
        "@id=#{xpath_string_literal(node.value.first.delete_prefix("#"))}"
      end

      def visit_attribute_condition(node)
        attribute = node.value.first.accept(self)
        return attribute if node.value.length == 1

        op = node.value[1]
        str_value = node.value[2]
        ci = (node.value[3] == :case_insensitive)

        if ci
          lhs = "translate(#{attribute},'ABCDEFGHIJKLMNOPQRSTUVWXYZ','abcdefghijklmnopqrstuvwxyz')"
          str_value = str_value.downcase
        else
          lhs = attribute
        end

        value = xpath_string_literal(str_value)

        case op
        when :equal
          "#{lhs}=#{value}"
        when :not_equal
          "#{lhs}!=#{value}"
        when :substring_match
          "contains(#{lhs},#{value})"
        when :prefix_match
          "starts-with(#{lhs},#{value})"
        when :dash_match
          "#{lhs}=#{value} or starts-with(#{lhs},concat(#{value},'-'))"
        when :includes
          css_class(lhs, str_value)
        when :suffix_match
          "substring(#{lhs},string-length(#{lhs})-string-length(#{value})+1,string-length(#{value}))=#{value}"
        else
          "#{lhs} #{op} #{value}"
        end
      end

      def visit_pseudo_class(node)
        first = node.value.first
        if first.is_a?(Nokogiri::CSS::Node) && first.type == :FUNCTION
          first.accept(self)
        else
          msg = :"visit_pseudo_class_#{first.delete("(")}"
          return send(msg, node) if respond_to?(msg)

          case first
          when "first" then "position()=1"
          when "first-child" then "count(preceding-sibling::*)=0"
          when "last" then "position()=last()"
          when "last-child" then "count(following-sibling::*)=0"
          when "first-of-type" then "position()=1"
          when "last-of-type" then "position()=last()"
          when "only-child" then "count(preceding-sibling::*)=0 and count(following-sibling::*)=0"
          when "only-of-type" then "last()=1"
          when "empty" then "not(node())"
          when "parent" then "node()"
          when "root" then "not(parent::*)"
          else
            validate_xpath_function_name(first)
            "nokogiri:#{first}(.)"
          end
        end
      end

      def visit_class_condition(node)
        css_class("@class", node.value.first)
      end

      def visit_combinator(node)
        if is_of_type_pseudo_class?(node.value.last)
          "#{node.value.first&.accept(self)}][#{node.value.last.accept(self)}"
        else
          "#{node.value.first&.accept(self)} and #{node.value.last.accept(self)}"
        end
      end

      {
        "direct_adjacent_selector" => "/following-sibling::*[1]/self::",
        "following_selector" => "/following-sibling::",
        "descendant_selector" => "//",
        "child_selector" => "/",
      }.each do |k, v|
        class_eval <<~RUBY, __FILE__, __LINE__ + 1
          def visit_#{k}(node)
            "\#{node.value.first.accept(self) if node.value.first}#{v}\#{node.value.last.accept(self)}"
          end
        RUBY
      end

      def visit_conditional_selector(node)
        "#{node.value.first.accept(self)}[#{node.value.last.accept(self)}]"
      end

      def visit_element_name(node)
        html5_local_name = @doctype == DoctypeConfig::HTML5 && html5_element_name_needs_namespace_handling(node)
        node.value.each { |name| validate_xpath_element_name(name) } unless html5_local_name

        if html5_local_name
          name = node.value.first
          if @builtins == BuiltinsConfig::ALWAYS || (@builtins == BuiltinsConfig::OPTIMAL && Nokogiri.uses_libxml?)
            if WILDCARD_NAMESPACES && xpath_name?(name)
              "*:#{name}"
            else
              "*[nokogiri-builtin:local-name-is(#{xpath_string_literal(name)})]"
            end
          else
            "*[local-name()=#{xpath_string_literal(name)}]"
          end
        elsif node.value.length == 2
          if node.value.first.nil?
            node.value.last
          else
            node.value.join(":")
          end
        elsif node.value.first != "*" && @namespaces&.key?("xmlns")
          "xmlns:#{node.value.first}"
        else
          node.value.first
        end
      end

      def visit_attrib_name(node)
        if node.value.length == 2
          unless node.value.all? { |name| xpath_name?(name) }
            raise Nokogiri::CSS::SyntaxError, "Invalid attribute name '#{node.value.join("|")}'"
          end

          "@#{node.value.join(":")}"
        elsif xpath_name?(node.value.first)
          "@#{node.value.first}"
        else
          "@*[namespace-uri()='' and name()=#{xpath_string_literal(node.value.first)}]"
        end
      end

      def accept(node)
        node.accept(self)
      end

      private

      def selector_as_self_predicate(sub)
        case sub.type
        when :ELEMENT_NAME
          "self::#{sub.accept(self)}"
        when :CONDITIONAL_SELECTOR
          el = sub.value.first
          if el.type == :ELEMENT_NAME && el.value.length == 1 && el.value.first == "*"
            sub.value.last.accept(self)
          else
            "self::#{el.accept(self)}[#{sub.value.last.accept(self)}]"
          end
        when :CHILD_SELECTOR
          lhs, rhs = sub.value
          rhs_pred = selector_as_self_predicate(rhs)
          lhs_pred = selector_as_self_predicate(lhs)
          "(#{rhs_pred} and parent::*[#{lhs_pred}])"
        when :DESCENDANT_SELECTOR
          lhs, rhs = sub.value
          rhs_pred = selector_as_self_predicate(rhs)
          lhs_pred = selector_as_self_predicate(lhs)
          "(#{rhs_pred} and ancestor::*[#{lhs_pred}])"
        when :DIRECT_ADJACENT_SELECTOR
          lhs, rhs = sub.value
          rhs_pred = selector_as_self_predicate(rhs)
          lhs_pred = selector_as_self_predicate(lhs)
          "(#{rhs_pred} and preceding-sibling::*[1][#{lhs_pred}])"
        when :FOLLOWING_SELECTOR
          lhs, rhs = sub.value
          rhs_pred = selector_as_self_predicate(rhs)
          lhs_pred = selector_as_self_predicate(lhs)
          "(#{rhs_pred} and preceding-sibling::*[#{lhs_pred}])"
        else
          sub.accept(self)
        end
      end

      def nth_of_selector(arg, of_node, last:)
        sel_pred = of_node.value.map { |s| selector_as_self_predicate(s) }.join(" or ")
        axis = last ? "following-sibling::*" : "preceding-sibling::*"
        pos_expr = "(count(#{axis}[#{sel_pred}])+1)"
        nth_cond = if arg.is_a?(Nokogiri::CSS::Node) && arg.type == :NTH
          a, b = read_a_and_positive_b(arg.value)
          if a.zero?
            "#{pos_expr}=#{b}"
          elsif b.zero? && a.positive?
            "(#{pos_expr} mod #{a})=0"
          else
            compare = a < 0 ? "<=" : ">="
            if a.abs == 1
              "#{pos_expr}#{compare}#{b}"
            else
              "(#{pos_expr}#{compare}#{b}) and (((#{pos_expr}-#{b}) mod #{a.abs})=0)"
            end
          end
        else
          "#{pos_expr}=#{arg.to_i}"
        end
        "(#{sel_pred}) and (#{nth_cond})"
      end

      def validate_xpath_function_name(name)
        if name.start_with?("-")
          raise Nokogiri::CSS::SyntaxError, "Invalid XPath function name '#{name}'"
        end
      end

      def validate_xpath_element_name(name)
        unless name.nil? || name == "*" || xpath_name?(name)
          raise Nokogiri::CSS::SyntaxError, "Invalid element name '#{name}'"
        end
      end

      def xpath_name?(name)
        XPATH_NAME.match?(name)
      end

      def xpath_function_argument(arg)
        if arg.is_a?(Nokogiri::CSS::Node)
          arg.accept(self)
        elsif arg.is_a?(String) && (arg.start_with?("'") || arg.start_with?('"'))
          xpath_string_literal(Parser.unescape_css_string(arg.byteslice(1, arg.bytesize - 2)))
        else
          arg
        end
      end

      def html5_element_name_needs_namespace_handling(node)
        node.value.length == 1 && node.value.first != "*"
      end

      def nth(node, options = {})
        unless node.value.size == 4
          raise(ArgumentError, "expected an+b node to contain 4 tokens, but is #{node.value.inspect}")
        end

        a, b = read_a_and_positive_b(node.value)
        position = if options[:child]
          options[:last] ? "(count(following-sibling::*)+1)" : "(count(preceding-sibling::*)+1)"
        else
          options[:last] ? "(last()-position()+1)" : "position()"
        end

        if a.zero?
          "#{position}=#{b}"
        elsif b.zero? && a.positive?
          "(#{position} mod #{a})=0"
        else
          compare = a < 0 ? "<=" : ">="
          if a.abs == 1
            "#{position}#{compare}#{b}"
          else
            "(#{position}#{compare}#{b}) and (((#{position}-#{b}) mod #{a.abs})=0)"
          end
        end
      end

      def read_a_and_positive_b(values)
        op = values[2].strip
        if op == "+"
          a = values[0].to_i
          b = values[3].to_i
        elsif op == "-"
          a = values[0].to_i
          b = a.zero? ? -values[3].to_i : a - (values[3].to_i % a)
        else
          raise ArgumentError, "expected an+b node to have either + or - as the operator, but is #{op.inspect}"
        end
        [a, b]
      end

      def is_of_type_pseudo_class?(node)
        if node.type == :PSEUDO_CLASS
          v = node.value[0]
          str = (v.is_a?(Nokogiri::CSS::Node) && v.type == :FUNCTION) ? v.value[0] : v
          str =~ /(nth|first|last|only)-of-type(\()?/
        end
      end

      def css_class(hay, needle)
        if @builtins == BuiltinsConfig::ALWAYS || (@builtins == BuiltinsConfig::OPTIMAL && Nokogiri.uses_libxml?)
          "nokogiri-builtin:css-class(#{hay},#{xpath_string_literal(needle)})"
        else
          "contains(concat(' ',normalize-space(#{hay}),' '),#{xpath_string_literal(" #{needle} ")})"
        end
      end

      def xpath_string_literal(string)
        if !string.include?("'")
          "'#{string}'"
        elsif !string.include?('"')
          %("#{string}")
        else
          "concat('" + string.split("'", -1).join(%q{',"'",'}) + "')"
        end
      end
    end
  end
end
