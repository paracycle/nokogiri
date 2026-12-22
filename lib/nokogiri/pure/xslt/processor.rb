# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      # W3C XSLT 1.0 execution engine.
      # Each transform allocates an isolated TransformContext so a compiled Stylesheet
      # can be executed concurrently or re-entrantly (nested transforms inside custom functions).
      module Processor
        ELEMENT_NODE       = XML::Node::ELEMENT_NODE
        ATTRIBUTE_NODE     = XML::Node::ATTRIBUTE_NODE
        TEXT_NODE          = XML::Node::TEXT_NODE
        CDATA_SECTION_NODE = XML::Node::CDATA_SECTION_NODE
        PI_NODE            = XML::Node::PI_NODE
        COMMENT_NODE       = XML::Node::COMMENT_NODE
        DOCUMENT_NODE      = XML::Node::DOCUMENT_NODE
        HTML_DOCUMENT_NODE = XML::Node::HTML_DOCUMENT_NODE
        DTD_NODE           = XML::Node::DTD_NODE
        DOCUMENT_TYPE_NODE = XML::Node::DOCUMENT_TYPE_NODE
        ELEMENT_DECL       = XML::Node::ELEMENT_DECL
        ATTRIBUTE_DECL     = XML::Node::ATTRIBUTE_DECL
        ENTITY_DECL        = XML::Node::ENTITY_DECL
        NOTATION_NODE      = XML::Node::NOTATION_NODE

        TEXTNOENC_NAME = Pure::Serializer::TEXTNOENC_NAME
        MAX_RECURSION_DEPTH = 500
        MAX_FUNC_RECURSION_DEPTH = 250

        def self.transform(compiled, source_doc, raw_params)
          TransformContext.new(compiled, source_doc, raw_params).run
        end

        def self.html_result_tree?(doc)
          c = doc._first_child
          while c
            t = c._node_type
            if t == ELEMENT_NODE
              ns = c._namespace
              return (ns.nil? || ns.href.nil? || ns.href.empty?) && c._name.casecmp?("html")
            elsif t == TEXT_NODE || t == CDATA_SECTION_NODE
              s = c._content
              return false if s && !s.empty? && !XSLT.xml_whitespace?(s)
            end
            c = c._next_sibling
          end
          false
        end

        class TransformContext
          # Sentinel passed as `out` inside func:function bodies so writing to the result tree raises
          class ForbiddenFuncOut; end
          FORBIDDEN_FUNC_OUT = ForbiddenFuncOut.new.freeze

          attr_reader :compiled, :source_doc, :current_node

          def initialize(compiled, source_doc, raw_params)
            @compiled          = compiled
            @source_doc        = if compiled.has_strip_space
              if source_doc._has_wrapped_blank_nodes?
                strip_whitespace_copy(source_doc)
              else
                strip_whitespace_in_tree(source_doc, false)
                source_doc
              end
            else
              source_doc
            end
            @raw_params        = raw_params
            @passed_params     = raw_params.empty? ? nil : {}
            @resolved_globals  = nil
            @resolving_globals = nil
            @template_scopes   = [] # stack of [scope_hash, ...] frames per template invocation
            @current_node      = @source_doc
            @current_pos       = 1
            @current_size      = 1
            @current_template  = nil
            @current_mode      = nil
            @depth             = 0
            @func_depth        = 0
            @errors            = []
            @ev                = XPathEvaluator.new(@source_doc, compiled.top_ns_map, self)
            @ext_handlers      = nil
            @doc_cache         = nil
            @key_indexes       = nil
            @generated_ids     = nil
            @next_gen_id       = 0
            @synth_ns_counter  = 0
            @result_doc        = XML::Document.allocate._init_document("1.0")
            @result_doc.encoding = compiled.output.encoding if compiled.output.encoding
          end

          def run
            evaluate_passed_params
            @compiled.global_vars.each_key { |k| lookup_variable(k, k) } unless @compiled.global_vars.empty?

            # Start template processing at root node '/'
            apply_template_to_node(@source_doc, 1, 1, nil, nil, @result_doc)

            raise RuntimeError, @errors.join("\n") unless @errors.empty?

            # Determine HTML vs XML document node type per W3C XSLT 1.0 Section 16
            out_method = @compiled.output.method
            if out_method == "html" || (out_method.nil? && Processor.html_result_tree?(@result_doc))
              @result_doc._node_type = HTML_DOCUMENT_NODE
            end

            @result_doc
          end

          def with_eval_depth
            if @func_depth >= MAX_FUNC_RECURSION_DEPTH || @depth >= MAX_RECURSION_DEPTH
              raise RuntimeError, "Recursion limit exceeded"
            end
            @depth += 1
            @func_depth += 1
            yield
          ensure
            @func_depth -= 1
            @depth -= 1
          end

          # --- Variable & Parameter Lookup ---

          def lookup_variable(expanded_name, qname)
            # 1. Search current template's local scope stack (innermost to outermost)
            frames = @template_scopes[-1]
            if frames
              i = frames.length - 1
              while i >= 0
                f = frames[i]
                return f[expanded_name] if f.key?(expanded_name)
                i -= 1
              end
            end

            # 2. Already-resolved global variable/param
            rg = @resolved_globals
            return rg[expanded_name] if rg && rg.key?(expanded_name)

            # 3. Declared global xsl:variable or xsl:param
            if (gdef = @compiled.global_vars[expanded_name])
              pp = @passed_params
              if gdef.is_param && pp && pp.key?(expanded_name)
                val = pp[expanded_name]
                (@resolved_globals ||= {})[expanded_name] = val
                return val
              end
              resolving = (@resolving_globals ||= {})
              if resolving[expanded_name]
                raise RuntimeError, "Circular global variable reference: $#{qname}"
              end
              resolving[expanded_name] = true
              val = nil
              begin
                saved_node = @current_node
                saved_pos  = @current_pos
                saved_size = @current_size
                @current_node = @source_doc
                @current_pos  = 1
                @current_size = 1
                @template_scopes.push([{}])
                begin
                  val = eval_var_binding(gdef.select_ast, gdef.children, gdef.ns_map)
                ensure
                  @template_scopes.pop
                  @current_node = saved_node
                  @current_pos  = saved_pos
                  @current_size = saved_size
                end
                (@resolved_globals ||= {})[expanded_name] = val
              ensure
                resolving.delete(expanded_name)
              end
              return val
            end

            # 4. Undeclared passed stylesheet parameter (supported by libxslt & test_xslt_parameters)
            pp = @passed_params
            if pp && pp.key?(expanded_name)
              val = pp[expanded_name]
              (@resolved_globals ||= {})[expanded_name] = val
              return val
            end

            raise RuntimeError, "runtime error: Variable '#{qname}' has not been declared."
          end

          # --- Extension Function Handler Lifecycle ---

          def extension_handler_instance(uri, handler_class)
            (@ext_handlers ||= {})[uri] ||= handler_class.new
          end

          # --- EXSLT func:function Invocation ---

          def invoke_exslt_function(func_def, arg_values, ctx_node, pos, size)
            if @func_depth >= MAX_FUNC_RECURSION_DEPTH || @depth >= MAX_RECURSION_DEPTH
              raise RuntimeError, "Recursion limit exceeded"
            end

            @depth += 1
            @func_depth += 1
            saved_node = @current_node
            saved_pos  = @current_pos
            saved_size = @current_size
            @current_node = ctx_node
            @current_pos  = pos
            @current_size = size

            scope = {}
            @template_scopes.push([scope])

            begin
              # Bind positional arguments to declared xsl:param elements
              params = func_def.params
              plen = params.length
              idx = 0
              while idx < plen
                pinst = params[idx]
                if idx < arg_values.length
                  scope[pinst.a] = arg_values[idx]
                else
                  scope[pinst.a] = eval_var_binding(pinst.b, pinst.c, pinst.ns_map)
                end
                idx += 1
              end

              catch(:xslt_func_result) do
                execute_instructions(func_def.body, FORBIDDEN_FUNC_OUT)
                ""
              end
            ensure
              @template_scopes.pop
              @current_node = saved_node
              @current_pos  = saved_pos
              @current_size = saved_size
              @func_depth -= 1
              @depth -= 1
            end
          end

          # --- generate-id() ---

          def generate_id_for(node)
            if node.is_a?(XML::Namespace)
              owner = node.instance_variable_get(:@_xpath_parent)
              base = owner ? generate_id_for(owner) : "id0"
              pref = node.prefix
              return "#{base}ns" if pref.nil? || pref.empty?
              hex = +""
              i = 0
              len = pref.bytesize
              while i < len
                b = pref.getbyte(i)
                hex << Functions::HEX_UPPER.getbyte((b >> 4) & 0x0F).chr
                hex << Functions::HEX_UPPER.getbyte(b & 0x0F).chr
                i += 1
              end
              return "#{base}ns#{hex}"
            end
            gids = (@generated_ids ||= {}.compare_by_identity)
            id = gids[node]
            return id if id
            @next_gen_id += 1
            gids[node] = "id#{@next_gen_id}"
          end

          # --- key() ---

          def lookup_key(key_name, key_val, doc)
            kdefs = @compiled.keys[key_name]
            return [] unless kdefs && !kdefs.empty?

            kidx = (@key_indexes ||= {}.compare_by_identity)
            doc_keys = (kidx[doc] ||= {})
            index = doc_keys[key_name]
            unless index
              index = build_key_index(doc, kdefs)
              doc_keys[key_name] = index
            end

            if key_val.is_a?(Array)
              out = []
              seen = {}.compare_by_identity
              key_val.each do |n|
                sv = @ev.node_string_value(n)
                if (bucket = index[sv])
                  bucket.each do |m|
                    unless seen[m]
                      seen[m] = true
                      out << m
                    end
                  end
                end
              end
              @ev.sort_doc_order!(out) if out.length > 1
              out
            else
              sv = @ev.to_string(key_val)
              bucket = index[sv]
              bucket ? bucket.dup : []
            end
          end

          # --- document() ---

          def load_documents(obj, explicit_base_url, ev)
            out = []
            seen = {}.compare_by_identity

            if obj.is_a?(Array)
              obj.each do |n|
                href = ev.node_string_value(n)
                base = explicit_base_url || n.document&.url
                fetch_document_nodes(href, base).each do |d|
                  unless seen[d]
                    seen[d] = true
                    out << d
                  end
                end
              end
            else
              href = ev.to_string(obj)
              fetch_document_nodes(href, explicit_base_url).each do |d|
                unless seen[d]
                  seen[d] = true
                  out << d
                end
              end
            end
            out
          end

          private

          def fetch_document_nodes(href, base_url)
            frag = nil
            if (hash_idx = href.index("#"))
              frag = href[(hash_idx + 1)..-1]
              href = href[0, hash_idx]
            end
            doc = fetch_document(href, base_url)
            return EMPTY_ARRAY unless doc
            return [doc] unless frag && !frag.empty?

            if frag =~ /\Axpointer\((.+)\)\z/
              xp = Regexp.last_match(1)
              begin
                ast = XPathParser.parse(xp)
                res = @ev.eval_in_xslt(ast, doc, 1, 1, @compiled.top_ns_map)
                return res.is_a?(Array) ? res : EMPTY_ARRAY
              rescue XML::XPath::SyntaxError, RuntimeError
                return EMPTY_ARRAY
              end
            else
              el = doc.at_xpath("//*[@id=#{frag.inspect} or @xml:id=#{frag.inspect}]")
              el ? [el] : EMPTY_ARRAY
            end
          end

          def fetch_document(href, base_url)
            if href.empty?
              return @compiled.stylesheet_doc
            end
            if href =~ %r{\Ahttps?://}i
              return nil # NONET
            end
            decoded = href.include?("%") ? Functions.exslt_decode_uri(href) : href
            decoded = href if decoded.empty? && !href.empty?
            resolved = if decoded.start_with?("file://")
              decoded.sub(%r{\Afile://}, "")
            elsif decoded.start_with?("/")
              decoded
            elsif base_url && !base_url.empty?
              base_path = base_url.sub(%r{\Afile://}, "")
              File.expand_path(decoded, File.dirname(base_path))
            else
              File.expand_path(decoded)
            end

            cache = (@doc_cache ||= {})
            return cache[resolved] if cache.key?(resolved)
            unless File.file?(resolved)
              @errors << "I/O warning : failed to load \"#{resolved}\": No such file or directory"
              return nil
            end

            doc = XML::Document.parse(File.read(resolved), resolved, nil, XML::ParseOptions::DEFAULT_XSLT)
            doc = strip_whitespace_copy(doc) if @compiled.has_strip_space
            cache[resolved] = doc
          end

          def build_key_index(doc, kdefs)
            index = Hash.new { |h, k| h[k] = [] }
            saved_node = @current_node
            saved_pos  = @current_pos
            saved_size = @current_size
            @template_scopes.push([{}])

            begin
              traverse_all_nodes(doc) do |node|
                kdefs.each do |kdef|
                  next unless kdef.match_pat.matches?(node, @ev)
                  @current_node = node
                  @current_pos  = 1
                  @current_size = 1
                  val = @ev.eval_in_xslt(kdef.use_ast, node, 1, 1, kdef.ns_map)
                  if val.is_a?(Array)
                    val.each do |vn|
                      sv = @ev.node_string_value(vn)
                      b = index[sv]
                      b << node unless b[-1].equal?(node)
                    end
                  else
                    sv = @ev.to_string(val)
                    b = index[sv]
                    b << node unless b[-1].equal?(node)
                  end
                end
              end
            ensure
              @template_scopes.pop
              @current_node = saved_node
              @current_pos  = saved_pos
              @current_size = saved_size
            end
            index
          end

          def traverse_all_nodes(node, &block)
            yield node
            if node._node_type == ELEMENT_NODE && (attrs = node._attrs)
              i = 0
              len = attrs.length
              while i < len
                aobj = attrs[i + 3] || node._materialize_attr_fast(attrs, i)
                yield aobj
                i += 4
              end
            end
            c = node._first_child
            while c
              nt = c._node_type
              unless nt == DTD_NODE || nt == DOCUMENT_TYPE_NODE || nt == ELEMENT_DECL ||
                     nt == ATTRIBUTE_DECL || nt == ENTITY_DECL || nt == NOTATION_NODE
                traverse_all_nodes(c, &block)
              end
              c = c._next_sibling
            end
          end

          def evaluate_passed_params
            raw = @raw_params
            len = raw.length
            i = 0
            while i + 1 < len
              key = raw[i]
              expr_str = raw[i + 1]
              begin
                ast = XPathParser.parse(expr_str)
              rescue XML::XPath::SyntaxError => e
                raise RuntimeError, "XPath error in stylesheet parameter '#{key}': #{e.message}"
              end
              val = @ev.eval_in_xslt(ast, @source_doc, 1, 1, @compiled.top_ns_map)
              @passed_params[key] = val
              i += 2
            end
          end

          # --- Whitespace Stripping (Non-Mutating Copy) ---

          def strip_whitespace_copy(doc)
            copy = doc.dup(1)
            strip_whitespace_in_tree(copy, false)
            copy
          end

          def strip_whitespace_in_tree(node, inherited_preserve)
            preserve = inherited_preserve
            should_strip = false

            if node._node_type == ELEMENT_NODE
              xml_sp = node._get_attr_with_ns_raw("space", XML_NS)
              if xml_sp == "preserve"
                preserve = true
              elsif xml_sp == "default"
                preserve = false
              end

              unless preserve
                rules = @compiled.space_rules
                i = 0
                rlen = rules.length
                while i < rlen
                  r = rules[i]
                  if r.matches?(node)
                    should_strip = r.strip
                    break
                  end
                  i += 1
                end
              end
            end

            c = node._first_child
            while c
              nxt = c._next_sibling
              nt = c._node_type
              if should_strip && (nt == TEXT_NODE || nt == CDATA_SECTION_NODE)
                s = c._content
                c.unlink if s.nil? || s.empty? || XSLT.xml_whitespace?(s)
              elsif nt == ELEMENT_NODE
                strip_whitespace_in_tree(c, preserve)
              end
              c = nxt
            end
          end

          # --- Template Matching & Invocation ---

          def find_matching_template(node, mode, max_prec = nil)
            idx = @compiled.mode_indices[mode]
            return nil unless idx

            cands = idx.candidates_for(node)
            i = 0
            len = cands.length
            while i < len
              rule = cands[i]
              if max_prec.nil? || rule.import_precedence < max_prec
                return rule if rule.alt.matches?(node, @ev)
              end
              i += 1
            end
            nil
          end

          def apply_template_to_node(node, pos, size, mode, with_params, out)
            rule = find_matching_template(node, mode, nil)
            if rule
              invoke_template(rule, node, pos, size, mode, with_params, out)
            else
              apply_builtin_rule(node, mode, out, with_params)
            end
          end

          def apply_builtin_rule(node, mode, out, with_params = nil)
            return unless node.is_a?(XML::Node)

            nt = node._node_type
            if nt == DOCUMENT_NODE || nt == HTML_DOCUMENT_NODE || nt == ELEMENT_NODE
              children = collect_xpath_children(node)
              len = children.length
              i = 0
              while i < len
                apply_template_to_node(children[i], i + 1, len, mode, with_params, out)
                i += 1
              end
            elsif nt == TEXT_NODE || nt == CDATA_SECTION_NODE || nt == ATTRIBUTE_NODE
              s = node._content
              append_text(out, s, false) if s && !s.empty?
            end
            # Comments, PIs, and Namespace nodes produce nothing under built-in rules
          end

          def invoke_template(rule, node, pos, size, mode, with_params, out)
            raise RuntimeError, "XSLT recursion depth exceeded" if @depth >= MAX_RECURSION_DEPTH

            @depth += 1
            saved_node = @current_node
            saved_pos  = @current_pos
            saved_size = @current_size
            saved_tmpl = @current_template
            saved_mode = @current_mode

            @current_node     = node
            @current_pos      = pos
            @current_size     = size
            @current_template = rule
            @current_mode     = mode

            scope = {}
            @template_scopes.push([scope])

            begin
              # Bind xsl:param defaults or caller-supplied xsl:with-param values
              params = rule.params
              if params && !params.empty?
                pi = 0
                plen = params.length
                while pi < plen
                  pinst = params[pi]
                  pname = pinst.a
                  if with_params && with_params.key?(pname)
                    scope[pname] = with_params[pname]
                  else
                    scope[pname] = eval_var_binding(pinst.b, pinst.c, pinst.ns_map)
                  end
                  pi += 1
                end
              end

              execute_instructions(rule.body, out)
            ensure
              @template_scopes.pop
              @current_node     = saved_node
              @current_pos      = saved_pos
              @current_size     = saved_size
              @current_template = saved_tmpl
              @current_mode     = saved_mode
              @depth -= 1
            end
          end

          # --- Instruction Execution ---

          def execute_instructions(list, out)
            return if list.nil? || list.empty?

            frames = @template_scopes[-1]
            pushed_frame = false
            i = 0
            len = list.length

            begin
              while i < len
                inst = list[i]
                op = inst.op
                if op == Compiler::INS_TEXT
                  append_text(out, inst.a, inst.b)

                elsif op == Compiler::INS_VALUE_OF
                  str = @ev.eval_to_string_in_xslt(inst.a, @current_node, @current_pos, @current_size, inst.ns_map)
                  append_text(out, str, inst.b) unless str.empty?

                elsif op == Compiler::INS_LITERAL_ELEM
                  exec_literal_element(inst, out)

                elsif op == Compiler::INS_FOR_EACH
                  exec_for_each(inst, out)

                elsif op == Compiler::INS_APPLY_TEMPLATES
                  exec_apply_templates(inst, out)

                elsif op == Compiler::INS_IF
                  val = @ev.eval_in_xslt(inst.a, @current_node, @current_pos, @current_size, inst.ns_map)
                  execute_instructions(inst.b, out) if @ev.to_boolean(val)

                elsif op == Compiler::INS_CHOOSE
                  exec_choose(inst, out)

                elsif op == Compiler::INS_COPY_OF
                  val = @ev.eval_in_xslt(inst.a, @current_node, @current_pos, @current_size, inst.ns_map)
                  exec_copy_of(val, out)

                elsif op == Compiler::INS_COPY
                  exec_copy(inst, out)

                elsif op == Compiler::INS_VARIABLE
                  unless pushed_frame
                    frames.push({})
                    pushed_frame = true
                  end
                  frames[-1][inst.a] = eval_var_binding(inst.b, inst.c, inst.ns_map)

                elsif op == Compiler::INS_CALL_TEMPLATE
                  exec_call_template(inst, out)

                elsif op == Compiler::INS_APPLY_IMPORTS
                  exec_apply_imports(out)

                elsif op == Compiler::INS_ELEMENT
                  exec_element(inst, out)

                elsif op == Compiler::INS_ATTRIBUTE
                  exec_attribute(inst, out)

                elsif op == Compiler::INS_COMMENT
                  check_result_tree!(out)
                  txt = eval_body_to_string(inst.a)
                  txt = txt.gsub("--", "- -")
                  txt = "#{txt} " if txt.end_with?("-")
                  out._append_child_fast(XML::Comment._fast_new(out.document, txt, 0))

                elsif op == Compiler::INS_PI
                  check_result_tree!(out)
                  pi_name = eval_avt(inst.a).strip
                  raise RuntimeError, "Invalid processing-instruction name '#{pi_name}'" if pi_name.empty? || pi_name.casecmp?("xml") || pi_name.include?(":")
                  txt = eval_body_to_string(inst.b).gsub("?>", "? >")
                  out._append_child_fast(XML::ProcessingInstruction._fast_new(out.document, pi_name, txt, 0))

                elsif op == Compiler::INS_NUMBER
                  str = exec_number(inst)
                  append_text(out, str, false) unless str.empty?

                elsif op == Compiler::INS_MESSAGE
                  msg = eval_body_to_string(inst.b)
                  if inst.a
                    raise RuntimeError, msg
                  else
                    @errors << (msg.empty? ? "\n" : msg)
                  end

                elsif op == Compiler::INS_FUNC_RESULT
                  val = eval_var_binding(inst.a, inst.b, inst.ns_map)
                  throw(:xslt_func_result, val)

                elsif op == Compiler::INS_EXTENSION_ELEM
                  if inst.b && !inst.b.empty?
                    execute_instructions(inst.b, out)
                  else
                    raise RuntimeError, "Unsupported extension element '#{inst.a}'"
                  end

                elsif op == Compiler::INS_DOCUMENT
                  exec_document(inst)

                elsif op == Compiler::INS_DEBUG
                  @errors << "Templates:\n"
                end
                i += 1
              end
            ensure
              frames.pop if pushed_frame && frames
            end
          end

          def exec_document(inst)
            dspec = inst.a
            return unless dspec.href_avt

            href = eval_avt(dspec.href_avt)
            return if href.nil? || href.empty?

            out_spec = Compiler::OutputSpec.new
            out_spec.method               = eval_avt(dspec.method_avt)         if dspec.method_avt
            out_spec.version              = eval_avt(dspec.version_avt)        if dspec.version_avt
            out_spec.encoding             = eval_avt(dspec.encoding_avt)       if dspec.encoding_avt
            out_spec.omit_xml_declaration = eval_avt(dspec.omit_xml_decl_avt)  if dspec.omit_xml_decl_avt
            out_spec.standalone           = eval_avt(dspec.standalone_avt)     if dspec.standalone_avt
            out_spec.doctype_public       = eval_avt(dspec.doctype_public_avt) if dspec.doctype_public_avt
            out_spec.doctype_system       = eval_avt(dspec.doctype_system_avt) if dspec.doctype_system_avt
            out_spec.indent               = eval_avt(dspec.indent_avt)         if dspec.indent_avt
            if dspec.cdata_avt
              eval_avt(dspec.cdata_avt).split.each do |qn|
                uri, loc = XSLT.resolve_qname(qn, dspec.ns_map, allow_default: true)
                out_spec.cdata_section_elements[XSLT.expanded_name(uri, loc)] = true
              end
            end

            append_val = dspec.append_avt ? eval_avt(dspec.append_avt) : nil
            append = (append_val == "yes" || append_val == "true")
            out_spec.omit_xml_declaration = "yes" if append

            sub_doc = XML::Document.allocate._init_document("1.0")
            sub_doc.encoding = out_spec.encoding if out_spec.encoding
            execute_instructions(inst.b, sub_doc)

            if out_spec.method == "html" || (out_spec.method.nil? && Processor.html_result_tree?(sub_doc))
              sub_doc._node_type = HTML_DOCUMENT_NODE
            end

            serialized = Serializer.serialize(sub_doc, out_spec)
            path = href.start_with?("file://") ? href.sub(%r{\Afile://}, "") : href
            File.open(path, append ? "ab" : "wb") { |f| f.write(serialized.b) }
          end

          def check_result_tree!(out)
            if out.equal?(FORBIDDEN_FUNC_OUT)
              raise RuntimeError, "cannot write to result tree while executing a function"
            end
          end

          def exec_literal_element(inst, out)
            check_result_tree!(out)
            info = inst.a
            doc = out.document
            elem = XML::Element.allocate._init_node(doc, ELEMENT_NODE, info.local, nil, 0)
            out._append_child_fast(elem)

            # Attach non-excluded namespace declarations (skipping those already in scope on parent)
            ns_defs = info.ns_defs
            if ns_defs && !ns_defs.empty?
              i = 0
              len = ns_defs.length
              while i < len
                pair = ns_defs[i]
                ensure_ns_def(elem, pair[0], pair[1])
                i += 1
              end
            end

            # Bind element's own namespace
            if info.ns_uri && !info.ns_uri.empty?
              ns_obj = ensure_ns_def(elem, info.prefix, info.ns_uri)
              elem._namespace = ns_obj
            end

            # Apply xsl:use-attribute-sets before literal attributes (so literal attrs override!)
            apply_attribute_sets(info.use_attr_sets, elem) if info.use_attr_sets

            # Evaluate & attach literal attributes (AVTs)
            attrs = info.attrs
            if attrs && !attrs.empty?
              i = 0
              alen = attrs.length
              while i < alen
                attr_spec = attrs[i]
                val = eval_avt(attr_spec[3])
                set_element_attr(elem, attr_spec[0], attr_spec[1], attr_spec[2], val)
                i += 1
              end
            end

            execute_instructions(inst.b, elem)
          end

          def exec_element(inst, out)
            check_result_tree!(out)
            qname = eval_avt(inst.a).strip
            raise RuntimeError, "xsl:element: invalid element name '#{qname}'" if qname.empty?

            if (colon = qname.byteindex(":"))
              prefix = qname.byteslice(0, colon)
              local  = qname.byteslice(colon + 1, qname.bytesize - colon - 1)
            else
              prefix = nil
              local  = qname
            end
            raise RuntimeError, "xsl:element: invalid element name '#{qname}'" if local.empty? || local.include?(":")

            ns_uri = if inst.b
              eval_avt(inst.b)
            elsif prefix
              u = inst.ns_map[prefix]
              raise RuntimeError, "xsl:element: undeclared namespace prefix '#{prefix}'" unless u
              u
            else
              inst.d # default namespace from stylesheet
            end

            doc = out.document
            elem = XML::Element._fast_new(doc, local, 0)
            out._append_child_fast(elem)

            if ns_uri && !ns_uri.empty?
              ns_obj = ensure_ns_def(elem, prefix, ns_uri)
              elem._namespace = ns_obj
            end

            uses, body = inst.c
            apply_attribute_sets(uses, elem) if uses
            execute_instructions(body, elem)
          end

          def exec_attribute(inst, out)
            check_result_tree!(out)
            # Per XSLT 1.0 Section 7.1.3: attributes can only be added to an element before any children
            return unless out._node_type == ELEMENT_NODE && out._first_child.nil?

            qname = eval_avt(inst.a).strip
            return if qname.empty? || qname == "xmlns"

            if (colon = qname.byteindex(":"))
              prefix = qname.byteslice(0, colon)
              local  = qname.byteslice(colon + 1, qname.bytesize - colon - 1)
              return if local.empty?
            else
              prefix = nil
              local  = qname
            end

            ns_uri = if inst.b
              u = eval_avt(inst.b)
              u.empty? ? nil : u
            elsif prefix
              return if prefix == "xmlns"
              u = inst.ns_map[prefix]
              u = XML_NS if u.nil? && prefix == "xml"
              raise RuntimeError, "xsl:attribute: undeclared namespace prefix '#{prefix}'" unless u
              u
            else
              nil
            end

            if prefix == "xmlns"
              return if ns_uri.nil? || ns_uri == XMLNS_NS
              prefix = nil # synthesize ns_1 prefix for non-xmlns URI
            end

            # If namespace URI specified without prefix, synthesize a prefix (attributes have no default ns!)
            if ns_uri && prefix.nil?
              existing = find_prefix_for_uri(out, ns_uri)
              if existing
                prefix = existing
              else
                @synth_ns_counter += 1
                prefix = "ns_#{@synth_ns_counter}"
              end
            end

            val = eval_body_to_string(inst.c)
            set_element_attr(out, local, prefix, ns_uri, val)
          end

          def exec_copy(inst, out)
            check_result_tree!(out)
            node = @current_node
            if node.is_a?(XML::Namespace)
              if out._node_type == ELEMENT_NODE && out._first_child.nil? && node.prefix != "xml"
                ensure_ns_def(out, node.prefix, node.href)
              end
              return
            end
            nt = node._node_type
            doc = out.document

            if nt == DOCUMENT_NODE || nt == HTML_DOCUMENT_NODE
              execute_instructions(inst.b, out)

            elsif nt == ELEMENT_NODE
              elem = XML::Element._fast_new(doc, node._name, 0)
              out._append_child_fast(elem)

              # Copy all in-scope namespace nodes from source element
              src_ns = collect_in_scope_namespaces(node)
              src_ns.each do |pref, href|
                next if pref == "xml"
                ensure_ns_def(elem, pref, href)
              end

              if (ns = node._namespace)
                ns_obj = ensure_ns_def(elem, ns.prefix, ns.href)
                elem._namespace = ns_obj
              end

              apply_attribute_sets(inst.a, elem) if inst.a
              execute_instructions(inst.b, elem)

            elsif nt == ATTRIBUTE_NODE
              if out._node_type == ELEMENT_NODE && out._first_child.nil?
                ns = node._namespace
                set_element_attr(out, node._name, ns&.prefix, ns&.href, node._content || "")
              end

            elsif nt == TEXT_NODE || nt == CDATA_SECTION_NODE
              s = node._content
              append_text(out, s, false) if s && !s.empty?

            elsif nt == COMMENT_NODE
              out._append_child_fast(XML::Comment._fast_new(doc, node._content || "", 0))

            elsif nt == PI_NODE
              out._append_child_fast(XML::ProcessingInstruction._fast_new(doc, node._name, node._content || "", 0))
            end
          end

          def exec_copy_of(val, out)
            check_result_tree!(out)
            if val.is_a?(Array)
              i = 0
              len = val.length
              while i < len
                deep_copy_node_into(val[i], out)
                i += 1
              end
            elsif val.is_a?(ResultTreeFragment)
              c = val.doc._first_child
              while c
                deep_copy_node_into(c, out)
                c = c._next_sibling
              end
            else
              s = @ev.to_string(val)
              append_text(out, s, false) unless s.empty?
            end
          end

          def deep_copy_node_into(node, out, top_level: true)
            unless node.is_a?(XML::Node)
              if node.is_a?(XML::Namespace) && out._node_type == ELEMENT_NODE
                return if node.prefix.nil? && out._namespace.nil?
                ensure_ns_def(out, node.prefix, node.href)
              end
              return
            end

            nt = node._node_type
            doc = out.document
            if nt == DOCUMENT_NODE || nt == HTML_DOCUMENT_NODE
              c = node._first_child
              while c
                deep_copy_node_into(c, out, top_level: true)
                c = c._next_sibling
              end

            elsif nt == ELEMENT_NODE
              elem = XML::Element._fast_new(doc, node._name, 0)
              out._append_child_fast(elem)

              # Copy namespace declarations (on top-level copied element, also include
              # in-scope namespaces inherited from ancestors in the source document)
              seen_pref = nil
              if (defs = node._ns_defs)
                seen_pref = {}
                defs.each do |d|
                  next if d.prefix == "xml"
                  seen_pref[d.prefix] = true
                  ensure_ns_def(elem, d.prefix, d.href)
                end
              end
              if top_level
                anc = node._parent
                while anc && anc._node_type == ELEMENT_NODE
                  if (adefs = anc._ns_defs)
                    seen_pref ||= {}
                    adefs.each do |d|
                      next if d.prefix == "xml" || seen_pref.key?(d.prefix)
                      seen_pref[d.prefix] = true
                      next if d.prefix.nil? && node._namespace.nil?
                      ensure_ns_def(elem, d.prefix, d.href)
                    end
                  end
                  anc = anc._parent
                end
              end
              if (ns = node._namespace)
                elem._namespace = ensure_ns_def(elem, ns.prefix, ns.href)
              end

              # Copy attributes
              if (attrs = node._attrs)
                i = 0
                alen = attrs.length
                while i < alen
                  ans = attrs[i + 2]
                  set_element_attr(elem, attrs[i], ans&.prefix, ans&.href, attrs[i + 1])
                  i += 4
                end
              end

              # Copy children
              c = node._first_child
              while c
                deep_copy_node_into(c, elem, top_level: false)
                c = c._next_sibling
              end

            elsif nt == ATTRIBUTE_NODE
              if out._node_type == ELEMENT_NODE && out._first_child.nil?
                ns = node._namespace
                set_element_attr(out, node._name, ns&.prefix, ns&.href, node._content || "")
              end

            elsif nt == TEXT_NODE || nt == CDATA_SECTION_NODE
              s = node._content
              doe = node._name.equal?(TEXTNOENC_NAME)
              append_text(out, s, doe) if s && !s.empty?

            elsif nt == COMMENT_NODE
              out._append_child_fast(XML::Comment._fast_new(doc, node._content || "", 0))

            elsif nt == PI_NODE
              out._append_child_fast(XML::ProcessingInstruction._fast_new(doc, node._name, node._content || "", 0))
            end
          end

          def exec_for_each(inst, out)
            nodes = @ev.eval_in_xslt(inst.a, @current_node, @current_pos, @current_size, inst.ns_map)
            unless nodes.is_a?(Array)
              raise RuntimeError, "xsl:for-each select expression must evaluate to a node-set"
            end
            return if nodes.empty?

            nodes = sort_nodes(nodes, inst.b) if inst.b

            saved_node = @current_node
            saved_pos  = @current_pos
            saved_size = @current_size
            saved_tmpl = @current_template
            @current_template = nil # per XSLT 1.0 Section 5.6, current template rule is null inside xsl:for-each

            len = nodes.length
            @current_size = len
            begin
              i = 0
              while i < len
                @current_node = nodes[i]
                @current_pos  = i + 1
                execute_instructions(inst.c, out)
                i += 1
              end
            ensure
              @current_node     = saved_node
              @current_pos      = saved_pos
              @current_size     = saved_size
              @current_template = saved_tmpl
            end
          end

          def exec_apply_templates(inst, out)
            nodes = if inst.a
              v = @ev.eval_in_xslt(inst.a, @current_node, @current_pos, @current_size, inst.ns_map)
              unless v.is_a?(Array)
                raise RuntimeError, "xsl:apply-templates select expression must evaluate to a node-set"
              end
              v
            else
              collect_xpath_children(@current_node)
            end
            return if nodes.empty?

            with_params = eval_with_params(inst.d)
            nodes = sort_nodes(nodes, inst.c) if inst.c

            mode = inst.b
            len = nodes.length
            i = 0
            while i < len
              apply_template_to_node(nodes[i], i + 1, len, mode, with_params, out)
              i += 1
            end
          end

          def exec_apply_imports(out)
            return unless @current_template
            rule = find_matching_template(@current_node, @current_mode, @current_template.import_precedence)
            if rule
              invoke_template(rule, @current_node, @current_pos, @current_size, @current_mode, nil, out)
            else
              apply_builtin_rule(@current_node, @current_mode, out)
            end
          end

          def exec_call_template(inst, out)
            rule = @compiled.named_templates[inst.a]
            raise RuntimeError, "xsl:call-template: template '#{inst.a}' not found" unless rule
            with_params = eval_with_params(inst.b)
            invoke_template(rule, @current_node, @current_pos, @current_size, @current_mode, with_params, out)
          end

          def exec_choose(inst, out)
            whens = inst.a
            i = 0
            len = whens.length
            while i < len
              w = whens[i]
              val = @ev.eval_in_xslt(w[0], @current_node, @current_pos, @current_size, w[2])
              if @ev.to_boolean(val)
                execute_instructions(w[1], out)
                return
              end
              i += 1
            end
            execute_instructions(inst.b, out) if inst.b
          end

          # --- Sorting (W3C XSLT 1.0 Section 10) ---

          def sort_nodes(nodes, sort_specs)
            return nodes if nodes.length <= 1

            # Evaluate AVT parameters of each xsl:sort in the CALLER's context!
            specs = Array.new(sort_specs.length)
            si = 0
            while si < sort_specs.length
              sp = sort_specs[si]
              specs[si] = [
                sp.select_ast,
                sp.ns_map,
                eval_avt(sp.data_type_avt) == "number",
                eval_avt(sp.order_avt) == "descending",
                sp.case_order_avt ? eval_avt(sp.case_order_avt) : nil,
              ]
              si += 1
            end

            saved_node = @current_node
            saved_pos  = @current_pos
            saved_size = @current_size
            len = nodes.length

            # Store each node and its keys in one tuple (stable tie-breaking index included).
            keyed = Array.new(len)
            begin
              @current_size = len
              i = 0
              while i < len
                n = nodes[i]
                @current_node = n
                @current_pos  = i + 1
                entry = [n, i]
                si = 0
                while si < specs.length
                  sp = specs[si]
                  v = @ev.eval_in_xslt(sp[0], n, i + 1, len, sp[1])
                  entry << (sp[2] ? @ev.to_number(v) : @ev.to_string(v))
                  si += 1
                end
                keyed[i] = entry
                i += 1
              end
            ensure
              @current_node = saved_node
              @current_pos  = saved_pos
              @current_size = saved_size
            end

            keyed.sort! do |a, b|
              cmp = 0
              si = 0
              slen = specs.length
              while si < slen
                sp = specs[si]
                va = a[si + 2]
                vb = b[si + 2]
                if sp[2]
                  a_nan = va.nan?
                  b_nan = vb.nan?
                  if a_nan && b_nan
                    c = 0
                  elsif a_nan
                    c = -1
                  elsif b_nan
                    c = 1
                  else
                    c = va <=> vb
                  end
                else
                  c = compare_sort_strings(va, vb, sp[4])
                end
                if c != 0
                  cmp = sp[3] ? -c : c
                  break
                end
                si += 1
              end
              cmp == 0 ? (a[1] <=> b[1]) : cmp
            end

            i = 0
            while i < keyed.length
              keyed[i] = keyed[i][0]
              i += 1
            end
            keyed
          end

          def compare_sort_strings(a, b, case_order)
            return 0 if a.equal?(b) || a == b
            if case_order == "upper-first" || case_order == "lower-first"
              da = a.downcase
              db = b.downcase
              c = da <=> db
              return c if c != 0
              # Same letters ignoring case: break tie by case_order
              a.each_char.zip(b.each_char) do |ca, cb|
                next if ca == cb
                a_upper = (ca == ca.upcase && ca != ca.downcase)
                b_upper = (cb == cb.upcase && cb != cb.downcase)
                if a_upper != b_upper
                  return (case_order == "upper-first") ? (a_upper ? -1 : 1) : (a_upper ? 1 : -1)
                end
                return ca <=> cb
              end
            end
            a <=> b
          end

          # --- xsl:number (W3C XSLT 1.0 Section 7.7) ---

          def exec_number(inst)
            spec = inst.a
            numbers = if spec.value_ast
              v = @ev.eval_in_xslt(spec.value_ast, @current_node, @current_pos, @current_size, inst.ns_map)
              n = @ev.to_number(v)
              return "NaN" if n.nan?
              return (n > 0 ? "Infinity" : "-Infinity") if n.infinite?
              if n < 0.0
                @errors << "xsl-number : negative value"
                return ""
              end
              [(n + 0.5).floor]
            else
              compute_node_numbers(spec, @current_node)
            end

            fmt = eval_avt(spec.format_avt)
            gsep = spec.group_sep_avt ? eval_avt(spec.group_sep_avt) : nil
            gsize = spec.group_size_avt ? eval_avt(spec.group_size_avt).to_i : 0
            format_number_list(numbers, fmt, gsep, gsize)
          end

          def node_parent_of(n)
            n.is_a?(XML::Namespace) ? n.instance_variable_get(:@_xpath_parent) : n._parent
          end

          def compute_node_numbers(spec, node)
            count_match = lambda do |n|
              if spec.count_pat
                spec.count_pat.matches?(n, @ev)
              else
                same_node_kind_and_name?(n, node)
              end
            end

            from_pat = spec.from_pat

            case spec.level
            when "multiple"
              ancestors = []
              cur = node
              while cur
                break if from_pat && from_pat.matches?(cur, @ev)
                ancestors << cur if count_match.call(cur)
                cur = node_parent_of(cur)
              end
              ancestors.reverse!
              ancestors.map { |a| count_preceding_siblings_matching(a, count_match) }

            when "any"
              # Count all matching nodes in document order up to & including node, starting after closest 'from'
              all = []
              if node.is_a?(XML::Namespace)
                par = node.instance_variable_get(:@_xpath_parent)
                collect_nodes_up_to(@source_doc, par, all) if par
                all << node
              elsif node._node_type == ATTRIBUTE_NODE
                par = node._parent
                collect_nodes_up_to(@source_doc, par, all) if par
                all << node
              else
                collect_nodes_up_to(@source_doc, node, all)
              end
              start_idx = 0
              if from_pat
                idx = all.length - 1
                while idx >= 0
                  if from_pat.matches?(all[idx], @ev)
                    start_idx = idx + 1
                    break
                  end
                  idx -= 1
                end
              end
              cnt = 0
              i = start_idx
              while i < all.length
                cnt += 1 if count_match.call(all[i])
                i += 1
              end
              cnt > 0 ? [cnt] : []

            else # "single"
              cur = node
              target = nil
              while cur
                if count_match.call(cur)
                  target = cur
                  break
                end
                break if from_pat && from_pat.matches?(cur, @ev)
                cur = node_parent_of(cur)
              end
              return [] unless target
              [count_preceding_siblings_matching(target, count_match)]
            end
          end

          def same_node_kind_and_name?(a, b)
            if a.is_a?(XML::Namespace) || b.is_a?(XML::Namespace)
              return a.is_a?(XML::Namespace) && b.is_a?(XML::Namespace) && a.prefix == b.prefix
            end
            return false unless a._node_type == b._node_type
            t = a._node_type
            if t == ELEMENT_NODE || t == ATTRIBUTE_NODE
              return false unless a._name == b._name
              ans = a._namespace
              bns = b._namespace
              (ans&.href || "") == (bns&.href || "")
            elsif t == PI_NODE
              a._name == b._name
            else
              true
            end
          end

          def count_preceding_siblings_matching(node, matcher)
            return 1 if node.is_a?(XML::Namespace)

            cnt = 1
            p = node._prev_sibling
            while p
              cnt += 1 if matcher.call(p)
              p = p._prev_sibling
            end
            cnt
          end

          def collect_nodes_up_to(cur, target, out)
            out << cur
            return true if cur.equal?(target)
            c = cur._first_child
            while c
              nt = c._node_type
              unless nt == DTD_NODE || nt == DOCUMENT_TYPE_NODE || nt == ELEMENT_DECL ||
                     nt == ATTRIBUTE_DECL || nt == ENTITY_DECL || nt == NOTATION_NODE
                return true if collect_nodes_up_to(c, target, out)
              end
              c = c._next_sibling
            end
            false
          end

          def format_number_list(numbers, fmt, gsep, gsize)
            # Tokenize format string into alternating non-alphanumeric separators and format tokens
            tokens = []
            seps = []
            i = 0
            chars = fmt.chars
            len = chars.length

            # Leading prefix separator
            buf = +""
            while i < len && !alnum_char?(chars[i])
              buf << chars[i]
              i += 1
            end
            prefix = buf

            while i < len
              tok = +""
              while i < len && alnum_char?(chars[i])
                tok << chars[i]
                i += 1
              end
              tokens << tok unless tok.empty?

              sep = +""
              while i < len && !alnum_char?(chars[i])
                sep << chars[i]
                i += 1
              end
              seps << sep
            end

            suffix = tokens.empty? ? "" : seps.pop
            tokens << "1" if tokens.empty?

            out = prefix.dup
            numbers.each_with_index do |num, idx|
              if idx > 0
                sep = seps[idx - 1] || seps[-1] || "."
                out << sep
              end
              tok = tokens[idx] || tokens[-1]
              out << format_single_number(num, tok, gsep, gsize)
            end
            out << suffix
            out
          end

          def alnum_char?(ch)
            ch =~ /\A[[:alnum:]]\z/
          end

          UNICODE_ZERO_DIGITS = [
            0x0660, 0x06F0, 0x0966, 0x09E6, 0x0A66, 0x0AE6, 0x0B66,
            0x0C66, 0x0CE6, 0x0D66, 0x0E50, 0x0ED0, 0x0F20,
          ].freeze

          def format_single_number(num, tok, gsep, gsize)
            case tok
            when "a"
              to_alpha(num, 97)
            when "A"
              to_alpha(num, 65)
            when "i"
              to_roman(num).downcase
            when "I"
              to_roman(num)
            else
              zero_cp = 48 # '0'
              first_cp = tok.ord
              if first_cp > 127
                UNICODE_ZERO_DIGITS.each do |z|
                  if first_cp == z || first_cp == z + 1
                    zero_cp = z
                    break
                  end
                end
              end
              s = num.to_s
              if tok.length > 1 && first_cp == zero_cp
                s = s.rjust(tok.length, "0")
              end
              if gsep && !gsep.empty? && gsize > 0 && s.length > gsize
                parts = []
                idx = s.length
                while idx > gsize
                  idx -= gsize
                  parts.unshift(s[idx, gsize])
                end
                parts.unshift(s[0, idx])
                s = parts.join(gsep)
              end
              if zero_cp != 48
                mapped = +""
                s.each_byte do |b|
                  mapped << ((b >= 48 && b <= 57) ? (zero_cp + (b - 48)).chr(Encoding::UTF_8) : b.chr)
                end
                mapped
              else
                s
              end
            end
          end

          def to_alpha(n, base)
            return n.to_s if n <= 0
            out = +""
            v = n
            while v > 0
              v -= 1
              out.prepend((base + (v % 26)).chr)
              v /= 26
            end
            out
          end

          ROMAN_TABLE = [
            [1000, "M"].freeze, [900, "CM"].freeze, [500, "D"].freeze, [400, "CD"].freeze,
            [100, "C"].freeze,  [90, "XC"].freeze,  [50, "L"].freeze,  [40, "XL"].freeze,
            [10, "X"].freeze,   [9, "IX"].freeze,   [5, "V"].freeze,   [4, "IV"].freeze, [1, "I"].freeze,
          ].freeze

          def to_roman(n)
            return n.to_s if n <= 0 || n >= 4000
            out = +""
            v = n
            ROMAN_TABLE.each do |val, sym|
              while v >= val
                out << sym
                v -= val
              end
            end
            out
          end

          # --- Helpers ---

          def eval_var_binding(select_ast, children, ns_map)
            if select_ast
              @ev.eval_in_xslt(select_ast, @current_node, @current_pos, @current_size, ns_map)
            elsif children && !children.empty?
              rtf_doc = XML::Document.new
              execute_instructions(children, rtf_doc)
              ResultTreeFragment.new(rtf_doc)
            else
              ""
            end
          end

          def eval_with_params(with_params)
            return nil if with_params.nil? || with_params.empty?
            map = {}
            i = 0
            len = with_params.length
            while i < len
              wp = with_params[i]
              map[wp.name] = eval_var_binding(wp.select_ast, wp.children, wp.ns_map)
              i += 1
            end
            map
          end

          def eval_body_to_string(children)
            return "" if children.nil? || children.empty?
            tmp_doc = XML::Document.new
            execute_instructions(children, tmp_doc)
            tmp_doc.content
          end

          def eval_avt(avt_or_str)
            return avt_or_str if avt_or_str.is_a?(String)
            parts = avt_or_str.parts
            ns_map = avt_or_str.ns_map
            buf = +""
            i = 0
            len = parts.length
            while i < len
              p = parts[i]
              if p.is_a?(String)
                buf << p
              else
                v = @ev.eval_in_xslt(p, @current_node, @current_pos, @current_size, ns_map)
                buf << @ev.to_string(v)
              end
              i += 1
            end
            buf
          end

          def apply_attribute_sets(set_names, elem, visited = nil)
            set_names.each do |name|
              aset = @compiled.attribute_sets[name]
              next unless aset
              visited ||= {}
              raise RuntimeError, "Circular xsl:attribute-set reference: #{name}" if visited[name]
              visited[name] = true
              begin
                apply_attribute_sets(aset.use_sets, elem, visited) unless aset.use_sets.empty?
                aset.attrs.each { |ainst| exec_attribute(ainst, elem) }
              ensure
                visited.delete(name)
              end
            end
          end

          def append_text(out, str, doe)
            return if str.nil? || str.empty?
            check_result_tree!(out)
            name = doe ? TEXTNOENC_NAME : "text"
            last = out._last_child
            if last && last._node_type == TEXT_NODE && last._name == name
              cur = last._content
              if cur.frozen?
                last._content = "#{cur}#{str}"
              else
                cur << str
              end
            else
              txt = if doe
                Pure::Serializer::TextNoEnc.allocate._init_node(out.document, TEXT_NODE, name, str.dup, 0)
              else
                XML::Text.allocate._init_node(out.document, TEXT_NODE, name, str.dup, 0)
              end
              out._append_child_fast(txt)
            end
          end

          def collect_xpath_children(node)
            return [] unless node.is_a?(XML::Node)

            out = []
            c = node._first_child
            while c
              nt = c._node_type
              unless nt == DTD_NODE || nt == DOCUMENT_TYPE_NODE || nt == ELEMENT_DECL ||
                     nt == ATTRIBUTE_DECL || nt == ENTITY_DECL || nt == NOTATION_NODE
                out << c
              end
              c = c._next_sibling
            end
            out
          end

          def ensure_ns_def(elem, prefix, uri)
            return elem.document._xml_namespace if prefix == "xml" || uri == XML_NS

            # Check if an identical declaration is already in scope on elem or its ancestors
            existing = elem._lookup_namespace(prefix)
            return existing if existing && existing.href == uri

            # Add declaration on elem itself
            ns = XML::Namespace.new(elem.document, prefix, uri)
            defs = elem._ns_defs
            if defs
              # Replace if same prefix already declared directly on elem
              i = 0
              while i < defs.length
                if defs[i].prefix == prefix
                  defs[i] = ns
                  return ns
                end
                i += 1
              end
              defs << ns
            else
              elem._ns_defs = [ns]
            end
            ns
          end

          def find_prefix_for_uri(elem, uri)
            cur = elem
            while cur && cur._node_type == ELEMENT_NODE
              if (defs = cur._ns_defs)
                defs.each do |d|
                  return d.prefix if d.prefix && d.href == uri
                end
              end
              cur = cur._parent
            end
            nil
          end

          def collect_in_scope_namespaces(elem)
            map = {}
            chain = []
            cur = elem
            while cur && cur._node_type == ELEMENT_NODE
              chain << cur
              cur = cur._parent
            end
            i = chain.length - 1
            while i >= 0
              if (defs = chain[i]._ns_defs)
                defs.each do |d|
                  if d.href.nil? || d.href.empty?
                    map.delete(d.prefix)
                  else
                    map[d.prefix] = d.href
                  end
                end
              end
              i -= 1
            end
            map
          end

          def set_element_attr(elem, local, prefix, ns_uri, val)
            ns_obj = nil
            if ns_uri && !ns_uri.empty?
              if prefix == "xml" || ns_uri == XML_NS
                ns_obj = elem.document._xml_namespace
              else
                # Ensure prefix doesn't clash with a different URI on elem
                existing = elem._lookup_namespace(prefix)
                if existing && existing.href != ns_uri
                  @synth_ns_counter += 1
                  prefix = "ns_#{@synth_ns_counter}"
                end
                ns_obj = ensure_ns_def(elem, prefix, ns_uri)
              end
            end

            # Overwrite existing attribute with same (local, ns_uri) or append
            doc = elem._document
            if doc && !doc._has_ctrl_attr? && val && (!val.frozen? || val.byteindex("\n") || val.byteindex("\t") || val.byteindex("\r"))
              doc._mark_has_ctrl_attr
            end
            attrs = elem._attrs
            if attrs
              i = 0
              alen = attrs.length
              while i < alen
                ans = attrs[i + 2]
                auri = ans ? ans.href : nil
                if attrs[i] == local && auri == ns_uri
                  attrs[i + 1] = val
                  attrs[i + 2] = ns_obj
                  if (aobj = attrs[i + 3])
                    aobj._content = val
                    aobj._namespace = ns_obj
                  end
                  return
                end
                i += 4
              end
              attrs.push(local, val, ns_obj, nil)
            else
              elem._attrs = [local, val, ns_obj, nil]
            end
          end
        end
      end
    end
  end
end
