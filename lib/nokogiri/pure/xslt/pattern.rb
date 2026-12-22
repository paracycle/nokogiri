# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      # W3C XSLT 1.0 Section 5.2 Pattern parser, matcher, and Section 5.5 default priority rules.
      module Pattern
        AXIS_CHILD = 0
        AXIS_ATTR  = 1

        TEST_NODE            = 0 # node()
        TEST_WILDCARD        = 1 # *
        TEST_PREFIX_WILDCARD = 2 # prefix:*
        TEST_NAME            = 3 # local or prefix:local
        TEST_TEXT            = 4 # text()
        TEST_COMMENT         = 5 # comment()
        TEST_PI              = 6 # processing-instruction()
        TEST_PI_TARGET       = 7 # processing-instruction('target')

        SEP_NONE   = 0
        SEP_SLASH  = 1
        SEP_DSLASH = 2

        ELEMENT_NODE       = XML::Node::ELEMENT_NODE
        ATTRIBUTE_NODE     = XML::Node::ATTRIBUTE_NODE
        TEXT_NODE          = XML::Node::TEXT_NODE
        CDATA_SECTION_NODE = XML::Node::CDATA_SECTION_NODE
        PI_NODE            = XML::Node::PI_NODE
        COMMENT_NODE       = XML::Node::COMMENT_NODE
        DOCUMENT_NODE      = XML::Node::DOCUMENT_NODE
        HTML_DOCUMENT_NODE = XML::Node::HTML_DOCUMENT_NODE

        # Shape-stable single step within a LocationPathPattern
        class Step
          attr_reader :sep, :axis, :test_type, :ns_uri, :local, :preds, :has_positional_pred

          def initialize(sep, axis, test_type, ns_uri, local, preds)
            @sep       = sep
            @axis      = axis
            @test_type = test_type
            @ns_uri    = ns_uri
            @local     = local
            @preds     = preds
            pos = false
            if preds && !preds.empty?
              i = 0
              len = preds.length
              while i < len
                if XPathParser.expr_may_be_positional?(preds[i])
                  pos = true
                  break
                end
                i += 1
              end
            end
            @has_positional_pred = pos
          end
        end

        # Single LocationPathPattern alternative (one branch of top-level '|')
        class Alternative
          attr_reader :source, :is_root, :leading, :id_key, :steps, :default_priority, :ns_map
          attr_reader :bucket_kind, :bucket_local

          def initialize(source, is_root, leading, id_key, steps, ns_map)
            @source  = source
            @is_root = is_root
            @leading = leading # SEP_NONE, SEP_SLASH, SEP_DSLASH
            @id_key  = id_key  # nil, [:id, arg], or [:key, name, val]
            @steps   = steps
            @ns_map  = ns_map
            @default_priority = _compute_default_priority
            @bucket_kind, @bucket_local = _compute_bucket
          end

          def matches?(node, evaluator)
            return false unless node.is_a?(XML::Node)

            nt = node._node_type
            if @is_root
              return nt == DOCUMENT_NODE || nt == HTML_DOCUMENT_NODE
            end

            steps = @steps
            if steps.empty?
              # Bare id('...') or key('...', '...')
              return _matches_id_key?(node, evaluator)
            end

            _match_step_at(steps.length - 1, node, evaluator)
          end

          private

          def _compute_default_priority
            return 0.5 if @is_root
            return 0.5 if @id_key
            return 0.5 if @leading != SEP_NONE || @steps.length != 1

            st = @steps[0]
            return 0.5 if st.preds && !st.preds.empty?

            if st.test_type == TEST_NAME || st.test_type == TEST_PI_TARGET
              0.0
            elsif st.test_type == TEST_PREFIX_WILDCARD
              -0.25
            else # TEST_WILDCARD, TEST_NODE, TEST_TEXT, TEST_COMMENT, TEST_PI
              -0.5
            end
          end

          def _compute_bucket
            return [:document, nil] if @is_root
            if @steps.empty?
              return @id_key && @id_key[0] == :id ? [:element_wildcard, nil] : [:any, nil]
            end

            last = @steps[-1]
            return [:attribute, nil] if last.axis == AXIS_ATTR

            if last.test_type == TEST_NAME
              [:element_name, last.local]
            elsif last.test_type == TEST_WILDCARD || last.test_type == TEST_PREFIX_WILDCARD
              [:element_wildcard, nil]
            elsif last.test_type == TEST_TEXT
              [:text, nil]
            elsif last.test_type == TEST_COMMENT
              [:comment, nil]
            elsif last.test_type == TEST_PI || last.test_type == TEST_PI_TARGET
              [:pi, nil]
            else # TEST_NODE
              [:any_child, nil]
            end
          end

          def _match_step_at(idx, node, evaluator)
            step = @steps[idx]
            return false unless _step_matches_node?(step, node, evaluator)

            if idx == 0
              if @id_key
                sep = step.sep
                parent = node._parent
                return false unless parent
                if sep == SEP_SLASH
                  return _matches_id_key?(parent, evaluator)
                else # SEP_DSLASH
                  anc = parent
                  while anc
                    return true if _matches_id_key?(anc, evaluator)
                    anc = anc._parent
                  end
                  return false
                end
              elsif @leading == SEP_NONE
                return true
              elsif @leading == SEP_SLASH
                parent = node._parent
                return false unless parent
                pt = parent._node_type
                return pt == DOCUMENT_NODE || pt == HTML_DOCUMENT_NODE
              else # SEP_DSLASH
                # Every non-root node in a document tree has a document root ancestor
                return !node._parent.nil?
              end
            end

            sep = step.sep
            parent = node._parent
            return false unless parent

            if sep == SEP_SLASH
              _match_step_at(idx - 1, parent, evaluator)
            else # SEP_DSLASH
              anc = parent
              while anc
                return true if _match_step_at(idx - 1, anc, evaluator)
                anc = anc._parent
              end
              false
            end
          end

          def _matches_id_key?(node, evaluator)
            kind = @id_key[0]
            if kind == :id
              nodes = evaluator.with_ns_map(@ns_map) { evaluator.xslt_id_lookup(@id_key[1], node) }
            else
              nodes = evaluator.with_ns_map(@ns_map) { evaluator.xslt_key_lookup(@id_key[1], @id_key[2], node) }
            end
            i = 0
            len = nodes.length
            while i < len
              return true if nodes[i].equal?(node)
              i += 1
            end
            false
          end

          def _step_matches_node?(step, node, evaluator)
            return false unless _node_test_matches?(step, node)

            preds = step.preds
            return true if preds.nil? || preds.empty?

            evaluator.with_ns_map(@ns_map) do
              if step.has_positional_pred
                _eval_positional_preds(step, node, preds, evaluator)
              else
                i = 0
                plen = preds.length
                while i < plen
                  return false unless evaluator.to_boolean(evaluator.eval_expr(preds[i], node, 1, 1))
                  i += 1
                end
                true
              end
            end
          end

          def _eval_positional_preds(step, node, preds, evaluator)
            parent = node._parent
            return false unless parent

            # Collect all sibling/attribute candidates under parent matching this step's axis & node test
            list = []
            if step.axis == AXIS_ATTR
              if parent._node_type == ELEMENT_NODE && (attrs = parent._attrs)
                i = 0
                len = attrs.length
                while i < len
                  aobj = attrs[i + 3] || parent._materialize_attr_fast(attrs, i)
                  list << aobj if _node_test_matches?(step, aobj)
                  i += 4
                end
              end
            else
              c = parent._first_child
              while c
                list << c if _node_test_matches?(step, c)
                c = c._next_sibling
              end
            end

            pi = 0
            plen = preds.length
            while pi < plen
              pred = preds[pi]
              next_list = []
              size = list.length
              li = 0
              while li < size
                cand = list[li]
                val = evaluator.eval_expr(pred, cand, li + 1, size)
                keep = if val.is_a?(Float) || val.is_a?(Integer)
                  val == (li + 1).to_f
                else
                  evaluator.to_boolean(val)
                end
                next_list << cand if keep
                li += 1
              end
              list = next_list
              return false if list.empty?
              pi += 1
            end

            i = 0
            len = list.length
            while i < len
              return true if list[i].equal?(node)
              i += 1
            end
            false
          end

          def _node_test_matches?(step, node)
            nt = node._node_type
            if step.axis == AXIS_ATTR
              return false unless nt == ATTRIBUTE_NODE
              return true if step.test_type == TEST_NODE
              return _principal_name_matches?(step, node)
            end

            # child axis NEVER matches document root, attributes, or DTD/decl nodes
            return false if nt == DOCUMENT_NODE || nt == HTML_DOCUMENT_NODE || nt == ATTRIBUTE_NODE ||
                            nt == XML::Node::DTD_NODE || nt == XML::Node::DOCUMENT_TYPE_NODE ||
                            nt == XML::Node::ELEMENT_DECL || nt == XML::Node::ATTRIBUTE_DECL ||
                            nt == XML::Node::ENTITY_DECL || nt == XML::Node::NOTATION_NODE

            test_type = step.test_type
            if test_type == TEST_NODE
              true
            elsif test_type == TEST_TEXT
              nt == TEXT_NODE || nt == CDATA_SECTION_NODE
            elsif test_type == TEST_COMMENT
              nt == COMMENT_NODE
            elsif test_type == TEST_PI
              nt == PI_NODE
            elsif test_type == TEST_PI_TARGET
              nt == PI_NODE && (node._name.equal?(step.local) || node._name == step.local)
            else # TEST_NAME, TEST_WILDCARD, TEST_PREFIX_WILDCARD -> Element only
              return false unless nt == ELEMENT_NODE
              _principal_name_matches?(step, node)
            end
          end

          def _principal_name_matches?(step, node)
            test_type = step.test_type
            if test_type == TEST_WILDCARD
              true
            elsif test_type == TEST_PREFIX_WILDCARD
              ns = node._namespace
              ns ? (ns.href.equal?(step.ns_uri) || ns.href == step.ns_uri) : false
            elsif test_type == TEST_NAME
              return false unless node._name.equal?(step.local) || node._name == step.local
              target = step.ns_uri
              ns = node._namespace
              if target
                ns ? (ns.href.equal?(target) || ns.href == target) : false
              else
                ns.nil? || ns.href.nil? || ns.href.empty?
              end
            else
              false
            end
          end
        end

        # Full pattern (array of Alternative branches from '|')
        class CompiledPattern
          attr_reader :source, :alternatives

          def initialize(source, alternatives)
            @source       = source
            @alternatives = alternatives
          end

          def matches?(node, evaluator)
            alts = @alternatives
            i = 0
            len = alts.length
            while i < len
              return true if alts[i].matches?(node, evaluator)
              i += 1
            end
            false
          end
        end

        class << self
          def parse(source, ns_map)
            src = source.strip
            raise RuntimeError, "Empty XSLT pattern" if src.empty?

            parts = split_top_level_union(src)
            alts = parts.map { |part| parse_alternative(part, ns_map) }
            CompiledPattern.new(source, alts)
          end

          private

          def split_top_level_union(str)
            parts = []
            len = str.bytesize
            start = 0
            i = 0
            bracket_depth = 0
            paren_depth = 0
            in_quote = 0

            while i < len
              b = str.getbyte(i)
              if in_quote != 0
                in_quote = 0 if b == in_quote
              elsif b == 34 || b == 39 # '"' or "'"
                in_quote = b
              elsif b == 91 # '['
                bracket_depth += 1
              elsif b == 93 # ']'
                bracket_depth -= 1
                raise RuntimeError, "Unmatched ']' in pattern '#{str}'" if bracket_depth < 0
              elsif b == 40 # '('
                paren_depth += 1
              elsif b == 41 # ')'
                paren_depth -= 1
                raise RuntimeError, "Unmatched ')' in pattern '#{str}'" if paren_depth < 0
              elsif b == 124 && bracket_depth == 0 && paren_depth == 0 # '|'
                seg = str.byteslice(start, i - start).strip
                raise RuntimeError, "Empty pattern alternative in '#{str}'" if seg.empty?
                parts << seg
                start = i + 1
              end
              i += 1
            end

            raise RuntimeError, "Unterminated quote or bracket in pattern '#{str}'" if in_quote != 0 || bracket_depth != 0 || paren_depth != 0

            tail = str.byteslice(start, len - start).strip
            raise RuntimeError, "Empty pattern alternative in '#{str}'" if tail.empty?
            parts << tail
            parts
          end

          def parse_alternative(src, ns_map)
            len = src.bytesize
            pos = skip_ws(src, 0, len)

            # Bare "/"
            if src == "/"
              return Alternative.new(src, true, SEP_SLASH, nil, [], ns_map)
            end

            leading = SEP_NONE
            id_key = nil

            if pos < len && src.getbyte(pos) == 47 # '/'
              if pos + 1 < len && src.getbyte(pos + 1) == 47
                leading = SEP_DSLASH
                pos += 2
              else
                leading = SEP_SLASH
                pos += 1
              end
              pos = skip_ws(src, pos, len)
              raise RuntimeError, "Invalid pattern '#{src}': expected step after '/'" if pos >= len
            elsif src.byteslice(pos, len - pos) =~ /\A(id|key)\s*\(/
              id_key, pos = parse_id_key(src, pos, len)
              pos = skip_ws(src, pos, len)
              if pos >= len
                return Alternative.new(src, false, SEP_NONE, id_key, [], ns_map)
              end
              # Must be followed by '/' or '//'
              unless src.getbyte(pos) == 47
                raise RuntimeError, "Invalid pattern '#{src}': expected '/' or '//' after #{id_key[0]}()"
              end
              if pos + 1 < len && src.getbyte(pos + 1) == 47
                leading = SEP_DSLASH
                pos += 2
              else
                leading = SEP_SLASH
                pos += 1
              end
              pos = skip_ws(src, pos, len)
              raise RuntimeError, "Invalid pattern '#{src}': expected step after '/'" if pos >= len
            end

            steps = []
            sep = id_key ? leading : SEP_NONE
            while pos < len
              step, pos = parse_step(src, pos, len, sep, ns_map)
              steps << step
              pos = skip_ws(src, pos, len)
              break if pos >= len

              if src.getbyte(pos) == 47 # '/'
                if pos + 1 < len && src.getbyte(pos + 1) == 47
                  sep = SEP_DSLASH
                  pos += 2
                else
                  sep = SEP_SLASH
                  pos += 1
                end
                pos = skip_ws(src, pos, len)
                raise RuntimeError, "Invalid pattern '#{src}': trailing '/'" if pos >= len
              else
                raise RuntimeError, "Invalid pattern '#{src}': unexpected '#{src.byteslice(pos, len - pos)}'"
              end
            end

            Alternative.new(src, false, id_key ? SEP_NONE : leading, id_key, steps, ns_map)
          end

          def parse_id_key(src, pos, len)
            if src.byteslice(pos, 2) == "id"
              p = skip_ws(src, pos + 2, len)
              raise RuntimeError, "Invalid id() pattern '#{src}'" unless p < len && src.getbyte(p) == 40
              p = skip_ws(src, p + 1, len)
              lit, p = scan_literal(src, p, len)
              p = skip_ws(src, p, len)
              raise RuntimeError, "Expected ')' in id() pattern '#{src}'" unless p < len && src.getbyte(p) == 41
              [[:id, lit], p + 1]
            else # key
              p = skip_ws(src, pos + 3, len)
              raise RuntimeError, "Invalid key() pattern '#{src}'" unless p < len && src.getbyte(p) == 40
              p = skip_ws(src, p + 1, len)
              lit1, p = scan_literal(src, p, len)
              p = skip_ws(src, p, len)
              raise RuntimeError, "Expected ',' in key() pattern '#{src}'" unless p < len && src.getbyte(p) == 44
              p = skip_ws(src, p + 1, len)
              lit2, p = scan_literal(src, p, len)
              p = skip_ws(src, p, len)
              raise RuntimeError, "Expected ')' in key() pattern '#{src}'" unless p < len && src.getbyte(p) == 41
              [[:key, lit1, lit2], p + 1]
            end
          end

          def parse_step(src, pos, len, sep, ns_map)
            pos = skip_ws(src, pos, len)
            axis = AXIS_CHILD

            if pos < len && src.getbyte(pos) == 64 # '@'
              axis = AXIS_ATTR
              pos = skip_ws(src, pos + 1, len)
            else
              # Check for explicit axis::
              rest = src.byteslice(pos, len - pos)
              if (m = /\A([A-Za-z_][A-Za-z0-9._-]*)\s*::/.match(rest))
                axis_name = m[1]
                if axis_name == "child"
                  axis = AXIS_CHILD
                elsif axis_name == "attribute"
                  axis = AXIS_ATTR
                else
                  raise RuntimeError, "Disallowed axis '#{axis_name}::' in XSLT pattern '#{src}'"
                end
                pos = skip_ws(src, pos + m[0].bytesize, len)
              end
            end

            # Parse NodeTest
            test_type = nil
            ns_uri = nil
            local = nil

            if pos < len && src.getbyte(pos) == 42 # '*'
              test_type = TEST_WILDCARD
              pos += 1
            else
              name_start = pos
              pos = scan_ncname(src, pos, len)
              raise RuntimeError, "Invalid node test in pattern '#{src}' at #{name_start}" if pos == name_start
              first = src.byteslice(name_start, pos - name_start)

              if pos < len && src.getbyte(pos) == 58 # ':'
                pos += 1
                if pos < len && src.getbyte(pos) == 42 # prefix:*
                  ns_uri = resolve_pattern_prefix(first, ns_map, src)
                  test_type = TEST_PREFIX_WILDCARD
                  pos += 1
                else
                  loc_start = pos
                  pos = scan_ncname(src, pos, len)
                  raise RuntimeError, "Invalid QName after '#{first}:' in pattern '#{src}'" if pos == loc_start
                  ns_uri = resolve_pattern_prefix(first, ns_map, src)
                  local = -src.byteslice(loc_start, pos - loc_start)
                  test_type = TEST_NAME
                end
              else
                ws_pos = skip_ws(src, pos, len)
                if ws_pos < len && src.getbyte(ws_pos) == 40 # '(' -> node type test
                  p = skip_ws(src, ws_pos + 1, len)
                  case first
                  when "node"
                    raise RuntimeError, "Expected ')' after node( in '#{src}'" unless p < len && src.getbyte(p) == 41
                    test_type = TEST_NODE
                    pos = p + 1
                  when "text"
                    raise RuntimeError, "Expected ')' after text( in '#{src}'" unless p < len && src.getbyte(p) == 41
                    test_type = TEST_TEXT
                    pos = p + 1
                  when "comment"
                    raise RuntimeError, "Expected ')' after comment( in '#{src}'" unless p < len && src.getbyte(p) == 41
                    test_type = TEST_COMMENT
                    pos = p + 1
                  when "processing-instruction"
                    if p < len && src.getbyte(p) == 41
                      test_type = TEST_PI
                      pos = p + 1
                    else
                      lit, p = scan_literal(src, p, len)
                      p = skip_ws(src, p, len)
                      raise RuntimeError, "Expected ')' in processing-instruction() in '#{src}'" unless p < len && src.getbyte(p) == 41
                      test_type = TEST_PI_TARGET
                      local = -lit
                      pos = p + 1
                    end
                  else
                    raise RuntimeError, "Unknown node type '#{first}()' in pattern '#{src}'"
                  end
                else
                  test_type = TEST_NAME
                  local = -first
                end
              end
            end

            # Parse zero or more predicates [...]
            preds = nil
            while true
              pos = skip_ws(src, pos, len)
              break unless pos < len && src.getbyte(pos) == 91 # '['

              pred_str, pos = scan_predicate(src, pos, len)
              begin
                pred_ast = XPathParser.parse(pred_str)
              rescue XML::XPath::SyntaxError => e
                raise RuntimeError, "Invalid predicate '#{pred_str}' in pattern '#{src}': #{e.message}"
              end
              (preds ||= []) << pred_ast
            end

            [Step.new(sep, axis, test_type, ns_uri, local, preds), pos]
          end

          def resolve_pattern_prefix(prefix, ns_map, src)
            uri = ns_map[prefix]
            uri = XML_NS if uri.nil? && prefix == "xml"
            raise RuntimeError, "Undefined namespace prefix '#{prefix}' in pattern '#{src}'" unless uri
            uri
          end

          def skip_ws(str, pos, len)
            while pos < len
              b = str.getbyte(pos)
              break unless b == 32 || b == 9 || b == 10 || b == 13
              pos += 1
            end
            pos
          end

          def scan_ncname(str, pos, len)
            return pos if pos >= len
            b = str.getbyte(pos)
            return pos unless (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 || b >= 0x80
            p = pos + 1
            while p < len
              b = str.getbyte(p)
              break unless (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) ||
                           b == 95 || b == 45 || b == 46 || b >= 0x80
              p += 1
            end
            p
          end

          def scan_literal(str, pos, len)
            raise RuntimeError, "Expected string literal in pattern '#{str}'" if pos >= len
            q = str.getbyte(pos)
            raise RuntimeError, "Expected quote in pattern '#{str}'" unless q == 34 || q == 39
            close = str.byteindex(q == 34 ? '"' : "'", pos + 1)
            raise RuntimeError, "Unterminated string literal in pattern '#{str}'" unless close
            [str.byteslice(pos + 1, close - pos - 1), close + 1]
          end

          def scan_predicate(str, pos, len)
            depth = 1
            p = pos + 1
            in_quote = 0
            while p < len
              b = str.getbyte(p)
              if in_quote != 0
                in_quote = 0 if b == in_quote
              elsif b == 34 || b == 39
                in_quote = b
              elsif b == 91
                depth += 1
              elsif b == 93
                depth -= 1
                if depth == 0
                  return [str.byteslice(pos + 1, p - pos - 1), p + 1]
                end
              end
              p += 1
            end
            raise RuntimeError, "Unterminated '[' in pattern '#{str}'"
          end
        end
      end
    end
  end
end
