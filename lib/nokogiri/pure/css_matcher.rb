# frozen_string_literal: true

module Nokogiri
  module Pure
    # ZJIT-optimized Direct CSS Selector Matcher.
    # Compiles Nokogiri::CSS::Node ASTs into shape-stable, right-to-left matcher plans
    # that walk the intrusive doubly-linked DOM directly with ZERO XPath translation,
    # early-exit for at_css, and O(depth) Node#matches?.
    # Falls back seamlessly to CSS.xpath_for + XPathEvaluator for custom handlers,
    # XPath-extended target selectors (@attr, text(), comment()), jQuery positional
    # pseudos, compound-conditioned *-of-type, or unknown pseudos.
    class CssMatcher
      ELEMENT_NODE       = XML::Node::ELEMENT_NODE
      DOCUMENT_NODE      = XML::Node::DOCUMENT_NODE
      HTML_DOCUMENT_NODE = XML::Node::HTML_DOCUMENT_NODE

      XPATH_NAME = /\A(?:[A-Za-z_]|[^\x00-\x7F])(?:[A-Za-z0-9_.-]|[^\x00-\x7F])*\z/

      # Combinator tags (integer constants)
      COMB_NONE       = 0
      COMB_DESCENDANT = 1
      COMB_CHILD      = 2
      COMB_ADJACENT   = 3
      COMB_SIBLING    = 4
      PREFIX_CHILD_DESC = 5
      PREFIX_SIB_TREE   = 6

      # Namespace matching modes
      NS_ANY  = 0 # Ignore namespace (HTML5 unprefixed, or * wildcard)
      NS_NONE = 1 # Must have nil namespace (XML unprefixed without default xmlns, or |tag)
      NS_URI  = 2 # Must match specific @ns_uri

      # Attribute operator tags
      ATTR_EXISTS    = 0
      ATTR_EQ        = 1
      ATTR_NEQ       = 2
      ATTR_INCLUDES  = 3
      ATTR_DASH      = 4
      ATTR_PREFIX    = 5
      ATTR_SUFFIX    = 6
      ATTR_SUBSTRING = 7

      # Pseudo-class tags
      PS_FIRST_CHILD      = 0
      PS_LAST_CHILD       = 1
      PS_ONLY_CHILD       = 2
      PS_EMPTY            = 3
      PS_ROOT             = 4
      PS_NTH_CHILD        = 5
      PS_NTH_LAST_CHILD   = 6
      PS_FIRST_OF_TYPE    = 7
      PS_LAST_OF_TYPE     = 8
      PS_ONLY_OF_TYPE     = 9
      PS_NTH_OF_TYPE      = 10
      PS_NTH_LAST_OF_TYPE = 11
      PS_NOT              = 12
      PS_IS               = 13
      PS_HAS              = 14
      PS_CONTAINS         = 15
      PS_PARENT           = 16

      FALLBACK = Object.new.freeze
      ID_ATTR_NAME = -"id"
      CLASS_ATTR_NAME = -"class"

      # Shape-stable attribute check (fixed 8 ivars)
      class AttrCheck
        attr_reader :name, :name_len, :name_b0, :ns_mode, :ns_uri, :op, :val, :ci

        def initialize(name, ns_mode, ns_uri, op, val, ci)
          @name     = -name
          @name_len = @name.bytesize
          @name_b0  = @name_len > 0 ? @name.getbyte(0) : -1
          @ns_mode  = ns_mode
          @ns_uri   = ns_uri
          @op       = op
          @val      = val
          @ci       = ci
        end
      end

      # Shape-stable pseudo-class check (fixed 5 ivars)
      class PseudoCheck
        attr_reader :kind, :a, :b, :sub, :val

        def initialize(kind, a = 0, b = 0, sub = nil, val = nil)
          @kind = kind
          @a    = a
          @b    = b
          @sub  = sub
          @val  = val
        end
      end

      MASK_TAG     = 1
      MASK_NS      = 2
      MASK_ID      = 4
      MASK_CLASS1  = 8
      MASK_CLASSES = 16
      MASK_ATTRS   = 32
      MASK_PSEUDOS = 64
      MASK_CONDS   = MASK_ID | MASK_CLASS1 | MASK_CLASSES | MASK_ATTRS | MASK_PSEUDOS

      # Shape-stable compound selector node in a right-to-left chain (fixed 14 ivars)
      class Compound
        attr_reader :combinator, :prev, :tag, :tag_len, :tag_b0, :ns_mode, :ns_uri
        attr_reader :id, :class1, :classes, :attrs, :pseudos, :has_conditions, :cond_mask

        def initialize(combinator, prev, tag, ns_mode, ns_uri, id, class1, classes, attrs, pseudos)
          @combinator     = combinator
          @prev           = prev
          @tag            = tag ? -tag : nil
          @tag_len        = @tag ? @tag.bytesize : 0
          @tag_b0         = (@tag && @tag_len > 0) ? @tag.getbyte(0) : -1
          @ns_mode        = ns_mode
          @ns_uri         = ns_uri
          @id             = id
          @class1         = class1
          @classes        = classes
          @attrs          = attrs
          @pseudos        = pseudos
          mask = 0
          mask |= MASK_TAG     if @tag
          mask |= MASK_NS      if ns_mode != NS_ANY
          mask |= MASK_ID      if id
          mask |= MASK_CLASS1  if class1
          mask |= MASK_CLASSES if classes
          mask |= MASK_ATTRS   if attrs
          mask |= MASK_PSEUDOS if pseudos
          @cond_mask      = mask
          @has_conditions = (mask & MASK_CONDS) != 0
        end

        def _with_link(combinator, prev)
          Compound.new(combinator, prev, @tag, @ns_mode, @ns_uri, @id, @class1, @classes, @attrs, @pseudos)
        end
      end

      # Shape-stable compiled selector plan (fixed 9 ivars)
      class Plan
        attr_reader :selectors, :single, :prefixless_comb
        attr_reader :fast_kind, :fast_str, :fast_len, :fast_b0, :fast_ns_mode, :fast_ns_uri

        FAST_NONE  = 0
        FAST_TAG   = 1
        FAST_CLASS = 2
        FAST_ID    = 3
        FAST_ALL   = 4

        def initialize(selectors)
          @selectors = selectors
          @single    = (selectors.length == 1) ? selectors[0] : nil
          @prefixless_comb = _compute_prefixless(selectors)
          @fast_kind    = FAST_NONE
          @fast_str     = nil
          @fast_len     = 0
          @fast_b0      = -1
          @fast_ns_mode = NS_ANY
          @fast_ns_uri  = nil

          if @single && @single.combinator == COMB_NONE && @single.prev.nil?
            s = @single
            if !s.has_conditions
              if s.tag.nil? && s.ns_mode == NS_ANY
                @fast_kind = FAST_ALL
              elsif s.tag
                @fast_kind    = FAST_TAG
                @fast_str     = s.tag
                @fast_len     = s.tag_len
                @fast_b0      = s.tag_b0
                @fast_ns_mode = s.ns_mode
                @fast_ns_uri  = s.ns_uri
              end
            elsif s.tag.nil? && s.ns_mode == NS_ANY && s.attrs.nil? && s.pseudos.nil?
              if s.id && s.class1.nil?
                @fast_kind = FAST_ID
                @fast_str  = s.id
                @fast_len  = s.id.bytesize
                @fast_b0   = @fast_len > 0 ? s.id.getbyte(0) : -1
              elsif s.class1 && s.classes.nil? && s.id.nil?
                @fast_kind = FAST_CLASS
                @fast_str  = s.class1
                @fast_len  = s.class1.bytesize
                @fast_b0   = @fast_len > 0 ? s.class1.getbyte(0) : -1
              end
            end
          end
        end

        private

        def _compute_prefixless(selectors)
          first = _prefixless_kind(selectors[0])
          i = 1
          len = selectors.length
          while i < len
            return -1 if _prefixless_kind(selectors[i]) != first
            i += 1
          end
          first
        end

        def _prefixless_kind(comp)
          prev = comp.prev
          return comp.combinator if prev.nil?

          cur = prev
          cur = cur.prev while cur.prev
          lcomb = cur.combinator
          if lcomb == COMB_NONE
            COMB_NONE
          elsif lcomb == COMB_CHILD
            PREFIX_CHILD_DESC
          else
            PREFIX_SIB_TREE
          end
        end
      end

      CACHE_LIMIT = 1024

      class << self
        def clear_cache
          caches = Thread.current[:nokogiri_css_matcher_cache]
          if caches
            caches[0].clear
            caches[1].clear
            caches[2].clear
            caches[3].clear
          end
        end

        # Returns Array<Node> on direct match, or FALLBACK if XPath fallback is needed.
        def match_all(scope_root, selector, doc, ns_map, has_explicit_ns, include_self)
          plan = lookup_or_compile(selector, doc, ns_map, has_explicit_ns)
          return FALLBACK if plan.equal?(FALLBACK)

          exec_match_all(scope_root, plan, include_self)
        end

        # Returns first matching Node (or nil if no match), or FALLBACK if XPath fallback is needed.
        def match_first(scope_root, selector, doc, ns_map, has_explicit_ns, include_self)
          plan = lookup_or_compile(selector, doc, ns_map, has_explicit_ns)
          return FALLBACK if plan.equal?(FALLBACK)

          exec_match_first(scope_root, plan, include_self)
        end

        # Returns true/false on direct match, or FALLBACK if XPath fallback is needed.
        def matches_node?(el, selector, doc)
          return false unless el._node_type == ELEMENT_NODE

          plan = lookup_or_compile(selector, doc, nil, false)
          return FALLBACK if plan.equal?(FALLBACK)

          single = plan.single
          if single
            match_chain?(el, single, doc, false)
          else
            match_any_selector?(el, plan.selectors, doc, false)
          end
        end

        # Zero-allocation cache lookup for common no-namespace queries
        def lookup_or_compile(selector, doc, ns_map, has_explicit_ns)
          if selector.empty?
            raise Nokogiri::CSS::SyntaxError, "empty CSS selector"
          end

          doctype = doc.xpath_doctype
          unless has_explicit_ns
            caches = Thread.current[:nokogiri_css_matcher_cache] || (Thread.current[:nokogiri_css_matcher_cache] = [{}, {}, {}, {}])
            root = doc.root
            defs = root ? root._ns_defs : nil
            if defs.nil?
              cache = case doctype
              when CSS::XPathVisitor::DoctypeConfig::HTML5 then caches[2]
              when CSS::XPathVisitor::DoctypeConfig::HTML4 then caches[1]
              else caches[0]
              end
              cached = cache[selector]
              return cached if cached

              plan = compile(selector, doctype, nil, nil)
              cache.clear if cache.size >= CACHE_LIMIT
              cache[selector.frozen? ? selector : -selector] = plan
              return plan
            end

            # Document root has namespace definitions: resolve default xmlns & prefix map
            default_uri = nil
            i = 0
            len = defs.length
            while i < len
              d = defs[i]
              if d.prefix.nil?
                default_uri = d.href
                break
              end
              i += 1
            end

            # If selector has no namespace pipe '|', only default_uri affects compilation!
            unless selector.byteindex("|")
              ns_cache = caches[3]
              key = [selector, doctype, default_uri]
              cached = ns_cache[key]
              return cached if cached

              plan = compile(selector, doctype, default_uri, nil)
              ns_cache.clear if ns_cache.size >= CACHE_LIMIT
              ns_cache[key] = plan
              return plan
            end

            # Build prefix map from root defs
            pmap = {}
            i = 0
            while i < len
              d = defs[i]
              pmap[d.prefix || "xmlns"] = d.href
              i += 1
            end
            return compile(selector, doctype, default_uri, pmap)
          end

          # Explicit namespaces passed by caller
          if has_explicit_ns && ns_map
            pmap = {}
            ns_map.each do |k, v|
              ks = k.to_s
              if (col = ks.byteindex(":"))
                ks = ks.byteslice(col + 1, ks.bytesize - col - 1)
              end
              pmap[ks] = v.to_s unless v.nil?
            end
            default_uri = pmap["xmlns"]
            compile(selector, doctype, default_uri, pmap)
          else
            compile(selector, doctype, nil, nil)
          end
        end

        # --- Compiler: CSS AST -> Plan (or FALLBACK) ---

        def compile(selector, doctype, default_ns_uri, prefix_map)
          asts = CSS::Parser.new.parse(selector)
          if asts.length == 1
            compiled = compile_selector_ast(asts[0], doctype, default_ns_uri, prefix_map)
            return FALLBACK unless compiled
            asts[0] = compiled
            return Plan.new(asts)
          end

          compiled = []
          i = 0
          len = asts.length
          while i < len
            c = compile_selector_ast(asts[i], doctype, default_ns_uri, prefix_map)
            return FALLBACK if c.nil?
            compiled << c
            i += 1
          end
          Plan.new(compiled)
        end

        def compile_selector_ast(ast, doctype, default_ns_uri, prefix_map)
          _compile_selector_chain(ast, COMB_NONE, nil, doctype, default_ns_uri, prefix_map)
        end

        def _compile_selector_chain(cur, combinator, prev, doctype, default_ns_uri, prefix_map)
          while cur
            case cur.type
            when :DESCENDANT_SELECTOR
              lhs = cur.value[0]
              return nil if lhs.nil?
              prev = compile_simple_selector(lhs, combinator, prev, doctype, default_ns_uri, prefix_map)
              return nil unless prev
              combinator = COMB_DESCENDANT
              cur = cur.value[1]
            when :CHILD_SELECTOR
              lhs = cur.value[0]
              if lhs
                prev = compile_simple_selector(lhs, combinator, prev, doctype, default_ns_uri, prefix_map)
                return nil unless prev
              end
              combinator = COMB_CHILD
              cur = cur.value[1]
            when :DIRECT_ADJACENT_SELECTOR
              lhs = cur.value[0]
              if lhs
                prev = compile_simple_selector(lhs, combinator, prev, doctype, default_ns_uri, prefix_map)
                return nil unless prev
              end
              combinator = COMB_ADJACENT
              cur = cur.value[1]
            when :FOLLOWING_SELECTOR
              lhs = cur.value[0]
              if lhs
                prev = compile_simple_selector(lhs, combinator, prev, doctype, default_ns_uri, prefix_map)
                return nil unless prev
              end
              combinator = COMB_SIBLING
              cur = cur.value[1]
            else
              return compile_simple_selector(cur, combinator, prev, doctype, default_ns_uri, prefix_map)
            end
          end
          prev
        end

        def compile_simple_selector(node, combinator, prev, doctype, default_ns_uri, prefix_map)
          case node.type
          when :ELEMENT_NAME
            tag, ns_mode, ns_uri = resolve_element_name(node, doctype, default_ns_uri, prefix_map)
            return nil if ns_mode.nil?
            Compound.new(combinator, prev, tag, ns_mode, ns_uri, nil, nil, nil, nil, nil)
          when :CONDITIONAL_SELECTOR
            el_node = node.value[0]
            cond_node = node.value[1]
            return nil unless el_node.type == :ELEMENT_NAME

            tag, ns_mode, ns_uri = resolve_element_name(el_node, doctype, default_ns_uri, prefix_map)
            return nil if ns_mode.nil?

            conds = []
            flatten_conditions(cond_node, conds)

            id = nil
            class1 = nil
            classes = nil
            attrs = nil
            pseudos = nil
            has_of_type = false

            ci = 0
            clen = conds.length
            while ci < clen
              c = conds[ci]
              case c.type
              when :ID
                val = c.value[0].delete_prefix("#")
                if id.nil?
                  id = val
                elsif id != val
                  # Conflicting IDs -> store as second attr check so it properly fails
                  (attrs ||= []) << AttrCheck.new("id", NS_NONE, nil, ATTR_EQ, val, false)
                end
              when :CLASS_CONDITION
                cls = c.value[0]
                if class1.nil?
                  class1 = cls
                else
                  (classes ||= []) << cls
                end
              when :ATTRIBUTE_CONDITION
                ac = compile_attr_condition(c, prefix_map)
                return nil if ac.nil?
                (attrs ||= []) << ac
              when :NOT
                subs = compile_selector_list_for_pseudo(c.value, doctype, default_ns_uri, prefix_map)
                return nil if subs.nil?
                (pseudos ||= []) << PseudoCheck.new(PS_NOT, 0, 0, subs, nil)
              when :PSEUDO_CLASS
                pc = compile_pseudo_class(c, doctype, default_ns_uri, prefix_map)
                return nil if pc.nil?
                if pc.kind == PS_FIRST_OF_TYPE || pc.kind == PS_LAST_OF_TYPE ||
                    pc.kind == PS_ONLY_OF_TYPE || pc.kind == PS_NTH_OF_TYPE ||
                    pc.kind == PS_NTH_LAST_OF_TYPE
                  has_of_type = true
                end
                (pseudos ||= []) << pc
              else
                return nil
              end
              ci += 1
            end

            # Match Nokogiri's XPathVisitor semantics for compound-conditioned *-of-type
            # (e.g. `div .a:nth-of-type(2n)` or `div/b.a:first-of-type`): fall back to XPath!
            if has_of_type && (tag.nil? || !id.nil? || !class1.nil? || !attrs.nil? || pseudos.length > 1)
              return nil
            end

            Compound.new(combinator, prev, tag, ns_mode, ns_uri, id, class1, classes, attrs, pseudos)
          else
            # :ATTRIB_NAME (@href), :FUNCTION (text(), comment(), self()) -> fallback to XPath
            nil
          end
        end

        def resolve_element_name(node, doctype, default_ns_uri, prefix_map)
          vals = node.value
          is_html5 = (doctype == CSS::XPathVisitor::DoctypeConfig::HTML5)

          if vals.length == 1
            name = vals[0]
            return [nil, NS_ANY, nil] if name == "*"

            unless is_html5 || XPATH_NAME.match?(name)
              raise Nokogiri::CSS::SyntaxError, "Invalid element name '#{name}'"
            end

            if is_html5
              [name, NS_ANY, nil]
            elsif default_ns_uri && doctype == CSS::XPathVisitor::DoctypeConfig::XML
              [name, NS_URI, default_ns_uri]
            else
              [name, NS_NONE, nil]
            end
          else # length == 2: [prefix, local]
            pref = vals[0]
            local = vals[1]
            unless pref.nil? || pref == "*" || XPATH_NAME.match?(pref)
              raise Nokogiri::CSS::SyntaxError, "Invalid element name '#{pref}'"
            end
            unless local == "*" || XPATH_NAME.match?(local)
              raise Nokogiri::CSS::SyntaxError, "Invalid element name '#{local}'"
            end

            tag = (local == "*") ? nil : local
            if pref.nil?
              # |tag -> explicitly no namespace
              [tag, NS_NONE, nil]
            elsif pref == "*"
              # *|tag -> any namespace
              [tag, NS_ANY, nil]
            else
              uri = prefix_map ? prefix_map[pref] : nil
              return [nil, nil, nil] unless uri # Fall back so XPath raises exact SyntaxError on unknown prefix!
              [tag, NS_URI, uri]
            end
          end
        end

        def compile_attr_condition(node, prefix_map)
          lhs = node.value[0]
          return nil unless lhs.type == :ATTRIB_NAME

          vals = lhs.value
          if vals.length == 2
            pref = vals[0]
            local = vals[1]
            unless XPATH_NAME.match?(pref) && XPATH_NAME.match?(local)
              raise Nokogiri::CSS::SyntaxError, "Invalid attribute name '#{vals.join("|")}'"
            end
            uri = prefix_map ? prefix_map[pref] : nil
            return nil unless uri # Fall back for unknown prefix
            ns_mode = NS_URI
            ns_uri = uri
            name = local
          else
            ns_mode = NS_NONE
            ns_uri = nil
            name = vals[0]
          end

          return AttrCheck.new(name, ns_mode, ns_uri, ATTR_EXISTS, nil, false) if node.value.length == 1

          op = case node.value[1]
          when :equal           then ATTR_EQ
          when :not_equal       then ATTR_NEQ
          when :includes        then ATTR_INCLUDES
          when :dash_match      then ATTR_DASH
          when :prefix_match    then ATTR_PREFIX
          when :suffix_match    then ATTR_SUFFIX
          when :substring_match then ATTR_SUBSTRING
          else return nil
          end

          val = node.value[2]
          ci = (node.value[3] == :case_insensitive)
          val = val.downcase if ci
          AttrCheck.new(name, ns_mode, ns_uri, op, val, ci)
        end

        def compile_pseudo_class(node, doctype, default_ns_uri, prefix_map)
          first = node.value[0]
          if first.is_a?(CSS::Node) && first.type == :FUNCTION
            fn = first.value[0]
            case fn
            when "nth-child("
              compile_nth_pseudo(PS_NTH_CHILD, first, doctype, default_ns_uri, prefix_map)
            when "nth-last-child("
              compile_nth_pseudo(PS_NTH_LAST_CHILD, first, doctype, default_ns_uri, prefix_map)
            when "nth-of-type("
              compile_nth_pseudo(PS_NTH_OF_TYPE, first, doctype, default_ns_uri, prefix_map)
            when "nth-last-of-type("
              compile_nth_pseudo(PS_NTH_LAST_OF_TYPE, first, doctype, default_ns_uri, prefix_map)
            when "first-of-type("
              PseudoCheck.new(PS_FIRST_OF_TYPE)
            when "last-of-type("
              PseudoCheck.new(PS_LAST_OF_TYPE)
            when "has("
              subs = compile_selector_list_for_pseudo(first.value[1..-1], doctype, default_ns_uri, prefix_map)
              return nil if subs.nil?
              PseudoCheck.new(PS_HAS, 0, 0, subs, nil)
            when "is(", "where("
              subs = compile_selector_list_for_pseudo(first.value[1..-1], doctype, default_ns_uri, prefix_map)
              return nil if subs.nil?
              PseudoCheck.new(PS_IS, 0, 0, subs, nil)
            when "contains("
              arg = first.value[1]
              return nil unless arg.is_a?(String)
              str = if arg.start_with?("'", '"')
                CSS::Parser.unescape_css_string(arg.byteslice(1, arg.bytesize - 2))
              else
                arg
              end
              PseudoCheck.new(PS_CONTAINS, 0, 0, nil, str)
            else
              # :eq(), :gt(), :nth(), :first(), :last(), :only-child(), custom functions -> fallback
              nil
            end
          else
            case first
            when "first-child"   then PseudoCheck.new(PS_FIRST_CHILD)
            when "last-child"    then PseudoCheck.new(PS_LAST_CHILD)
            when "only-child"    then PseudoCheck.new(PS_ONLY_CHILD)
            when "empty"         then PseudoCheck.new(PS_EMPTY)
            when "parent"        then PseudoCheck.new(PS_PARENT)
            when "root"          then PseudoCheck.new(PS_ROOT)
            when "first-of-type" then PseudoCheck.new(PS_FIRST_OF_TYPE)
            when "last-of-type"  then PseudoCheck.new(PS_LAST_OF_TYPE)
            when "only-of-type"  then PseudoCheck.new(PS_ONLY_OF_TYPE)
            else
              # :first, :last, unknown pseudo-classes -> fallback
              nil
            end
          end
        end

        def compile_nth_pseudo(kind, fn_node, doctype, default_ns_uri, prefix_map)
          arg = fn_node.value[1]
          if arg.is_a?(CSS::Node) && arg.type == :NTH
            vals = arg.value
            return nil unless vals.length == 4
            a = vals[0].to_i
            op = vals[2].strip
            b_raw = vals[3].to_i
            b = (op == "-") ? -b_raw : b_raw
          elsif arg.is_a?(String) && /\A-?\d+\z/.match?(arg)
            a = 0
            b = arg.to_i
          else
            return nil
          end

          of_subs = nil
          of_node = fn_node.value[2]
          if of_node.is_a?(CSS::Node) && of_node.type == :OF
            of_subs = compile_selector_list_for_pseudo(of_node.value, doctype, default_ns_uri, prefix_map)
            return nil if of_subs.nil?
          end

          PseudoCheck.new(kind, a, b, of_subs, nil)
        end

        def compile_selector_list_for_pseudo(ast_list, doctype, default_ns_uri, prefix_map)
          out = []
          i = 0
          len = ast_list.length
          while i < len
            sub = ast_list[i]
            # Handle bare hcap inside :not(.a)
            if sub.type == :CLASS_CONDITION || sub.type == :ID || sub.type == :ATTRIBUTE_CONDITION ||
                sub.type == :PSEUDO_CLASS || sub.type == :NOT || sub.type == :COMBINATOR
              wrapped = CSS::Node.new(:CONDITIONAL_SELECTOR, [CSS::Node.new(:ELEMENT_NAME, ["*"]), sub])
              c = compile_simple_selector(wrapped, COMB_NONE, nil, doctype, default_ns_uri, prefix_map)
            else
              c = compile_selector_ast(sub, doctype, default_ns_uri, prefix_map)
            end
            return nil if c.nil?
            out << c
            i += 1
          end
          out
        end

        def flatten_conditions(node, out)
          if node.type == :COMBINATOR
            flatten_conditions(node.value[0], out)
            flatten_conditions(node.value[1], out)
          else
            out << node
          end
        end

        # --- Direct DOM Execution (ZJIT Hot Loops) ---

        def exec_match_all(scope_root, plan, include_self)
          out = []

          # Prefixless combinators (> a, + a, ~ a, > a b, + a b, ~ a b, mixed comma)
          pcomb = plan.prefixless_comb
          if pcomb != COMB_NONE
            if pcomb == COMB_CHILD
              c = scope_root._first_child
              single = plan.single
              sels = plan.selectors
              while c
                if c._node_type == ELEMENT_NODE
                  if single
                    out << c if match_chain?(c, single, scope_root, include_self)
                  else
                    out << c if match_any_selector?(c, sels, scope_root, include_self)
                  end
                end
                c = c._next_sibling
              end
              return out
            elsif pcomb == COMB_ADJACENT
              c = scope_root._next_sibling
              while c && c._node_type != ELEMENT_NODE
                c = c._next_sibling
              end
              if c
                single = plan.single
                if single
                  out << c if match_chain?(c, single, scope_root, include_self)
                else
                  out << c if match_any_selector?(c, plan.selectors, scope_root, include_self)
                end
              end
              return out
            elsif pcomb == COMB_SIBLING
              c = scope_root._next_sibling
              single = plan.single
              sels = plan.selectors
              while c
                if c._node_type == ELEMENT_NODE
                  if single
                    out << c if match_chain?(c, single, scope_root, include_self)
                  else
                    out << c if match_any_selector?(c, sels, scope_root, include_self)
                  end
                end
                c = c._next_sibling
              end
              return out
            elsif pcomb == PREFIX_CHILD_DESC
              single = plan.single
              if single
                _scan_single_chain_all(scope_root, single, false, out)
              else
                _scan_multi_chain_all(scope_root, plan.selectors, false, out)
              end
              return out
            elsif pcomb == PREFIX_SIB_TREE
              _scan_sib_tree_all(scope_root, plan, out)
              return out
            else
              return _exec_mixed_all(scope_root, plan, include_self)
            end
          end

          # Ultra-tight specialized preorder scans for single tag / .class / #id / *
          fk = plan.fast_kind
          if fk == Plan::FAST_TAG
            _scan_tag_all(scope_root, plan.fast_str, plan.fast_len, plan.fast_b0, plan.fast_ns_mode, plan.fast_ns_uri, include_self, out)
            return out
          elsif fk == Plan::FAST_CLASS
            _scan_class_all(scope_root, plan.fast_str, include_self, out)
            return out
          elsif fk == Plan::FAST_ID
            _scan_id_all(scope_root, plan.fast_str, include_self, out)
            return out
          elsif fk == Plan::FAST_ALL
            _scan_all_elems(scope_root, include_self, out)
            return out
          end

          # General single or multi-selector preorder scan (exact document order, zero duplicates!)
          single = plan.single
          if single
            _scan_single_chain_all(scope_root, single, include_self, out)
          else
            _scan_multi_chain_all(scope_root, plan.selectors, include_self, out)
          end
          out
        end

        def exec_match_first(scope_root, plan, include_self)
          pcomb = plan.prefixless_comb
          if pcomb != COMB_NONE
            if pcomb == COMB_CHILD
              c = scope_root._first_child
              single = plan.single
              sels = plan.selectors
              while c
                if c._node_type == ELEMENT_NODE
                  if single
                    return c if match_chain?(c, single, scope_root, include_self)
                  else
                    return c if match_any_selector?(c, sels, scope_root, include_self)
                  end
                end
                c = c._next_sibling
              end
              return nil
            elsif pcomb == COMB_ADJACENT
              c = scope_root._next_sibling
              c = c._next_sibling while c && c._node_type != ELEMENT_NODE
              return nil unless c
              single = plan.single
              if single
                return c if match_chain?(c, single, scope_root, include_self)
              else
                return c if match_any_selector?(c, plan.selectors, scope_root, include_self)
              end
              return nil
            elsif pcomb == COMB_SIBLING
              c = scope_root._next_sibling
              single = plan.single
              sels = plan.selectors
              while c
                if c._node_type == ELEMENT_NODE
                  if single
                    return c if match_chain?(c, single, scope_root, include_self)
                  else
                    return c if match_any_selector?(c, sels, scope_root, include_self)
                  end
                end
                c = c._next_sibling
              end
              return nil
            elsif pcomb == PREFIX_CHILD_DESC
              return _scan_descendants_first(scope_root, plan)
            elsif pcomb == PREFIX_SIB_TREE
              return _scan_sib_tree_first(scope_root, plan)
            else
              return _exec_mixed_all(scope_root, plan, include_self)[0]
            end
          end

          single = plan.single
          sels = plan.selectors

          if include_self && scope_root._node_type == ELEMENT_NODE
            if single
              return scope_root if match_chain?(scope_root, single, scope_root, true)
            else
              return scope_root if match_any_selector?(scope_root, sels, scope_root, true)
            end
          end

          cur = scope_root._first_child
          depth = 0
          while cur
            if cur._node_type == ELEMENT_NODE
              if single
                return cur if match_chain?(cur, single, scope_root, include_self)
              else
                return cur if match_any_selector?(cur, sels, scope_root, include_self)
              end
              if (child = cur._first_child)
                cur = child
                depth += 1
                next
              end
            end

            sib = cur._next_sibling
            if sib
              cur = sib
            else
              while true
                return nil if depth == 0
                cur = cur._parent
                depth -= 1
                sib = cur._next_sibling
                if sib
                  cur = sib
                  break
                end
              end
            end
          end
          nil
        end

        def _scan_tag_all(root, tag, tlen, tb0, ns_mode, ns_uri, include_self, out)
          if include_self && root._node_type == ELEMENT_NODE
            rn = root._name
            if (rn.equal?(tag) || (rn.bytesize == tlen && rn.getbyte(0) == tb0 && rn == tag)) && (ns_mode == NS_ANY || _ns_ok?(root, ns_mode, ns_uri))
              out << root
            end
          end

          cur = root._first_child
          depth = 0
          while cur
            if cur._node_type == ELEMENT_NODE
              nm = cur._name
              if (nm.equal?(tag) || (nm.bytesize == tlen && nm.getbyte(0) == tb0 && nm == tag)) && (ns_mode == NS_ANY || _ns_ok?(cur, ns_mode, ns_uri))
                out << cur
              end
              if (child = cur._first_child)
                cur = child
                depth += 1
                next
              end
            end

            sib = cur._next_sibling
            if sib
              cur = sib
            else
              while true
                return if depth == 0
                cur = cur._parent
                depth -= 1
                sib = cur._next_sibling
                if sib
                  cur = sib
                  break
                end
              end
            end
          end
        end

        def _scan_class_all(root, cls, include_self, out)
          if include_self && root._node_type == ELEMENT_NODE && _has_class_fast?(root, cls)
            out << root
          end

          cur = root._first_child
          depth = 0
          while cur
            if cur._node_type == ELEMENT_NODE
              out << cur if _has_class_fast?(cur, cls)
              if (child = cur._first_child)
                cur = child
                depth += 1
                next
              end
            end

            sib = cur._next_sibling
            if sib
              cur = sib
            else
              while true
                return if depth == 0
                cur = cur._parent
                depth -= 1
                sib = cur._next_sibling
                if sib
                  cur = sib
                  break
                end
              end
            end
          end
        end

        def _scan_id_all(root, id, include_self, out)
          if include_self && root._node_type == ELEMENT_NODE && _attr_id_eq?(root, id)
            out << root
          end

          cur = root._first_child
          depth = 0
          while cur
            if cur._node_type == ELEMENT_NODE
              out << cur if _attr_id_eq?(cur, id)
              if (child = cur._first_child)
                cur = child
                depth += 1
                next
              end
            end

            sib = cur._next_sibling
            if sib
              cur = sib
            else
              while true
                return if depth == 0
                cur = cur._parent
                depth -= 1
                sib = cur._next_sibling
                if sib
                  cur = sib
                  break
                end
              end
            end
          end
        end

        def _scan_all_elems(root, include_self, out)
          out << root if include_self && root._node_type == ELEMENT_NODE

          cur = root._first_child
          depth = 0
          while cur
            if cur._node_type == ELEMENT_NODE
              out << cur
              if (child = cur._first_child)
                cur = child
                depth += 1
                next
              end
            end

            sib = cur._next_sibling
            if sib
              cur = sib
            else
              while true
                return if depth == 0
                cur = cur._parent
                depth -= 1
                sib = cur._next_sibling
                if sib
                  cur = sib
                  break
                end
              end
            end
          end
        end

        def _scan_single_chain_all(root, single, include_self, out)
          has_tag = (single.cond_mask & MASK_TAG) != 0
          tag  = single.tag
          tlen = single.tag_len
          tb0  = single.tag_b0

          if include_self && root._node_type == ELEMENT_NODE
            if !has_tag || ((rn = root._name).bytesize == tlen && rn.getbyte(0) == tb0 && rn == tag)
              out << root if match_chain?(root, single, root, true)
            end
          end

          cur = root._first_child
          depth = 0
          if has_tag
            while cur
              if cur._node_type == ELEMENT_NODE
                nm = cur._name
                if (nm.equal?(tag) || (nm.bytesize == tlen && nm.getbyte(0) == tb0 && nm == tag)) && match_chain?(cur, single, root, include_self)
                  out << cur
                end
                if (child = cur._first_child)
                  cur = child
                  depth += 1
                  next
                end
              end

              sib = cur._next_sibling
              if sib
                cur = sib
              else
                while true
                  return if depth == 0
                  cur = cur._parent
                  depth -= 1
                  sib = cur._next_sibling
                  if sib
                    cur = sib
                    break
                  end
                end
              end
            end
          else
            while cur
              if cur._node_type == ELEMENT_NODE
                out << cur if match_chain?(cur, single, root, include_self)
                if (child = cur._first_child)
                  cur = child
                  depth += 1
                  next
                end
              end

              sib = cur._next_sibling
              if sib
                cur = sib
              else
                while true
                  return if depth == 0
                  cur = cur._parent
                  depth -= 1
                  sib = cur._next_sibling
                  if sib
                    cur = sib
                    break
                  end
                end
              end
            end
          end
        end

        def _scan_multi_chain_all(root, sels, include_self, out)
          if include_self && root._node_type == ELEMENT_NODE
            out << root if match_any_selector?(root, sels, root, true)
          end

          cur = root._first_child
          depth = 0
          while cur
            if cur._node_type == ELEMENT_NODE
              out << cur if match_any_selector?(cur, sels, root, include_self)
              if (child = cur._first_child)
                cur = child
                depth += 1
                next
              end
            end

            sib = cur._next_sibling
            if sib
              cur = sib
            else
              while true
                return if depth == 0
                cur = cur._parent
                depth -= 1
                sib = cur._next_sibling
                if sib
                  cur = sib
                  break
                end
              end
            end
          end
        end

        def _scan_descendants_first(scope_root, plan)
          single = plan.single
          sels = plan.selectors
          cur = scope_root._first_child
          depth = 0
          while cur
            if cur._node_type == ELEMENT_NODE
              if single
                return cur if match_chain?(cur, single, scope_root, false)
              else
                return cur if match_any_selector?(cur, sels, scope_root, false)
              end
              if (child = cur._first_child)
                cur = child
                depth += 1
                next
              end
            end

            sib = cur._next_sibling
            if sib
              cur = sib
            else
              while true
                return nil if depth == 0
                cur = cur._parent
                depth -= 1
                sib = cur._next_sibling
                if sib
                  cur = sib
                  break
                end
              end
            end
          end
          nil
        end

        def _scan_sib_tree_all(scope_root, plan, out)
          single = plan.single
          sels = plan.selectors
          sib = scope_root._next_sibling
          while sib
            if sib._node_type == ELEMENT_NODE
              if single
                out << sib if match_chain?(sib, single, scope_root, false)
                _scan_subtree_single_with_scope(sib, single, scope_root, out)
              else
                out << sib if match_any_selector?(sib, sels, scope_root, false)
                _scan_subtree_multi_with_scope(sib, sels, scope_root, out)
              end
            end
            sib = sib._next_sibling
          end
        end

        def _scan_subtree_single_with_scope(root, single, scope_root, out)
          has_tag = (single.cond_mask & MASK_TAG) != 0
          tag  = single.tag
          tlen = single.tag_len
          tb0  = single.tag_b0
          cur = root._first_child
          depth = 0
          while cur
            if cur._node_type == ELEMENT_NODE
              if !has_tag || ((nm = cur._name).equal?(tag) || (nm.bytesize == tlen && nm.getbyte(0) == tb0 && nm == tag))
                out << cur if match_chain?(cur, single, scope_root, false)
              end
              if (child = cur._first_child)
                cur = child
                depth += 1
                next
              end
            end

            sib = cur._next_sibling
            if sib
              cur = sib
            else
              while true
                return if depth == 0
                cur = cur._parent
                depth -= 1
                sib = cur._next_sibling
                if sib
                  cur = sib
                  break
                end
              end
            end
          end
        end

        def _scan_subtree_multi_with_scope(root, sels, scope_root, out)
          cur = root._first_child
          depth = 0
          while cur
            if cur._node_type == ELEMENT_NODE
              out << cur if match_any_selector?(cur, sels, scope_root, false)
              if (child = cur._first_child)
                cur = child
                depth += 1
                next
              end
            end

            sib = cur._next_sibling
            if sib
              cur = sib
            else
              while true
                return if depth == 0
                cur = cur._parent
                depth -= 1
                sib = cur._next_sibling
                if sib
                  cur = sib
                  break
                end
              end
            end
          end
        end

        def _scan_sib_tree_first(scope_root, plan)
          single = plan.single
          sels = plan.selectors
          sib = scope_root._next_sibling
          while sib
            if sib._node_type == ELEMENT_NODE
              if single
                return sib if match_chain?(sib, single, scope_root, false)
              else
                return sib if match_any_selector?(sib, sels, scope_root, false)
              end

              cur = sib._first_child
              depth = 0
              while cur
                if cur._node_type == ELEMENT_NODE
                  if single
                    return cur if match_chain?(cur, single, scope_root, false)
                  else
                    return cur if match_any_selector?(cur, sels, scope_root, false)
                  end
                  if (child = cur._first_child)
                    cur = child
                    depth += 1
                    next
                  end
                end

                nxt = cur._next_sibling
                if nxt
                  cur = nxt
                else
                  while true
                    break if depth == 0
                    cur = cur._parent
                    depth -= 1
                    nxt = cur._next_sibling
                    if nxt
                      cur = nxt
                      break
                    end
                  end
                  break if depth == 0 && nxt.nil?
                end
              end
            end
            sib = sib._next_sibling
          end
          nil
        end

        def _exec_mixed_all(scope_root, plan, include_self)
          # Rare: comma list mixing prefixless + normal selectors; collect and sort
          out = []
          seen = {}.compare_by_identity
          sels = plan.selectors
          i = 0
          len = sels.length
          while i < len
            sub_plan = Plan.new([sels[i]])
            sub_res = exec_match_all(scope_root, sub_plan, include_self)
            j = 0
            slen = sub_res.length
            while j < slen
              n = sub_res[j]
              unless seen[n]
                seen[n] = true
                out << n
              end
              j += 1
            end
            i += 1
          end
          out.sort! { |a, b| XPathEvaluator.doc_order_compare(a, b) } if out.length > 1
          out
        end

        # --- Right-to-Left Selector Matching Engine ---

        def match_any_selector?(el, sels, scope_root, include_self)
          i = 0
          len = sels.length
          while i < len
            return true if match_chain?(el, sels[i], scope_root, include_self)
            i += 1
          end
          false
        end

        def match_chain?(el, comp, scope_root, include_self)
          return false unless match_compound?(el, comp, scope_root, include_self)

          comb = comp.combinator
          return true if comb == COMB_NONE

          prev = comp.prev
          if prev.nil?
            # Prefixless combinator anchored at scope_root
            if comb == COMB_CHILD
              return el._parent.equal?(scope_root)
            elsif comb == COMB_ADJACENT
              s = el._prev_sibling
              s = s._prev_sibling while s && s._node_type != ELEMENT_NODE
              return s.equal?(scope_root)
            elsif comb == COMB_SIBLING
              s = el._prev_sibling
              while s
                return true if s.equal?(scope_root)
                s = s._prev_sibling
              end
              return false
            end
            return false
          end

          if comb == COMB_CHILD
            return false if el.equal?(scope_root)
            p = el._parent
            return false if p.nil?
            if p.equal?(scope_root)
              return false unless include_self && p._node_type == ELEMENT_NODE
              return match_chain?(p, prev, scope_root, true)
            end
            return false if p._node_type != ELEMENT_NODE
            match_chain?(p, prev, scope_root, include_self)
          elsif comb == COMB_DESCENDANT
            return false if el.equal?(scope_root)
            p = el._parent
            while p
              if p.equal?(scope_root)
                return (include_self && p._node_type == ELEMENT_NODE) ? match_chain?(p, prev, scope_root, true) : false
              end
              return false if p._node_type != ELEMENT_NODE
              return true if match_chain?(p, prev, scope_root, include_self)
              p = p._parent
            end
            false
          elsif comb == COMB_ADJACENT
            return false if el.equal?(scope_root)
            s = el._prev_sibling
            s = s._prev_sibling while s && s._node_type != ELEMENT_NODE
            return false unless s
            match_chain?(s, prev, scope_root, include_self)
          elsif comb == COMB_SIBLING
            return false if el.equal?(scope_root)
            s = el._prev_sibling
            while s
              if s._node_type == ELEMENT_NODE && match_chain?(s, prev, scope_root, include_self)
                return true
              end
              s = s._prev_sibling
            end
            false
          else
            false
          end
        end

        def match_compound?(el, comp, scope_root, include_self)
          mask = comp.cond_mask

          if (mask & MASK_TAG) != 0
            nm = el._name
            return false unless (nm.equal?(comp.tag) || (nm.bytesize == comp.tag_len && nm.getbyte(0) == comp.tag_b0 && nm == comp.tag))
          end

          if (mask & MASK_NS) != 0
            return false unless _ns_ok?(el, comp.ns_mode, comp.ns_uri)
          end

          return true if (mask & MASK_CONDS) == 0

          if (mask & MASK_ID) != 0
            return false unless _attr_id_eq?(el, comp.id)
          end

          if (mask & MASK_CLASS1) != 0
            return false unless _has_class_fast?(el, comp.class1)
            if (mask & MASK_CLASSES) != 0
              extra = comp.classes
              i = 0
              len = extra.length
              while i < len
                return false unless _has_class_fast?(el, extra[i])
                i += 1
              end
            end
          end

          if (mask & MASK_ATTRS) != 0
            attrs = comp.attrs
            i = 0
            len = attrs.length
            while i < len
              return false unless match_attr?(el, attrs[i])
              i += 1
            end
          end

          if (mask & MASK_PSEUDOS) != 0
            pseudos = comp.pseudos
            i = 0
            len = pseudos.length
            while i < len
              return false unless match_pseudo?(el, pseudos[i], scope_root, include_self)
              i += 1
            end
          end

          true
        end

        def _ns_ok?(el, ns_mode, ns_uri)
          ns = el._namespace
          if ns_mode == NS_NONE
            ns.nil?
          else
            ns ? (ns.href == ns_uri) : false
          end
        end

        def _attr_id_eq?(el, val)
          attrs = el._attrs
          return false unless attrs
          i = 0
          len = attrs.length
          while i < len
            an = attrs[i]
            if (an.equal?(ID_ATTR_NAME) || (an.bytesize == 2 && an.getbyte(0) == 105 && an == ID_ATTR_NAME)) && attrs[i + 2].nil?
              return attrs[i + 1] == val
            end
            i += 4
          end
          false
        end

        def _has_class_fast?(el, cls)
          attrs = el._attrs
          return false unless attrs
          i = 0
          len = attrs.length
          while i < len
            an = attrs[i]
            if (an.equal?(CLASS_ATTR_NAME) || (an.bytesize == 5 && an.getbyte(0) == 99 && an == CLASS_ATTR_NAME)) && attrs[i + 2].nil?
              val = attrs[i + 1]
              return false if val.nil?
              return true if val == cls
              return XPathEvaluator.css_class_match?(val, cls)
            end
            i += 4
          end
          false
        end

        def match_attr?(el, ac)
          attrs = el._attrs
          return false unless attrs

          name     = ac.name
          name_len = ac.name_len
          name_b0  = ac.name_b0
          ns_mode  = ac.ns_mode
          ns_uri   = ac.ns_uri

          val = nil
          found = false
          i = 0
          len = attrs.length
          while i < len
            an = attrs[i]
            if (an.equal?(name) || (an.bytesize == name_len && an.getbyte(0) == name_b0 && an == name))
              ns = attrs[i + 2]
              ok = (ns_mode == NS_NONE) ? ns.nil? : (ns ? (ns.href == ns_uri) : false)
              if ok
                val = attrs[i + 1] || ""
                found = true
                break
              end
            end
            i += 4
          end
          return false unless found

          op = ac.op
          return true if op == ATTR_EXISTS

          return false if val.nil?
          val = val.downcase if ac.ci
          want = ac.val

          if op == ATTR_EQ
            val == want
          elsif op == ATTR_NEQ
            val != want
          elsif op == ATTR_INCLUDES
            XPathEvaluator.css_class_match?(val, want)
          elsif op == ATTR_DASH
            val == want || (val.start_with?(want) && val.getbyte(want.bytesize) == 45)
          elsif op == ATTR_PREFIX
            !want.empty? && val.start_with?(want)
          elsif op == ATTR_SUFFIX
            !want.empty? && val.end_with?(want)
          elsif op == ATTR_SUBSTRING
            !want.empty? && !val.byteindex(want).nil?
          else
            false
          end
        end

        def match_pseudo?(el, pc, scope_root, include_self)
          if pc.kind == PS_FIRST_CHILD
            s = el._prev_sibling
            while s
              return false if s._node_type == ELEMENT_NODE
              s = s._prev_sibling
            end
            true
          elsif pc.kind == PS_LAST_CHILD
            s = el._next_sibling
            while s
              return false if s._node_type == ELEMENT_NODE
              s = s._next_sibling
            end
            true
          elsif pc.kind == PS_ONLY_CHILD
            s = el._prev_sibling
            while s
              return false if s._node_type == ELEMENT_NODE
              s = s._prev_sibling
            end
            s = el._next_sibling
            while s
              return false if s._node_type == ELEMENT_NODE
              s = s._next_sibling
            end
            true
          elsif pc.kind == PS_EMPTY
            el._first_child.nil?
          elsif pc.kind == PS_PARENT
            !el._first_child.nil?
          elsif pc.kind == PS_ROOT
            p = el._parent
            p.nil? || p._node_type != ELEMENT_NODE
          elsif pc.kind == PS_NTH_CHILD
            of_subs = pc.sub
            if of_subs
              return false unless match_any_selector?(el, of_subs, scope_root, include_self)
              pos = 1
              s = el._prev_sibling
              while s
                pos += 1 if s._node_type == ELEMENT_NODE && match_any_selector?(s, of_subs, scope_root, include_self)
                s = s._prev_sibling
              end
            else
              pos = 1
              s = el._prev_sibling
              while s
                pos += 1 if s._node_type == ELEMENT_NODE
                s = s._prev_sibling
              end
            end
            _nth_match?(pos, pc.a, pc.b)
          elsif pc.kind == PS_NTH_LAST_CHILD
            of_subs = pc.sub
            if of_subs
              return false unless match_any_selector?(el, of_subs, scope_root, include_self)
              pos = 1
              s = el._next_sibling
              while s
                pos += 1 if s._node_type == ELEMENT_NODE && match_any_selector?(s, of_subs, scope_root, include_self)
                s = s._next_sibling
              end
            else
              pos = 1
              s = el._next_sibling
              while s
                pos += 1 if s._node_type == ELEMENT_NODE
                s = s._next_sibling
              end
            end
            _nth_match?(pos, pc.a, pc.b)
          elsif pc.kind == PS_FIRST_OF_TYPE
            t = el._name
            ns_href = el._namespace ? el._namespace.href : nil
            s = el._prev_sibling
            while s
              if s._node_type == ELEMENT_NODE && s._name == t && _same_ns_href?(s, ns_href)
                return false
              end
              s = s._prev_sibling
            end
            true
          elsif pc.kind == PS_LAST_OF_TYPE
            t = el._name
            ns_href = el._namespace ? el._namespace.href : nil
            s = el._next_sibling
            while s
              if s._node_type == ELEMENT_NODE && s._name == t && _same_ns_href?(s, ns_href)
                return false
              end
              s = s._next_sibling
            end
            true
          elsif pc.kind == PS_ONLY_OF_TYPE
            t = el._name
            ns_href = el._namespace ? el._namespace.href : nil
            s = el._prev_sibling
            while s
              return false if s._node_type == ELEMENT_NODE && s._name == t && _same_ns_href?(s, ns_href)
              s = s._prev_sibling
            end
            s = el._next_sibling
            while s
              return false if s._node_type == ELEMENT_NODE && s._name == t && _same_ns_href?(s, ns_href)
              s = s._next_sibling
            end
            true
          elsif pc.kind == PS_NTH_OF_TYPE
            t = el._name
            ns_href = el._namespace ? el._namespace.href : nil
            pos = 1
            s = el._prev_sibling
            while s
              pos += 1 if s._node_type == ELEMENT_NODE && s._name == t && _same_ns_href?(s, ns_href)
              s = s._prev_sibling
            end
            _nth_match?(pos, pc.a, pc.b)
          elsif pc.kind == PS_NTH_LAST_OF_TYPE
            t = el._name
            ns_href = el._namespace ? el._namespace.href : nil
            pos = 1
            s = el._next_sibling
            while s
              pos += 1 if s._node_type == ELEMENT_NODE && s._name == t && _same_ns_href?(s, ns_href)
              s = s._next_sibling
            end
            _nth_match?(pos, pc.a, pc.b)
          elsif pc.kind == PS_NOT
            !match_any_selector?(el, pc.sub, scope_root, include_self)
          elsif pc.kind == PS_IS
            match_any_selector?(el, pc.sub, scope_root, include_self)
          elsif pc.kind == PS_HAS
            _match_has?(el, pc.sub)
          elsif pc.kind == PS_CONTAINS
            val = pc.val
            val.empty? || !el.content.byteindex(val).nil?
          else
            false
          end
        end

        def _same_ns_href?(node, href)
          ns = node._namespace
          href.nil? ? ns.nil? : (ns ? (ns.href == href) : false)
        end

        def _nth_match?(pos, a, b)
          if a == 0
            pos == b
          elsif a > 0
            pos >= b && ((pos - b) % a) == 0
          else
            pos <= b && ((b - pos) % (-a)) == 0
          end
        end

        def _match_has?(el, subs)
          i = 0
          len = subs.length
          while i < len
            comp = subs[i]
            # Check leftmost combinator of this :has() relative selector
            cur = comp
            cur = cur.prev while cur.prev
            lcomb = cur.combinator

            if lcomb == COMB_CHILD
              # Direct child of el (or chain starting with direct child of el)
              # If comp itself is leftmost (`:has(> b)`), only check direct children of el;
              # otherwise (`:has(> b c)`) check descendants of el with scope_root = el!
              if cur.equal?(comp)
                c = el._first_child
                while c
                  if c._node_type == ELEMENT_NODE && match_chain?(c, comp, el, false)
                    return true
                  end
                  c = c._next_sibling
                end
              else
                return true if _has_descendant_match?(el, comp, el)
              end
            elsif lcomb == COMB_ADJACENT
              if cur.equal?(comp)
                c = el._next_sibling
                c = c._next_sibling while c && c._node_type != ELEMENT_NODE
                return true if c && match_chain?(c, comp, el, false)
              else
                return true if _has_sib_tree_match?(el, comp)
              end
            elsif lcomb == COMB_SIBLING
              if cur.equal?(comp)
                c = el._next_sibling
                while c
                  return true if c._node_type == ELEMENT_NODE && match_chain?(c, comp, el, false)
                  c = c._next_sibling
                end
              else
                return true if _has_sib_tree_match?(el, comp)
              end
            else
              return true if _has_descendant_match?(el, comp, el)
            end
            i += 1
          end
          false
        end

        def _has_sib_tree_match?(el, comp)
          sib = el._next_sibling
          while sib
            if sib._node_type == ELEMENT_NODE
              return true if match_chain?(sib, comp, el, false)
              return true if _has_descendant_match?(sib, comp, el)
            end
            sib = sib._next_sibling
          end
          false
        end

        def _has_descendant_match?(root, comp, scope_root)
          has_tag = (comp.cond_mask & MASK_TAG) != 0
          tag  = comp.tag
          tlen = comp.tag_len
          tb0  = comp.tag_b0
          cur = root._first_child
          depth = 0
          while cur
            if cur._node_type == ELEMENT_NODE
              if !has_tag || ((nm = cur._name).bytesize == tlen && nm.getbyte(0) == tb0 && nm == tag)
                return true if match_chain?(cur, comp, scope_root, false)
              end
              if (child = cur._first_child)
                cur = child
                depth += 1
                next
              end
            end

            sib = cur._next_sibling
            if sib
              cur = sib
            else
              while true
                return false if depth == 0
                cur = cur._parent
                depth -= 1
                sib = cur._next_sibling
                if sib
                  cur = sib
                  break
                end
              end
            end
          end
          false
        end
      end
    end
  end
end
