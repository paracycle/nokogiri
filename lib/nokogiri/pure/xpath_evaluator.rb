# frozen_string_literal: true

module Nokogiri
  module Pure
    # ZJIT-optimized W3C XPath 1.0 evaluator operating directly on nokogiri-pure's
    # intrusive doubly-linked DOM with zero-allocation fast paths, antichain
    # document-order tracking, and full spec compliance.
    class XPathEvaluator
      ELEMENT_NODE       = XML::Node::ELEMENT_NODE
      ATTRIBUTE_NODE     = XML::Node::ATTRIBUTE_NODE
      TEXT_NODE          = XML::Node::TEXT_NODE
      CDATA_SECTION_NODE = XML::Node::CDATA_SECTION_NODE
      ENTITY_REF_NODE    = XML::Node::ENTITY_REF_NODE
      PI_NODE            = XML::Node::PI_NODE
      COMMENT_NODE       = XML::Node::COMMENT_NODE
      DOCUMENT_NODE      = XML::Node::DOCUMENT_NODE
      DOCUMENT_TYPE_NODE = XML::Node::DOCUMENT_TYPE_NODE
      DOCUMENT_FRAG_NODE = XML::Node::DOCUMENT_FRAG_NODE
      HTML_DOCUMENT_NODE = XML::Node::HTML_DOCUMENT_NODE
      DTD_NODE           = XML::Node::DTD_NODE
      ELEMENT_DECL       = XML::Node::ELEMENT_DECL
      ATTRIBUTE_DECL     = XML::Node::ATTRIBUTE_DECL
      ENTITY_DECL        = XML::Node::ENTITY_DECL
      NOTATION_NODE      = XML::Node::NOTATION_NODE
      XML_NS_URI         = XML::Node::XML_NS_URI

      NOKOGIRI_URI         = XML::XPathContext::NOKOGIRI_URI
      NOKOGIRI_BUILTIN_URI = XML::XPathContext::NOKOGIRI_BUILTIN_URI

      OP_PATH        = XPathParser::OP_PATH
      OP_FILTER_PATH = XPathParser::OP_FILTER_PATH
      OP_UNION       = XPathParser::OP_UNION
      OP_OR          = XPathParser::OP_OR
      OP_AND         = XPathParser::OP_AND
      OP_EQ          = XPathParser::OP_EQ
      OP_NEQ         = XPathParser::OP_NEQ
      OP_LT          = XPathParser::OP_LT
      OP_LE          = XPathParser::OP_LE
      OP_GT          = XPathParser::OP_GT
      OP_GE          = XPathParser::OP_GE
      OP_ADD         = XPathParser::OP_ADD
      OP_SUB         = XPathParser::OP_SUB
      OP_MUL         = XPathParser::OP_MUL
      OP_DIV         = XPathParser::OP_DIV
      OP_MOD         = XPathParser::OP_MOD
      OP_NEG         = XPathParser::OP_NEG
      OP_LITERAL     = XPathParser::OP_LITERAL
      OP_NUMBER      = XPathParser::OP_NUMBER
      OP_VAR         = XPathParser::OP_VAR
      OP_FUNC        = XPathParser::OP_FUNC

      AXIS_CHILD                = XPathParser::AXIS_CHILD
      AXIS_DESCENDANT           = XPathParser::AXIS_DESCENDANT
      AXIS_DESCENDANT_OR_SELF   = XPathParser::AXIS_DESCENDANT_OR_SELF
      AXIS_PARENT               = XPathParser::AXIS_PARENT
      AXIS_ANCESTOR             = XPathParser::AXIS_ANCESTOR
      AXIS_ANCESTOR_OR_SELF     = XPathParser::AXIS_ANCESTOR_OR_SELF
      AXIS_FOLLOWING_SIBLING    = XPathParser::AXIS_FOLLOWING_SIBLING
      AXIS_PRECEDING_SIBLING    = XPathParser::AXIS_PRECEDING_SIBLING
      AXIS_FOLLOWING            = XPathParser::AXIS_FOLLOWING
      AXIS_PRECEDING            = XPathParser::AXIS_PRECEDING
      AXIS_ATTRIBUTE            = XPathParser::AXIS_ATTRIBUTE
      AXIS_NAMESPACE            = XPathParser::AXIS_NAMESPACE
      AXIS_SELF                 = XPathParser::AXIS_SELF
      AXIS_DESCENDANT_CHILD     = XPathParser::AXIS_DESCENDANT_CHILD
      AXIS_DESCENDANT_SELF_ATTR = XPathParser::AXIS_DESCENDANT_SELF_ATTR
      AXIS_DESCENDANT_SELF_NS   = XPathParser::AXIS_DESCENDANT_SELF_NS

      TEST_ANY_NODE        = XPathParser::TEST_ANY_NODE
      TEST_ANY_PRINCIPAL   = XPathParser::TEST_ANY_PRINCIPAL
      TEST_NAME            = XPathParser::TEST_NAME
      TEST_PREFIX_WILDCARD = XPathParser::TEST_PREFIX_WILDCARD
      TEST_WILDCARD_LOCAL  = XPathParser::TEST_WILDCARD_LOCAL
      TEST_TEXT            = XPathParser::TEST_TEXT
      TEST_COMMENT         = XPathParser::TEST_COMMENT
      TEST_PI              = XPathParser::TEST_PI

      FAST_NONE        = XPathParser::FAST_NONE
      FAST_ATTR_EQ     = XPathParser::FAST_ATTR_EQ
      FAST_ATTR_NEQ    = XPathParser::FAST_ATTR_NEQ
      FAST_ATTR_EXISTS = XPathParser::FAST_ATTR_EXISTS
      FAST_POS_1       = XPathParser::FAST_POS_1
      FAST_POS_N       = XPathParser::FAST_POS_N
      FAST_LAST        = XPathParser::FAST_LAST
      FAST_ATTR_EQ_VAR = XPathParser::FAST_ATTR_EQ_VAR
      FAST_GENERAL     = XPathParser::FAST_GENERAL

      FN_CUSTOM             = XPathParser::FN_CUSTOM
      FN_LAST               = XPathParser::FN_LAST
      FN_POSITION           = XPathParser::FN_POSITION
      FN_COUNT              = XPathParser::FN_COUNT
      FN_ID                 = XPathParser::FN_ID
      FN_LOCAL_NAME         = XPathParser::FN_LOCAL_NAME
      FN_NAMESPACE_URI      = XPathParser::FN_NAMESPACE_URI
      FN_NAME               = XPathParser::FN_NAME
      FN_STRING             = XPathParser::FN_STRING
      FN_CONCAT             = XPathParser::FN_CONCAT
      FN_STARTS_WITH        = XPathParser::FN_STARTS_WITH
      FN_CONTAINS           = XPathParser::FN_CONTAINS
      FN_SUBSTRING_BEFORE   = XPathParser::FN_SUBSTRING_BEFORE
      FN_SUBSTRING_AFTER    = XPathParser::FN_SUBSTRING_AFTER
      FN_SUBSTRING          = XPathParser::FN_SUBSTRING
      FN_STRING_LENGTH      = XPathParser::FN_STRING_LENGTH
      FN_NORMALIZE_SPACE    = XPathParser::FN_NORMALIZE_SPACE
      FN_TRANSLATE          = XPathParser::FN_TRANSLATE
      FN_BOOLEAN            = XPathParser::FN_BOOLEAN
      FN_NOT                = XPathParser::FN_NOT
      FN_TRUE               = XPathParser::FN_TRUE
      FN_FALSE              = XPathParser::FN_FALSE
      FN_LANG               = XPathParser::FN_LANG
      FN_NUMBER             = XPathParser::FN_NUMBER
      FN_SUM                = XPathParser::FN_SUM
      FN_FLOOR              = XPathParser::FN_FLOOR
      FN_CEILING            = XPathParser::FN_CEILING
      FN_ROUND              = XPathParser::FN_ROUND
      FN_NOKOGIRI_CSS_CLASS = XPathParser::FN_NOKOGIRI_CSS_CLASS
      FN_NOKOGIRI_LOCAL_IS  = XPathParser::FN_NOKOGIRI_LOCAL_IS

      EMPTY_STR = "".freeze

      # Entry point for both XPathContext#evaluate and Searchable fast path
      def self.evaluate_ast(ast, context_node, doc, ns_map, has_explicit_ns, vars, handler)
        ev = new(doc, ns_map, has_explicit_ns, vars, handler)
        res = ev.eval_expr(ast, context_node, 1, 1)
        if res.is_a?(Array)
          XML::NodeSet._from_array(doc, res)
        elsif res.is_a?(Float) || res.is_a?(String) || res.equal?(true) || res.equal?(false)
          res
        elsif res.is_a?(Integer)
          res.to_f
        else
          XML::NodeSet.new(doc)
        end
      end

      # Fast helper for css-class whitespace-delimited token check (shared with CSS matcher)
      # Mirrors libxml2's _noko_xml_xpath_context__css_class exactly (0 allocations).
      def self.css_class_match?(hay, needle)
        nlen = needle.bytesize
        return true if nlen == 0

        hlen = hay.bytesize
        return false if hlen < nlen
        return hay == needle if hlen == nlen

        pos = 0
        while true
          idx = hay.byteindex(needle, pos)
          return false unless idx

          left_ok = if idx == 0
            true
          else
            lb = hay.getbyte(idx - 1)
            lb == 32 || lb == 9 || lb == 10 || lb == 13
          end

          if left_ok
            after = idx + nlen
            if after == hlen
              return true
            else
              rb = hay.getbyte(after)
              return true if rb == 32 || rb == 9 || rb == 10 || rb == 13
            end
          end

          pos = idx + 1
          return false if pos + nlen > hlen
        end
      end

      # Zero-allocation document-order comparison between two nodes (or Namespace nodes).
      # Keeps Element loops strictly monomorphic by checking Document upfront so ZJIT
      # never mixes Document's 23-ivar shape with Element's 13-ivar shape.
      def self.doc_order_compare(a, b)
        return 0 if a.equal?(b)

        a_namespace = a.is_a?(XML::Namespace)
        b_namespace = b.is_a?(XML::Namespace)
        if a_namespace || b_namespace
          if a_namespace && b_namespace
            a_parent = a.instance_variable_get(:@_xpath_parent)
            b_parent = b.instance_variable_get(:@_xpath_parent)
            if a_parent && a_parent.equal?(b_parent)
              a_idx = a.instance_variable_get(:@_xpath_ns_index)
              b_idx = b.instance_variable_get(:@_xpath_ns_index)
              return a_idx <=> b_idx if a_idx && b_idx && a_idx != b_idx
              a_prefix = a.prefix
              b_prefix = b.prefix
              return -1 if a_prefix == "xml" && b_prefix != "xml"
              return 1 if b_prefix == "xml" && a_prefix != "xml"
              return 1 if a_prefix.nil? && !b_prefix.nil?
              return -1 if b_prefix.nil? && !a_prefix.nil?
              cmp = (a_prefix || EMPTY_STR) <=> (b_prefix || EMPTY_STR)
              return cmp unless cmp == 0
              return (a.href || EMPTY_STR) <=> (b.href || EMPTY_STR)
            end
            return doc_order_compare(a_parent, b_parent) if a_parent && b_parent
            return 0
          elsif a_namespace
            a_parent = a.instance_variable_get(:@_xpath_parent)
            return 0 unless a_parent
            if b.is_a?(XML::Node) && b._node_type == ATTRIBUTE_NODE && b._parent.equal?(a_parent)
              return 1
            end
            cmp = doc_order_compare(a_parent, b)
            return cmp == 0 ? 1 : cmp
          else
            b_parent = b.instance_variable_get(:@_xpath_parent)
            return 0 unless b_parent
            if a.is_a?(XML::Node) && a._node_type == ATTRIBUTE_NODE && a._parent.equal?(b_parent)
              return -1
            end
            cmp = doc_order_compare(a, b_parent)
            return cmp == 0 ? -1 : cmp
          end
        end

        unless a.is_a?(XML::Node) && b.is_a?(XML::Node)
          return 0
        end

        return -1 if a.is_a?(XML::Document)
        return 1 if b.is_a?(XML::Document)

        ap = a._parent
        bp = b._parent
        if ap.equal?(bp)
          return _compare_same_parent(a, b, ap)
        end

        # Compute depths stopping at top-level child of Document (never calling Document#_parent!)
        da = 0
        ca = a
        p = ap
        while p && !p.is_a?(XML::Document)
          da += 1
          ca = p
          p = ca._parent
        end

        db = 0
        cb = b
        p2 = bp
        while p2 && !p2.is_a?(XML::Document)
          db += 1
          cb = p2
          p2 = cb._parent
        end

        unless ca.equal?(cb)
          # Both are top-level children of same Document (or detached trees)
          if p && p.equal?(p2)
            return _compare_same_parent(ca, cb, p)
          end
          return a.object_id <=> b.object_id
        end

        # Walk deeper node up to same depth
        ca = a
        cb = b
        while da > db
          ca = ca._parent
          da -= 1
        end
        return 1 if ca.equal?(cb) # b is ancestor of a

        while db > da
          cb = cb._parent
          db -= 1
        end
        return -1 if ca.equal?(cb) # a is ancestor of b

        # Walk both up until parents are identical
        while !ca._parent.equal?(cb._parent)
          ca = ca._parent
          cb = cb._parent
        end

        _compare_same_parent(ca, cb, ca._parent)
      end

      def self._compare_same_parent(a, b, parent)
        at = a._node_type
        bt = b._node_type
        if at == ATTRIBUTE_NODE
          return -1 if bt != ATTRIBUTE_NODE
          attrs = parent ? parent._attrs : nil
          return 0 unless attrs
          i = 0
          len = attrs.length
          while i < len
            ao = attrs[i + 3]
            return -1 if ao.equal?(a)
            return 1 if ao.equal?(b)
            i += 4
          end
          return 0
        elsif bt == ATTRIBUTE_NODE
          return 1
        end

        sib = a._next_sibling
        while sib
          return -1 if sib.equal?(b)
          sib = sib._next_sibling
        end
        1
      end

      # Shape-stable initialization of all evaluator instance variables
      def initialize(doc, ns_map, has_explicit_ns, vars, handler)
        @doc             = doc
        @root            = doc ? doc.root : nil
        @ns_map          = ns_map
        @has_explicit_ns = has_explicit_ns
        @vars            = vars
        @handler         = handler
        @is_html4        = doc ? (doc._node_type == HTML_DOCUMENT_NODE) : false
        @step_nested     = false
        @resolved_ns_obj = nil
        @xpath_ns_cache  = nil
      end

      # --- Expression Evaluation ---

      def eval_expr(expr, ctx_node, pos, size)
        op = expr.op
        if op == OP_PATH
          eval_location_path(expr.a, expr.b, ctx_node)
        elsif op == OP_FUNC
          eval_function(expr, ctx_node, pos, size)
        elsif op == OP_EQ
          eval_equality(expr.a, expr.b, ctx_node, pos, size, false)
        elsif op == OP_NEQ
          eval_equality(expr.a, expr.b, ctx_node, pos, size, true)
        elsif op == OP_AND
          a_expr = expr.a
          if a_expr.op == OP_AND
            eval_bool_chain(expr, OP_AND, ctx_node, pos, size)
          else
            to_boolean(eval_expr(a_expr, ctx_node, pos, size)) &&
              to_boolean(eval_expr(expr.b, ctx_node, pos, size))
          end
        elsif op == OP_OR
          a_expr = expr.a
          if a_expr.op == OP_OR
            eval_bool_chain(expr, OP_OR, ctx_node, pos, size)
          else
            to_boolean(eval_expr(a_expr, ctx_node, pos, size)) ||
              to_boolean(eval_expr(expr.b, ctx_node, pos, size))
          end
        elsif op == OP_UNION
          eval_union(expr.a, expr.b, ctx_node, pos, size)
        elsif op == OP_LITERAL
          expr.a
        elsif op == OP_NUMBER
          expr.a
        elsif op == OP_LT
          eval_relational(expr.a, expr.b, ctx_node, pos, size, OP_LT)
        elsif op == OP_LE
          eval_relational(expr.a, expr.b, ctx_node, pos, size, OP_LE)
        elsif op == OP_GT
          eval_relational(expr.a, expr.b, ctx_node, pos, size, OP_GT)
        elsif op == OP_GE
          eval_relational(expr.a, expr.b, ctx_node, pos, size, OP_GE)
        elsif op == OP_ADD
          a_expr = expr.a
          if a_expr.op == OP_ADD || a_expr.op == OP_SUB
            eval_additive_chain(expr, ctx_node, pos, size)
          else
            to_number(eval_expr(a_expr, ctx_node, pos, size)) +
              to_number(eval_expr(expr.b, ctx_node, pos, size))
          end
        elsif op == OP_SUB
          a_expr = expr.a
          if a_expr.op == OP_ADD || a_expr.op == OP_SUB
            eval_additive_chain(expr, ctx_node, pos, size)
          else
            to_number(eval_expr(a_expr, ctx_node, pos, size)) -
              to_number(eval_expr(expr.b, ctx_node, pos, size))
          end
        elsif op == OP_MUL
          a_expr = expr.a
          if a_expr.op == OP_MUL || a_expr.op == OP_DIV || a_expr.op == OP_MOD
            eval_multiplicative_chain(expr, ctx_node, pos, size)
          else
            to_number(eval_expr(a_expr, ctx_node, pos, size)) *
              to_number(eval_expr(expr.b, ctx_node, pos, size))
          end
        elsif op == OP_DIV
          a_expr = expr.a
          if a_expr.op == OP_MUL || a_expr.op == OP_DIV || a_expr.op == OP_MOD
            eval_multiplicative_chain(expr, ctx_node, pos, size)
          else
            to_number(eval_expr(a_expr, ctx_node, pos, size)) /
              to_number(eval_expr(expr.b, ctx_node, pos, size))
          end
        elsif op == OP_MOD
          a_expr = expr.a
          if a_expr.op == OP_MUL || a_expr.op == OP_DIV || a_expr.op == OP_MOD
            eval_multiplicative_chain(expr, ctx_node, pos, size)
          else
            a = to_number(eval_expr(a_expr, ctx_node, pos, size))
            b = to_number(eval_expr(expr.b, ctx_node, pos, size))
            if b == 0.0 || b.nan? || a.nan? || a.infinite?
              Float::NAN
            else
              a.remainder(b)
            end
          end
        elsif op == OP_NEG
          -to_number(eval_expr(expr.a, ctx_node, pos, size))
        elsif op == OP_VAR
          eval_var(expr.a, expr.b)
        elsif op == OP_FILTER_PATH
          eval_filter_path(expr, ctx_node, pos, size)
        else
          raise XML::XPath::SyntaxError, "Unknown XPath opcode: #{op}"
        end
      end

      # --- Namespace & Variable Resolution ---

      def resolve_prefix_uri(prefix)
        @resolved_ns_obj = nil
        return nil if prefix.nil?

        if @has_explicit_ns
          uri = @ns_map[prefix]
          return uri if uri
          return XML_NS_URI if prefix == "xml"
          raise XML::XPath::SyntaxError, "Undefined namespace prefix: #{prefix}"
        end

        return XML_NS_URI if prefix == "xml"
        return NOKOGIRI_URI if prefix == "nokogiri"
        return NOKOGIRI_BUILTIN_URI if prefix == "nokogiri-builtin"

        # Fast path: resolve directly from document root's @ns_defs (zero Hash allocation!)
        root = @root
        if root
          defs = root._ns_defs
          if defs
            want = (prefix == "xmlns") ? nil : prefix
            i = 0
            len = defs.length
            while i < len
              d = defs[i]
              if d.prefix == want
                @resolved_ns_obj = d
                return d.href
              end
              i += 1
            end
          end
        end

        raise XML::XPath::SyntaxError, "Undefined namespace prefix: #{prefix}"
      end

      def eval_var(prefix, local)
        key = prefix ? "#{prefix}:#{local}" : local
        if @vars && @vars.key?(key)
          @vars[key]
        else
          raise XML::XPath::SyntaxError, "Undefined variable: $#{key}"
        end
      end

      # --- Location Path Evaluation (with Antichain Zero-Sort Fast Path) ---

      def eval_location_path(steps, absolute, ctx_node)
        start = absolute ? @doc : ctx_node
        return [] unless start

        slen = steps.length
        return [start] if slen == 0

        # Fast path for single-step location paths (most common case!)
        if slen == 1
          return eval_step_single(steps[0], start, false)
        end

        # Multi-step path with antichain tracking (zero sort & zero dedup Hash!)
        step0 = steps[0]
        is_antichain = false
        axis0 = step0.axis
        if axis0 == AXIS_DESCENDANT
          @step_nested = false
          current = eval_descendant_step(step0, start, 1)
          is_antichain = !@step_nested
        elsif axis0 == AXIS_CHILD || axis0 == AXIS_ATTRIBUTE || axis0 == AXIS_SELF
          current = eval_step_single(step0, start, false)
          is_antichain = true
        else
          current = eval_step_single(step0, start, false)
          is_antichain = false
        end
        if current.empty?
          # Validate namespace prefixes on remaining steps even if earlier step matched nothing (libxml2 parity)
          vi = 1
          while vi < slen
            vp = steps[vi].prefix
            resolve_prefix_uri(vp) if vp
            vi += 1
          end
          return current
        end

        si = 1
        while si < slen
          step = steps[si]
          axis = step.axis

          if axis == AXIS_ATTRIBUTE
            # Theorem: For ANY document-ordered list of distinct nodes, attributes of e_i
            # strictly precede attributes of e_j (for i < j) even if e_i is an ancestor of e_j,
            # and no two distinct elements share an attribute. Zero dedup, zero sort!
            out = []
            ci = 0
            clen = current.length
            while ci < clen
              append_attribute_step(step, current[ci], out)
              ci += 1
            end
            current = out
          elsif axis == AXIS_NAMESPACE
            # Each element has its own distinct namespace nodes in XPath 1.0 (even when
            # sharing the same XML::Namespace object such as @doc._xml_namespace), and
            # namespace nodes of e_i strictly precede those of e_j for i < j.
            out = []
            ci = 0
            clen = current.length
            while ci < clen
              res = eval_namespace_step(step, current[ci])
              out.concat(res) unless res.empty?
              ci += 1
            end
            current = out
          elsif is_antichain && (axis == AXIS_CHILD || axis == AXIS_SELF)
            out = []
            ci = 0
            clen = current.length
            while ci < clen
              append_step_results(step, current[ci], out)
              ci += 1
            end
            current = out
          elsif is_antichain && axis == AXIS_DESCENDANT
            @step_nested = false
            out = []
            ci = 0
            clen = current.length
            while ci < clen
              append_descendant_step(step, current[ci], out, 1)
              ci += 1
            end
            current = out
            is_antichain = !@step_nested
          elsif axis == AXIS_FOLLOWING_SIBLING && step.fast_kind == FAST_POS_1
            current = _step_following_sibling_1(current, step)
            is_antichain = false
          elsif axis == AXIS_ANCESTOR && step.fast_kind == FAST_NONE && step.test_type == TEST_NAME
            current = _step_ancestor_elem_name(current, step)
            is_antichain = false
          else
            out = []
            seen = {}.compare_by_identity
            need_sort = false
            prev_out = nil
            ci = 0
            clen = current.length
            while ci < clen
              sub = eval_step_single(step, current[ci], false)
              ji = 0
              jlen = sub.length
              while ji < jlen
                n = sub[ji]
                unless seen[n]
                  seen[n] = true
                  need_sort = true if prev_out && XPathEvaluator.doc_order_compare(prev_out, n) > 0
                  out << n
                  prev_out = n
                end
                ji += 1
              end
              ci += 1
            end
            sort_doc_order!(out) if need_sort && out.length > 1
            current = out
            is_antichain = false
          end

          if current.empty?
            vi = si + 1
            while vi < slen
              vp = steps[vi].prefix
              resolve_prefix_uri(vp) if vp
              vi += 1
            end
            return current
          end
          si += 1
        end

        current
      end

      def _step_following_sibling_1(current, step)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        target_ns  = @resolved_ns_obj
        tt    = step.test_type
        local = step.local
        llen  = step.local_len
        lb0   = step.local_b0
        out   = []
        seen  = {}.compare_by_identity
        need_sort = false
        prev_out  = nil
        ci = 0
        clen = current.length
        while ci < clen
          n = _find_following_sibling_1(current[ci], tt, local, llen, lb0, target_uri, target_ns)
          if n
            unless seen[n]
              seen[n] = true
              need_sort = true if prev_out && XPathEvaluator.doc_order_compare(prev_out, n) > 0
              out << n
              prev_out = n
            end
          end
          ci += 1
        end
        sort_doc_order!(out) if need_sort && out.length > 1
        out
      end

      def _step_ancestor_elem_name(current, step)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        target_ns  = @resolved_ns_obj
        local = step.local
        llen  = step.local_len
        lb0   = step.local_b0
        doc   = @doc
        out   = []
        seen  = {}.compare_by_identity
        need_sort = false
        prev_out  = nil
        ci = 0
        clen = current.length
        while ci < clen
          cur = current[ci]
          if cur.is_a?(XML::Node)
            anc = cur._parent
            while anc && !anc.equal?(doc)
              if anc._node_type == ELEMENT_NODE
                nm = anc._name
                if (nm.equal?(local) || (nm.bytesize == llen && nm.getbyte(0) == lb0 && nm == local))
                  ns_ok = if target_uri
                    ns = anc._namespace
                    ns ? (ns.equal?(target_ns) || ns.href == target_uri) : false
                  else
                    anc._namespace.nil?
                  end
                  if ns_ok
                    unless seen[anc]
                      seen[anc] = true
                      need_sort = true if prev_out && XPathEvaluator.doc_order_compare(prev_out, anc) > 0
                      out << anc
                      prev_out = anc
                    end
                  end
                end
              end
              anc = anc._parent
            end
          end
          ci += 1
        end
        sort_doc_order!(out) if need_sort && out.length > 1
        out
      end

      def _find_following_sibling_1(base, tt, local, llen, lb0, target_uri, target_ns)
        return nil unless base.is_a?(XML::Node) && base._node_type != ATTRIBUTE_NODE
        c = base._next_sibling
        while c
          if tt == TEST_NAME
            if c._node_type == ELEMENT_NODE
              nm = c._name
              if (nm.equal?(local) || (nm.bytesize == llen && nm.getbyte(0) == lb0 && nm == local))
                if target_uri
                  ns = c._namespace
                  return c if ns && (ns.equal?(target_ns) || ns.href == target_uri)
                else
                  return c if c._namespace.nil?
                end
              end
            end
          elsif match_node_test?(c, tt, local, target_uri, AXIS_FOLLOWING_SIBLING)
            return c
          end
          c = c._next_sibling
        end
        nil
      end

      def eval_filter_path(expr, ctx_node, pos, size)
        base = eval_expr(expr.a, ctx_node, pos, size)
        preds = expr.b
        steps = expr.c

        unless base.is_a?(Array)
          raise XML::XPath::SyntaxError, "Invalid type: expected node-set"
        end

        current = base
        if preds
          pi = 0
          plen = preds.length
          while pi < plen
            current = filter_by_predicate(current, preds[pi])
            return current if current.empty?
            pi += 1
          end
        end

        return current unless steps && !steps.empty?

        slen = steps.length
        si = 0
        while si < slen
          step = steps[si]
          out = []
          seen = {}.compare_by_identity
          ci = 0
          clen = current.length
          while ci < clen
            sub = eval_step_single(step, current[ci], false)
            ji = 0
            jlen = sub.length
            while ji < jlen
              n = sub[ji]
              unless seen[n]
                seen[n] = true
                out << n
              end
              ji += 1
            end
            ci += 1
          end
          sort_doc_order!(out) if out.length > 1
          current = out
          return current if current.empty?
          si += 1
        end
        current
      end

      # --- Single-Step Evaluation ---

      def eval_step_single(step, base, _unused)
        return eval_namespace_node_step(step, base) if base.is_a?(XML::Namespace)

        axis = step.axis
        if axis == AXIS_CHILD
          out = []
          append_child_step(step, base, out)
          out
        elsif axis == AXIS_DESCENDANT
          eval_descendant_step(step, base, 0)
        elsif axis == AXIS_ATTRIBUTE
          out = []
          append_attribute_step(step, base, out)
          out
        elsif axis == AXIS_SELF
          out = []
          append_self_step(step, base, out)
          out
        elsif axis == AXIS_DESCENDANT_CHILD
          eval_descendant_child_step(step, base)
        elsif axis == AXIS_FOLLOWING_SIBLING
          eval_following_sibling_step(step, base)
        elsif axis == AXIS_PRECEDING_SIBLING
          eval_preceding_sibling_step(step, base)
        elsif axis == AXIS_PARENT
          eval_parent_step(step, base)
        elsif axis == AXIS_ANCESTOR
          eval_ancestor_step(step, base, false)
        elsif axis == AXIS_ANCESTOR_OR_SELF
          eval_ancestor_step(step, base, true)
        elsif axis == AXIS_DESCENDANT_OR_SELF
          eval_descendant_or_self_step(step, base)
        elsif axis == AXIS_FOLLOWING
          eval_following_step(step, base)
        elsif axis == AXIS_PRECEDING
          eval_preceding_step(step, base)
        elsif axis == AXIS_NAMESPACE
          eval_namespace_step(step, base)
        elsif axis == AXIS_DESCENDANT_SELF_ATTR
          eval_descendant_self_attr_step(step, base)
        elsif axis == AXIS_DESCENDANT_SELF_NS
          eval_descendant_self_ns_step(step, base)
        else
          []
        end
      end

      def eval_namespace_node_step(step, base)
        case step.axis
        when AXIS_SELF
          target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
          return [] unless match_node_test?(base, step.test_type, step.local, target_uri, AXIS_SELF)

          step.fast_kind == FAST_NONE ? [base] : apply_step_predicates([base], step)
        when AXIS_PARENT
          eval_parent_step(step, base)
        when AXIS_ANCESTOR
          eval_ancestor_step(step, base, false)
        when AXIS_ANCESTOR_OR_SELF
          eval_ancestor_step(step, base, true)
        when AXIS_DESCENDANT_OR_SELF
          eval_descendant_or_self_step(step, base)
        when AXIS_FOLLOWING
          eval_following_step(step, base)
        when AXIS_PRECEDING
          eval_preceding_step(step, base)
        else
          []
        end
      end

      def append_step_results(step, base, out)
        return if base.is_a?(XML::Namespace) && step.axis != AXIS_SELF

        axis = step.axis
        if axis == AXIS_CHILD
          append_child_step(step, base, out)
        elsif axis == AXIS_ATTRIBUTE
          append_attribute_step(step, base, out)
        elsif axis == AXIS_SELF
          append_self_step(step, base, out)
        elsif axis == AXIS_NAMESPACE
          res = eval_namespace_step(step, base)
          out.concat(res) unless res.empty?
        end
      end

      # --- Hot Axis Implementations ---

      def eval_descendant_step(step, base, track_nested)
        out = []
        append_descendant_step(step, base, out, track_nested)
        out
      end

      def append_descendant_step(step, base, out, track_nested)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        target_ns  = @resolved_ns_obj
        test_type  = step.test_type
        local      = step.local
        fast_kind  = step.fast_kind

        # Dispatch into small, specialized ZJIT-inlineable hot loops (< 40 lines each!)
        if test_type == TEST_NAME
          llen = step.local_len
          lb0  = step.local_b0
          if fast_kind == FAST_ATTR_EQ
            if target_uri
              _desc_name_ns_attr_eq(base, out, local, llen, lb0, target_uri, target_ns, step.fast_name, step.fast_name_len, step.fast_name_b0, step.fast_val, track_nested)
              return
            else
              _desc_name_unns_attr_eq(base, out, local, llen, lb0, step.fast_name, step.fast_name_len, step.fast_name_b0, step.fast_val, track_nested)
              return
            end
          elsif fast_kind == FAST_NONE
            if target_uri
              _desc_name_ns(base, out, local, llen, lb0, target_uri, target_ns, track_nested)
              return
            else
              _desc_name_unns(base, out, local, llen, lb0, track_nested)
              return
            end
          elsif fast_kind == FAST_GENERAL && target_uri
            start_len = out.length
            _desc_name_ns(base, out, local, llen, lb0, target_uri, target_ns, track_nested)
            if out.length > start_len
              sub = (start_len == 0) ? out : out.slice!(start_len, out.length - start_len)
              filtered = apply_preds_direct(sub, fast_kind, 0, step.preds)
              if start_len == 0
                out.replace(filtered)
              else
                out.concat(filtered)
              end
            end
            return
          end
        end

        if test_type == TEST_NAME || test_type == TEST_ANY_PRINCIPAL ||
            test_type == TEST_PREFIX_WILDCARD || test_type == TEST_WILDCARD_LOCAL
          _append_descendant_elements(
            base, out, track_nested, test_type, local, target_uri,
            fast_kind, step.fast_name, step.fast_val, step.preds
          )
          return
        end

        # Non-element node tests: node(), text(), comment(), processing-instruction()
        start_len = out.length
        cur = base._first_child
        depth = 0
        matched_depth = -1
        while cur
          nt = cur._node_type
          if nt != DTD_NODE && nt != DOCUMENT_TYPE_NODE && match_non_element_test?(cur, nt, test_type, local)
            if track_nested != 0
              if matched_depth >= 0
                @step_nested = true
              else
                matched_depth = depth
              end
            end
            out << cur
          end

          if (child = cur._first_child)
            cur = child
            depth += 1
          else
            sib = cur._next_sibling
            if sib
              matched_depth = -1 if matched_depth == depth
              cur = sib
            else
              while true
                if depth == 0
                  cur = nil
                  break
                end
                matched_depth = -1 if matched_depth == depth
                cur = cur._parent
                depth -= 1
                sib = cur._next_sibling
                if sib
                  matched_depth = -1 if matched_depth == depth
                  cur = sib
                  break
                end
              end
            end
          end
        end

        if fast_kind != FAST_NONE && out.length > start_len
          sub = (start_len == 0) ? out : out.slice!(start_len, out.length - start_len)
          filtered = apply_step_predicates(sub, step)
          if start_len == 0
            out.replace(filtered)
          else
            out.concat(filtered)
          end
        end
      end

      # Ultra-tight ZJIT-inlineable loop: //ns:tag[@attr='val'] (Fixnum track: 0 or 1!)
      def _desc_name_ns_attr_eq(base, out, local, llen, lb0, target_uri, target_ns, fname, flen, fb0, fval, track)
        depth = 0
        matched_depth = -1
        cur = base._first_child
        while cur
          if cur._node_type == ELEMENT_NODE
            nm = cur._name
            if (nm.equal?(local) || (nm.bytesize == llen && nm.getbyte(0) == lb0 && nm == local))
              ns = cur._namespace
              if ns && (ns.equal?(target_ns) || ns.href == target_uri)
                attrs = cur._attrs
                if attrs
                  i = 0
                  alen = attrs.length
                  while i < alen
                    an = attrs[i]
                    if (an.equal?(fname) || (an.bytesize == flen && an.getbyte(0) == fb0 && an == fname)) && attrs[i + 2].nil?
                      if attrs[i + 1] == fval
                        if track != 0
                          if matched_depth >= 0
                            @step_nested = true
                          else
                            matched_depth = depth
                          end
                        end
                        out << cur
                      end
                      break
                    end
                    i += 4
                  end
                end
              end
            end
            if (child = cur._first_child)
              cur = child
              depth += 1
              next
            end
          end

          sib = cur._next_sibling
          if sib
            matched_depth = -1 if track != 0 && depth == matched_depth
            cur = sib
          else
            while true
              matched_depth = -1 if track != 0 && depth == matched_depth
              return if depth == 0
              cur = cur._parent
              depth -= 1
              sib = cur._next_sibling
              if sib
                matched_depth = -1 if track != 0 && depth == matched_depth
                cur = sib
                break
              end
            end
          end
        end
      end

      # Ultra-tight ZJIT-inlineable loop: //ns:tag (Fixnum track: 0 or 1!)
      def _desc_name_ns(base, out, local, llen, lb0, target_uri, target_ns, track)
        depth = 0
        matched_depth = -1
        cur = base._first_child
        while cur
          if cur._node_type == ELEMENT_NODE
            nm = cur._name
            if (nm.equal?(local) || (nm.bytesize == llen && nm.getbyte(0) == lb0 && nm == local))
              ns = cur._namespace
              if ns && (ns.equal?(target_ns) || ns.href == target_uri)
                if track != 0
                  if matched_depth >= 0
                    @step_nested = true
                  else
                    matched_depth = depth
                  end
                end
                out << cur
              end
            end
            if (child = cur._first_child)
              cur = child
              depth += 1
              next
            end
          end

          sib = cur._next_sibling
          if sib
            matched_depth = -1 if track != 0 && depth == matched_depth
            cur = sib
          else
            while true
              matched_depth = -1 if track != 0 && depth == matched_depth
              return if depth == 0
              cur = cur._parent
              depth -= 1
              sib = cur._next_sibling
              if sib
                matched_depth = -1 if track != 0 && depth == matched_depth
                cur = sib
                break
              end
            end
          end
        end
      end

      # Ultra-tight ZJIT-inlineable loop: //tag[@attr='val']
      def _desc_name_unns_attr_eq(base, out, local, llen, lb0, fname, flen, fb0, fval, track)
        depth = 0
        matched_depth = -1
        cur = base._first_child
        while cur
          if cur._node_type == ELEMENT_NODE
            nm = cur._name
            if (nm.equal?(local) || (nm.bytesize == llen && nm.getbyte(0) == lb0 && nm == local)) && cur._namespace.nil?
              attrs = cur._attrs
              if attrs
                i = 0
                alen = attrs.length
                while i < alen
                  an = attrs[i]
                  if (an.equal?(fname) || (an.bytesize == flen && an.getbyte(0) == fb0 && an == fname)) && attrs[i + 2].nil?
                    if attrs[i + 1] == fval
                      if track != 0
                        if matched_depth >= 0
                          @step_nested = true
                        else
                          matched_depth = depth
                        end
                      end
                      out << cur
                    end
                    break
                  end
                  i += 4
                end
              end
            end
            if (child = cur._first_child)
              cur = child
              depth += 1
              next
            end
          end

          sib = cur._next_sibling
          if sib
            matched_depth = -1 if track != 0 && depth == matched_depth
            cur = sib
          else
            while true
              matched_depth = -1 if track != 0 && depth == matched_depth
              return if depth == 0
              cur = cur._parent
              depth -= 1
              sib = cur._next_sibling
              if sib
                matched_depth = -1 if track != 0 && depth == matched_depth
                cur = sib
                break
              end
            end
          end
        end
      end

      # Ultra-tight ZJIT-inlineable loop: //tag
      def _desc_name_unns(base, out, local, llen, lb0, track)
        depth = 0
        matched_depth = -1
        cur = base._first_child
        while cur
          if cur._node_type == ELEMENT_NODE
            nm = cur._name
            if (nm.equal?(local) || (nm.bytesize == llen && nm.getbyte(0) == lb0 && nm == local)) && cur._namespace.nil?
              if track != 0
                if matched_depth >= 0
                  @step_nested = true
                else
                  matched_depth = depth
                end
              end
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
            matched_depth = -1 if track != 0 && depth == matched_depth
            cur = sib
          else
            while true
              matched_depth = -1 if track != 0 && depth == matched_depth
              return if depth == 0
              cur = cur._parent
              depth -= 1
              sib = cur._next_sibling
              if sib
                matched_depth = -1 if track != 0 && depth == matched_depth
                cur = sib
                break
              end
            end
          end
        end
      end

      def _append_descendant_elements(base, out, track_nested, test_type, local, target_uri, fast_kind, fname, fval, preds)
        if fast_kind == FAST_ATTR_EQ_VAR
          fval = eval_var(nil, fval)
          fast_kind = FAST_ATTR_EQ
        end

        need_post_filter = (fast_kind == FAST_GENERAL || fast_kind == FAST_POS_1 ||
                            fast_kind == FAST_POS_N || fast_kind == FAST_LAST)
        start_len = out.length
        depth = 0
        matched_depth = -1

        cur = base._first_child
        while cur
          if cur._node_type == ELEMENT_NODE
            matched = if test_type == TEST_NAME
              (cur._name.equal?(local) || cur._name == local) && _match_elem_ns?(cur, target_uri)
            elsif test_type == TEST_ANY_PRINCIPAL
              true
            elsif test_type == TEST_PREFIX_WILDCARD
              (ns = cur._namespace) ? (ns.href == target_uri) : false
            else
              cur._name.equal?(local) || cur._name == local
            end

            if matched
              pass = if fast_kind == FAST_NONE
                true
              elsif fast_kind == FAST_ATTR_EQ
                _attr_unprefixed_eq?(cur, fname, fval)
              elsif fast_kind == FAST_ATTR_NEQ
                _attr_unprefixed_neq?(cur, fname, fval)
              elsif fast_kind == FAST_ATTR_EXISTS
                _attr_unprefixed_exists?(cur, fname)
              else
                true
              end

              if pass
                if track_nested != 0
                  if matched_depth >= 0
                    @step_nested = true
                  else
                    matched_depth = depth
                  end
                end
                out << cur
              end
            end

            if (child = cur._first_child)
              cur = child
              depth += 1
              next
            end
          end

          sib = cur._next_sibling
          if sib
            matched_depth = -1 if track_nested != 0 && depth == matched_depth
            cur = sib
          else
            while true
              matched_depth = -1 if track_nested != 0 && depth == matched_depth
              if depth == 0
                cur = nil
                break
              end
              cur = cur._parent
              depth -= 1
              sib = cur._next_sibling
              if sib
                matched_depth = -1 if track_nested != 0 && depth == matched_depth
                cur = sib
                break
              end
            end
          end
        end

        if need_post_filter && out.length > start_len
          sub = (start_len == 0) ? out : out.slice!(start_len, out.length - start_len)
          filtered = apply_preds_direct(sub, fast_kind, 0, preds)
          if start_len == 0
            out.replace(filtered)
          else
            out.concat(filtered)
          end
        end
      end

      def append_child_step(step, base, out)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        target_ns  = @resolved_ns_obj
        test_type  = step.test_type
        local      = step.local
        llen       = step.local_len
        lb0        = step.local_b0
        fast_kind  = step.fast_kind
        fname      = step.fast_name
        fval       = step.fast_val

        if fast_kind == FAST_ATTR_EQ_VAR
          fval = eval_var(nil, fval)
          fast_kind = FAST_ATTR_EQ
        end

        # Ultra-hot specialized small helpers so ZJIT compiles each with 1 version & 0 getivar fallback!
        if test_type == TEST_NAME && fast_kind == FAST_NONE
          if target_uri
            _append_child_name_ns(base, out, local, llen, lb0, target_uri, target_ns)
          else
            _append_child_name_unns(base, out, local, llen, lb0)
          end
          return
        end

        if test_type == TEST_NAME && fast_kind == FAST_GENERAL && step.preds.length == 1 && !step.uses_last && target_uri
          _append_child_name_ns_pred(base, out, local, llen, lb0, target_uri, target_ns, step.preds[0])
          return
        end

        is_elem_test = (test_type == TEST_NAME || test_type == TEST_ANY_PRINCIPAL ||
                        test_type == TEST_PREFIX_WILDCARD || test_type == TEST_WILDCARD_LOCAL)

        # Inline zero-alloc fast path for single non-last() predicate (e.g. [contains(@sku, 'PRO') and position() <= 3])
        if fast_kind == FAST_GENERAL && step.preds.length == 1 && !step.uses_last
          pred0 = step.preds[0]
          pos = 0
          c = base._first_child
          while c
            nt = c._node_type
            matched = if is_elem_test
              if nt == ELEMENT_NODE
                if test_type == TEST_NAME
                  nm = c._name
                  (nm.equal?(local) || (nm.bytesize == llen && nm.getbyte(0) == lb0 && nm == local)) &&
                    (target_uri ? ((ns = c._namespace) ? (ns.equal?(target_ns) || ns.href == target_uri) : false) : c._namespace.nil?)
                else
                  match_elem_test?(c, test_type, local, target_uri)
                end
              else
                false
              end
            else
              nt != DTD_NODE && nt != DOCUMENT_TYPE_NODE && match_non_element_test?(c, nt, test_type, local)
            end

            if matched
              pos += 1
              val = eval_expr(pred0, c, pos, 0)
              keep = if val.equal?(true)
                true
              elsif val.equal?(false)
                false
              elsif val.is_a?(Float)
                val == pos.to_f
              elsif val.is_a?(Integer)
                val == pos
              elsif val.is_a?(Array)
                !val.empty?
              elsif val.is_a?(String)
                !val.empty?
              else
                false
              end
              out << c if keep
            end
            c = c._next_sibling
          end
          return
        end

        # Inline zero-alloc fast path for non-positional attribute predicates
        if fast_kind == FAST_NONE || fast_kind == FAST_ATTR_EQ ||
            fast_kind == FAST_ATTR_NEQ || fast_kind == FAST_ATTR_EXISTS
          c = base._first_child
          while c
            nt = c._node_type
            matched = if is_elem_test
              if nt == ELEMENT_NODE
                if test_type == TEST_NAME
                  nm = c._name
                  (nm.equal?(local) || (nm.bytesize == llen && nm.getbyte(0) == lb0 && nm == local)) &&
                    (target_uri ? ((ns = c._namespace) ? (ns.equal?(target_ns) || ns.href == target_uri) : false) : c._namespace.nil?)
                elsif test_type == TEST_ANY_PRINCIPAL
                  true
                elsif test_type == TEST_PREFIX_WILDCARD
                  (ns = c._namespace) ? (ns.href == target_uri) : false
                else
                  c._name.equal?(local) || c._name == local
                end
              else
                false
              end
            else
              nt != DTD_NODE && nt != DOCUMENT_TYPE_NODE && match_non_element_test?(c, nt, test_type, local)
            end

            if matched
              pass = if fast_kind == FAST_NONE
                true
              elsif fast_kind == FAST_ATTR_EQ
                _attr_unprefixed_eq?(c, fname, fval)
              elsif fast_kind == FAST_ATTR_NEQ
                _attr_unprefixed_neq?(c, fname, fval)
              else
                _attr_unprefixed_exists?(c, fname)
              end
              out << c if pass
            end
            c = c._next_sibling
          end
          return
        end

        # Fast path for [1] and [N]
        if fast_kind == FAST_POS_1 || fast_kind == FAST_POS_N
          want = (fast_kind == FAST_POS_1) ? 1 : step.fast_num
          seen = 0
          c = base._first_child
          while c
            nt = c._node_type
            matched = if is_elem_test
              nt == ELEMENT_NODE && match_elem_test?(c, test_type, local, target_uri)
            else
              nt != DTD_NODE && nt != DOCUMENT_TYPE_NODE && match_non_element_test?(c, nt, test_type, local)
            end
            if matched
              seen += 1
              if seen == want
                out << c
                return
              end
            end
            c = c._next_sibling
          end
          return
        end

        # Fast path for [last()]
        if fast_kind == FAST_LAST
          last_match = nil
          c = base._first_child
          while c
            nt = c._node_type
            matched = if is_elem_test
              nt == ELEMENT_NODE && match_elem_test?(c, test_type, local, target_uri)
            else
              nt != DTD_NODE && nt != DOCUMENT_TYPE_NODE && match_non_element_test?(c, nt, test_type, local)
            end
            last_match = c if matched
            c = c._next_sibling
          end
          out << last_match if last_match
          return
        end

        # General multi-predicate or last()-using child step
        tmp = []
        c = base._first_child
        while c
          nt = c._node_type
          matched = if is_elem_test
            nt == ELEMENT_NODE && match_elem_test?(c, test_type, local, target_uri)
          else
            nt != DTD_NODE && nt != DOCUMENT_TYPE_NODE && match_non_element_test?(c, nt, test_type, local)
          end
          tmp << c if matched
          c = c._next_sibling
        end
        return if tmp.empty?

        filtered = apply_step_predicates(tmp, step)
        i = 0
        len = filtered.length
        while i < len
          out << filtered[i]
          i += 1
        end
      end

      def _append_child_name_ns(base, out, local, llen, lb0, target_uri, target_ns)
        c = base._first_child
        while c
          if c._node_type == ELEMENT_NODE
            nm = c._name
            if (nm.equal?(local) || (nm.bytesize == llen && nm.getbyte(0) == lb0 && nm == local))
              ns = c._namespace
              out << c if ns && (ns.equal?(target_ns) || ns.href == target_uri)
            end
          end
          c = c._next_sibling
        end
      end

      def _append_child_name_unns(base, out, local, llen, lb0)
        c = base._first_child
        while c
          if c._node_type == ELEMENT_NODE
            nm = c._name
            out << c if (nm.equal?(local) || (nm.bytesize == llen && nm.getbyte(0) == lb0 && nm == local)) && c._namespace.nil?
          end
          c = c._next_sibling
        end
      end

      def _append_child_name_ns_pred(base, out, local, llen, lb0, target_uri, target_ns, pred0)
        pos = 0
        c = base._first_child
        while c
          if c._node_type == ELEMENT_NODE
            nm = c._name
            if (nm.equal?(local) || (nm.bytesize == llen && nm.getbyte(0) == lb0 && nm == local))
              ns = c._namespace
              if ns && (ns.equal?(target_ns) || ns.href == target_uri)
                pos += 1
                val = eval_expr(pred0, c, pos, 0)
                keep = if val.equal?(true)
                  true
                elsif val.equal?(false)
                  false
                elsif val.is_a?(Float)
                  val == pos.to_f
                elsif val.is_a?(Integer)
                  val == pos
                elsif val.is_a?(Array)
                  !val.empty?
                elsif val.is_a?(String)
                  !val.empty?
                else
                  false
                end
                out << c if keep
              end
            end
          end
          c = c._next_sibling
        end
      end

      # Fused //tag[positional_pred]: evaluates child::tag[preds] on base and each descendant element
      # in exact pre-order document order (zero sorting, zero hash dedup!).
      def eval_descendant_child_step(step, base)
        # Resolve prefix early so unregistered prefix raises even on empty doc
        resolve_prefix_uri(step.prefix) if step.prefix

        out = []
        _eval_descendant_child_preorder(step, base, out)
        out
      end

      def _eval_descendant_child_preorder(step, node, out)
        c = node._first_child
        return unless c

        matched = []
        append_child_step(step, node, matched)
        mlen = matched.length
        mi = 0
        while c
          if mi < mlen && c.equal?(matched[mi])
            out << c
            mi += 1
          end
          if c._node_type == ELEMENT_NODE && c._first_child
            _eval_descendant_child_preorder(step, c, out)
          end
          c = c._next_sibling
        end
      end

      def append_attribute_step(step, base, out)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        return unless base.is_a?(XML::Node) && base._node_type == ELEMENT_NODE

        attrs = base._attrs
        return unless attrs

        test_type = step.test_type
        local     = step.local
        llen      = step.local_len
        lb0       = step.local_b0
        fast_kind = step.fast_kind
        len = attrs.length
        start_len = out.length

        i = 0
        while i < len
          an = attrs[i]
          ns = attrs[i + 2]
          if test_type == TEST_NAME
            matched = (an.equal?(local) || (an.bytesize == llen && an.getbyte(0) == lb0 && an == local)) &&
              (target_uri ? (ns && ns.href == target_uri) : ns.nil?)
          elsif test_type == TEST_ANY_PRINCIPAL || test_type == TEST_ANY_NODE
            matched = true
          elsif test_type == TEST_PREFIX_WILDCARD
            matched = ns && ns.href == target_uri
          elsif test_type == TEST_WILDCARD_LOCAL
            matched = an.equal?(local) || (an.bytesize == llen && an.getbyte(0) == lb0 && an == local)
          else
            matched = false
          end

          if matched
            out << base._materialize_attr_fast(attrs, i)
          end
          i += 4
        end

        if fast_kind != FAST_NONE && out.length > start_len
          sub = (start_len == 0) ? out : out.slice!(start_len, out.length - start_len)
          filtered = apply_step_predicates(sub, step)
          if start_len == 0
            out.replace(filtered)
          else
            out.concat(filtered)
          end
        end
      end

      def eval_descendant_self_attr_step(step, base)
        resolve_prefix_uri(step.prefix) if step.prefix
        out = []
        append_attribute_step(step, base, out) if base._node_type == ELEMENT_NODE

        cur = base._first_child
        while cur
          if cur._node_type == ELEMENT_NODE
            append_attribute_step(step, cur, out) if cur._attrs
            if (child = cur._first_child)
              cur = child
              next
            end
          end
          while true
            if (sib = cur._next_sibling)
              cur = sib
              break
            end
            cur = cur._parent
            if cur.nil? || cur.equal?(base)
              cur = nil
              break
            end
          end
        end
        out
      end

      def append_self_step(step, base, out)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        return unless match_node_test?(base, step.test_type, step.local, target_uri, AXIS_SELF)

        if step.fast_kind == FAST_NONE
          out << base
        else
          filtered = apply_step_predicates([base], step)
          out << filtered[0] unless filtered.empty?
        end
      end

      def eval_parent_step(step, base)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        if base.is_a?(XML::Namespace)
          parent = base.instance_variable_get(:@_xpath_parent)
          return [] unless parent && match_node_test?(parent, step.test_type, step.local, target_uri, AXIS_PARENT)

          return step.fast_kind == FAST_NONE ? [parent] : apply_step_predicates([parent], step)
        end
        return [] unless base.is_a?(XML::Node)

        p = base._parent
        return [] unless p
        return [] unless match_node_test?(p, step.test_type, step.local, target_uri, AXIS_PARENT)

        step.fast_kind == FAST_NONE ? [p] : apply_step_predicates([p], step)
      end

      def eval_following_sibling_step(step, base)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        return [] unless base.is_a?(XML::Node)
        nt_base = base._node_type
        return [] if nt_base == ATTRIBUTE_NODE

        test_type = step.test_type
        local     = step.local
        fast_kind = step.fast_kind

        # Fast path for following-sibling::*[1] (CSS adjacent sibling + and xpath_complex!)
        if fast_kind == FAST_POS_1 || fast_kind == FAST_POS_N
          want = (fast_kind == FAST_POS_1) ? 1 : step.fast_num
          seen = 0
          c = base._next_sibling
          while c
            if match_node_test?(c, test_type, local, target_uri, AXIS_FOLLOWING_SIBLING)
              seen += 1
              return [c] if seen == want
            end
            c = c._next_sibling
          end
          return []
        end

        out = []
        c = base._next_sibling
        while c
          if match_node_test?(c, test_type, local, target_uri, AXIS_FOLLOWING_SIBLING)
            out << c
          end
          c = c._next_sibling
        end
        return out if fast_kind == FAST_NONE || out.empty?
        apply_step_predicates(out, step)
      end

      def eval_preceding_sibling_step(step, base)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        return [] unless base.is_a?(XML::Node)
        return [] if base._node_type == ATTRIBUTE_NODE

        test_type = step.test_type
        local     = step.local
        fast_kind = step.fast_kind

        # Collect in reverse document order for proximity-position predicates!
        out = []
        c = base._prev_sibling
        while c
          if match_node_test?(c, test_type, local, target_uri, AXIS_PRECEDING_SIBLING)
            out << c
            return out if fast_kind == FAST_POS_1
          end
          c = c._prev_sibling
        end
        return out if out.empty?

        out = apply_step_predicates(out, step) unless fast_kind == FAST_NONE
        out.reverse! if out.length > 1
        out
      end

      def eval_ancestor_step(step, base, include_self)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        if base.is_a?(XML::Namespace)
          parent = base.instance_variable_get(:@_xpath_parent)
          return [] unless parent

          out = []
          out << base if include_self && match_node_test?(base, step.test_type, step.local, target_uri, AXIS_ANCESTOR)
          cur = parent
          while cur
            if match_node_test?(cur, step.test_type, step.local, target_uri, AXIS_ANCESTOR)
              out << cur
              return out if step.fast_kind == FAST_POS_1
            end
            cur = cur._parent
          end
          return out if out.empty?
          out = apply_step_predicates(out, step) unless step.fast_kind == FAST_NONE
          out.reverse! if out.length > 1
          return out
        end
        return [] unless base.is_a?(XML::Node)

        test_type = step.test_type
        local     = step.local
        fast_kind = step.fast_kind

        out = []
        cur = include_self ? base : base._parent
        while cur
          if match_node_test?(cur, test_type, local, target_uri, AXIS_ANCESTOR)
            out << cur
            return out if fast_kind == FAST_POS_1
          end
          cur = cur._parent
        end
        return out if out.empty?

        out = apply_step_predicates(out, step) unless fast_kind == FAST_NONE
        out.reverse! if out.length > 1
        out
      end

      def eval_descendant_or_self_step(step, base)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        test_type  = step.test_type
        local      = step.local

        if base.is_a?(XML::Namespace)
          return [] unless match_node_test?(base, test_type, local, target_uri, AXIS_DESCENDANT_OR_SELF)

          return step.fast_kind == FAST_NONE ? [base] : apply_step_predicates([base], step)
        end

        out = []
        out << base if match_node_test?(base, test_type, local, target_uri, AXIS_DESCENDANT_OR_SELF)

        cur = base._first_child
        while cur
          if match_node_test?(cur, test_type, local, target_uri, AXIS_DESCENDANT_OR_SELF)
            out << cur
          end
          if (child = cur._first_child)
            cur = child
          else
            while true
              break if cur.equal?(base)
              if (sib = cur._next_sibling)
                cur = sib
                break
              end
              cur = cur._parent
              if cur.nil? || cur.equal?(base)
                cur = nil
                break
              end
            end
          end
        end
        return out if step.fast_kind == FAST_NONE || out.empty?
        apply_step_predicates(out, step)
      end

      def eval_following_step(step, base)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        base = base.instance_variable_get(:@_xpath_parent) if base.is_a?(XML::Namespace)
        return [] unless base.is_a?(XML::Node)

        test_type = step.test_type
        local     = step.local
        out = []

        # If base is an attribute, following starts with owner element's children then following siblings/ancestors
        start = base
        if base._node_type == ATTRIBUTE_NODE
          owner = base._parent
          return [] unless owner
          # All descendants of owner element
          cur = owner._first_child
          while cur
            out << cur if match_node_test?(cur, test_type, local, target_uri, AXIS_FOLLOWING)
            if (child = cur._first_child)
              cur = child
            else
              while true
                break if cur.equal?(owner)
                if (sib = cur._next_sibling)
                  cur = sib
                  break
                end
                cur = cur._parent
                if cur.nil? || cur.equal?(owner)
                  cur = nil
                  break
                end
              end
            end
          end
          start = owner
        end

        anc = start
        while anc
          sib = anc._next_sibling
          while sib
            out << sib if match_node_test?(sib, test_type, local, target_uri, AXIS_FOLLOWING)
            cur = sib._first_child
            while cur
              out << cur if match_node_test?(cur, test_type, local, target_uri, AXIS_FOLLOWING)
              if (child = cur._first_child)
                cur = child
              else
                while true
                  break if cur.equal?(sib)
                  if (nsib = cur._next_sibling)
                    cur = nsib
                    break
                  end
                  cur = cur._parent
                  if cur.nil? || cur.equal?(sib)
                    cur = nil
                    break
                  end
                end
              end
            end
            sib = sib._next_sibling
          end
          anc = anc._parent
        end

        return out if step.fast_kind == FAST_NONE || out.empty?
        apply_step_predicates(out, step)
      end

      def eval_preceding_step(step, base)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        base = base.instance_variable_get(:@_xpath_parent) if base.is_a?(XML::Namespace)
        return [] unless base.is_a?(XML::Node)

        test_type = step.test_type
        local     = step.local
        out = []

        # Collect in reverse document order for proximity-position predicates
        anc = (base._node_type == ATTRIBUTE_NODE) ? base._parent : base
        while anc
          sib = anc._prev_sibling
          while sib
            # Reverse preorder of sib's subtree (last descendant first, then sib itself)
            _collect_reverse_preorder(sib, test_type, local, target_uri, out)
            sib = sib._prev_sibling
          end
          anc = anc._parent
        end

        return out if out.empty?
        out = apply_step_predicates(out, step) unless step.fast_kind == FAST_NONE
        out.reverse! if out.length > 1
        out
      end

      def _collect_reverse_preorder(node, test_type, local, target_uri, out)
        # Visit children from last to first, then node itself (reverse of document order!)
        c = node._last_child
        while c
          _collect_reverse_preorder(c, test_type, local, target_uri, out)
          c = c._prev_sibling
        end
        if match_node_test?(node, test_type, local, target_uri, AXIS_PRECEDING)
          out << node
        end
      end

      def eval_namespace_step(step, base)
        resolve_prefix_uri(step.prefix) if step.prefix
        return [] unless base.is_a?(XML::Node) && base._node_type == ELEMENT_NODE

        test_type = step.test_type
        local     = step.local
        out = []
        _collect_element_namespaces(base, test_type, local, out)
        return out if step.fast_kind == FAST_NONE || out.empty?
        apply_step_predicates(out, step)
      end

      def eval_descendant_self_ns_step(step, base)
        resolve_prefix_uri(step.prefix) if step.prefix
        test_type = step.test_type
        local     = step.local
        out = []

        _collect_element_namespaces(base, test_type, local, out) if base._node_type == ELEMENT_NODE
        cur = base._first_child
        while cur
          if cur._node_type == ELEMENT_NODE
            _collect_element_namespaces(cur, test_type, local, out)
            if (child = cur._first_child)
              cur = child
              next
            end
          end
          while true
            if (sib = cur._next_sibling)
              cur = sib
              break
            end
            cur = cur._parent
            if cur.nil? || cur.equal?(base)
              cur = nil
              break
            end
          end
        end
        return out if step.fast_kind == FAST_NONE || out.empty?
        apply_step_predicates(out, step)
      end

      def _xpath_namespace_node(owner, namespace, ns_index)
        cache = @xpath_ns_cache
        unless cache
          cache = @xpath_ns_cache = {}.compare_by_identity
        end
        owner_cache = cache[owner]
        unless owner_cache
          owner_cache = cache[owner] = {}.compare_by_identity
        end
        owner_cache[namespace] ||= begin
          node = namespace.dup
          node.instance_variable_set(:@_xpath_parent, owner)
          node.instance_variable_set(:@_xpath_ns_index, ns_index)
          node
        end
      end

      def _collect_element_namespaces(el, test_type, local, out)
        return unless test_type == TEST_ANY_NODE || test_type == TEST_ANY_PRINCIPAL || test_type == TEST_NAME

        xml_ns = @doc._xml_namespace
        if test_type != TEST_NAME || local == "xml"
          out << _xpath_namespace_node(el, xml_ns, 0)
        end
        scopes = el.namespace_scopes
        len = scopes.length
        i = len - 1
        while i >= 0
          ns = scopes[i]
          if ns.href && (!ns.href.empty? || ns.prefix.nil?)
            if test_type != TEST_NAME || (ns.prefix || EMPTY_STR) == local
              out << _xpath_namespace_node(el, ns, len - i)
            end
          end
          i -= 1
        end
      end

      # --- Node Test Matching ---

      def _match_elem_ns?(el, target_uri)
        ns = el._namespace
        if target_uri
          ns ? (ns.href == target_uri) : false
        else
          ns.nil?
        end
      end

      def match_elem_test?(el, test_type, local, target_uri)
        if test_type == TEST_NAME
          (el._name.equal?(local) || el._name == local) && _match_elem_ns?(el, target_uri)
        elsif test_type == TEST_ANY_PRINCIPAL
          true
        elsif test_type == TEST_PREFIX_WILDCARD
          (ns = el._namespace) ? (ns.href == target_uri) : false
        elsif test_type == TEST_WILDCARD_LOCAL
          el._name.equal?(local) || el._name == local
        else
          false
        end
      end

      def match_non_element_test?(node, nt, test_type, local)
        if test_type == TEST_ANY_NODE
          true
        elsif test_type == TEST_TEXT
          nt == TEXT_NODE || nt == CDATA_SECTION_NODE
        elsif test_type == TEST_COMMENT
          nt == COMMENT_NODE
        elsif test_type == TEST_PI
          nt == PI_NODE && (local.nil? || node._name.equal?(local) || node._name == local)
        else
          false
        end
      end

      def match_node_test?(node, test_type, local, target_uri, axis)
        if node.is_a?(XML::Namespace)
          return test_type == TEST_ANY_NODE
        end
        return false unless node.is_a?(XML::Node)
        nt = node._node_type
        return false if nt == DTD_NODE || nt == DOCUMENT_TYPE_NODE ||
                        nt == ELEMENT_DECL || nt == ATTRIBUTE_DECL ||
                        nt == ENTITY_DECL || nt == NOTATION_NODE

        if test_type == TEST_ANY_NODE
          return true
        elsif test_type == TEST_TEXT
          return nt == TEXT_NODE || nt == CDATA_SECTION_NODE
        elsif test_type == TEST_COMMENT
          return nt == COMMENT_NODE
        elsif test_type == TEST_PI
          return nt == PI_NODE && (local.nil? || (node._name.equal?(local) || node._name == local))
        end

        # Principal node type: Attribute for attribute axis, Element for all others
        if axis == AXIS_ATTRIBUTE
          return false unless nt == ATTRIBUTE_NODE
          return true if test_type == TEST_ANY_PRINCIPAL
          return (node._name.equal?(local) || node._name == local) if test_type == TEST_WILDCARD_LOCAL
          ns = node._namespace
          if test_type == TEST_PREFIX_WILDCARD
            return ns ? (ns.href == target_uri) : false
          end
          (node._name.equal?(local) || node._name == local) && (target_uri ? (ns ? ns.href == target_uri : false) : ns.nil?)
        else
          return false unless nt == ELEMENT_NODE
          match_elem_test?(node, test_type, local, target_uri)
        end
      end

      # --- Zero-Alloc Flat Attribute Helpers ---

      def _attr_unprefixed_eq?(el, name, val)
        attrs = el._attrs
        return false unless attrs
        i = 0
        len = attrs.length
        while i < len
          if (attrs[i].equal?(name) || attrs[i] == name) && attrs[i + 2].nil?
            return attrs[i + 1] == val
          end
          i += 4
        end
        false
      end

      def _attr_unprefixed_neq?(el, name, val)
        attrs = el._attrs
        return false unless attrs
        i = 0
        len = attrs.length
        while i < len
          if (attrs[i].equal?(name) || attrs[i] == name) && attrs[i + 2].nil?
            return attrs[i + 1] != val
          end
          i += 4
        end
        false
      end

      def _attr_unprefixed_exists?(el, name)
        attrs = el._attrs
        return false unless attrs
        i = 0
        len = attrs.length
        while i < len
          return true if (attrs[i].equal?(name) || attrs[i] == name) && attrs[i + 2].nil?
          i += 4
        end
        false
      end

      def _get_attr_value_fast(el, prefix, local)
        return nil unless el.is_a?(XML::Node) && el._node_type == ELEMENT_NODE
        attrs = el._attrs
        return nil unless attrs

        target_uri = prefix ? resolve_prefix_uri(prefix) : nil
        i = 0
        len = attrs.length
        while i < len
          if attrs[i].equal?(local) || attrs[i] == local
            ns = attrs[i + 2]
            if target_uri
              return attrs[i + 1] if ns && ns.href == target_uri
            else
              return attrs[i + 1] if ns.nil?
            end
          end
          i += 4
        end
        nil
      end

      # --- Predicate Filtering ---

      def apply_step_predicates(nodes, step)
        apply_preds_direct(nodes, step.fast_kind, step.fast_num, step.preds)
      end

      def apply_preds_direct(nodes, fast_kind, fast_num, preds)
        return nodes if nodes.empty?

        if fast_kind == FAST_POS_1
          return [nodes[0]]
        elsif fast_kind == FAST_POS_N
          idx = fast_num - 1
          return (idx >= 0 && idx < nodes.length) ? [nodes[idx]] : []
        elsif fast_kind == FAST_LAST
          return [nodes[nodes.length - 1]]
        end

        return nodes unless preds

        current = nodes
        pi = 0
        plen = preds.length
        while pi < plen
          current = filter_by_predicate(current, preds[pi])
          return current if current.empty?
          pi += 1
        end
        current
      end

      def filter_by_predicate(nodes, pred_expr)
        size = nodes.length
        return nodes if size == 0

        out = []
        i = 0
        while i < size
          node = nodes[i]
          pos = i + 1
          val = eval_expr(pred_expr, node, pos, size)
          keep = if val.is_a?(Float)
            val == pos.to_f
          elsif val.is_a?(Integer)
            val == pos
          elsif val.equal?(true)
            true
          elsif val.equal?(false)
            false
          elsif val.is_a?(Array)
            !val.empty?
          elsif val.is_a?(String)
            !val.empty?
          else
            false
          end
          out << node if keep
          i += 1
        end
        out
      end

      # --- Union (Two-Pointer Document-Order Merge) ---

      def eval_union(left_expr, right_expr, ctx_node, pos, size)
        if left_expr.op == OP_UNION
          rights = [right_expr]
          cur = left_expr
          while cur.op == OP_UNION
            rights << cur.b
            cur = cur.a
          end
          acc = eval_expr(cur, ctx_node, pos, size)
          unless acc.is_a?(Array)
            raise XML::XPath::SyntaxError, "Invalid type: union requires node-sets"
          end
          idx = rights.length - 1
          while idx >= 0
            rhs = eval_expr(rights[idx], ctx_node, pos, size)
            unless rhs.is_a?(Array)
              raise XML::XPath::SyntaxError, "Invalid type: union requires node-sets"
            end
            acc = _merge_union(acc, rhs)
            idx -= 1
          end
          return acc
        end

        a = eval_expr(left_expr, ctx_node, pos, size)
        b = eval_expr(right_expr, ctx_node, pos, size)
        unless a.is_a?(Array) && b.is_a?(Array)
          raise XML::XPath::SyntaxError, "Invalid type: union requires node-sets"
        end
        _merge_union(a, b)
      end

      def _merge_union(a, b)
        return b if a.empty?
        return a if b.empty?

        alen = a.length
        blen = b.length
        out = []
        ia = 0
        ib = 0
        while ia < alen && ib < blen
          na = a[ia]
          nb = b[ib]
          cmp = XPathEvaluator.doc_order_compare(na, nb)
          if cmp < 0
            out << na
            ia += 1
          elsif cmp > 0
            out << nb
            ib += 1
          else
            out << na
            ia += 1
            ib += 1
          end
        end
        while ia < alen
          out << a[ia]
          ia += 1
        end
        while ib < blen
          out << b[ib]
          ib += 1
        end
        out
      end

      def eval_bool_chain(expr, op, ctx_node, pos, size)
        terms = []
        cur = expr
        while cur.op == op
          terms << cur.b
          cur = cur.a
        end
        acc = to_boolean(eval_expr(cur, ctx_node, pos, size))
        idx = terms.length - 1
        if op == OP_AND
          while acc && idx >= 0
            acc = to_boolean(eval_expr(terms[idx], ctx_node, pos, size))
            idx -= 1
          end
        else
          while !acc && idx >= 0
            acc = to_boolean(eval_expr(terms[idx], ctx_node, pos, size))
            idx -= 1
          end
        end
        acc
      end

      def eval_additive_chain(expr, ctx_node, pos, size)
        ops = []
        rights = []
        cur = expr
        while cur.op == OP_ADD || cur.op == OP_SUB
          ops << cur.op
          rights << cur.b
          cur = cur.a
        end
        acc = to_number(eval_expr(cur, ctx_node, pos, size))
        idx = rights.length - 1
        while idx >= 0
          rhs = to_number(eval_expr(rights[idx], ctx_node, pos, size))
          acc = ops[idx] == OP_ADD ? (acc + rhs) : (acc - rhs)
          idx -= 1
        end
        acc
      end

      def eval_multiplicative_chain(expr, ctx_node, pos, size)
        ops = []
        rights = []
        cur = expr
        while cur.op == OP_MUL || cur.op == OP_DIV || cur.op == OP_MOD
          ops << cur.op
          rights << cur.b
          cur = cur.a
        end
        acc = to_number(eval_expr(cur, ctx_node, pos, size))
        idx = rights.length - 1
        while idx >= 0
          rhs = to_number(eval_expr(rights[idx], ctx_node, pos, size))
          mop = ops[idx]
          if mop == OP_MUL
            acc = acc * rhs
          elsif mop == OP_DIV
            acc = acc / rhs
          elsif rhs == 0.0 || rhs.nan? || acc.nan? || acc.infinite?
            acc = Float::NAN
          else
            acc = acc.remainder(rhs)
          end
          idx -= 1
        end
        acc
      end

      def eval_equality_chain(expr, ctx_node, pos, size)
        negs = []
        rights = []
        cur = expr
        while cur.op == OP_EQ || cur.op == OP_NEQ
          negs << (cur.op == OP_NEQ)
          rights << cur.b
          cur = cur.a
        end
        acc = eval_expr(cur, ctx_node, pos, size)
        idx = rights.length - 1
        while idx >= 0
          rhs = eval_expr(rights[idx], ctx_node, pos, size)
          acc = _compare_eq(acc, rhs, negs[idx])
          idx -= 1
        end
        acc
      end

      def eval_relational_chain(expr, ctx_node, pos, size)
        ops = []
        rights = []
        cur = expr
        while cur.op == OP_LT || cur.op == OP_LE || cur.op == OP_GT || cur.op == OP_GE
          ops << cur.op
          rights << cur.b
          cur = cur.a
        end
        acc = eval_expr(cur, ctx_node, pos, size)
        idx = rights.length - 1
        while idx >= 0
          rhs = eval_expr(rights[idx], ctx_node, pos, size)
          acc = _compare_rel_values(acc, rhs, ops[idx])
          idx -= 1
        end
        acc
      end

      def sort_doc_order!(arr)
        arr.sort! { |a, b| XPathEvaluator.doc_order_compare(a, b) }
        arr
      end

      # --- Comparison Operators (Exact W3C XPath 1.0 Section 3.4) ---

      def eval_equality(lhs_expr, rhs_expr, ctx_node, pos, size, negate)
        left_step = _simple_relative_step(lhs_expr)
        if left_step && rhs_expr.op == OP_LITERAL
          return _relative_step_eq?(left_step, ctx_node, rhs_expr.a, negate)
        end
        right_step = _simple_relative_step(rhs_expr)
        if right_step && lhs_expr.op == OP_LITERAL
          return _relative_step_eq?(right_step, ctx_node, lhs_expr.a, negate)
        end

        # Fast path for a named attribute against a non-literal scalar.
        if left_step && left_step.axis == AXIS_ATTRIBUTE && left_step.test_type == TEST_NAME &&
            !_expr_may_return_nodeset?(rhs_expr)
          value = _first_attribute_value(left_step, ctx_node)
          return false if value.nil?
          scalar = eval_expr(rhs_expr, ctx_node, pos, size)
          return _compare_attribute_scalar_eq(value, scalar, negate)
        end

        a = (lhs_expr.op == OP_EQ || lhs_expr.op == OP_NEQ) ? eval_equality_chain(lhs_expr, ctx_node, pos, size) : eval_expr(lhs_expr, ctx_node, pos, size)
        b = eval_expr(rhs_expr, ctx_node, pos, size)
        _compare_eq(a, b, negate)
      end

      def _simple_relative_step(expr)
        return nil unless expr.op == OP_PATH && !expr.b && expr.a.length == 1

        step = expr.a[0]
        return nil unless step.fast_kind == FAST_NONE
        return nil unless step.axis == AXIS_CHILD || step.axis == AXIS_ATTRIBUTE

        step
      end

      def _expr_may_return_nodeset?(expr)
        op = expr.op
        op == OP_PATH || op == OP_FILTER_PATH || op == OP_UNION || op == OP_VAR ||
          (op == OP_FUNC && (expr.a == FN_ID || expr.a == FN_CUSTOM))
      end

      def _relative_step_eq?(step, base, value, negate)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        if step.axis == AXIS_CHILD
          return false unless base.is_a?(XML::Node)
          node = base._first_child
          while node
            if match_node_test?(node, step.test_type, step.local, target_uri, AXIS_CHILD)
              node_value = node_string_value(node)
              return true if negate ? (node_value != value) : (node_value == value)
            end
            node = node._next_sibling
          end
        elsif base.is_a?(XML::Node) && base._node_type == ELEMENT_NODE
          attrs = base._attrs
          if attrs
            i = 0
            len = attrs.length
            while i < len
              if _matches_attribute_step?(step, attrs, i, target_uri)
                node_value = attrs[i + 1] || EMPTY_STR
                return true if negate ? (node_value != value) : (node_value == value)
              end
              i += 4
            end
          end
        end
        false
      end

      def _matches_attribute_step?(step, attrs, i, target_uri)
        name = attrs[i]
        ns = attrs[i + 2]
        if step.test_type == TEST_NAME
          (name.equal?(step.local) || (name.bytesize == step.local_len &&
            name.getbyte(0) == step.local_b0 && name == step.local)) &&
            (target_uri ? (ns && ns.href == target_uri) : ns.nil?)
        elsif step.test_type == TEST_ANY_PRINCIPAL || step.test_type == TEST_ANY_NODE
          true
        elsif step.test_type == TEST_PREFIX_WILDCARD
          ns && ns.href == target_uri
        elsif step.test_type == TEST_WILDCARD_LOCAL
          name.equal?(step.local) || (name.bytesize == step.local_len &&
            name.getbyte(0) == step.local_b0 && name == step.local)
        else
          false
        end
      end

      def _compare_eq(a, b, negate)
        a_set = a.is_a?(Array)
        b_set = b.is_a?(Array)

        if a_set && b_set
          return false if a.empty? || b.empty?
          alen = a.length
          blen = b.length
          i = 0
          while i < alen
            sa = node_string_value(a[i])
            j = 0
            while j < blen
              sb = node_string_value(b[j])
              if negate ? (sa != sb) : (sa == sb)
                return true
              end
              j += 1
            end
            i += 1
          end
          return false
        elsif a_set
          return _compare_set_scalar_eq(a, b, negate)
        elsif b_set
          return _compare_set_scalar_eq(b, a, negate)
        end

        if a.equal?(true) || a.equal?(false) || b.equal?(true) || b.equal?(false)
          eq = (to_boolean(a) == to_boolean(b))
          negate ? !eq : eq
        elsif a.is_a?(Float) || a.is_a?(Integer) || b.is_a?(Float) || b.is_a?(Integer)
          na = to_number(a)
          nb = to_number(b)
          negate ? (na != nb) : (na == nb)
        else
          sa = to_string(a)
          sb = to_string(b)
          negate ? (sa != sb) : (sa == sb)
        end
      end

      def _compare_attribute_scalar_eq(value, scalar, negate)
        if scalar.equal?(true) || scalar.equal?(false)
          eq = scalar.equal?(true)
          negate ? !eq : eq
        elsif scalar.is_a?(Float) || scalar.is_a?(Integer)
          num = string_to_number(value)
          want = scalar.to_f
          negate ? (num != want) : (num == want)
        else
          str = to_string(scalar)
          negate ? (value != str) : (value == str)
        end
      end

      def _compare_set_scalar_eq(set, scalar, negate)
        if scalar.equal?(true) || scalar.equal?(false)
          eq = (!set.empty?) == scalar
          return negate ? !eq : eq
        end
        return false if set.empty?

        if scalar.is_a?(Float) || scalar.is_a?(Integer)
          num = scalar.to_f
          i = 0
          len = set.length
          while i < len
            nv = string_to_number(node_string_value(set[i]))
            if negate ? (nv != num) : (nv == num)
              return true
            end
            i += 1
          end
          false
        else
          str = to_string(scalar)
          i = 0
          len = set.length
          while i < len
            sv = node_string_value(set[i])
            if negate ? (sv != str) : (sv == str)
              return true
            end
            i += 1
          end
          false
        end
      end

      def eval_relational(lhs_expr, rhs_expr, ctx_node, pos, size, op)
        left_step = _simple_relative_step(lhs_expr)
        if left_step && !_expr_may_return_nodeset?(rhs_expr)
          scalar = eval_expr(rhs_expr, ctx_node, pos, size)
          return _relative_step_relational?(left_step, ctx_node, scalar, op, true)
        end
        right_step = _simple_relative_step(rhs_expr)
        if right_step && !_expr_may_return_nodeset?(lhs_expr)
          scalar = eval_expr(lhs_expr, ctx_node, pos, size)
          return _relative_step_relational?(right_step, ctx_node, scalar, op, false)
        end

        lhs_op = lhs_expr.op
        a = (lhs_op == OP_LT || lhs_op == OP_LE || lhs_op == OP_GT || lhs_op == OP_GE) ? eval_relational_chain(lhs_expr, ctx_node, pos, size) : eval_expr(lhs_expr, ctx_node, pos, size)
        b = eval_expr(rhs_expr, ctx_node, pos, size)
        _compare_rel_values(a, b, op)
      end

      def _compare_rel_values(a, b, op)
        a_set = a.is_a?(Array)
        b_set = b.is_a?(Array)

        if a_set && b_set
          return false if a.empty? || b.empty?
          alen = a.length
          blen = b.length
          i = 0
          while i < alen
            na = string_to_number(node_string_value(a[i]))
            j = 0
            while j < blen
              nb = string_to_number(node_string_value(b[j]))
              return true if _rel_num(na, nb, op)
              j += 1
            end
            i += 1
          end
          return false
        elsif a_set
          if b.equal?(true) || b.equal?(false)
            return _rel_num(a.empty? ? 0.0 : 1.0, b ? 1.0 : 0.0, op)
          end
          nb = to_number(b)
          i = 0
          len = a.length
          while i < len
            return true if _rel_num(string_to_number(node_string_value(a[i])), nb, op)
            i += 1
          end
          return false
        elsif b_set
          if a.equal?(true) || a.equal?(false)
            return _rel_num(a ? 1.0 : 0.0, b.empty? ? 0.0 : 1.0, op)
          end
          na = to_number(a)
          i = 0
          len = b.length
          while i < len
            return true if _rel_num(na, string_to_number(node_string_value(b[i])), op)
            i += 1
          end
          return false
        end

        _rel_num(to_number(a), to_number(b), op)
      end

      def _relative_step_relational?(step, base, scalar, op, step_left)
        if scalar.equal?(true) || scalar.equal?(false)
          has_node = if step.axis == AXIS_CHILD
            !_first_matching_child(step, base).nil?
          else
            !_first_attribute_value(step, base).nil?
          end
          set_num = has_node ? 1.0 : 0.0
          scalar_num = scalar.equal?(true) ? 1.0 : 0.0
          return step_left ? _rel_num(set_num, scalar_num, op) : _rel_num(scalar_num, set_num, op)
        end

        scalar_num = to_number(scalar)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        if step.axis == AXIS_CHILD
          return false unless base.is_a?(XML::Node)
          node = base._first_child
          while node
            if match_node_test?(node, step.test_type, step.local, target_uri, AXIS_CHILD)
              node_num = string_to_number(node_string_value(node))
              return true if step_left ? _rel_num(node_num, scalar_num, op) : _rel_num(scalar_num, node_num, op)
            end
            node = node._next_sibling
          end
        elsif base.is_a?(XML::Node) && base._node_type == ELEMENT_NODE
          attrs = base._attrs
          if attrs
            i = 0
            len = attrs.length
            while i < len
              if _matches_attribute_step?(step, attrs, i, target_uri)
                node_num = string_to_number(attrs[i + 1] || EMPTY_STR)
                return true if step_left ? _rel_num(node_num, scalar_num, op) : _rel_num(scalar_num, node_num, op)
              end
              i += 4
            end
          end
        end
        false
      end

      def _rel_num(a, b, op)
        if op == OP_LT
          a < b
        elsif op == OP_LE
          a <= b
        elsif op == OP_GT
          a > b
        else
          a >= b
        end
      end

      # --- Fast String Evaluation (0-alloc for @attr and .) ---

      def eval_to_string(expr, ctx_node, pos, size)
        op = expr.op
        if op == OP_LITERAL
          return expr.a
        elsif op == OP_PATH && !expr.b && expr.a.length == 1
          st = expr.a[0]
          if st.fast_kind == FAST_NONE
            if st.axis == AXIS_SELF && st.test_type == TEST_ANY_NODE
              return node_string_value(ctx_node)
            elsif st.axis == AXIS_ATTRIBUTE
              val = _first_attribute_value(st, ctx_node)
              return val || EMPTY_STR
            elsif st.axis == AXIS_CHILD
              node = _first_matching_child(st, ctx_node)
              return node ? node_string_value(node) : EMPTY_STR
            end
          end
        end
        to_string(eval_expr(expr, ctx_node, pos, size))
      end

      def eval_to_number(expr, ctx_node, pos, size)
        if expr.op == OP_PATH && !expr.b && expr.a.length == 1
          step = expr.a[0]
          if step.fast_kind == FAST_NONE && (step.axis == AXIS_CHILD || step.axis == AXIS_ATTRIBUTE)
            return string_to_number(eval_to_string(expr, ctx_node, pos, size))
          end
        end
        to_number(eval_expr(expr, ctx_node, pos, size))
      end

      def _first_matching_child(step, base)
        return nil unless base.is_a?(XML::Node)

        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        child = base._first_child
        while child
          return child if match_node_test?(child, step.test_type, step.local, target_uri, AXIS_CHILD)
          child = child._next_sibling
        end
        nil
      end

      def _first_attribute_value(step, base)
        return nil unless base.is_a?(XML::Node) && base._node_type == ELEMENT_NODE

        attrs = base._attrs
        return nil unless attrs

        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        local = step.local
        llen = step.local_len
        lb0 = step.local_b0
        i = 0
        len = attrs.length
        while i < len
          name = attrs[i]
          ns = attrs[i + 2]
          matched = if step.test_type == TEST_NAME
            (name.equal?(local) || (name.bytesize == llen && name.getbyte(0) == lb0 && name == local)) &&
              (target_uri ? (ns && ns.href == target_uri) : ns.nil?)
          elsif step.test_type == TEST_ANY_PRINCIPAL || step.test_type == TEST_ANY_NODE
            true
          elsif step.test_type == TEST_PREFIX_WILDCARD
            ns && ns.href == target_uri
          elsif step.test_type == TEST_WILDCARD_LOCAL
            name.equal?(local) || (name.bytesize == llen && name.getbyte(0) == lb0 && name == local)
          else
            false
          end
          return attrs[i + 1] || EMPTY_STR if matched
          i += 4
        end
        nil
      end

      # --- XPath 1.0 Functions (All 27 Core + Builtins + Custom Ruby Handlers) ---

      def eval_function(expr, ctx_node, pos, size)
        fid  = expr.a
        args = expr.b
        argc = args.length

        if fid == FN_POSITION
          _check_arity!(argc, 0, 0, "position")
          pos.to_f
        elsif fid == FN_LAST
          _check_arity!(argc, 0, 0, "last")
          size.to_f
        elsif fid == FN_COUNT
          _check_arity!(argc, 1, 1, "count")
          eval_count_fast(args[0], ctx_node, pos, size)
        elsif fid == FN_CONTAINS
          _check_arity!(argc, 2, 2, "contains")
          s1 = eval_to_string(args[0], ctx_node, pos, size)
          s2 = eval_to_string(args[1], ctx_node, pos, size)
          s2.empty? || !s1.byteindex(s2).nil?
        elsif fid == FN_STARTS_WITH
          _check_arity!(argc, 2, 2, "starts-with")
          s1 = eval_to_string(args[0], ctx_node, pos, size)
          s2 = eval_to_string(args[1], ctx_node, pos, size)
          s1.start_with?(s2)
        elsif fid == FN_NOT
          _check_arity!(argc, 1, 1, "not")
          !to_boolean(eval_expr(args[0], ctx_node, pos, size))
        elsif fid == FN_TRUE
          _check_arity!(argc, 0, 0, "true")
          true
        elsif fid == FN_FALSE
          _check_arity!(argc, 0, 0, "false")
          false
        elsif fid == FN_BOOLEAN
          _check_arity!(argc, 1, 1, "boolean")
          to_boolean(eval_expr(args[0], ctx_node, pos, size))
        elsif fid == FN_STRING
          _check_arity!(argc, 0, 1, "string")
          argc == 0 ? node_string_value(ctx_node) : eval_to_string(args[0], ctx_node, pos, size)
        elsif fid == FN_CONCAT
          _check_arity!(argc, 2, 999_999, "concat")
          buf = String.new("", capacity: 32, encoding: Encoding::UTF_8)
          i = 0
          while i < argc
            buf << eval_to_string(args[i], ctx_node, pos, size)
            i += 1
          end
          buf
        elsif fid == FN_NORMALIZE_SPACE
          _check_arity!(argc, 0, 1, "normalize-space")
          s = (argc == 0) ? node_string_value(ctx_node) : eval_to_string(args[0], ctx_node, pos, size)
          _normalize_space(s)
        elsif fid == FN_STRING_LENGTH
          _check_arity!(argc, 0, 1, "string-length")
          s = (argc == 0) ? node_string_value(ctx_node) : eval_to_string(args[0], ctx_node, pos, size)
          s.length.to_f
        elsif fid == FN_SUBSTRING
          _check_arity!(argc, 2, 3, "substring")
          s = eval_to_string(args[0], ctx_node, pos, size)
          start = _xpath_round(to_number(eval_expr(args[1], ctx_node, pos, size)))
          len = (argc == 3) ? _xpath_round(to_number(eval_expr(args[2], ctx_node, pos, size))) : nil
          _xpath_substring(s, start, len)
        elsif fid == FN_SUBSTRING_BEFORE
          _check_arity!(argc, 2, 2, "substring-before")
          s1 = eval_to_string(args[0], ctx_node, pos, size)
          s2 = eval_to_string(args[1], ctx_node, pos, size)
          return EMPTY_STR if s2.empty?
          idx = s1.byteindex(s2)
          idx ? s1.byteslice(0, idx) : EMPTY_STR
        elsif fid == FN_SUBSTRING_AFTER
          _check_arity!(argc, 2, 2, "substring-after")
          s1 = eval_to_string(args[0], ctx_node, pos, size)
          s2 = eval_to_string(args[1], ctx_node, pos, size)
          return s1 if s2.empty?
          idx = s1.byteindex(s2)
          idx ? s1.byteslice(idx + s2.bytesize, s1.bytesize - idx - s2.bytesize) : EMPTY_STR
        elsif fid == FN_TRANSLATE
          _check_arity!(argc, 3, 3, "translate")
          s    = eval_to_string(args[0], ctx_node, pos, size)
          from = eval_to_string(args[1], ctx_node, pos, size)
          to   = eval_to_string(args[2], ctx_node, pos, size)
          _xpath_translate(s, from, to)
        elsif fid == FN_LOCAL_NAME
          _check_arity!(argc, 0, 1, "local-name")
          n = _first_arg_or_ctx(args, argc, ctx_node, pos, size)
          return EMPTY_STR unless n
          _node_local_name(n)
        elsif fid == FN_NAMESPACE_URI
          _check_arity!(argc, 0, 1, "namespace-uri")
          n = _first_arg_or_ctx(args, argc, ctx_node, pos, size)
          return EMPTY_STR unless n
          _node_namespace_uri(n)
        elsif fid == FN_NAME
          _check_arity!(argc, 0, 1, "name")
          n = _first_arg_or_ctx(args, argc, ctx_node, pos, size)
          return EMPTY_STR unless n
          _node_qname(n)
        elsif fid == FN_NUMBER
          _check_arity!(argc, 0, 1, "number")
          argc == 0 ? string_to_number(node_string_value(ctx_node)) : eval_to_number(args[0], ctx_node, pos, size)
        elsif fid == FN_SUM
          _check_arity!(argc, 1, 1, "sum")
          v = eval_expr(args[0], ctx_node, pos, size)
          raise XML::XPath::SyntaxError, "sum() requires a node-set" unless v.is_a?(Array)
          total = 0.0
          i = 0
          len = v.length
          while i < len
            total += string_to_number(node_string_value(v[i]))
            i += 1
          end
          total
        elsif fid == FN_FLOOR
          _check_arity!(argc, 1, 1, "floor")
          n = to_number(eval_expr(args[0], ctx_node, pos, size))
          (n.nan? || n.infinite? || n == 0.0) ? n : n.floor.to_f
        elsif fid == FN_CEILING
          _check_arity!(argc, 1, 1, "ceiling")
          n = to_number(eval_expr(args[0], ctx_node, pos, size))
          if n.nan? || n.infinite? || n == 0.0
            n
          else
            c = n.ceil.to_f
            (c == 0.0 && n < 0.0) ? -0.0 : c
          end
        elsif fid == FN_ROUND
          _check_arity!(argc, 1, 1, "round")
          _xpath_round(to_number(eval_expr(args[0], ctx_node, pos, size)))
        elsif fid == FN_LANG
          _check_arity!(argc, 1, 1, "lang")
          target = eval_to_string(args[0], ctx_node, pos, size)
          _xpath_lang(ctx_node, target)
        elsif fid == FN_ID
          _check_arity!(argc, 1, 1, "id")
          _xpath_id(eval_expr(args[0], ctx_node, pos, size))
        elsif fid == FN_NOKOGIRI_CSS_CLASS
          _check_arity!(argc, 2, 2, "nokogiri-builtin:css-class")
          hay = eval_to_string(args[0], ctx_node, pos, size)
          needle = eval_to_string(args[1], ctx_node, pos, size)
          XPathEvaluator.css_class_match?(hay, needle)
        elsif fid == FN_NOKOGIRI_LOCAL_IS
          _check_arity!(argc, 1, 1, "nokogiri-builtin:local-name-is")
          want = eval_to_string(args[0], ctx_node, pos, size)
          ctx_node.is_a?(XML::Node) && ctx_node._name == want
        else # FN_CUSTOM
          eval_custom_function(expr.c, expr.d, args, ctx_node, pos, size)
        end
      end

      # Zero-allocation count() fast path for single-step descendant, child, preceding-sibling, following-sibling
      def eval_count_fast(arg_expr, ctx_node, pos, size)
        if arg_expr.op == OP_PATH && arg_expr.a.length == 1
          step = arg_expr.a[0]
          axis = step.axis
          fk   = step.fast_kind
          start = arg_expr.b ? @doc : ctx_node
          return 0.0 unless start

          if fk == FAST_NONE || fk == FAST_ATTR_EQ || fk == FAST_ATTR_NEQ || fk == FAST_ATTR_EXISTS
            if axis == AXIS_PRECEDING_SIBLING && step.test_type == TEST_ANY_PRINCIPAL && fk == FAST_NONE
              cnt = 0
              c = start._prev_sibling
              while c
                cnt += 1 if c._node_type == ELEMENT_NODE
                c = c._prev_sibling
              end
              return cnt.to_f
            elsif axis == AXIS_FOLLOWING_SIBLING && step.test_type == TEST_ANY_PRINCIPAL && fk == FAST_NONE
              cnt = 0
              c = start._next_sibling
              while c
                cnt += 1 if c._node_type == ELEMENT_NODE
                c = c._next_sibling
              end
              return cnt.to_f
            elsif axis == AXIS_DESCENDANT &&
                (step.test_type == TEST_NAME || step.test_type == TEST_ANY_PRINCIPAL ||
                 step.test_type == TEST_PREFIX_WILDCARD || step.test_type == TEST_WILDCARD_LOCAL)
              return _count_descendant_elements(start, step).to_f
            elsif axis == AXIS_CHILD &&
                (step.test_type == TEST_NAME || step.test_type == TEST_ANY_PRINCIPAL)
              target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
              tt = step.test_type
              local = step.local
              fname = step.fast_name
              fval = step.fast_val
              cnt = 0
              c = start._first_child
              while c
                if c._node_type == ELEMENT_NODE
                  m = (tt == TEST_ANY_PRINCIPAL) ||
                    ((c._name.equal?(local) || c._name == local) && _match_elem_ns?(c, target_uri))
                  if m
                    p = if fk == FAST_NONE
                      true
                    elsif fk == FAST_ATTR_EQ
                      _attr_unprefixed_eq?(c, fname, fval)
                    elsif fk == FAST_ATTR_NEQ
                      _attr_unprefixed_neq?(c, fname, fval)
                    else
                      _attr_unprefixed_exists?(c, fname)
                    end
                    cnt += 1 if p
                  end
                end
                c = c._next_sibling
              end
              return cnt.to_f
            end
          end
        end

        v = eval_expr(arg_expr, ctx_node, pos, size)
        raise XML::XPath::SyntaxError, "count() requires a node-set" unless v.is_a?(Array)
        v.length.to_f
      end

      def _count_descendant_elements(base, step)
        target_uri = step.prefix ? resolve_prefix_uri(step.prefix) : nil
        target_ns  = @resolved_ns_obj
        tt    = step.test_type
        local = step.local
        fk    = step.fast_kind

        if tt == TEST_NAME && fk == FAST_ATTR_EQ && target_uri
          return _count_desc_name_ns_attr_eq(
            base, local, step.local_len, step.local_b0, target_uri, target_ns,
            step.fast_name, step.fast_name_len, step.fast_name_b0, step.fast_val
          )
        end

        fname = step.fast_name
        fval  = step.fast_val
        cnt   = 0
        depth = 0

        cur = base._first_child
        while cur
          if cur._node_type == ELEMENT_NODE
            m = if tt == TEST_NAME
              (cur._name.equal?(local) || cur._name == local) && _match_elem_ns?(cur, target_uri)
            elsif tt == TEST_ANY_PRINCIPAL
              true
            elsif tt == TEST_PREFIX_WILDCARD
              (ns = cur._namespace) ? (ns.href == target_uri) : false
            else
              cur._name.equal?(local) || cur._name == local
            end

            if m
              p = if fk == FAST_NONE
                true
              elsif fk == FAST_ATTR_EQ
                _attr_unprefixed_eq?(cur, fname, fval)
              elsif fk == FAST_ATTR_NEQ
                _attr_unprefixed_neq?(cur, fname, fval)
              else
                _attr_unprefixed_exists?(cur, fname)
              end
              cnt += 1 if p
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
              return cnt if depth == 0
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
        cnt
      end

      def _count_desc_name_ns_attr_eq(base, local, llen, lb0, target_uri, target_ns, fname, flen, fb0, fval)
        cnt = 0
        depth = 0
        cur = base._first_child
        while cur
          if cur._node_type == ELEMENT_NODE
            nm = cur._name
            if (nm.equal?(local) || (nm.bytesize == llen && nm.getbyte(0) == lb0 && nm == local))
              ns = cur._namespace
              if ns && (ns.equal?(target_ns) || ns.href == target_uri)
                attrs = cur._attrs
                if attrs
                  i = 0
                  alen = attrs.length
                  while i < alen
                    an = attrs[i]
                    if (an.equal?(fname) || (an.bytesize == flen && an.getbyte(0) == fb0 && an == fname)) && attrs[i + 2].nil?
                      cnt += 1 if attrs[i + 1] == fval
                      break
                    end
                    i += 4
                  end
                end
              end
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
              return cnt if depth == 0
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
        cnt
      end

      def eval_custom_function(prefix, local, args, ctx_node, pos, size)
        # Validate namespace prefix if present
        resolve_prefix_uri(prefix) if prefix

        handler = @handler
        if handler && handler.respond_to?(local)
          if prefix.nil?
            warn(
              "A custom XPath or CSS handler function named '#{local}' is being invoked without a namespace. " \
              "Please update your query to reference this function as 'nokogiri:#{local}'. " \
              "Invoking custom handler functions without a namespace is deprecated and will become an error in Nokogiri v1.17.0.",
              uplevel: 1,
              category: :deprecated,
            )
          end

          argc = args.length
          ruby_args = Array.new(argc)
          i = 0
          while i < argc
            v = eval_expr(args[i], ctx_node, pos, size)
            ruby_args[i] = if v.is_a?(Array)
              XML::NodeSet._from_array(@doc, v)
            else
              v
            end
            i += 1
          end

          ret = handler.public_send(local, *ruby_args)
          return _marshal_ruby_return(ret)
        end

        qname = prefix ? "#{prefix}:#{local}" : local
        raise XML::XPath::SyntaxError, "ERROR: Unregistered function: #{qname}"
      end

      def _marshal_ruby_return(ret)
        if ret.is_a?(Float)
          ret
        elsif ret.is_a?(Integer)
          ret.to_f
        elsif ret.is_a?(String)
          ret
        elsif ret.equal?(true) || ret.equal?(false)
          ret
        elsif ret.nil?
          []
        elsif ret.is_a?(XML::NodeSet)
          ret.to_a
        elsif ret.is_a?(Array)
          XML::NodeSet.new(@doc, ret).to_a
        else
          raise RuntimeError, "Invalid return type"
        end
      end

      # --- Type Conversions & Helper Functions ---

      def node_string_value(node)
        if node.is_a?(XML::Node)
          node.content
        elsif node.is_a?(XML::Namespace)
          node.href || EMPTY_STR
        else
          EMPTY_STR
        end
      end

      def to_boolean(v)
        if v.equal?(true)
          true
        elsif v.equal?(false)
          false
        elsif v.is_a?(Array)
          !v.empty?
        elsif v.is_a?(String)
          !v.empty?
        elsif v.is_a?(Float) || v.is_a?(Integer)
          v != 0.0 && !(v.is_a?(Float) && v.nan?)
        else
          !v.nil?
        end
      end

      def to_string(v)
        if v.is_a?(String)
          v
        elsif v.is_a?(Array)
          v.empty? ? EMPTY_STR : node_string_value(v[0])
        elsif v.equal?(true)
          "true"
        elsif v.equal?(false)
          "false"
        elsif v.is_a?(Float)
          _float_to_xpath_string(v)
        elsif v.is_a?(Integer)
          v.to_s.force_encoding(Encoding::UTF_8)
        else
          EMPTY_STR
        end
      end

      def to_number(v)
        if v.is_a?(Float)
          v
        elsif v.is_a?(Integer)
          v.to_f
        elsif v.equal?(true)
          1.0
        elsif v.equal?(false)
          0.0
        elsif v.is_a?(String)
          string_to_number(v)
        elsif v.is_a?(Array)
          v.empty? ? Float::NAN : string_to_number(node_string_value(v[0]))
        else
          Float::NAN
        end
      end

      # Exact XPath 1.0 string-to-number conversion (no leading '+', no scientific notation)
      def string_to_number(str)
        len = str.bytesize
        return Float::NAN if len == 0

        pos = 0
        while pos < len
          b = str.getbyte(pos)
          break unless b == 32 || b == 9 || b == 10 || b == 13
          pos += 1
        end
        return Float::NAN if pos >= len

        end_pos = len
        while end_pos > pos
          b = str.getbyte(end_pos - 1)
          break unless b == 32 || b == 9 || b == 10 || b == 13
          end_pos -= 1
        end

        p = pos
        if str.getbyte(p) == 45 # '-'
          p += 1
          return Float::NAN if p >= end_pos
        end

        has_digits = false
        seen_dot = false
        i = p
        while i < end_pos
          b = str.getbyte(i)
          if b >= 48 && b <= 57
            has_digits = true
          elsif b == 46 && !seen_dot
            seen_dot = true
          else
            return Float::NAN
          end
          i += 1
        end
        return Float::NAN unless has_digits

        slice = (pos == 0 && end_pos == len) ? str : str.byteslice(pos, end_pos - pos)
        slice.to_f
      end

      def _float_to_xpath_string(f)
        return "NaN" if f.nan?
        if f.infinite?
          return f > 0 ? "Infinity" : "-Infinity"
        end
        return "0" if f == 0.0

        absolute = f.abs
        if absolute > 1_000_000_000.0 || absolute < 0.00001
          formatted = format("%.14e", f)
        else
          integer_place = Math.log10(absolute).to_i
          fraction_place = integer_place > 0 ? 15 - integer_place - 1 : 15 - integer_place
          formatted = format("%.*f", fraction_place, f)
        end

        exponent_at = formatted.byteindex("e")
        end_pos = exponent_at || formatted.bytesize
        while end_pos > 0 && formatted.getbyte(end_pos - 1) == 48
          end_pos -= 1
        end
        end_pos -= 1 if end_pos > 0 && formatted.getbyte(end_pos - 1) == 46
        if end_pos < (exponent_at || formatted.bytesize)
          formatted = formatted.byteslice(0, end_pos) + (exponent_at ? formatted.byteslice(exponent_at..) : EMPTY_STR)
        end
        formatted.force_encoding(Encoding::UTF_8)
      end

      def _xpath_round(n)
        return n if n.nan? || n.infinite? || n == 0.0
        if n < 0.0 && n >= -0.5
          -0.0
        else
          (n + 0.5).floor.to_f
        end
      end

      def _normalize_space(s)
        len = s.bytesize
        return EMPTY_STR if len == 0

        buf = String.new("", capacity: len, encoding: Encoding::UTF_8)
        i = 0
        # Skip leading XML whitespace
        while i < len
          b = s.getbyte(i)
          break unless b == 32 || b == 9 || b == 10 || b == 13
          i += 1
        end
        return EMPTY_STR if i >= len

        in_ws = false
        seg_start = i
        while i < len
          b = s.getbyte(i)
          if b == 32 || b == 9 || b == 10 || b == 13
            unless in_ws
              buf << s.byteslice(seg_start, i - seg_start) if i > seg_start
              in_ws = true
            end
          else
            if in_ws
              buf << 32
              seg_start = i
              in_ws = false
            end
          end
          i += 1
        end
        buf << s.byteslice(seg_start, len - seg_start) unless in_ws
        buf
      end

      def _xpath_substring(s, start, len)
        return EMPTY_STR if start.nan?
        return EMPTY_STR if len && len.nan?
        return EMPTY_STR if start.infinite? && start > 0

        if len
          end_pos = start + len
          return EMPTY_STR if end_pos.nan?
        else
          end_pos = Float::INFINITY
        end

        return EMPTY_STR if end_pos == -Float::INFINITY

        slen = s.length
        first_idx = start < 1.0 ? 0 : (start.to_i - 1)
        return EMPTY_STR if first_idx >= slen

        if end_pos == Float::INFINITY
          s[first_idx..] || EMPTY_STR
        else
          last_excl = end_pos.to_i - 1
          return EMPTY_STR if last_excl <= first_idx
          last_excl = slen if last_excl > slen
          s[first_idx, last_excl - first_idx] || EMPTY_STR
        end
      end

      def _xpath_translate(s, from, to)
        return s if from.empty? || s.empty?

        map = {}
        from_chars = from.chars
        to_chars = to.chars
        i = 0
        flen = from_chars.length
        tlen = to_chars.length
        while i < flen
          ch = from_chars[i]
          unless map.key?(ch)
            map[ch] = (i < tlen) ? to_chars[i] : EMPTY_STR
          end
          i += 1
        end

        buf = String.new("", capacity: s.bytesize, encoding: Encoding::UTF_8)
        s.each_char do |ch|
          repl = map[ch]
          buf << (repl.nil? ? ch : repl)
        end
        buf
      end

      def _xpath_lang(ctx_node, target)
        cur = ctx_node
        cur = cur._parent if cur.is_a?(XML::Node) && cur._node_type != ELEMENT_NODE
        lang_val = nil
        while cur && cur._node_type == ELEMENT_NODE
          lang_val = cur._get_attr_with_ns_raw("lang", XML_NS_URI)
          break if lang_val
          cur = cur._parent
        end
        return false unless lang_val

        tl = target.downcase
        ll = lang_val.downcase
        ll == tl || (ll.start_with?(tl) && ll.getbyte(tl.bytesize) == 45) # '-'
      end

      def _xpath_id(arg)
        tokens = if arg.is_a?(Array)
          toks = []
          arg.each do |n|
            toks.concat(node_string_value(n).split)
          end
          toks
        else
          to_string(arg).split
        end
        return [] if tokens.empty? || @doc.nil?

        want = {}
        tokens.each { |t| want[t] = true }

        # Per XML / XPath 1.0 + HTML specs:
        # - xml:id is always an ID attribute
        # - HTML documents treat unprefixed 'id' as an ID attribute
        # - XML documents with a DTD declaring an attribute of type ID (attribute_type == 1) match those
        check_html_id = @is_html4 || (@doc.respond_to?(:xpath_doctype) && @doc.xpath_doctype != Nokogiri::CSS::XPathVisitor::DoctypeConfig::XML)
        dtd = @doc.internal_subset

        out = []
        cur = @doc._first_child
        while cur
          if cur._node_type == ELEMENT_NODE
            id_val = cur._get_attr_with_ns_raw("id", XML_NS_URI)
            if id_val.nil? && (check_html_id || (dtd && !dtd.attributes.empty?))
              id_val = _get_attr_value_fast(cur, nil, "id")
            end
            out << cur if id_val && want.key?(id_val)
            if (child = cur._first_child)
              cur = child
              next
            end
          end
          while true
            if (sib = cur._next_sibling)
              cur = sib
              break
            end
            cur = cur._parent
            if cur.nil? || cur.equal?(@doc)
              cur = nil
              break
            end
          end
        end
        out
      end

      def _first_arg_or_ctx(args, argc, ctx_node, pos, size)
        if argc == 0
          ctx_node
        else
          v = eval_expr(args[0], ctx_node, pos, size)
          raise XML::XPath::SyntaxError, "Expected node-set argument" unless v.is_a?(Array)
          v.empty? ? nil : v[0]
        end
      end

      def _node_local_name(n)
        if n.is_a?(XML::Namespace)
          n.prefix || EMPTY_STR
        elsif n.is_a?(XML::Node)
          nt = n._node_type
          if nt == ELEMENT_NODE || nt == ATTRIBUTE_NODE || nt == PI_NODE
            n._name || EMPTY_STR
          else
            EMPTY_STR
          end
        else
          EMPTY_STR
        end
      end

      def _node_namespace_uri(n)
        if n.is_a?(XML::Node)
          nt = n._node_type
          if nt == ELEMENT_NODE || nt == ATTRIBUTE_NODE
            ns = n._namespace
            ns ? (ns.href || EMPTY_STR) : EMPTY_STR
          else
            EMPTY_STR
          end
        else
          EMPTY_STR
        end
      end

      def _node_qname(n)
        if n.is_a?(XML::Namespace)
          n.prefix || EMPTY_STR
        elsif n.is_a?(XML::Node)
          nt = n._node_type
          if nt == ELEMENT_NODE || nt == ATTRIBUTE_NODE
            ns = n._namespace
            if ns && ns.prefix
              "#{ns.prefix}:#{n._name}"
            else
              n._name || EMPTY_STR
            end
          elsif nt == PI_NODE
            n._name || EMPTY_STR
          else
            EMPTY_STR
          end
        else
          EMPTY_STR
        end
      end

      def _check_arity!(argc, min, max, name)
        if argc < min || argc > max
          raise XML::XPath::SyntaxError, "Invalid number of arguments for #{name}() (given #{argc}, expected #{min}..#{max})"
        end
      end
    end
  end
end
