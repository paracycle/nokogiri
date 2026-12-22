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
        ENTITY_REF_NODE    = XML::Node::ENTITY_REF_NODE
        COMMENT_NODE       = XML::Node::COMMENT_NODE
        PI_NODE            = XML::Node::PI_NODE
        DTD_NODE           = XML::Node::DTD_NODE
        DOCUMENT_FRAG_NODE = XML::Node::DOCUMENT_FRAG_NODE

        TEXTNOENC_NAME = Pure::Serializer::TEXTNOENC_NAME

        XHTML_NS = "http://www.w3.org/1999/xhtml".freeze

        XHTML_PUBLIC_IDS = {
          "-//W3C//DTD XHTML 1.0 Strict//EN"       => true,
          "-//W3C//DTD XHTML 1.0 Transitional//EN" => true,
          "-//W3C//DTD XHTML 1.0 Frameset//EN"     => true,
        }.freeze

        XHTML_SYSTEM_IDS = {
          "http://www.w3.org/TR/xhtml1/DTD/xhtml1-strict.dtd"       => true,
          "http://www.w3.org/TR/xhtml1/DTD/xhtml1-transitional.dtd" => true,
          "http://www.w3.org/TR/xhtml1/DTD/xhtml1-frameset.dtd"     => true,
        }.freeze

        # libxml2 xmlsave.c xhtmlIsEmpty() exact element set
        XHTML_EMPTY_ELEMENTS = {
          "area" => true, "base" => true, "basefont" => true, "br" => true,
          "col" => true, "frame" => true, "hr" => true, "img" => true,
          "input" => true, "isindex" => true, "link" => true, "meta" => true,
          "param" => true,
        }.freeze

        HTML_VOID_ELEMENTS = {
          "area" => true, "base" => true, "basefont" => true, "br" => true,
          "col" => true, "embed" => true, "frame" => true, "hr" => true,
          "img" => true, "input" => true, "isindex" => true, "link" => true,
          "meta" => true, "param" => true,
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

        HTML_NON_INLINE_ELEMENTS = Pure::Html4Serializer::NON_INLINE_ELEMENTS

        HTML_URI_ATTRS = {
          "href" => true, "action" => true, "src" => true,
        }.freeze

        # Exact libxslt xsltHTMLVersions table (libxslt/transform.c)
        HTML_VERSION_DOCTYPES = {
          "5"          => [nil, "about:legacy-compat"].freeze,
          "4.01frame"  => ["-//W3C//DTD HTML 4.01 Frameset//EN", "http://www.w3.org/TR/1999/REC-html401-19991224/frameset.dtd"].freeze,
          "4.01strict" => ["-//W3C//DTD HTML 4.01//EN", "http://www.w3.org/TR/1999/REC-html401-19991224/strict.dtd"].freeze,
          "4.01trans"  => ["-//W3C//DTD HTML 4.01 Transitional//EN", "http://www.w3.org/TR/1999/REC-html401-19991224/loose.dtd"].freeze,
          "4.01"       => ["-//W3C//DTD HTML 4.01 Transitional//EN", "http://www.w3.org/TR/1999/REC-html401-19991224/loose.dtd"].freeze,
          "4.0strict"  => ["-//W3C//DTD HTML 4.01//EN", "http://www.w3.org/TR/html4/strict.dtd"].freeze,
          "4.0trans"   => ["-//W3C//DTD HTML 4.01 Transitional//EN", "http://www.w3.org/TR/html4/loose.dtd"].freeze,
          "4.0frame"   => ["-//W3C//DTD HTML 4.01 Frameset//EN", "http://www.w3.org/TR/html4/frameset.dtd"].freeze,
          "4.0"        => ["-//W3C//DTD HTML 4.01 Transitional//EN", "http://www.w3.org/TR/html4/loose.dtd"].freeze,
          "3.2"        => ["-//W3C//DTD HTML 3.2//EN", nil].freeze,
        }.freeze

        HEX_UPPER = "0123456789ABCDEF".freeze

        class << self
          def serialize(doc, output_spec)
            # Match libxslt xsltSaveResultTo: empty result tree (or DTD-only) serializes to ""
            return +"" unless has_non_dtd_children?(doc)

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

          def has_non_dtd_children?(doc)
            c = doc._first_child
            while c
              return true unless c._node_type == DTD_NODE
              c = c._next_sibling
            end
            false
          end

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

            out = if method == "text"
              str.encode(enc, undef: :replace, invalid: :replace)
            else
              str.encode(enc, fallback: ->(ch) { "&##{ch.ord};" })
            end
            # Native Nokogiri wraps xsltSaveResultToString bytes via NOKOGIRI_STR_NEW (UTF-8 tagged).
            out.force_encoding(Encoding::UTF_8)
          rescue Encoding::ConverterNotFoundError, Encoding::UndefinedConversionError
            str
          end
        end

        class XmlWriter
          MAX_RECURSION_DEPTH = 128

          def initialize(spec)
            @spec             = spec
            @buf              = "".dup
            @indent           = (spec.indent == "yes")
            @emit_trailing_nl = (spec.indent != "no")
            @cdata_elems      = spec.cdata_section_elements
            @has_cdata        = !@cdata_elems.empty?
            @is_xhtml         = xhtml_doctype?(spec.doctype_public, spec.doctype_system)
          end

          def xhtml_doctype?(pub, sys)
            (pub && XHTML_PUBLIC_IDS[pub]) || (sys && XHTML_SYSTEM_IDS[sys]) ? true : false
          end

          def xhtml_empty_elem?(ns, name)
            return false unless @is_xhtml
            return false if ns && ns.href != XHTML_NS
            XHTML_EMPTY_ELEMENTS[name] ? true : false
          end

          def xhtml_head_needs_meta?(elem, ns, name)
            return false unless @is_xhtml && name == "head"
            return false if ns && ns.href != XHTML_NS
            c = elem._first_child
            while c
              if c._node_type == ELEMENT_NODE && c._name == "meta"
                cns = c._namespace
                if cns.nil? || cns.href == XHTML_NS
                  attrs = c._attrs
                  if attrs
                    i = 0
                    while i < attrs.length
                      if attrs[i + 2].nil? && attrs[i] == "http-equiv" &&
                         (attrs[i + 1] || "").strip.casecmp?("Content-Type")
                        return false
                      end
                      i += 4
                    end
                  end
                end
              end
              c = c._next_sibling
            end
            true
          end

          def xhtml_meta_tag
            enc = (@spec.encoding && !@spec.encoding.empty?) ? @spec.encoding : "UTF-8"
            "<meta http-equiv=\"Content-Type\" content=\"text/html; charset=#{enc}\" />"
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
            while c
              nt = c._node_type
              unless nt == DTD_NODE
                write_node(c, 0, false, @indent)
                if @emit_trailing_nl && nt == COMMENT_NODE && c._next_sibling
                  buf << "\n"
                end
              end
              c = c._next_sibling
            end
            buf << "\n" if @emit_trailing_nl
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
            buf << ">"
            buf << "\n" if @emit_trailing_nl
          end

          def write_node(node, depth, in_cdata_elem, indent_enabled, active_def_ns = nil)
            nt = node._node_type
            if nt == ELEMENT_NODE
              write_element(node, depth, indent_enabled, active_def_ns)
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

          def write_element(elem, depth, indent_enabled, active_def_ns = nil)
            if depth >= MAX_RECURSION_DEPTH
              write_element_iterative(elem, depth, indent_enabled)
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

            next_def_ns = active_def_ns
            has_explicit_def = false
            if (defs = elem._ns_defs)
              write_ns_defs(elem, defs)
              defs.each do |d|
                if d.prefix.nil? || d.prefix.empty?
                  has_explicit_def = true
                  next_def_ns = (d.href && !d.href.empty?) ? d.href : nil
                end
              end
            end
            # Undeclare inherited default namespace if element itself is in no namespace
            if ns.nil? && !has_explicit_def && active_def_ns && !active_def_ns.empty?
              buf << ' xmlns=""'
              next_def_ns = nil
            end
            if (attrs = elem._attrs)
              write_attrs(attrs)
            end

            add_meta = xhtml_head_needs_meta?(elem, ns, name)
            first = elem._first_child
            if first.nil?
              if @is_xhtml
                if !add_meta && xhtml_empty_elem?(ns, name)
                  buf << " />"
                else
                  buf << ">"
                  if add_meta
                    if indent_enabled
                      buf << "\n"
                      ind_n = (depth + 1) > 30 ? 30 : (depth + 1)
                      ind_n.times { buf << "  " }
                    end
                    buf << xhtml_meta_tag
                    if indent_enabled
                      buf << "\n"
                      p_ind = depth > 30 ? 30 : depth
                      p_ind.times { buf << "  " }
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
              else
                buf << "/>"
              end
              return
            end

            buf << ">"

            cdata_child = false
            if @has_cdata
              exp = XSLT.expanded_name(ns&.href, name)
              cdata_child = @cdata_elems.key?(exp)
            end

            # Match libxml2 xmlsave.c: if an element has any text/cdata/entity-ref child,
            # disable formatting for this element AND its entire subtree (unformattedNode).
            should_indent = false
            if indent_enabled
              should_indent = true
              c = first
              while c
                ct = c._node_type
                if ct == TEXT_NODE || ct == CDATA_SECTION_NODE || ct == ENTITY_REF_NODE
                  should_indent = false
                  break
                end
                c = c._next_sibling
              end
            end

            next_depth = depth + 1
            if should_indent
              ind_n = next_depth > 30 ? 30 : next_depth
              if add_meta
                buf << "\n"
                k = 0
                while k < ind_n
                  buf << "  "
                  k += 1
                end
                buf << xhtml_meta_tag
              end
              c = first
              while c
                buf << "\n"
                k = 0
                while k < ind_n
                  buf << "  "
                  k += 1
                end
                write_node(c, next_depth, cdata_child, true, next_def_ns)
                c = c._next_sibling
              end
              buf << "\n"
              p_ind = depth > 30 ? 30 : depth
              k = 0
              while k < p_ind
                buf << "  "
                k += 1
              end
            else
              buf << xhtml_meta_tag if add_meta
              c = first
              while c
                write_node(c, next_depth, cdata_child, false, next_def_ns)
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

          def write_element_iterative(root_elem, root_depth, root_indent_enabled)
            buf = @buf
            stack = []
            cur = root_elem
            cur_depth = root_depth
            cur_cdata = false
            cur_indent = false
            cur_indent_enabled = root_indent_enabled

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
                    if cur_indent_enabled
                      should_indent = true
                      sc = first
                      while sc
                        ct = sc._node_type
                        if ct == TEXT_NODE || ct == CDATA_SECTION_NODE || ct == ENTITY_REF_NODE
                          should_indent = false
                          break
                        end
                        sc = sc._next_sibling
                      end
                    end
                    nxt = stack.empty? ? nil : cur._next_sibling
                    stack.push([nxt, prefix, name, cur_depth, cur_cdata, cur_indent, cur_indent_enabled])
                    cur = first
                    cur_depth += 1
                    cur_cdata = cdata_child
                    cur_indent = should_indent
                    cur_indent_enabled = should_indent
                    next
                  end
                else
                  write_node(cur, cur_depth, cur_cdata, cur_indent_enabled)
                end

                break if stack.empty?
                cur = cur._next_sibling
              else
                break if stack.empty?
                nxt, prefix, name, parent_depth, parent_cdata, parent_indent, parent_indent_enabled = stack.pop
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
                cur_indent_enabled = parent_indent_enabled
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
            @spec              = spec
            @buf               = "".dup
            @indent            = (spec.indent != "no")
            @meta_prepend_head = nil
            @meta_enc          = nil
            @meta_update_nodes = nil
          end

          def serialize(doc)
            buf = @buf
            prepare_meta_encoding(doc)

            root = doc.root
            pub = @spec.doctype_public
            sys = @spec.doctype_system
            if pub.nil? && sys.nil? && @spec.version
              if (ids = HTML_VERSION_DOCTYPES[@spec.version.downcase])
                pub, sys = ids
              end
            end

            if root && (pub || sys)
              buf << "<!DOCTYPE "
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
              elsif sys && sys != "about:legacy-compat"
                buf << ' SYSTEM "'
                buf << sys
                buf << '"'
              end
              buf << ">\n"
            end

            c = doc._first_child
            while c
              nt = c._node_type
              write_node(c, 0, false, nil) unless nt == DTD_NODE
              c = c._next_sibling
            end
            buf << "\n"
            buf
          end

          private

          def prepare_meta_encoding(doc)
            enc = (@spec.encoding && !@spec.encoding.empty?) ? @spec.encoding : "UTF-8"

            # Match libxml2 htmlFindHead(doc): first element child matching "html", then "head" (case-insensitive)
            html_el = find_first_elem_ci(doc, "html")
            return unless html_el

            head_el = find_first_elem_ci(html_el, "head")
            return unless head_el

            found = false
            update_enc = enc.casecmp?("HTML") ? "ASCII" : enc
            m = head_el._first_child
            while m
              if m._node_type == ELEMENT_NODE && m._name.casecmp?("meta")
                upd = match_meta_encoding_attr(m, update_enc)
                if upd
                  found = true
                  (@meta_update_nodes ||= {}.compare_by_identity)[m] = upd
                end
              end
              m = m._next_sibling
            end

            unless found
              @meta_prepend_head = head_el
              @meta_enc = enc
            end
          end

          def find_first_elem_ci(parent, target)
            c = parent._first_child
            while c
              return c if c._node_type == ELEMENT_NODE && c._name.casecmp?(target)
              c = c._next_sibling
            end
            nil
          end

          # Match libxml2 htmlParseMetaEncoding / htmlFindMetaEncodingAttr
          def match_meta_encoding_attr(meta_el, new_enc)
            attrs = meta_el._attrs
            return nil unless attrs

            is_ct = false
            content_idx = nil
            content_val = nil
            i = 0
            len = attrs.length
            while i < len
              if attrs[i + 2].nil?
                an = attrs[i]
                if an.casecmp?("charset")
                  val = attrs[i + 1] || ""
                  new_val = val.sub(/\A(\s*).*?(\s*)\z/m, "\\1#{new_enc}\\2")
                  return [i, new_val]
                elsif an.casecmp?("http-equiv")
                  v = (attrs[i + 1] || "").strip
                  is_ct = true if v.casecmp?("Content-Type")
                elsif an.casecmp?("content")
                  content_idx = i
                  content_val = attrs[i + 1] || ""
                end
              end
              i += 4
            end

            if is_ct && content_idx && content_val
              if content_val =~ /(charset\s*=\s*)(?:"(\s*)([^"]*?)(\s*)"|'(\s*)([^']*?)(\s*)'|([^\s;]+))/i
                replaced = if $2
                  "#{Regexp.last_match.pre_match}#{$1}\"#{$2}#{new_enc}#{$4}\"#{Regexp.last_match.post_match}"
                elsif $5
                  "#{Regexp.last_match.pre_match}#{$1}'#{$5}#{new_enc}#{$7}'#{Regexp.last_match.post_match}"
                else
                  "#{Regexp.last_match.pre_match}#{$1}#{new_enc}#{Regexp.last_match.post_match}"
                end
                return [content_idx, replaced]
              end
            end

            nil
          end

          def text_like_node?(node)
            t = node._node_type
            t == TEXT_NODE || t == CDATA_SECTION_NODE || t == ENTITY_REF_NODE
          end

          def write_node(node, depth, raw_text, parent_elem, active_def_ns = nil)
            nt = node._node_type
            if nt == ELEMENT_NODE
              write_element(node, depth, parent_elem, active_def_ns)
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

          def write_element(elem, depth, parent_elem, active_def_ns = nil)
            if depth >= MAX_RECURSION_DEPTH
              write_element_iterative(elem, depth, parent_elem)
              return
            end
            buf = @buf
            ns = elem._namespace
            in_html_ns = ns.nil? || ns.href.nil? || ns.href.empty?
            prefix = ns ? ns.prefix : nil
            name = elem._name
            lname = (in_html_ns && has_upper_ascii?(name)) ? name.downcase : name
            non_inline = in_html_ns && HTML_NON_INLINE_ELEMENTS[lname]
            not_p = (name.getbyte(0) != 112) # 'p' (p, pre, param)
            parent_not_p = (parent_elem != nil && parent_elem._name.getbyte(0) != 112)

            buf << "<"
            if prefix
              buf << prefix
              buf << ":"
            end
            buf << name

            next_def_ns = active_def_ns
            has_explicit_def = false
            if (defs = elem._ns_defs)
              write_ns_defs(elem, defs)
              defs.each do |d|
                if d.prefix.nil? || d.prefix.empty?
                  has_explicit_def = true
                  next_def_ns = (d.href && !d.href.empty?) ? d.href : nil
                end
              end
            end
            if ns.nil? && !has_explicit_def && active_def_ns && !active_def_ns.empty?
              buf << ' xmlns=""'
              next_def_ns = nil
            end
            if (attrs = elem._attrs)
              write_attrs(elem, attrs, in_html_ns, lname)
            end

            # HTML4 void elements have no closing tag
            if in_html_ns && HTML_VOID_ELEMENTS[lname]
              buf << ">"
              if @indent && non_inline && (nxt = elem._next_sibling) && !text_like_node?(nxt) && parent_not_p
                buf << "\n"
              end
              return
            end

            prepend_meta = elem.equal?(@meta_prepend_head)
            first = elem._first_child

            if first.nil?
              if prepend_meta
                buf << '><meta charset="'
                escape_html_attr(buf, @meta_enc)
                buf << '"></'
              else
                buf << "></"
              end
              if prefix
                buf << prefix
                buf << ":"
              end
              buf << name
              buf << ">"
              if @indent && non_inline && (nxt = elem._next_sibling) && !text_like_node?(nxt) && parent_not_p
                buf << "\n"
              end
              return
            end

            buf << ">"
            raw_child = in_html_ns && HTML_RAW_ELEMENTS[lname]
            last = elem._last_child
            multi_child = prepend_meta || !first.equal?(last)

            if prepend_meta
              if @indent && non_inline && multi_child && not_p
                buf << "\n"
              end
              buf << '<meta charset="'
              escape_html_attr(buf, @meta_enc)
              buf << '">'
              if @indent && !text_like_node?(first) && not_p
                buf << "\n"
              end
            elsif @indent && non_inline && !text_like_node?(first) && multi_child && not_p
              buf << "\n"
            end

            c = first
            next_depth = depth + 1
            while c
              write_node(c, next_depth, raw_child, elem, next_def_ns)
              c = c._next_sibling
            end

            if @indent && non_inline && !text_like_node?(last) && multi_child && not_p
              buf << "\n"
            end

            buf << "</"
            if prefix
              buf << prefix
              buf << ":"
            end
            buf << name
            buf << ">"

            if @indent && non_inline && (nxt = elem._next_sibling) && !text_like_node?(nxt) && parent_not_p
              buf << "\n"
            end
          end

          def write_element_iterative(root_elem, root_depth, root_parent)
            buf = @buf
            stack = []
            cur = root_elem
            cur_parent = root_parent
            cur_raw = false

            while true
              if cur
                nt = cur._node_type
                if nt == ELEMENT_NODE
                  ns = cur._namespace
                  in_html_ns = ns.nil? || ns.href.nil? || ns.href.empty?
                  prefix = ns ? ns.prefix : nil
                  name = cur._name
                  lname = (in_html_ns && has_upper_ascii?(name)) ? name.downcase : name
                  non_inline = in_html_ns && HTML_NON_INLINE_ELEMENTS[lname]
                  not_p = (name.getbyte(0) != 112)
                  parent_not_p = (cur_parent != nil && cur_parent._name.getbyte(0) != 112)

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
                    write_attrs(cur, attrs, in_html_ns, lname)
                  end

                  if in_html_ns && HTML_VOID_ELEMENTS[lname]
                    buf << ">"
                    if @indent && non_inline && (nxt = cur._next_sibling) && !text_like_node?(nxt) && parent_not_p
                      buf << "\n"
                    end
                  else
                    first = cur._first_child
                    if first
                      buf << ">"
                      raw_child = in_html_ns && HTML_RAW_ELEMENTS[lname]
                      last = cur._last_child
                      multi_child = !first.equal?(last)
                      if @indent && non_inline && !text_like_node?(first) && multi_child && not_p
                        buf << "\n"
                      end
                      nxt = stack.empty? ? nil : cur._next_sibling
                      stack.push([cur, nxt, cur_parent, prefix, name, non_inline, not_p, multi_child, last, cur_raw])
                      cur_parent = cur
                      cur = first
                      cur_raw = raw_child
                      next
                    else
                      buf << "></"
                      if prefix
                        buf << prefix
                        buf << ":"
                      end
                      buf << name
                      buf << ">"
                      if @indent && non_inline && (nxt = cur._next_sibling) && !text_like_node?(nxt) && parent_not_p
                        buf << "\n"
                      end
                    end
                  end
                else
                  write_node(cur, root_depth, cur_raw, cur_parent)
                end

                break if stack.empty?
                cur = cur._next_sibling
              else
                break if stack.empty?
                elem_done, nxt, prev_parent, prefix, name, non_inline, not_p, multi_child, last, prev_raw = stack.pop
                if @indent && non_inline && !text_like_node?(last) && multi_child && not_p
                  buf << "\n"
                end
                buf << "</"
                if prefix
                  buf << prefix
                  buf << ":"
                end
                buf << name
                buf << ">"
                parent_not_p = (prev_parent != nil && prev_parent._name.getbyte(0) != 112)
                if @indent && non_inline && (enxt = elem_done._next_sibling) && !text_like_node?(enxt) && parent_not_p
                  buf << "\n"
                end
                break if stack.empty?
                cur = nxt
                cur_parent = prev_parent
                cur_raw = prev_raw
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

          def write_attrs(elem, attrs, in_html_ns, elem_lname)
            buf = @buf
            meta_upd = @meta_update_nodes ? @meta_update_nodes[elem] : nil
            i = 0
            len = attrs.length
            while i < len
              aname = attrs[i]
              av    = (meta_upd && meta_upd[0] == i) ? meta_upd[1] : attrs[i + 1]
              ans   = attrs[i + 2]
              buf << " "
              if ans && (ap = ans.prefix)
                buf << ap
                buf << ":"
              end
              buf << aname

              alow = has_upper_ascii?(aname) ? aname.downcase : aname
              if HTML_BOOLEAN_ATTRS[alow]
                # HTML boolean attribute minimization (libxml2 htmlIsBooleanAttr)
              else
                buf << '="'
                if av && !av.empty?
                  if in_html_ns && ans.nil? && (HTML_URI_ATTRS[alow] || (alow == "name" && elem_lname == "a"))
                    html_serialize_uri(buf, av)
                  else
                    escape_html_attr(buf, av)
                  end
                end
                buf << '"'
              end
              i += 4
            end
          end

          # Match libxml2 HTMLtree.c htmlSerializeUri:
          # Preserve leading HTML whitespace, then percent-encode bytes <= 0x20 or >= 0x7F
          # and escape & and ".
          def html_serialize_uri(buf, str)
            len = str.bytesize
            i = 0
            while i < len
              b = str.getbyte(i)
              break unless b == 32 || b == 9 || b == 10 || b == 12 || b == 13
              i += 1
            end
            buf << str.byteslice(0, i) if i > 0

            seg = i
            while i < len
              b = str.getbyte(i)
              if b <= 32 || b >= 127
                buf << str.byteslice(seg, i - seg) if i > seg
                buf << "%"
                buf << HEX_UPPER.getbyte((b >> 4) & 0x0F).chr
                buf << HEX_UPPER.getbyte(b & 0x0F).chr
                seg = i + 1
              elsif b == 34 # "
                buf << str.byteslice(seg, i - seg) if i > seg
                buf << "&quot;"
                seg = i + 1
              elsif b == 38 # &
                buf << str.byteslice(seg, i - seg) if i > seg
                buf << "&amp;"
                seg = i + 1
              end
              i += 1
            end
            buf << str.byteslice(seg, len - seg) if seg < len
          end

          def escape_html_attr(buf, str)
            len = str.bytesize
            seg = 0
            i = 0
            while i < len
              b = str.getbyte(i)
              if b == 38 || b == 60 || b == 62 || b == 34 # &, <, >, "
                buf << str.byteslice(seg, i - seg) if i > seg
                buf << case b
                when 38 then "&amp;"
                when 60 then "&lt;"
                when 62 then "&gt;"
                else "&quot;"
                end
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
