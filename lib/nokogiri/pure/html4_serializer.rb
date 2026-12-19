# frozen_string_literal: true

module Nokogiri
  module Pure
    # ZJIT-optimized HTML4 and XHTML serializer (libxml2-compatible).
    module Html4Serializer
      SO = XML::Node::SaveOptions

      VOID_ELEMENTS = {
        "area" => true, "base" => true, "basefont" => true, "br" => true,
        "col" => true, "frame" => true, "hr" => true, "img" => true,
        "input" => true, "isindex" => true, "link" => true, "meta" => true,
        "param" => true, "embed" => true, "source" => true, "track" => true,
        "wbr" => true,
      }.freeze

      RAW_TEXT_ELEMENTS = {
        "script" => true, "style" => true,
      }.freeze

      BOOLEAN_ATTRS = Html4Parser::BOOLEAN_ATTRS

      HTML_TEXT_ESCAPE_BYTE = begin
        tbl = Array.new(256, false)
        tbl[38] = true # &
        tbl[60] = true # <
        tbl[62] = true # >
        tbl.freeze
      end

      HTML_ATTR_ESCAPE_BYTE = begin
        tbl = Array.new(256, false)
        tbl[38] = true # &
        tbl[60] = true # <
        tbl[62] = true # >
        tbl[34] = true # "
        tbl.freeze
      end

      BLOCK_ELEMENTS = {
        "html" => true, "head" => true, "body" => true, "frameset" => true,
        "div" => true, "p" => true, "ul" => true, "ol" => true, "li" => true,
        "dl" => true, "dt" => true, "dd" => true, "table" => true, "thead" => true,
        "tbody" => true, "tfoot" => true, "tr" => true, "td" => true, "th" => true,
        "colgroup" => true, "caption" => true, "form" => true, "fieldset" => true,
        "blockquote" => true, "address" => true, "center" => true, "pre" => true,
        "h1" => true, "h2" => true, "h3" => true, "h4" => true, "h5" => true, "h6" => true,
        "hr" => true, "noscript" => true, "noframes" => true, "select" => true,
        "optgroup" => true, "option" => true, "title" => true, "meta" => true,
        "link" => true, "base" => true, "style" => true, "script" => true,
        "section" => true, "article" => true, "nav" => true, "header" => true,
        "footer" => true, "main" => true, "aside" => true,
      }.freeze

      class << self
        def serialize_to_string(node, encoding, indentation, save_options)
          t = node._node_type
          is_doc = (t == XML::Node::DOCUMENT_NODE || t == XML::Node::HTML_DOCUMENT_NODE)
          cap = is_doc ? 32768 : 256
          writer = Writer.new(encoding, indentation, save_options, cap)
          if is_doc
            writer.serialize_document(node)
          else
            writer.serialize_node(node, 0)
            writer.buf
          end
        end
      end

      class Writer
        attr_reader :buf

        def initialize(encoding, indentation, save_options, cap)
          @buf           = String.new(capacity: cap, encoding: Encoding::UTF_8)
          @encoding      = encoding
          @indentation   = indentation
          @format        = (save_options & SO::FORMAT) != 0
          @indent_active = @format && !indentation.empty?
          @no_decl       = (save_options & SO::NO_DECLARATION) != 0
          @as_html       = (save_options & SO::AS_HTML) != 0
          @as_xhtml      = (save_options & SO::AS_XHTML) != 0
          @in_doc        = false
        end

        def serialize_document(doc)
          @in_doc = true
          buf = @buf

          if @as_xhtml && !@no_decl
            buf << '<?xml version="'
            buf << (doc.version || "1.0")
            buf << '"'
            if @encoding && !@encoding.empty?
              buf << ' encoding="'
              buf << @encoding
              buf << '"'
            end
            buf << "?>\n"
          end

          c = doc._first_child
          while c
            serialize_node(c, 0)
            buf << "\n"
            c = c._next_sibling
          end
          buf
        end

        def serialize_node(node, depth)
          t = node._node_type
          if t == XML::Node::ELEMENT_NODE
            serialize_element(node, depth)
          elsif t == XML::Node::TEXT_NODE
            s = node._content
            if s && !s.empty?
              if @as_html && raw_text_parent?(node)
                @buf << s
              else
                append_html_text(s)
              end
            end
          elsif t == XML::Node::CDATA_SECTION_NODE
            s = node._content
            if @as_html
              @buf << s if s
            else
              @buf << "<![CDATA["
              @buf << s if s
              @buf << "]]>"
            end
          elsif t == XML::Node::COMMENT_NODE
            @buf << "<!--"
            s = node._content
            @buf << s if s
            @buf << "-->"
          elsif t == XML::Node::PI_NODE
            @buf << "<?"
            @buf << node._name
            s = node._content
            if s && !s.empty?
              @buf << " "
              @buf << s
            end
            @buf << (@as_html ? ">" : "?>")
          elsif t == XML::Node::ENTITY_REF_NODE
            @buf << "&"
            @buf << node._name
            @buf << ";"
          elsif t == XML::Node::DTD_NODE
            serialize_dtd(node)
          elsif t == XML::Node::ATTRIBUTE_NODE
            serialize_standalone_attr(node)
          elsif t == XML::Node::DOCUMENT_FRAG_NODE
            c = node._first_child
            while c
              serialize_node(c, depth)
              c = c._next_sibling
            end
          end
        end

        private

        def raw_text_parent?(node)
          p = node._parent
          !p.nil? && p._node_type == XML::Node::ELEMENT_NODE && RAW_TEXT_ELEMENTS[p._name]
        end

        def append_html_text(s)
          len = s.bytesize
          tbl = HTML_TEXT_ESCAPE_BYTE
          i = 0
          while i < len
            if tbl[s.getbyte(i)]
              append_html_text_slow(s, i, len)
              return
            end
            i += 1
          end
          @buf << s
        end

        def append_html_text_slow(s, first_esc, len)
          buf = @buf
          tbl = HTML_TEXT_ESCAPE_BYTE
          buf << s.byteslice(0, first_esc) if first_esc > 0
          seg_start = first_esc
          i = first_esc
          while i < len
            b = s.getbyte(i)
            if tbl[b]
              buf << s.byteslice(seg_start, i - seg_start) if i > seg_start
              if b == 38 # &
                buf << "&amp;"
              elsif b == 60 # <
                buf << "&lt;"
              else # >
                buf << "&gt;"
              end
              seg_start = i + 1
            end
            i += 1
          end
          buf << s.byteslice(seg_start, len - seg_start) if seg_start < len
        end

        def append_attr_value(s)
          len = s.bytesize
          return if len == 0

          if @as_html
            # Escape &, <, >, " (and neutralize quotes inside SSI '<!--' sequences as %22)
            has_ssi = s.byteindex("<!--")
            tbl = HTML_ATTR_ESCAPE_BYTE
            i = 0
            while i < len
              if tbl[s.getbyte(i)]
                append_html_attr_slow(s, i, len, !has_ssi.nil?)
                return
              end
              i += 1
            end
            @buf << s
          else
            Serializer.escape_attr_into(@buf, s)
          end
        end

        def append_html_attr_slow(s, first_esc, len, escape_ssi_quote)
          buf = @buf
          tbl = HTML_ATTR_ESCAPE_BYTE
          buf << s.byteslice(0, first_esc) if first_esc > 0
          seg_start = first_esc
          i = first_esc
          while i < len
            b = s.getbyte(i)
            if tbl[b]
              buf << s.byteslice(seg_start, i - seg_start) if i > seg_start
              if b == 38 # &
                buf << "&amp;"
              elsif b == 60 # <
                buf << "&lt;"
              elsif b == 62 # >
                buf << "&gt;"
              else # "
                buf << (escape_ssi_quote ? "%22" : "&quot;")
              end
              seg_start = i + 1
            end
            i += 1
          end
          buf << s.byteslice(seg_start, len - seg_start) if seg_start < len
        end

        def serialize_standalone_attr(node)
          buf = @buf
          buf << " "
          ns = node._namespace
          aname = node._name
          if ns && ns.prefix
            buf << ns.prefix
            buf << ":"
          end
          buf << aname
          av = node._content
          if @as_html && (av.nil? || (BOOLEAN_ATTRS[aname] && (av.empty? || av.casecmp?(aname))))
            return
          end
          buf << '="'
          append_attr_value(av) if av && !av.empty?
          buf << '"'
        end

        def serialize_ns_defs(elem, defs)
          buf = @buf
          i = 0
          dlen = defs.length
          parent_el = elem._parent
          while i < dlen
            d = defs[i]
            dp = d.prefix
            dh = d.href
            if parent_el && parent_el._node_type == XML::Node::ELEMENT_NODE
              anc = parent_el._lookup_namespace(dp)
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
            append_attr_value(dh) if dh && !dh.empty?
            buf << '"'
            i += 1
          end
        end

        def serialize_attrs(elem_name, attrs)
          buf = @buf
          is_meta_rewrite = @in_doc && @encoding && !@encoding.empty? && elem_name == "meta"
          is_content_type_meta = false
          if is_meta_rewrite
            j = 0
            alen = attrs.length
            while j < alen
              if attrs[j] == "http-equiv" && attrs[j + 1]&.casecmp?("Content-Type")
                is_content_type_meta = true
                break
              end
              j += 4
            end
          end

          i = 0
          alen = attrs.length
          while i < alen
            aname = attrs[i]
            av    = attrs[i + 1]
            ans   = attrs[i + 2]

            if is_meta_rewrite
              if aname == "charset"
                av = @encoding
              elsif is_content_type_meta && aname == "content" && av
                av = av.sub(/(charset\s*=\s*)[\w-]+/i, "\\1#{@encoding}")
              end
            end

            buf << " "
            if ans && (ap = ans.prefix)
              buf << ap
              buf << ":"
            end
            buf << aname
            if @as_html && (av.nil? || (BOOLEAN_ATTRS[aname] && (av.empty? || av.casecmp?(aname))))
              i += 4
              next
            end
            buf << '="'
            append_attr_value(av) if av && !av.empty?
            buf << '"'
            i += 4
          end
        end

        def serialize_element(elem, depth)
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
            serialize_ns_defs(elem, defs)
          end

          if (attrs = elem._attrs)
            serialize_attrs(name, attrs)
          end

          is_void = prefix.nil? && VOID_ELEMENTS[name]
          first = elem._first_child

          if first.nil?
            if is_void
              buf << (@as_xhtml ? " />" : ">")
            else
              buf << "></"
              if prefix
                buf << prefix
                buf << ":"
              end
              buf << name
              buf << ">"
            end
            return
          end

          buf << ">"

          if @as_xhtml && @indent_active
            should_indent = true
            c = first
            while c
              ct = c._node_type
              if ct == XML::Node::TEXT_NODE || ct == XML::Node::CDATA_SECTION_NODE || ct == XML::Node::ENTITY_REF_NODE
                should_indent = false
                break
              end
              c = c._next_sibling
            end

            next_depth = depth + 1
            if should_indent
              c = first
              while c
                buf << "\n"
                k = 0
                while k < next_depth
                  buf << @indentation
                  k += 1
                end
                serialize_node(c, next_depth)
                c = c._next_sibling
              end
              buf << "\n"
              k = 0
              while k < depth
                buf << @indentation
                k += 1
              end
            else
              c = first
              while c
                serialize_node(c, next_depth)
                c = c._next_sibling
              end
            end
          elsif @as_html && @format && BLOCK_ELEMENTS[name]
            # HTML4 formatting: only separate block element siblings with newlines (never indent inline elements!)
            should_break = false
            if first._next_sibling
              should_break = true
              c = first
              while c
                ct = c._node_type
                if ct == XML::Node::TEXT_NODE || ct == XML::Node::CDATA_SECTION_NODE || ct == XML::Node::ENTITY_REF_NODE
                  should_break = false
                  break
                elsif ct == XML::Node::ELEMENT_NODE && !BLOCK_ELEMENTS[c._name]
                  should_break = false
                  break
                end
                c = c._next_sibling
              end
            end

            next_depth = depth + 1
            if should_break
              c = first
              while c
                buf << "\n"
                serialize_node(c, next_depth)
                c = c._next_sibling
              end
              buf << "\n"
            else
              c = first
              while c
                serialize_node(c, next_depth)
                c = c._next_sibling
              end
            end
          else
            next_depth = depth + 1
            c = first
            while c
              serialize_node(c, next_depth)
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

        def serialize_dtd(dtd)
          buf = @buf
          buf << "<!DOCTYPE "
          buf << dtd._name
          ext = dtd.external_id
          sys = dtd.system_id
          if ext
            buf << ' PUBLIC "'
            buf << ext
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
        end
      end
    end
  end
end
