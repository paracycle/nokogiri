# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      # W3C XSLT 1.0 Section 16 <xsl:output> serializer supporting method="xml|html|text",
      # version, encoding, omit-xml-declaration, standalone, doctype-public, doctype-system,
      # cdata-section-elements, indent, and disable-output-escaping (textnoenc).
      module Serializer
        ELEMENT_NODE       = XML::Node::ELEMENT_NODE
        TEXT_NODE          = XML::Node::TEXT_NODE
        CDATA_SECTION_NODE = XML::Node::CDATA_SECTION_NODE
        COMMENT_NODE       = XML::Node::COMMENT_NODE
        PI_NODE            = XML::Node::PI_NODE
        DTD_NODE           = XML::Node::DTD_NODE
        DOCUMENT_FRAG_NODE = XML::Node::DOCUMENT_FRAG_NODE

        TEXTNOENC_NAME = Pure::Serializer::TEXTNOENC_NAME

        HTML_VOID_ELEMENTS = {
          "area" => true, "base" => true, "basefont" => true, "br" => true,
          "col" => true, "frame" => true, "hr" => true, "img" => true,
          "input" => true, "isindex" => true, "link" => true, "meta" => true,
          "param" => true,
        }.freeze

        HTML_RAW_ELEMENTS = {
          "script" => true, "style" => true,
        }.freeze

        HTML_BOOLEAN_ATTRS = {
          "checked" => true, "compact" => true, "declare" => true, "defer" => true,
          "disabled" => true, "ismap" => true, "multiple" => true, "nohref" => true,
          "noresize" => true, "noshade" => true, "nowrap" => true, "readonly" => true,
          "selected" => true,
        }.freeze

        class << self
          def serialize(doc, output_spec)
            method = output_spec.method
            if method.nil?
              method = (doc.html? || Processor.html_result_tree?(doc)) ? "html" : "xml"
            end

            out = case method
            when "text"
              serialize_text(doc)
            when "html"
              HtmlWriter.new(output_spec).serialize(doc)
            else # "xml" (and fallback for QName methods)
              XmlWriter.new(output_spec).serialize(doc)
            end

            enc_name = output_spec.encoding
            return out if enc_name.nil? || enc_name.empty?
            transcode_output(out, enc_name, method)
          end

          private

          def serialize_text(doc)
            buf = +""
            collect_text(doc, buf)
            buf
          end

          def collect_text(node, buf)
            cur = node._first_child
            while cur
              nt = cur._node_type
              if nt == TEXT_NODE || nt == CDATA_SECTION_NODE
                s = cur._content
                buf << s if s && !s.empty?
              elsif nt == ELEMENT_NODE || nt == DOCUMENT_FRAG_NODE
                fc = cur._first_child
                if fc
                  cur = fc
                  next
                end
              end
              while true
                nxt = cur._next_sibling
                if nxt
                  cur = nxt
                  break
                end
                par = cur._parent
                return if par.nil? || par.equal?(node)
                cur = par
              end
            end
          end

          def transcode_output(str, enc_name, method)
            return str if enc_name.nil? || enc_name.empty?
            return str if enc_name.casecmp?("UTF-8") || enc_name.casecmp?("UTF8")

            enc = EncodingHandler.resolve_encoding(enc_name)
            return str unless enc && str.encoding != enc

            if method == "text"
              str.encode(enc, undef: :replace, invalid: :replace)
            else
              str.encode(enc, fallback: ->(ch) { "&##{ch.ord};" })
            end
          rescue Encoding::ConverterNotFoundError, Encoding::UndefinedConversionError
            str
          end
        end

        class XmlWriter
          MAX_RECURSION_DEPTH = 128

          def initialize(spec)
            @spec        = spec
            @buf         = "".dup
            @indent      = spec.indent == "yes"
            @cdata_elems = spec.cdata_section_elements
            @has_cdata   = !@cdata_elems.empty?
          end

          def serialize(doc)
            buf = @buf
            unless @spec.omit_xml_declaration == "yes"
              buf << '<?xml version="'
              buf << (@spec.version || "1.0")
              buf << '"'
              if (enc = @spec.encoding) && !enc.empty?
                buf << ' encoding="'
                buf << enc
                buf << '"'
              end
              if (sa = @spec.standalone) && !sa.empty?
                buf << ' standalone="'
                buf << sa
                buf << '"'
              end
              buf << "?>\n"
            end

            root = doc.root
            if root && (@spec.doctype_system || @spec.doctype_public)
              write_doctype(root, @spec.doctype_public, @spec.doctype_system)
            end

            c = doc._first_child
            has_content = false
            while c
              nt = c._node_type
              unless nt == DTD_NODE
                write_node(c, 0, false)
                has_content = true
              end
              c = c._next_sibling
            end
            buf << "\n" if has_content && !buf.end_with?("\n")
            buf
          end

          private

          def write_doctype(root, pub, sys)
            buf = @buf
            buf << "<!DOCTYPE "
            ns = root._namespace
            if ns && ns.prefix
              buf << ns.prefix
              buf << ":"
            end
            buf << root._name
            if pub
              buf << ' PUBLIC "'
              buf << pub
              buf << '"'
              if sys
                buf << ' "'
                buf << sys
                buf << '"'
              end
            elsif sys
              buf << ' SYSTEM "'
              buf << sys
              buf << '"'
            end
            buf << ">\n"
          end

          def write_node(node, depth, in_cdata_elem)
            nt = node._node_type
            if nt == ELEMENT_NODE
              write_element(node, depth)
            elsif nt == TEXT_NODE
              s = node._content
              return if s.nil? || s.empty?
              if node._name.equal?(TEXTNOENC_NAME)
                @buf << s
              elsif in_cdata_elem
                write_cdata(s)
              else
                Pure::Serializer.escape_text_into(@buf, s)
              end
            elsif nt == CDATA_SECTION_NODE
              s = node._content
              write_cdata(s) if s && !s.empty?
            elsif nt == COMMENT_NODE
              @buf << "<!--"
              s = node._content
              @buf << s if s
              @buf << "-->"
            elsif nt == PI_NODE
              @buf << "<?"
              @buf << node._name
              s = node._content
              if s && !s.empty?
                @buf << " "
                @buf << s
              end
              @buf << "?>"
            end
          end

          def write_cdata(str)
            @buf << "<![CDATA["
            if str.include?("]]>")
              @buf << str.gsub("]]>", "]]]]><![CDATA[>")
            else
              @buf << str
            end
            @buf << "]]>"
          end

          def write_element(elem, depth)
            if depth >= MAX_RECURSION_DEPTH
              write_element_iterative(elem, depth)
              return
            end
            buf = @buf
            buf << "<"
            ns = elem._namespace
            prefix = ns ? ns.prefix : nil
            name = elem._name
            if prefix
              buf << prefix
              buf << ":"
            end
            buf << name

            if (defs = elem._ns_defs)
              write_ns_defs(elem, defs)
            end
            if (attrs = elem._attrs)
              write_attrs(attrs)
            end

            first = elem._first_child
            if first.nil?
              buf << "/>"
              return
            end

            buf << ">"

            cdata_child = false
            if @has_cdata
              exp = XSLT.expanded_name(ns&.href, name)
              cdata_child = @cdata_elems.key?(exp)
            end

            should_indent = false
            if @indent
              should_indent = true
              c = first
              while c
                ct = c._node_type
                if ct == TEXT_NODE || ct == CDATA_SECTION_NODE
                  should_indent = false
                  break
                end
                c = c._next_sibling
              end
            end

            next_depth = depth + 1
            if should_indent
              c = first
              while c
                buf << "\n"
                k = 0
                while k < next_depth
                  buf << "  "
                  k += 1
                end
                write_node(c, next_depth, cdata_child)
                c = c._next_sibling
              end
              buf << "\n"
              k = 0
              while k < depth
                buf << "  "
                k += 1
              end
            else
              c = first
              while c
                write_node(c, next_depth, cdata_child)
                c = c._next_sibling
              end
            end

            buf << "</"
            if prefix
              buf << prefix
              buf << ":"
            end
            buf << name
            buf << ">"
          end

          def write_element_iterative(root_elem, root_depth)
            buf = @buf
            stack = []
            cur = root_elem
            cur_depth = root_depth
            cur_cdata = false
            cur_indent = false

            while true
              if cur
                if cur_indent
                  buf << "\n"
                  ind_n = cur_depth > 30 ? 30 : cur_depth
                  k = 0
                  while k < ind_n
                    buf << "  "
                    k += 1
                  end
                end

                nt = cur._node_type
                if nt == ELEMENT_NODE
                  buf << "<"
                  ns = cur._namespace
                  prefix = ns ? ns.prefix : nil
                  name = cur._name
                  if prefix
                    buf << prefix
                    buf << ":"
                  end
                  buf << name
                  if (defs = cur._ns_defs)
                    write_ns_defs(cur, defs)
                  end
                  if (attrs = cur._attrs)
                    write_attrs(attrs)
                  end
                  first = cur._first_child
                  if first.nil?
                    buf << "/>"
                  else
                    buf << ">"
                    cdata_child = false
                    if @has_cdata
                      exp = XSLT.expanded_name(ns&.href, name)
                      cdata_child = @cdata_elems.key?(exp)
                    end
                    should_indent = false
                    if @indent
                      should_indent = true
                      sc = first
                      while sc
                        ct = sc._node_type
                        if ct == TEXT_NODE || ct == CDATA_SECTION_NODE
                          should_indent = false
                          break
                        end
                        sc = sc._next_sibling
                      end
                    end
                    nxt = stack.empty? ? nil : cur._next_sibling
                    stack.push([nxt, prefix, name, cur_depth, cur_cdata, cur_indent])
                    cur = first
                    cur_depth += 1
                    cur_cdata = cdata_child
                    cur_indent = should_indent
                    next
                  end
                else
                  write_node(cur, cur_depth, cur_cdata)
                end

                break if stack.empty?
                cur = cur._next_sibling
              else
                break if stack.empty?
                nxt, prefix, name, parent_depth, parent_cdata, parent_indent = stack.pop
                if cur_indent
                  buf << "\n"
                  ind_n = parent_depth > 30 ? 30 : parent_depth
                  k = 0
                  while k < ind_n
                    buf << "  "
                    k += 1
                  end
                end
                buf << "</"
                if prefix
                  buf << prefix
                  buf << ":"
                end
                buf << name
                buf << ">"
                break if stack.empty?
                cur = nxt
                cur_depth = parent_depth
                cur_cdata = parent_cdata
                cur_indent = parent_indent
              end
            end
          end

          def write_ns_defs(elem, defs)
            buf = @buf
            parent = elem._parent
            i = 0
            len = defs.length
            while i < len
              d = defs[i]
              dp = d.prefix
              dh = d.href
              if parent && parent._node_type == ELEMENT_NODE
                anc = parent._lookup_namespace(dp)
                if anc && anc.href == dh
                  i += 1
                  next
                end
              end
              if dp
                buf << " xmlns:"
                buf << dp
                buf << '="'
              else
                buf << ' xmlns="'
              end
              Pure::Serializer.escape_attr_into(buf, dh) if dh && !dh.empty?
              buf << '"'
              i += 1
            end
          end

          def write_attrs(attrs)
            buf = @buf
            i = 0
            len = attrs.length
            while i < len
              buf << " "
              ans = attrs[i + 2]
              if ans && (ap = ans.prefix)
                buf << ap
                buf << ":"
              end
              buf << attrs[i]
              buf << '="'
              av = attrs[i + 1]
              Pure::Serializer.escape_attr_into(buf, av) if av && !av.empty?
              buf << '"'
              i += 4
            end
          end
        end

        class HtmlWriter
          MAX_RECURSION_DEPTH = 128

          def initialize(spec)
            @spec   = spec
            @buf    = "".dup
            @indent = spec.indent != "no"
          end

          def serialize(doc)
            buf = @buf
            root = doc.root
            if root && (@spec.doctype_public || @spec.doctype_system)
              buf << "<!DOCTYPE "
              buf << root._name
              if @spec.doctype_public
                buf << ' PUBLIC "'
                buf << @spec.doctype_public
                buf << '"'
                if @spec.doctype_system
                  buf << ' "'
                  buf << @spec.doctype_system
                  buf << '"'
                end
              elsif @spec.doctype_system
                buf << ' SYSTEM "'
                buf << @spec.doctype_system
                buf << '"'
              end
              buf << ">\n"
            end

            c = doc._first_child
            has_content = false
            while c
              nt = c._node_type
              unless nt == DTD_NODE
                write_node(c, 0, false)
                has_content = true
              end
              c = c._next_sibling
            end
            buf << "\n" if has_content && !buf.end_with?("\n")
            buf
          end

          private

          def write_node(node, depth, raw_text)
            nt = node._node_type
            if nt == ELEMENT_NODE
              write_element(node, depth)
            elsif nt == TEXT_NODE || nt == CDATA_SECTION_NODE
              s = node._content
              return if s.nil? || s.empty?
              if raw_text || node._name.equal?(TEXTNOENC_NAME)
                @buf << s
              else
                Pure::Serializer.escape_text_into(@buf, s)
              end
            elsif nt == COMMENT_NODE
              @buf << "<!--"
              s = node._content
              @buf << s if s
              @buf << "-->"
            elsif nt == PI_NODE
              @buf << "<?"
              @buf << node._name
              s = node._content
              if s && !s.empty?
                @buf << " "
                @buf << s
              end
              @buf << ">"
            end
          end

          def has_upper_ascii?(str)
            i = 0
            len = str.bytesize
            while i < len
              b = str.getbyte(i)
              return true if b >= 65 && b <= 90
              i += 1
            end
            false
          end

          def write_element(elem, depth)
            if depth >= MAX_RECURSION_DEPTH
              write_element_iterative(elem, depth)
              return
            end
            buf = @buf
            ns = elem._namespace
            in_html_ns = ns.nil? || ns.href.nil? || ns.href.empty?
            prefix = ns ? ns.prefix : nil
            name = elem._name

            buf << "<"
            if prefix
              buf << prefix
              buf << ":"
            end
            buf << name

            if (defs = elem._ns_defs)
              write_ns_defs(elem, defs)
            end
            if (attrs = elem._attrs)
              write_attrs(attrs, in_html_ns)
            end
            buf << ">"

            # HTML4 void elements have no closing tag
            if in_html_ns
              return if HTML_VOID_ELEMENTS[name] || (has_upper_ascii?(name) && HTML_VOID_ELEMENTS[name.downcase])
            end

            first = elem._first_child
            if first
              raw_child = in_html_ns && (HTML_RAW_ELEMENTS[name] || (has_upper_ascii?(name) && HTML_RAW_ELEMENTS[name.downcase]))
              should_indent = false
              if @indent && !raw_child
                should_indent = true
                c = first
                while c
                  ct = c._node_type
                  if ct == TEXT_NODE || ct == CDATA_SECTION_NODE
                    should_indent = false
                    break
                  end
                  c = c._next_sibling
                end
              end

              if should_indent
                c = first
                while c
                  buf << "\n"
                  write_node(c, depth + 1, raw_child)
                  c = c._next_sibling
                end
                buf << "\n"
              else
                c = first
                while c
                  write_node(c, depth + 1, raw_child)
                  c = c._next_sibling
                end
              end
            end

            buf << "</"
            if prefix
              buf << prefix
              buf << ":"
            end
            buf << name
            buf << ">"
          end

          def write_element_iterative(root_elem, root_depth)
            buf = @buf
            stack = []
            cur = root_elem
            cur_depth = root_depth
            cur_raw = false
            cur_indent = false

            while true
              if cur
                buf << "\n" if cur_indent
                nt = cur._node_type
                if nt == ELEMENT_NODE
                  ns = cur._namespace
                  in_html_ns = ns.nil? || ns.href.nil? || ns.href.empty?
                  prefix = ns ? ns.prefix : nil
                  name = cur._name
                  buf << "<"
                  if prefix
                    buf << prefix
                    buf << ":"
                  end
                  buf << name
                  if (defs = cur._ns_defs)
                    write_ns_defs(cur, defs)
                  end
                  if (attrs = cur._attrs)
                    write_attrs(attrs, in_html_ns)
                  end
                  buf << ">"

                  is_void = in_html_ns && (HTML_VOID_ELEMENTS[name] || (has_upper_ascii?(name) && HTML_VOID_ELEMENTS[name.downcase]))
                  unless is_void
                    first = cur._first_child
                    if first
                      raw_child = in_html_ns && (HTML_RAW_ELEMENTS[name] || (has_upper_ascii?(name) && HTML_RAW_ELEMENTS[name.downcase]))
                      should_indent = false
                      if @indent && !raw_child
                        should_indent = true
                        sc = first
                        while sc
                          ct = sc._node_type
                          if ct == TEXT_NODE || ct == CDATA_SECTION_NODE
                            should_indent = false
                            break
                          end
                          sc = sc._next_sibling
                        end
                      end
                      nxt = stack.empty? ? nil : cur._next_sibling
                      stack.push([nxt, prefix, name, cur_depth, cur_raw, cur_indent])
                      cur = first
                      cur_depth += 1
                      cur_raw = raw_child
                      cur_indent = should_indent
                      next
                    else
                      buf << "</"
                      if prefix
                        buf << prefix
                        buf << ":"
                      end
                      buf << name
                      buf << ">"
                    end
                  end
                else
                  write_node(cur, cur_depth, cur_raw)
                end

                break if stack.empty?
                cur = cur._next_sibling
              else
                break if stack.empty?
                nxt, prefix, name, parent_depth, parent_raw, parent_indent = stack.pop
                buf << "\n" if cur_indent
                buf << "</"
                if prefix
                  buf << prefix
                  buf << ":"
                end
                buf << name
                buf << ">"
                break if stack.empty?
                cur = nxt
                cur_depth = parent_depth
                cur_raw = parent_raw
                cur_indent = parent_indent
              end
            end
          end

          def write_ns_defs(elem, defs)
            buf = @buf
            parent = elem._parent
            defs.each do |d|
              dp = d.prefix
              dh = d.href
              if parent && parent._node_type == ELEMENT_NODE
                anc = parent._lookup_namespace(dp)
                next if anc && anc.href == dh
              end
              if dp
                buf << " xmlns:"
                buf << dp
                buf << '="'
              else
                buf << ' xmlns="'
              end
              Pure::Serializer.escape_attr_into(buf, dh) if dh && !dh.empty?
              buf << '"'
            end
          end

          def write_attrs(attrs, in_html_ns)
            buf = @buf
            i = 0
            len = attrs.length
            while i < len
              aname = attrs[i]
              av    = attrs[i + 1]
              ans   = attrs[i + 2]
              buf << " "
              if ans && (ap = ans.prefix)
                buf << ap
                buf << ":"
              end
              buf << aname
              if in_html_ns && ans.nil? &&
                  (HTML_BOOLEAN_ATTRS[aname] || (has_upper_ascii?(aname) && HTML_BOOLEAN_ATTRS[aname.downcase])) &&
                  av.casecmp?(aname)
                # HTML boolean attribute minimization
              else
                buf << '="'
                escape_html_attr(buf, av) if av && !av.empty?
                buf << '"'
              end
              i += 4
            end
          end

          def escape_html_attr(buf, str)
            len = str.bytesize
            seg = 0
            i = 0
            while i < len
              b = str.getbyte(i)
              if b == 38 || b == 34 # & or " (HTML allows < and > in attr values)
                buf << str.byteslice(seg, i - seg) if i > seg
                buf << (b == 38 ? "&amp;" : "&quot;")
                seg = i + 1
              end
              i += 1
            end
            buf << str.byteslice(seg, len - seg) if seg < len
          end
        end
      end
    end
  end
end
