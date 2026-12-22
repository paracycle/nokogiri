# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      # XSLT 1.0 extended XPath evaluator reusing Pure::XPathEvaluator's ZJIT-optimized
      # axes, predicates, antichain fast paths, and 27 core XPath functions.
      class XPathEvaluator < Pure::XPathEvaluator
        attr_reader :processor

        def initialize(doc, ns_map, processor)
          super(doc, ns_map, true, nil, nil)
          @processor = processor
          @id_index_cache = nil
        end

        def with_ns_map(new_map)
          saved = @ns_map
          @ns_map = new_map
          yield
        ensure
          @ns_map = saved
        end

        def eval_to_string_in_xslt(expr, ctx_node, pos, size, ns_map)
          saved = @ns_map
          @ns_map = ns_map
          res = eval_to_string(expr, ctx_node, pos, size)
          @ns_map = saved
          res
        rescue XML::XPath::SyntaxError => e
          @ns_map = saved
          raise RuntimeError, e.message
        rescue Exception
          @ns_map = saved
          raise
        end

        def eval_in_xslt(expr, ctx_node, pos, size, ns_map)
          saved = @ns_map
          @ns_map = ns_map
          res = eval_expr(expr, ctx_node, pos, size)
          @ns_map = saved
          res
        rescue XML::XPath::SyntaxError => e
          @ns_map = saved
          raise RuntimeError, e.message
        rescue Exception
          @ns_map = saved
          raise
        end

        def eval_location_path(steps, absolute, ctx_node)
          if absolute && ctx_node && (ctx_node.is_a?(XML::Node) || ctx_node.is_a?(XML::Namespace))
            cdoc = ctx_node.document
            if cdoc && !cdoc.equal?(@doc)
              saved_doc = @doc
              saved_root = @root
              @doc = cdoc
              @root = cdoc.root
              res = nil
              begin
                res = super
              ensure
                @doc = saved_doc
                @root = saved_root
              end
              return res
            end
          end
          super
        end

        def eval_filter_path(expr, ctx_node, pos, size)
          base = eval_expr(expr.a, ctx_node, pos, size)
          if base.is_a?(ResultTreeFragment)
            raise RuntimeError, "Cannot apply path step or predicate to a result tree fragment"
          end
          unless base.is_a?(Array)
            raise RuntimeError, "Invalid type: expected node-set"
          end

          preds = expr.b
          steps = expr.c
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

        def eval_var(prefix, local)
          uri = prefix ? resolve_prefix_uri(prefix) : nil
          exp = XSLT.expanded_name(uri, local)
          @processor.lookup_variable(exp, prefix ? "#{prefix}:#{local}" : local)
        end

        # Deterministic cross-document union matching libxml2 xmlXPathNodeSetMerge
        # (preserves document order within each document; orders left-hand documents
        # before right-hand documents rather than nondeterministic object_id order).
        def _merge_union(a, b)
          return b if a.empty?
          return a if b.empty?

          da0 = a[0].respond_to?(:document) ? a[0].document : nil
          db0 = b[0].respond_to?(:document) ? b[0].document : nil
          if da0 && db0 && da0.equal?(db0) &&
             (a.length == 1 || (a[-1].respond_to?(:document) && a[-1].document.equal?(da0))) &&
             (b.length == 1 || (b[-1].respond_to?(:document) && b[-1].document.equal?(db0)))
            return super
          end

          by_doc_a = {}.compare_by_identity
          doc_order = []
          a.each do |n|
            d = n.respond_to?(:document) ? n.document : nil
            list = by_doc_a[d]
            if list
              list << n
            else
              by_doc_a[d] = [n]
              doc_order << d
            end
          end

          by_doc_b = {}.compare_by_identity
          b.each do |n|
            d = n.respond_to?(:document) ? n.document : nil
            list = by_doc_b[d]
            if list
              list << n
            else
              by_doc_b[d] = [n]
              doc_order << d unless by_doc_a.key?(d)
            end
          end

          out = []
          doc_order.each do |d|
            la = by_doc_a[d]
            lb = by_doc_b[d]
            if la && lb
              out.concat(super(la, lb))
            elsif la
              out.concat(la)
            else
              out.concat(lb)
            end
          end
          out
        end

        def eval_custom_function(prefix, local, args, ctx_node, pos, size)
          Functions.dispatch(self, @processor, prefix, local, args, ctx_node, pos, size)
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
            elsif val.is_a?(ResultTreeFragment)
              true
            else
              false
            end
            out << node if keep
            i += 1
          end
          out
        end

        def _xpath_id(arg)
          tokens = if arg.is_a?(Array)
            toks = []
            arg.each { |n| toks.concat(node_string_value(n).split) }
            toks
          else
            to_string(arg).split
          end
          return [] if tokens.empty? || @doc.nil?

          idx = id_index_for(@doc)
          return [] if idx.empty?

          if tokens.length == 1
            n = idx[tokens[0]]
            return n ? [n] : []
          end

          out = []
          seen = {}.compare_by_identity
          tokens.each do |tok|
            n = idx[tok]
            if n && !seen[n]
              seen[n] = true
              out << n
            end
          end
          sort_doc_order!(out) if out.length > 1
          out
        end

        def id_index_for(doc)
          cache = (@id_index_cache ||= {}.compare_by_identity)
          existing = cache[doc]
          return existing if existing

          # Collect DTD ID attribute names (type == 2 == XML_ATTRIBUTE_ID) from internal + external DTD
          id_attr_names = nil
          dtd = doc.internal_subset
          if dtd
            dtd.attributes.each do |attr_name, decl|
              if decl.respond_to?(:attribute_type) && decl.attribute_type == 2
                (id_attr_names ||= {})[attr_name] = true
              end
            end
            if (sys_id = dtd.system_id) && !sys_id.empty? && doc.url && !doc.url.empty?
              ext_path = resolve_dtd_path(sys_id, doc.url)
              scan_dtd_id_attrs(ext_path, (id_attr_names ||= {}), {}) if ext_path
            end
          end

          check_html_id = (doc._node_type == XML::Node::HTML_DOCUMENT_NODE)
          if check_html_id
            (id_attr_names ||= {})["id"] = true
          end

          # Split ID attr names into unprefixed vs prefixed ("prefix:local")
          unprefixed_ids = nil
          prefixed_ids = nil
          if id_attr_names
            id_attr_names.each_key do |an|
              if (col = an.byteindex(":"))
                (prefixed_ids ||= {})[an.byteslice(col + 1, an.bytesize - col - 1)] = an.byteslice(0, col)
              else
                (unprefixed_ids ||= {})[an] = true
              end
            end
          end

          index = {}
          cur = doc._first_child
          while cur
            if cur._node_type == ELEMENT_NODE
              if (attrs = cur._attrs)
                i = 0
                alen = attrs.length
                while i < alen
                  aname = attrs[i]
                  aval  = attrs[i + 1]
                  ans   = attrs[i + 2]
                  matched = false
                  if ans
                    if aname == "id" && ans.href == XML_NS_URI
                      matched = true
                    elsif prefixed_ids && prefixed_ids[aname] == ans.prefix
                      matched = true
                    end
                  elsif unprefixed_ids && unprefixed_ids[aname]
                    matched = true
                  end
                  if matched && aval && !aval.empty? && !index.key?(aval)
                    index[aval] = cur
                  end
                  i += 4
                end
              end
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
              if cur.nil? || cur.equal?(doc)
                cur = nil
                break
              end
            end
          end

          cache[doc] = index
        end

        def resolve_dtd_path(sys_id, base_url)
          return nil if sys_id =~ %r{\Ahttps?://}i
          if sys_id.start_with?("file://")
            sys_id.sub(%r{\Afile://}, "")
          elsif sys_id.start_with?("/")
            sys_id
          else
            File.expand_path(sys_id, File.dirname(base_url.sub(%r{\Afile://}, "")))
          end
        end

        def scan_dtd_id_attrs(path, out_names, visited)
          return if visited[path] || !File.file?(path)
          visited[path] = true
          content = File.binread(path)
          content.scan(/(?:<!ATTLIST\s+[\w:.-]+\s+|[\s'"])([A-Za-z_][\w:.-]*)\s+ID\s+#(?:IMPLIED|REQUIRED|FIXED)\b/) do |m|
            out_names[m[0]] = true
          end
          content.scan(/<!ENTITY\s+%\s+[\w.-]+\s+(?:PUBLIC\s+"[^"]*"\s+|SYSTEM\s+)"([^"]+)"/) do |m|
            sub = resolve_dtd_path(m[0], path)
            scan_dtd_id_attrs(sub, out_names, visited) if sub
          end
        end

        def eval_count_fast(arg_expr, ctx_node, pos, size)
          if arg_expr.op != OP_PATH
            v = eval_expr(arg_expr, ctx_node, pos, size)
            return 1.0 if v.is_a?(ResultTreeFragment)
            raise XML::XPath::SyntaxError, "count() requires a node-set" unless v.is_a?(Array)
            return v.length.to_f
          end
          super
        end

        def to_string(v)
          if v.is_a?(ResultTreeFragment)
            v.string_value
          elsif v.is_a?(Float)
            if v.nan?
              "NaN"
            elsif v.infinite?
              v > 0 ? "Infinity" : "-Infinity"
            elsif v == 0.0
              "0"
            elsif v > -2_147_483_648.0 && v < 2_147_483_647.0 && v == v.to_i
              v.to_i.to_s
            else
              super
            end
          else
            super
          end
        end

        def to_boolean(v)
          if v.is_a?(ResultTreeFragment)
            true
          else
            super
          end
        end

        def to_number(v)
          if v.is_a?(ResultTreeFragment)
            string_to_number(v.string_value)
          else
            super
          end
        end

        def _compare_eq(a, b, negate)
          a = a.string_value if a.is_a?(ResultTreeFragment)
          b = b.string_value if b.is_a?(ResultTreeFragment)
          super(a, b, negate)
        end

        def current_ns_map
          @ns_map
        end

        def xslt_id_lookup(val, ctx_node)
          cdoc = ctx_node.document
          if cdoc && !cdoc.equal?(@doc)
            saved_doc = @doc
            saved_root = @root
            @doc = cdoc
            @root = cdoc.root
            res = nil
            begin
              res = _xpath_id(val)
            ensure
              @doc = saved_doc
              @root = saved_root
            end
            return res
          end
          _xpath_id(val)
        end

        def xslt_key_lookup(key_name, key_val, ctx_node)
          uri, loc = XSLT.resolve_qname(key_name, @ns_map)
          exp = XSLT.expanded_name(uri, loc)
          @processor.lookup_key(exp, key_val, ctx_node.document || @doc)
        end

        def xslt_check_arity!(argc, min, max, name)
          if argc < min || argc > max
            raise RuntimeError, "Invalid number of arguments for #{name}() (given #{argc}, expected #{min}..#{max})"
          end
        end

        def xslt_marshal_ruby_return(ret, doc)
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
            XML::NodeSet.new(doc, ret).to_a
          else
            raise RuntimeError, "Invalid return type"
          end
        end
      end
    end
  end
end
