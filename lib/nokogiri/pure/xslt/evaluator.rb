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
          if absolute && ctx_node && ctx_node.is_a?(XML::Node)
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

        def eval_custom_function(prefix, local, args, ctx_node, pos, size)
          Functions.dispatch(self, @processor, prefix, local, args, ctx_node, pos, size)
        end

        def to_string(v)
          if v.is_a?(ResultTreeFragment)
            v.string_value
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
