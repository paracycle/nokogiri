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

      HTML4_ENTITY_NAMES = begin
        names = {}
        HTML4::EntityLookup::ENTITIES.each do |name, entry|
          names[entry[0]] ||= name
        end
        names.freeze
      end

      BOOLEAN_ATTRS = Html4Parser::BOOLEAN_ATTRS

      URI_ATTRS = {
        "href" => true, "src" => true, "action" => true, "cite" => true,
        "background" => true, "longdesc" => true, "usemap" => true,
        "profile" => true, "codebase" => true, "data" => true,
      }.freeze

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

      # Exact libxml2 HTML4 non-inline element set (!info->isinline in HTMLtree.c)
      NON_INLINE_ELEMENTS = {
        "address" => true, "area" => true, "base" => true, "blockquote" => true,
        "body" => true, "caption" => true, "center" => true, "col" => true,
        "colgroup" => true, "dd" => true, "dir" => true, "div" => true,
        "dl" => true, "dt" => true, "fieldset" => true, "form" => true,
        "frame" => true, "frameset" => true, "h1" => true, "h2" => true,
        "h3" => true, "h4" => true, "h5" => true, "h6" => true,
        "head" => true, "hr" => true, "html" => true, "isindex" => true,
        "legend" => true, "li" => true, "link" => true, "menu" => true,
        "meta" => true, "noframes" => true, "noscript" => true, "ol" => true,
        "optgroup" => true, "option" => true, "p" => true, "param" => true,
        "pre" => true, "style" => true, "table" => true, "tbody" => true,
        "td" => true, "tfoot" => true, "th" => true, "thead" => true,
        "title" => true, "tr" => true, "ul" => true,
      }.freeze

      TAG_VOID        = 1
      TAG_RAW         = 2
      TAG_NON_INLINE  = 4
      TAG_NO_CHILD_NL = 8 # p, pre: libxml2 suppresses formatting newlines inside direct children
      TAG_META = begin
        tags = {}
        VOID_ELEMENTS.each_key { |name| tags[name] = (tags[name] || 0) | TAG_VOID }
        RAW_TEXT_ELEMENTS.each_key { |name| tags[name] = (tags[name] || 0) | TAG_RAW }
        NON_INLINE_ELEMENTS.each_key { |name| tags[name] = (tags[name] || 0) | TAG_NON_INLINE }
        tags["p"]   = (tags["p"] || 0) | TAG_NO_CHILD_NL
        tags["pre"] = (tags["pre"] || 0) | TAG_NO_CHILD_NL
        tags.freeze
      end

      class NameCache
        attr_reader :keys, :tag_flags, :attr_flags, :open_strs, :attr_open_strs, :close_strs, :empty_strs, :tag_map

        def initialize
          @keys           = Array.new(256)
          @tag_flags      = Array.new(256, 0)
          @attr_flags     = Array.new(256, 0)
          @open_strs      = Array.new(256)
          @attr_open_strs = Array.new(256)
          @close_strs     = Array.new(256)
          @empty_strs     = Array.new(256)
          @tag_map        = {}
        end
      end

      class << self
        def serialize_to_string(node, encoding, indentation, save_options)
          t = node._node_type
          is_doc = (t == XML::Node::DOCUMENT_NODE || t == XML::Node::HTML_DOCUMENT_NODE)
          cap = if is_doc
            src_sz = node._source_bytesize
            src_sz > 0 ? (src_sz > 16_777_216 ? 16_777_216 : src_sz + (src_sz >> 3) + 64) : 32_768
          else
            256
          end
          writer = Writer.new(encoding, indentation, save_options, cap)
          if is_doc
            writer.serialize_document(node)
          else
            writer.serialize_node(node, 0)
            writer.append_top_level_node_newline(node)
            writer.finalize_buf
          end
        end
      end

      class Writer
        MAX_RECURSION_DEPTH = 128

        attr_reader :buf

        def initialize(encoding, indentation, save_options, cap)
          @buf           = Pure::BinaryBuffer.new(cap)
          @encoding      = encoding
          @indentation   = indentation
          @format        = (save_options & SO::FORMAT) != 0
          @indent_active = @format && !indentation.empty?
          @max_indent_depth = (@indent_active && indentation.bytesize > 0) ? (60 / indentation.bytesize) : 0
          @no_decl       = (save_options & SO::NO_DECLARATION) != 0
          @no_empty_tags = (save_options & SO::NO_EMPTY_TAGS) != 0
          @as_html       = (save_options & SO::AS_HTML) != 0
          @as_xhtml      = (save_options & SO::AS_XHTML) != 0
          @escape_non_ascii = encoding.nil? || encoding.empty?
          @in_doc        = false
          @use_xml_empty_tags = false
          cache = Thread.current[:nokogiri_html4_name_cache] || (Thread.current[:nokogiri_html4_name_cache] = NameCache.new)
          @cache             = cache
          @name_keys         = cache.keys
          @cached_tag_flags  = cache.tag_flags
          @cached_attr_flags = cache.attr_flags
          @open_strs         = cache.open_strs
          @attr_open_strs    = cache.attr_open_strs
          @close_strs        = cache.close_strs
          @empty_strs        = cache.empty_strs
        end

        def finalize_buf
          Pure::BinaryBuffer.to_utf8_string(@buf)
        end

        def append_top_level_node_newline(node)
          return unless @as_html && @format && node._node_type == XML::Node::ELEMENT_NODE && node._namespace.nil?
          return unless tag_flag?(node._name, TAG_NON_INLINE)

          par = node._parent
          return unless par && par._node_type == XML::Node::ELEMENT_NODE
          return if par._namespace.nil? && tag_flag?(par._name, TAG_NO_CHILD_NL)

          nxt = node._next_sibling
          @buf << "\n" if nxt && nxt._node_type != XML::Node::TEXT_NODE && nxt._node_type != XML::Node::ENTITY_REF_NODE
        end

        def serialize_document(doc)
          @in_doc = true
          if @as_xhtml && !@no_empty_tags
            dtd = doc.internal_subset
            ext = dtd && dtd.external_id
            is_xhtml_dtd = ext && ext.include?("XHTML")
            @use_xml_empty_tags = !is_xhtml_dtd
          end
          buf = @buf

          if @as_xhtml && !@no_decl
            if @encoding && !@encoding.empty?
              buf.append_as_bytes('<?xml version="', doc.version || "1.0", '" encoding="', @encoding, "\"?>\n")
            else
              buf.append_as_bytes('<?xml version="', doc.version || "1.0", "\"?>\n")
            end
          end

          c = doc._first_child
          if c.nil?
            buf << "\n" if @as_html || @no_decl
          elsif @as_xhtml
            while c
              serialize_node(c, 0, false, true)
              buf << "\n"
              c = c._next_sibling
            end
          else
            while c
              serialize_node(c, 0, false, true)
              buf << "\n" if c._node_type == XML::Node::DTD_NODE
              c = c._next_sibling
            end
            buf << "\n"
          end
          Pure::BinaryBuffer.to_utf8_string(buf)
        end

        def serialize_node(node, depth, in_raw = nil, allow_indent = true)
          t = node._node_type
          if t == XML::Node::ELEMENT_NODE
            serialize_element(node, depth, allow_indent)
          elsif t == XML::Node::TEXT_NODE
            s = node._content
            if s && !s.empty?
              raw = in_raw.nil? ? (@as_html && raw_text_parent?(node)) : in_raw
              if raw
                @buf.append_as_bytes(s)
              else
                append_html_text(s)
              end
            end
          elsif t == XML::Node::CDATA_SECTION_NODE
            s = node._content
            if @as_html
              @buf.append_as_bytes(s) if s
            elsif s
              if s.byteindex("]]>")
                @buf.append_as_bytes("<![CDATA[", s.gsub("]]>", "]]]]><![CDATA[>"), "]]>")
              else
                @buf.append_as_bytes("<![CDATA[", s, "]]>")
              end
            else
              @buf << "<![CDATA[]]>"
            end
          elsif t == XML::Node::COMMENT_NODE
            s = node._content
            if s
              if @as_html && @escape_non_ascii && !s.ascii_only?
                @buf.append_as_bytes("<!--", escape_comment_non_ascii(s), "-->")
              else
                @buf.append_as_bytes("<!--", s, "-->")
              end
            else
              @buf << "<!---->"
            end
          elsif t == XML::Node::PI_NODE
            s = node._content
            if s
              @buf.append_as_bytes("<?", node._name, " ", s, @as_html ? ">" : "?>")
            else
              @buf.append_as_bytes("<?", node._name, @as_html ? ">" : "?>")
            end
          elsif t == XML::Node::ENTITY_REF_NODE
            @buf.append_as_bytes("&", node._name, ";")
          elsif t == XML::Node::DTD_NODE
            serialize_dtd(node)
          elsif t == XML::Node::ATTRIBUTE_NODE
            serialize_standalone_attr(node)
          elsif t == XML::Node::DOCUMENT_FRAG_NODE
            c = node._first_child
            while c
              serialize_node(c, depth, false)
              c = c._next_sibling
            end
          end
        end

        private

        def cached_name_slot(name)
          nlen = name.bytesize
          return -1 if nlen == 0
          slot = ((name.getbyte(0) * 33) ^ (name.getbyte(nlen >> 1) * 13) ^ (name.getbyte(nlen - 1) * 7) ^ nlen) & 255
          return slot if @name_keys[slot].equal?(name)

          populate_name_slot(slot, name)
        end

        def populate_name_slot(slot, name)
          map = @cache.tag_map
          entry = map[name]
          unless entry
            return -1 if map.size >= 4096
            tf = TAG_META[name] || 0
            af = BOOLEAN_ATTRS[name] ? 1 : 0
            entry = [tf, af, -"<#{name}>", -"<#{name}", -"</#{name}>", -"<#{name}></#{name}>"].freeze
            map[-name] = entry
          end
          if name.frozen?
            @name_keys[slot]         = name
            @cached_tag_flags[slot]  = entry[0]
            @cached_attr_flags[slot] = entry[1]
            @open_strs[slot]         = entry[2]
            @attr_open_strs[slot]    = entry[3]
            @close_strs[slot]        = entry[4]
            @empty_strs[slot]        = entry[5]
            return slot
          end
          -1
        end

        def tag_flag?(name, flag)
          slot = cached_name_slot(name)
          if slot >= 0
            (@cached_tag_flags[slot] & flag) != 0
          else
            ((TAG_META[name] || 0) & flag) != 0
          end
        end

        def boolean_attr?(name)
          slot = cached_name_slot(name)
          if slot >= 0
            @cached_attr_flags[slot] != 0
          else
            BOOLEAN_ATTRS.key?(name)
          end
        end

        def raw_text_parent?(node)
          p = node._parent
          !p.nil? && p._node_type == XML::Node::ELEMENT_NODE && tag_flag?(p._name, TAG_RAW)
        end

        def escape_html_text_val(s)
          if @escape_non_ascii && !s.ascii_only?
            return escape_text_non_ascii(s)
          end
          len = s.bytesize
          if @as_xhtml && s.match?(/[\x00-\x08\x0B\x0C\x0E-\x1F]/)
            return escape_text_non_ascii(s)
          end
          if Serializer::HAS_ERB_ESCAPE && len > 16
            if s.byteindex("&").nil? && s.byteindex("<").nil? && s.byteindex(">").nil?
              return s
            elsif s.byteindex('"').nil? && s.byteindex("'").nil?
              return Serializer::ERB_ESCAPE.html_escape(s)
            end
          end

          i = 0
          while i < len
            b = s.getbyte(i)
            if b <= 62 && (b == 38 || b == 60 || b == 62)
              out = Pure::BinaryBuffer.new(len + 16)
              append_html_text_slow_into(out, s, i, len)
              return out
            end
            i += 1
          end
          s
        end

        def append_html_text(s)
          if @escape_non_ascii && !s.ascii_only?
            @buf.append_as_bytes(escape_text_non_ascii(s))
            return
          end
          len = s.bytesize
          if @as_xhtml && s.match?(/[\x00-\x08\x0B\x0C\x0E-\x1F]/)
            @buf.append_as_bytes(escape_text_non_ascii(s))
            return
          end
          if Serializer::HAS_ERB_ESCAPE && len > 16
            if s.byteindex("&").nil? && s.byteindex("<").nil? && s.byteindex(">").nil?
              @buf.append_as_bytes(s)
              return
            elsif s.byteindex('"').nil? && s.byteindex("'").nil?
              @buf.append_as_bytes(Serializer::ERB_ESCAPE.html_escape(s))
              return
            end
          end

          i = 0
          while i < len
            b = s.getbyte(i)
            if b <= 62 && (b == 38 || b == 60 || b == 62)
              append_html_text_slow_into(@buf, s, i, len)
              return
            end
            i += 1
          end
          @buf.append_as_bytes(s)
        end

        def append_html_text_slow_into(buf, s, first_esc, len)
          buf.append_as_bytes(s.byteslice(0, first_esc)) if first_esc > 0
          seg_start = first_esc
          i = first_esc
          while i < len
            b = s.getbyte(i)
            if b <= 62 && (b == 38 || b == 60 || b == 62)
              buf.append_as_bytes(s.byteslice(seg_start, i - seg_start)) if i > seg_start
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
          buf.append_as_bytes(s.byteslice(seg_start, len - seg_start)) if seg_start < len
        end

        def escape_text_non_ascii(s)
          out = String.new("", capacity: s.bytesize + 32, encoding: Encoding::UTF_8)
          as_html = @as_html
          s.each_codepoint do |cp|
            if cp == 38
              out << "&amp;"
            elsif cp == 60
              out << "&lt;"
            elsif cp == 62
              out << "&gt;"
            elsif !as_html && (cp < 32 && cp != 9 && cp != 10 && cp != 13)
              out << "&#xFFFD;"
            elsif cp >= 128 && @escape_non_ascii
              if as_html
                append_html_entity_reference(out, cp)
              else
                out << "&#x" << cp.to_s(16).upcase << ";"
              end
            else
              out << cp
            end
          end
          out
        end

        def append_html_entity_reference(out, cp)
          if (name = HTML4_ENTITY_NAMES[cp])
            out << "&" << name << ";"
          else
            out << "&#" << cp.to_s << ";"
          end
        end

        def escape_comment_non_ascii(s)
          out = String.new("", capacity: s.bytesize + 32, encoding: Encoding::UTF_8)
          s.each_codepoint do |cp|
            if cp >= 128
              append_html_entity_reference(out, cp)
            else
              out << cp
            end
          end
          out
        end

        def escape_html_attr_non_ascii(s)
          out = String.new("", capacity: s.bytesize + 32, encoding: Encoding::UTF_8)
          s.each_codepoint do |cp|
            if cp == 38
              out << "&amp;"
            elsif cp == 60
              out << "&lt;"
            elsif cp == 62
              out << "&gt;"
            elsif cp == 34
              out << "&quot;"
            elsif cp >= 128
              append_html_entity_reference(out, cp)
            else
              out << cp
            end
          end
          out
        end

        def escape_attr_val(s, is_uri = false)
          len = s.bytesize
          return "" if len == 0

          if @as_html
            if is_uri
              # Match libxml2 htmlAttrDumpOutput: leading ASCII whitespace is preserved verbatim,
              # while subsequent whitespace/control/non-ASCII bytes are percent-encoded.
              i = 0
              while i < len
                b = s.getbyte(i)
                break unless b == 32 || b == 9 || b == 10 || b == 13
                i += 1
              end
              while i < len
                b = s.getbyte(i)
                if b <= 32 || b == 38 || b == 34 || b >= 128
                  out = Pure::BinaryBuffer.new(len + 16)
                  append_html_uri_attr_slow_into(out, s, i, len)
                  return out
                end
                i += 1
              end
              return s
            end
            return escape_html_attr_non_ascii(s) if @escape_non_ascii && !s.ascii_only?

            if Serializer::HAS_ERB_ESCAPE && len > 12
              escaped = Serializer::ERB_ESCAPE.html_escape(s)
              return escaped if escaped.equal?(s) || s.byteindex("'").nil?
            end

            i = 0
            while i < len
              b = s.getbyte(i)
              if b <= 62 && (b == 38 || b == 34 || b == 60 || b == 62)
                out = Pure::BinaryBuffer.new(len + 16)
                append_html_attr_slow_into(out, s, i, len)
                return out
              end
              i += 1
            end
            s
          else
            if (@escape_non_ascii && !s.ascii_only?) || s.match?(/[\x00-\x08\x0B\x0C\x0E-\x1F]/)
              out = String.new("", capacity: len + 32, encoding: Encoding::UTF_8)
              s.each_codepoint do |cp|
                if cp == 38
                  out << "&amp;"
                elsif cp == 60
                  out << "&lt;"
                elsif cp == 62
                  out << "&gt;"
                elsif cp == 34
                  out << "&quot;"
                elsif cp == 13
                  out << "&#13;"
                elsif cp == 10
                  out << "&#10;"
                elsif cp == 9
                  out << "&#9;"
                elsif cp < 32
                  out << "&#xFFFD;"
                elsif cp >= 128 && @escape_non_ascii
                  out << "&#x" << cp.to_s(16).upcase << ";"
                else
                  out << cp
                end
              end
              return out
            end
            out = String.new("", capacity: len + 16)
            Serializer.escape_attr_into(out, s)
            out
          end
        end

        HEX_DIGITS = "0123456789ABCDEF".freeze

        def append_html_uri_attr_slow_into(buf, s, first_esc, len)
          buf.append_as_bytes(s.byteslice(0, first_esc)) if first_esc > 0
          seg_start = first_esc
          i = first_esc
          while i < len
            b = s.getbyte(i)
            if b <= 32 || b == 38 || b == 34 || b >= 128
              buf.append_as_bytes(s.byteslice(seg_start, i - seg_start)) if i > seg_start
              if b == 38
                buf << "&amp;"
              elsif b == 34
                buf << "&quot;"
              else
                buf.append_as_bytes("%", HEX_DIGITS.getbyte(b >> 4), HEX_DIGITS.getbyte(b & 0xF))
              end
              seg_start = i + 1
            end
            i += 1
          end
          buf.append_as_bytes(s.byteslice(seg_start, len - seg_start)) if seg_start < len
        end

        def append_attr_value(s)
          return if s.bytesize == 0
          @buf.append_as_bytes(escape_attr_val(s))
        end

        def append_html_attr_slow_into(buf, s, first_esc, len)
          buf.append_as_bytes(s.byteslice(0, first_esc)) if first_esc > 0
          seg_start = first_esc
          i = first_esc
          while i < len
            b = s.getbyte(i)
            if b <= 62 && (b == 38 || b == 34 || b == 60 || b == 62)
              buf.append_as_bytes(s.byteslice(seg_start, i - seg_start)) if i > seg_start
              if b == 38 # &
                buf << "&amp;"
              elsif b == 60 # <
                buf << "&lt;"
              elsif b == 62 # >
                buf << "&gt;"
              else # "
                buf << "&quot;"
              end
              seg_start = i + 1
            end
            i += 1
          end
          buf.append_as_bytes(s.byteslice(seg_start, len - seg_start)) if seg_start < len
        end

        def serialize_standalone_attr(node)
          buf = @buf
          ns = node._namespace
          prefix = ns && ns.prefix
          aname = node._name
          av = node._content
          if @as_html && (av.nil? || (boolean_attr?(aname) && (av.empty? || av.casecmp?(aname))))
            if prefix
              buf.append_as_bytes(" ", prefix, ":", aname)
            else
              buf.append_as_bytes(" ", aname)
            end
            return
          end
          if prefix
            buf.append_as_bytes(" ", prefix, ":", aname, '="')
          else
            buf.append_as_bytes(" ", aname, '="')
          end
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
              buf.append_as_bytes(" xmlns:", dp, '="')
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
          is_meta_rewrite = @as_html && elem_name == "meta"
          meta_enc = is_meta_rewrite ? ((@encoding && !@encoding.empty?) ? @encoding : "HTML") : nil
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
                av = meta_enc
              elsif is_content_type_meta && aname == "content" && av
                av = av.sub(/(charset\s*=\s*)[\w-]+/i, "\\1#{meta_enc}")
              end
            end

            ap = ans && ans.prefix
            if @as_html && (av.nil? || (boolean_attr?(aname) && (av.empty? || av.casecmp?(aname))))
              if ap
                buf.append_as_bytes(" ", ap, ":", aname)
              else
                buf.append_as_bytes(" ", aname)
              end
              i += 4
              next
            end
            eav = (av && !av.empty?) ? escape_attr_val(av, @as_html && URI_ATTRS.key?(aname)) : ""
            if ap
              buf.append_as_bytes(" ", ap, ":", aname, '="', eav, '"')
            else
              buf.append_as_bytes(" ", aname, '="', eav, '"')
            end
            i += 4
          end
        end

        def serialize_element(elem, depth, allow_indent = true)
          if depth >= MAX_RECURSION_DEPTH
            serialize_element_iterative(elem, depth, allow_indent)
            return
          end
          buf = @buf
          ns = elem._namespace
          prefix = ns ? ns.prefix : nil
          name = elem._name
          defs = elem._ns_defs
          attrs = elem._attrs
          first = elem._first_child
          inject_meta = false

          if prefix.nil?
            slot = cached_name_slot(name)
            tflags = ns.nil? ? (slot >= 0 ? @cached_tag_flags[slot] : (TAG_META[name] || 0)) : 0
            is_void = (tflags & TAG_VOID) != 0
            in_raw  = @as_html && (tflags & TAG_RAW) != 0

            inject_meta = @as_html && @encoding && !@encoding.empty? && name == "head" &&
              (hp = elem._parent) && hp._node_type == XML::Node::ELEMENT_NODE && hp._name.casecmp?("html") &&
              (hgp = hp._parent) && hgp._node_type == XML::Node::HTML_DOCUMENT_NODE &&
              !head_has_meta_encoding?(first)

            if first.nil? && defs.nil? && attrs.nil? && !inject_meta
              if is_void
                if slot >= 0
                  buf.append_as_bytes(@attr_open_strs[slot], @as_xhtml ? (@use_xml_empty_tags ? "/>" : " />") : ">")
                else
                  buf.append_as_bytes("<", name, @as_xhtml ? (@use_xml_empty_tags ? "/>" : " />") : ">")
                end
              elsif @use_xml_empty_tags
                if slot >= 0
                  buf.append_as_bytes(@attr_open_strs[slot], "/>")
                else
                  buf.append_as_bytes("<", name, "/>")
                end
              elsif slot >= 0
                buf.append_as_bytes(@empty_strs[slot])
              else
                buf.append_as_bytes("<", name, "></", name, ">")
              end
              return
            end

            if defs.nil? && attrs.nil?
              close_s = slot >= 0 ? @close_strs[slot] : nil
              if @as_html && is_void
                buf.append_as_bytes(slot >= 0 ? @open_strs[slot] : "<#{name}>")
                return
              end
              if first && first._node_type == XML::Node::TEXT_NODE && first._next_sibling.nil? && !is_void && !inject_meta
                s = first._content
                open_s = slot >= 0 ? @open_strs[slot] : "<#{name}>"
                c_str = close_s || "</#{name}>"
                if s && !s.empty?
                  txt = in_raw ? s : escape_html_text_val(s)
                  buf.append_as_bytes(open_s, txt, c_str)
                else
                  buf.append_as_bytes(open_s, c_str)
                end
                return
              end
              buf.append_as_bytes(slot >= 0 ? @open_strs[slot] : "<#{name}>")
            else
              # Capture close_s BEFORE serialize_attrs, because boolean_attr? shares the
              # direct-mapped NameCache and an attribute colliding on `slot` (e.g. table/title)
              # would overwrite @close_strs[slot].
              close_s = slot >= 0 ? @close_strs[slot] : nil
              buf.append_as_bytes(slot >= 0 ? @attr_open_strs[slot] : "<#{name}")
              serialize_ns_defs(elem, defs) if defs
              serialize_attrs(name, attrs) if attrs
              if @as_html && is_void
                buf << ">"
                return
              end
              if first.nil? && !inject_meta
                if is_void
                  buf << (@as_xhtml ? (@use_xml_empty_tags ? "/>" : " />") : ">")
                elsif @use_xml_empty_tags
                  buf << "/>"
                elsif close_s
                  buf.append_as_bytes(">", close_s)
                else
                  buf.append_as_bytes("></", name, ">")
                end
                return
              end
              buf << ">"
            end

            if inject_meta
              if first.nil?
                buf.append_as_bytes('<meta charset="', @encoding, '">')
                buf.append_as_bytes(close_s || "</head>")
                return
              elsif @format
                ft = first._node_type
                buf << "\n"
                buf.append_as_bytes('<meta charset="', @encoding, '">')
                buf << "\n" if ft != XML::Node::TEXT_NODE && ft != XML::Node::ENTITY_REF_NODE
              else
                buf.append_as_bytes('<meta charset="', @encoding, '">')
              end
            end
          else
            tflags = 0
            in_raw = false
            buf.append_as_bytes("<", prefix, ":", name)
            serialize_ns_defs(elem, defs) if defs
            serialize_attrs(name, attrs) if attrs
            if first.nil?
              buf.append_as_bytes("></", prefix, ":", name, ">")
              return
            end
            buf << ">"
            close_s = nil
          end

          if @as_xhtml && @indent_active && allow_indent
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
              child_ind_n = next_depth > @max_indent_depth ? @max_indent_depth : next_depth
              parent_ind_n = depth > @max_indent_depth ? @max_indent_depth : depth
              c = first
              while c
                buf << "\n"
                k = 0
                while k < child_ind_n
                  buf.append_as_bytes(@indentation)
                  k += 1
                end
                serialize_node(c, next_depth, in_raw, true)
                c = c._next_sibling
              end
              buf << "\n"
              k = 0
              while k < parent_ind_n
                buf.append_as_bytes(@indentation)
                k += 1
              end
            else
              c = first
              while c
                serialize_node(c, next_depth, in_raw, false)
                c = c._next_sibling
              end
            end
          elsif @as_html && @format
            # Exact libxml2 HTMLtree.c htmlNodeDumpFormatOutput newline formatting
            is_non_inline  = (tflags & TAG_NON_INLINE) != 0
            allow_child_nl = (tflags & TAG_NO_CHILD_NL) == 0
            has_multi      = !first._next_sibling.nil? || inject_meta
            if is_non_inline && allow_child_nl && has_multi && !inject_meta
              ft = first._node_type
              buf << "\n" if ft != XML::Node::TEXT_NODE && ft != XML::Node::ENTITY_REF_NODE
            end

            next_depth = depth + 1
            last_c = first
            c = first
            while c
              serialize_node(c, next_depth, in_raw)
              nxt = c._next_sibling
              if nxt && allow_child_nl && c._node_type == XML::Node::ELEMENT_NODE &&
                  c._namespace.nil? && tag_flag?(c._name, TAG_NON_INLINE)
                nt = nxt._node_type
                buf << "\n" if nt != XML::Node::TEXT_NODE && nt != XML::Node::ENTITY_REF_NODE
              end
              last_c = c
              c = nxt
            end

            if is_non_inline && allow_child_nl && has_multi
              lt = last_c._node_type
              buf << "\n" if lt != XML::Node::TEXT_NODE && lt != XML::Node::ENTITY_REF_NODE
            end
          else
            next_depth = depth + 1
            c = first
            while c
              serialize_node(c, next_depth, in_raw, allow_indent)
              c = c._next_sibling
            end
          end

          if close_s
            buf.append_as_bytes(close_s)
          elsif prefix
            buf.append_as_bytes("</", prefix, ":", name, ">")
          else
            buf.append_as_bytes("</", name, ">")
          end
        end

        def serialize_element_iterative(root_elem, root_depth, root_allow_indent)
          buf = @buf
          # Frame: [done_node, next_sibling, close_tag, parent_depth, parent_in_raw, parent_allow_indent, parent_mode, parent_arg1, parent_arg2]
          stack = []
          cur = root_elem
          cur_depth = root_depth
          cur_in_raw = false
          cur_allow_indent = root_allow_indent
          cur_mode = 0 # 0 = plain, 1 = xhtml_indent, 2 = html_format
          cur_arg1 = false
          cur_arg2 = false
          cur_last = nil

          while true
            if cur
              if cur_mode == 1
                buf << "\n"
                ind_n = cur_depth > @max_indent_depth ? @max_indent_depth : cur_depth
                k = 0
                while k < ind_n
                  buf.append_as_bytes(@indentation)
                  k += 1
                end
              end

              t = cur._node_type
              if t == XML::Node::ELEMENT_NODE
                opened = emit_element_open_iterative(cur)
                if opened
                  first_child, close_tag, tflags, child_in_raw, inject_meta = opened
                  child_depth = cur_depth + 1
                  child_mode = 0
                  child_allow_indent = cur_allow_indent
                  child_arg1 = false
                  child_arg2 = false

                  if @as_xhtml && @indent_active && cur_allow_indent
                    should_indent = true
                    sc = first_child
                    while sc
                      ct = sc._node_type
                      if ct == XML::Node::TEXT_NODE || ct == XML::Node::CDATA_SECTION_NODE || ct == XML::Node::ENTITY_REF_NODE
                        should_indent = false
                        break
                      end
                      sc = sc._next_sibling
                    end
                    if should_indent
                      child_mode = 1
                      child_allow_indent = true
                    else
                      child_mode = 0
                      child_allow_indent = false
                    end
                  elsif @as_html && @format
                    is_non_inline  = (tflags & TAG_NON_INLINE) != 0
                    allow_child_nl = (tflags & TAG_NO_CHILD_NL) == 0
                    has_multi      = !first_child._next_sibling.nil? || inject_meta
                    if is_non_inline && allow_child_nl && has_multi && !inject_meta
                      ft = first_child._node_type
                      buf << "\n" if ft != XML::Node::TEXT_NODE && ft != XML::Node::ENTITY_REF_NODE
                    end
                    child_mode = 2
                    child_allow_indent = true
                    child_arg1 = allow_child_nl
                    child_arg2 = is_non_inline && allow_child_nl && has_multi
                  end

                  nxt = stack.empty? ? nil : cur._next_sibling
                  stack.push([cur, nxt, close_tag, cur_depth, cur_in_raw, cur_allow_indent, cur_mode, cur_arg1, cur_arg2])
                  cur = first_child
                  cur_depth = child_depth
                  cur_in_raw = child_in_raw
                  cur_allow_indent = child_allow_indent
                  cur_mode = child_mode
                  cur_arg1 = child_arg1
                  cur_arg2 = child_arg2
                  cur_last = nil
                  next
                end
              elsif t == XML::Node::DOCUMENT_FRAG_NODE
                fc = cur._first_child
                if fc
                  nxt = stack.empty? ? nil : cur._next_sibling
                  stack.push([cur, nxt, nil, cur_depth, cur_in_raw, cur_allow_indent, cur_mode, cur_arg1, cur_arg2])
                  cur = fc
                  cur_last = nil
                  next
                end
              else
                serialize_node(cur, cur_depth, cur_in_raw, cur_allow_indent)
              end

              # Leaf / empty element done
              break if stack.empty?
              done = cur
              cur_last = done
              nxt = done._next_sibling
              if nxt && cur_mode == 2 && cur_arg1 && done._node_type == XML::Node::ELEMENT_NODE &&
                  done._namespace.nil? && tag_flag?(done._name, TAG_NON_INLINE)
                nt = nxt._node_type
                buf << "\n" if nt != XML::Node::TEXT_NODE && nt != XML::Node::ENTITY_REF_NODE
              end
              cur = nxt
            else
              break if stack.empty?
              done, nxt, close_tag, parent_depth, parent_in_raw, parent_allow_indent, parent_mode, parent_arg1, parent_arg2 = stack.pop
              if cur_mode == 1
                buf << "\n"
                ind_n = parent_depth > @max_indent_depth ? @max_indent_depth : parent_depth
                k = 0
                while k < ind_n
                  buf.append_as_bytes(@indentation)
                  k += 1
                end
              elsif cur_mode == 2 && cur_arg2 && cur_last
                lt = cur_last._node_type
                buf << "\n" if lt != XML::Node::TEXT_NODE && lt != XML::Node::ENTITY_REF_NODE
              end

              buf.append_as_bytes(close_tag) if close_tag

              break if stack.empty?
              cur_depth = parent_depth
              cur_in_raw = parent_in_raw
              cur_allow_indent = parent_allow_indent
              cur_mode = parent_mode
              cur_arg1 = parent_arg1
              cur_arg2 = parent_arg2
              cur_last = done
              if nxt && cur_mode == 2 && cur_arg1 && done._node_type == XML::Node::ELEMENT_NODE &&
                  done._namespace.nil? && tag_flag?(done._name, TAG_NON_INLINE)
                nt = nxt._node_type
                buf << "\n" if nt != XML::Node::TEXT_NODE && nt != XML::Node::ENTITY_REF_NODE
              end
              cur = nxt
            end
          end
        end

        def emit_element_open_iterative(elem)
          buf = @buf
          ns = elem._namespace
          prefix = ns ? ns.prefix : nil
          name = elem._name
          defs = elem._ns_defs
          attrs = elem._attrs
          first = elem._first_child
          inject_meta = false

          if prefix.nil?
            slot = cached_name_slot(name)
            tflags = ns.nil? ? (slot >= 0 ? @cached_tag_flags[slot] : (TAG_META[name] || 0)) : 0
            is_void = (tflags & TAG_VOID) != 0
            in_raw  = @as_html && (tflags & TAG_RAW) != 0

            inject_meta = @as_html && @encoding && !@encoding.empty? && name == "head" &&
              (hp = elem._parent) && hp._node_type == XML::Node::ELEMENT_NODE && hp._name.casecmp?("html") &&
              (hgp = hp._parent) && hgp._node_type == XML::Node::HTML_DOCUMENT_NODE &&
              !head_has_meta_encoding?(first)

            if first.nil? && defs.nil? && attrs.nil? && !inject_meta
              if is_void
                if slot >= 0
                  buf.append_as_bytes(@attr_open_strs[slot], @as_xhtml ? (@use_xml_empty_tags ? "/>" : " />") : ">")
                else
                  buf.append_as_bytes("<", name, @as_xhtml ? (@use_xml_empty_tags ? "/>" : " />") : ">")
                end
              elsif @use_xml_empty_tags
                if slot >= 0
                  buf.append_as_bytes(@attr_open_strs[slot], "/>")
                else
                  buf.append_as_bytes("<", name, "/>")
                end
              elsif slot >= 0
                buf.append_as_bytes(@empty_strs[slot])
              else
                buf.append_as_bytes("<", name, "></", name, ">")
              end
              return nil
            end

            if defs.nil? && attrs.nil?
              close_s = (slot >= 0 ? @close_strs[slot] : nil) || "</#{name}>"
              if @as_html && is_void
                buf.append_as_bytes(slot >= 0 ? @open_strs[slot] : "<#{name}>")
                return nil
              end
              if first && first._node_type == XML::Node::TEXT_NODE && first._next_sibling.nil? && !is_void && !inject_meta
                s = first._content
                open_s = slot >= 0 ? @open_strs[slot] : "<#{name}>"
                if s && !s.empty?
                  txt = in_raw ? s : escape_html_text_val(s)
                  buf.append_as_bytes(open_s, txt, close_s)
                else
                  buf.append_as_bytes(open_s, close_s)
                end
                return nil
              end
              buf.append_as_bytes(slot >= 0 ? @open_strs[slot] : "<#{name}>")
            else
              close_s = (slot >= 0 ? @close_strs[slot] : nil) || "</#{name}>"
              buf.append_as_bytes(slot >= 0 ? @attr_open_strs[slot] : "<#{name}")
              serialize_ns_defs(elem, defs) if defs
              serialize_attrs(name, attrs) if attrs
              if @as_html && is_void
                buf << ">"
                return nil
              end
              if first.nil? && !inject_meta
                if is_void
                  buf << (@as_xhtml ? (@use_xml_empty_tags ? "/>" : " />") : ">")
                elsif @use_xml_empty_tags
                  buf << "/>"
                else
                  buf.append_as_bytes(">", close_s)
                end
                return nil
              end
              buf << ">"
            end

            if inject_meta
              if first.nil?
                buf.append_as_bytes('<meta charset="', @encoding, '">', close_s)
                return nil
              elsif @format
                ft = first._node_type
                buf << "\n"
                buf.append_as_bytes('<meta charset="', @encoding, '">')
                buf << "\n" if ft != XML::Node::TEXT_NODE && ft != XML::Node::ENTITY_REF_NODE
              else
                buf.append_as_bytes('<meta charset="', @encoding, '">')
              end
            end

            [first, close_s, tflags, in_raw, inject_meta]
          else
            buf.append_as_bytes("<", prefix, ":", name)
            serialize_ns_defs(elem, defs) if defs
            serialize_attrs(name, attrs) if attrs
            if first.nil?
              buf.append_as_bytes("></", prefix, ":", name, ">")
              return nil
            end
            buf << ">"
            [first, "</#{prefix}:#{name}>", 0, false, false]
          end
        end

        def head_has_meta_encoding?(first_child)
          c = first_child
          while c
            if c._node_type == XML::Node::ELEMENT_NODE && c._name == "meta"
              attrs = c._attrs
              if attrs
                i = 0
                alen = attrs.length
                while i < alen
                  an = attrs[i]
                  if an == "charset"
                    return true
                  elsif an == "http-equiv" && attrs[i + 1]&.casecmp?("Content-Type")
                    return true
                  end
                  i += 4
                end
              end
            end
            c = c._next_sibling
          end
          false
        end

        def serialize_dtd(dtd)
          buf = @buf
          if dtd._name
            buf.append_as_bytes("<!DOCTYPE ", dtd._name)
          else
            buf << "<!DOCTYPE "
          end
          ext = dtd.external_id
          sys = dtd.system_id
          if ext
            if sys
              buf.append_as_bytes(' PUBLIC "', ext, '" "', sys, '"')
            else
              buf.append_as_bytes(' PUBLIC "', ext, '"')
            end
          elsif sys
            buf.append_as_bytes(' SYSTEM "', sys, '"')
          end
          buf << ">"
        end
      end
    end
  end
end
