# frozen_string_literal: true

begin
  require "erb/escape"
rescue LoadError
  # Pure-Ruby fallback used if erb/escape stdlib is unavailable
end

module Nokogiri
  module Pure
    # ZJIT-optimized XML serializer using a shape-stable Writer operating on a
    # pre-sized UTF-8 String buffer with direct-mapped frozen tag/attribute-name caches,
    # fused indentation-tag emission, and fast stdlib/byte-level entity escaping.
    module Serializer
      SO = XML::Node::SaveOptions
      TEXTNOENC_NAME = "textnoenc".freeze
      HAS_ERB_ESCAPE = defined?(::ERB::Escape) && ::ERB::Escape.respond_to?(:html_escape)
      ERB_ESCAPE     = HAS_ERB_ESCAPE ? ::ERB::Escape : nil

      XHTML_1_0_PUBLIC_IDS = {
        "-//W3C//DTD XHTML 1.0 Strict//EN" => true,
        "-//W3C//DTD XHTML 1.0 Transitional//EN" => true,
        "-//W3C//DTD XHTML 1.0 Frameset//EN" => true,
      }.freeze

      XHTML_1_0_SYSTEM_IDS = {
        "http://www.w3.org/TR/xhtml1/DTD/xhtml1-strict.dtd" => true,
        "http://www.w3.org/TR/xhtml1/DTD/xhtml1-transitional.dtd" => true,
        "http://www.w3.org/TR/xhtml1/DTD/xhtml1-frameset.dtd" => true,
      }.freeze

      XHTML_VOID_ELEMENTS = {
        "area" => true, "base" => true, "basefont" => true, "br" => true,
        "col" => true, "frame" => true, "hr" => true, "img" => true,
        "input" => true, "isindex" => true, "link" => true, "meta" => true,
        "param" => true,
      }.freeze

      XHTML_NAME_TO_ID_ELEMENTS = {
        "a" => true, "p" => true, "div" => true, "img" => true, "map" => true,
        "applet" => true, "form" => true, "frame" => true, "iframe" => true,
      }.freeze

      XHTML_BOOLEAN_ATTRS = {
        "checked" => true, "compact" => true, "declare" => true, "defer" => true,
        "disabled" => true, "ismap" => true, "multiple" => true, "nohref" => true,
        "noresize" => true, "noshade" => true, "nowrap" => true, "readonly" => true,
        "selected" => true,
      }.freeze

      # Distinct subclass of XML::Text for disable-output-escaping nodes so hot
      # `TEXT_CLASS.equal?(kc)` checks in Writer route them straight to serialize_node
      # with zero branches or extra arguments on the normal XML::Text fast path.
      class TextNoEnc < XML::Text
      end

      class << self
        def encode_special_chars(str)
          len = str.bytesize
          return +"" if len == 0

          i = 0
          while i < len
            b = str.getbyte(i)
            if b <= 62 && (b == 38 || b == 60 || b == 62 || b == 34 || b == 13 || (b < 32 && b != 9 && b != 10))
              out = String.new("", capacity: len + 16)
              out.force_encoding(str.encoding) if str.encoding != Encoding::UTF_8
              encode_special_chars_slow(out, str, i, len)
              out.force_encoding(Encoding::UTF_8) if out.encoding != Encoding::UTF_8
              return out
            end
            i += 1
          end
          out = str.dup
          out.force_encoding(Encoding::UTF_8) if out.encoding != Encoding::UTF_8
          out
        end

        def encode_special_chars_slow(buf, str, first_esc, len)
          buf << str.byteslice(0, first_esc) if first_esc > 0
          seg_start = first_esc
          i = first_esc
          while i < len
            b = str.getbyte(i)
            if b <= 62 && (b == 38 || b == 60 || b == 62 || b == 34 || b == 13 || (b < 32 && b != 9 && b != 10))
              buf << str.byteslice(seg_start, i - seg_start) if i > seg_start
              if b == 38 # &
                buf << "&amp;"
              elsif b == 60 # <
                buf << "&lt;"
              elsif b == 62 # >
                buf << "&gt;"
              elsif b == 34 # "
                buf << "&quot;"
              elsif b == 13 # \r
                buf << "&#13;"
              elsif b == 0
                raise ArgumentError, "string contains null byte"
              else # invalid XML 1.0 C0 control
                buf << "&#xFFFD;"
              end
              seg_start = i + 1
            end
            i += 1
          end
          buf << str.byteslice(seg_start, len - seg_start) if seg_start < len
        end

        def escape_text(str)
          len = str.bytesize
          return str if len == 0

          i = 0
          while i < len
            b = str.getbyte(i)
            if b <= 62 && (b == 38 || b == 60 || b == 62 || b == 13)
              out = String.new("", capacity: len + 16)
              out.force_encoding(str.encoding) if str.encoding != Encoding::UTF_8
              escape_text_slow(out, str, i, len)
              return out
            end
            i += 1
          end
          str
        end

        def escape_text_into(buf, str)
          len = str.bytesize
          i = 0
          while i < len
            b = str.getbyte(i)
            if b <= 62 && (b == 38 || b == 60 || b == 62 || b == 13)
              escape_text_slow(buf, str, i, len)
              return
            end
            i += 1
          end
          buf << str
        end

        def escape_text_slow(buf, str, first_esc, len)
          buf << str.byteslice(0, first_esc) if first_esc > 0
          seg_start = first_esc
          i = first_esc
          while i < len
            b = str.getbyte(i)
            if b <= 62 && (b == 38 || b == 60 || b == 62 || b == 13)
              buf << str.byteslice(seg_start, i - seg_start) if i > seg_start
              if b == 38 # &
                buf << "&amp;"
              elsif b == 60 # <
                buf << "&lt;"
              elsif b == 62 # >
                buf << "&gt;"
              else # \r
                buf << "&#13;"
              end
              seg_start = i + 1
            end
            i += 1
          end
          buf << str.byteslice(seg_start, len - seg_start) if seg_start < len
        end

        def escape_attr_into(buf, str)
          len = str.bytesize
          i = 0
          while i < len
            b = str.getbyte(i)
            if b <= 62 && (b == 60 || b == 62 || (b <= 38 && (b == 38 || b == 34 || b == 13 || b == 10 || b == 9)))
              escape_attr_slow(buf, str, i, len)
              return
            end
            i += 1
          end
          buf << str
        end

        def escape_attr_slow(buf, str, first_esc, len)
          buf << str.byteslice(0, first_esc) if first_esc > 0
          seg_start = first_esc
          i = first_esc
          while i < len
            b = str.getbyte(i)
            if b <= 62 && (b == 60 || b == 62 || (b <= 38 && (b == 38 || b == 34 || b == 13 || b == 10 || b == 9)))
              buf << str.byteslice(seg_start, i - seg_start) if i > seg_start
              if b == 38 # &
                buf << "&amp;"
              elsif b == 60 # <
                buf << "&lt;"
              elsif b == 62 # >
                buf << "&gt;"
              elsif b == 34 # "
                buf << "&quot;"
              elsif b == 13 # \r
                buf << "&#13;"
              elsif b == 10 # \n
                buf << "&#10;"
              else # \t
                buf << "&#9;"
              end
              seg_start = i + 1
            end
            i += 1
          end
          buf << str.byteslice(seg_start, len - seg_start) if seg_start < len
        end

        def serialize_to_string(node, encoding, indentation, save_options)
          t = node._node_type
          is_doc = (t == XML::Node::DOCUMENT_NODE || t == XML::Node::HTML_DOCUMENT_NODE)
          doc = is_doc ? node : node._document
          if (save_options & (SO::AS_HTML | SO::AS_XHTML)) > 0 ||
              (doc && doc._node_type == XML::Node::HTML_DOCUMENT_NODE && (save_options & SO::AS_XML) == 0)
            eff_opts = ((save_options & (SO::AS_HTML | SO::AS_XHTML)) == 0) ? (save_options | SO::AS_HTML) : save_options
            return Html4Serializer.serialize_to_string(node, encoding, indentation, eff_opts)
          end
          if is_doc && (dtd = node.internal_subset) && xhtml_1_0_dtd?(dtd)
            return serialize_xhtml1_document(node, encoding, indentation, save_options)
          end
          cap = if is_doc
            src_sz = node._source_bytesize
            if src_sz > 0
              est = src_sz + (src_sz >> 3) + 64
              est > 16_777_216 ? 16_777_216 : est
            else
              4096
            end
          else
            256
          end
          writer = Writer.new(indentation, save_options, cap, doc, encoding)
          if is_doc
            writer.serialize_document(node, encoding)
          else
            writer.serialize_node(node, 0)
            writer.finalize_node_buf
          end
        end

        def xhtml_1_0_dtd?(dtd)
          ext = dtd.external_id
          return true if ext && XHTML_1_0_PUBLIC_IDS[ext]
          sys = dtd.system_id
          return true if sys && XHTML_1_0_SYSTEM_IDS[sys]
          false
        end

        def serialize_xhtml1_document(doc, encoding, indentation, save_options)
          writer = Writer.new(indentation, save_options, 4096, doc, encoding)
          writer.serialize_xhtml1_document(doc, encoding)
        end
      end

      # Shape-stable serializer writer optimized for Ruby HEAD ZJIT.
      class Writer
        ELEM_CLASS = XML::Element
        TEXT_CLASS = XML::Text
        MAX_RECURSION_DEPTH = 128

        # Pre-built frozen indentation strings matching XmlParser::INDENT_STRINGS ("\n", "\n ", ..., "\n" + " "*16)
        INDENTS = Array.new(17) { |n| -("\n" + " " * n) }.freeze
        TAB_INDENTS = Array.new(17) { |n| -("\n" + ("\t" * n)) }.freeze

        # Cached default 2-space indent prefixes matching libxml2's exact 60-byte indent cap (depth 0..30)!
        DEFAULT_INDENT_LINES = Array.new(31) { |d| -("\n" + "  " * d) }.freeze

        # Per-Thread/Ractor direct-mapped tag-name and attribute-name caches (never value-keyed).
        # Fetched ONCE per Writer#initialize (~8 ns/doc, 0 overhead in hot loops, 100% Thread- & Ractor-safe).
        # Each frozen TAG entry is a flat 72-element Array:
        #   0..17  = "<tag>"  / INDENTS[0..16] + "<tag>"
        #  18..35  = "<tag"   / INDENTS[0..16] + "<tag"
        #  36..53  = "</tag>" / INDENTS[0..16] + "</tag>"
        #  54..71  = "<tag/>" / INDENTS[0..16] + "<tag/>"
        class Cache
          attr_reader :tag_cache, :tag_keys, :tag_entries,
                      :ns_tag_cache, :ns_tag_keys, :ns_tag_prefs, :ns_tag_entries,
                      :attr_cache, :attr_keys, :attr_first, :attr_next,
                      :attr_ns_cache, :attr_ns_keys, :attr_ns_prefs, :attr_ns_first, :attr_ns_next,
                      :ea0_cache, :ea0_open, :ea0_key, :ea0_str

          def initialize
            @tag_cache      = {}
            @tag_keys       = Array.new(256)
            @tag_entries    = Array.new(256)

            @ns_tag_cache   = {}
            @ns_tag_keys    = Array.new(128)
            @ns_tag_prefs   = Array.new(128)
            @ns_tag_entries = Array.new(128)

            @attr_cache     = {}
            @attr_keys      = Array.new(512)
            @attr_first     = Array.new(512)
            @attr_next      = Array.new(512)

            @attr_ns_cache  = {}
            @attr_ns_keys   = Array.new(64)
            @attr_ns_prefs  = Array.new(64)
            @attr_ns_first  = Array.new(64)
            @attr_ns_next   = Array.new(64)

            @ea0_cache      = {}
            @ea0_open       = Array.new(256)
            @ea0_key        = Array.new(256)
            @ea0_str        = Array.new(256)
          end
        end

        attr_reader :buf

        def initialize(indentation, save_options, cap, doc = nil, encoding = nil)
          # Use ASCII-8BIT (BINARY) buffer during serialization so append_as_bytes & byteindex("\r")
          # never trigger O(N) UTF-8 coderange re-scans; force_encoding(UTF_8) once at the end (O(1))!
          @buf            = Pure::BinaryBuffer.new(cap)
          @esc            = String.new("", capacity: 256)
          @indentation      = indentation
          @indent_active    = ((save_options & SO::FORMAT) == 0 || indentation.empty?) ? 0 : 1
          @default_ind      = (@indent_active == 1 && indentation == "  ") ? 1 : 0
          @max_indent_depth = (@indent_active == 1 && indentation.bytesize > 0) ? (60 / indentation.bytesize) : 0
          @custom_indents   = nil
          @no_decl        = (save_options & SO::NO_DECLARATION) == 0 ? 0 : 1
          @no_empty_tags  = (save_options & SO::NO_EMPTY_TAGS) == 0 ? 0 : 1
          @fmt_depth      = 0
          @rec_depth      = 0
          @doc            = doc
          @escape_non_ascii = (encoding.nil? || encoding.empty?) ? 1 : 0
          @has_raw_attrs  = (doc && doc._has_attr_raw_values?) ? 1 : 0
          @has_ctrl_attr  = (doc.nil? || doc._has_ctrl_attr?) ? 1 : 0
          @check_cr       = 0
          @text_flags     = @escape_non_ascii
          @attr_flags     = @escape_non_ascii | (@has_ctrl_attr == 1 ? 2 : 0)

          c               = Thread.current[:nokogiri_serializer_cache] || (Thread.current[:nokogiri_serializer_cache] = Cache.new)
          @cache          = c
          @tag_keys       = c.tag_keys
          @tag_entries    = c.tag_entries
          @ns_tag_keys    = c.ns_tag_keys
          @ns_tag_prefs   = c.ns_tag_prefs
          @ns_tag_entries = c.ns_tag_entries
          @attr_keys      = c.attr_keys
          @attr_first     = c.attr_first
          @attr_next      = c.attr_next
          @attr_ns_keys   = c.attr_ns_keys
          @attr_ns_prefs  = c.attr_ns_prefs
          @attr_ns_first  = c.attr_ns_first
          @attr_ns_next   = c.attr_ns_next
          @ea0_open       = c.ea0_open
          @ea0_key        = c.ea0_key
          @ea0_str        = c.ea0_str
        end

        def serialize_document(doc, encoding)
          buf = @buf
          if @no_decl == 0
            standalone = doc._standalone
            if encoding && !encoding.empty?
              if standalone
                buf.append_as_bytes('<?xml version="', doc.version || "1.0", '" encoding="', encoding, '" standalone="', standalone, "\"?>\n")
              else
                buf.append_as_bytes('<?xml version="', doc.version || "1.0", '" encoding="', encoding, "\"?>\n")
              end
            elsif standalone
              buf.append_as_bytes('<?xml version="', doc.version || "1.0", '" standalone="', standalone, "\"?>\n")
            else
              buf.append_as_bytes('<?xml version="', doc.version || "1.0", "\"?>\n")
            end
          end

          c = doc._first_child
          while c
            if ELEM_CLASS.equal?(c.class)
              serialize_element_fast(c, buf, 0)
            else
              serialize_node(c, 0)
            end
            buf << "\n"
            c = c._next_sibling
          end
          buf.gsub!("\r", "&#13;") if @check_cr == 0 && buf.byteindex("\r")
          Pure::BinaryBuffer.to_utf8_string(buf)
        end

        def serialize_xhtml1_document(doc, encoding)
          buf = @buf
          if @no_decl == 0
            standalone = doc._standalone
            if encoding && !encoding.empty?
              if standalone
                buf.append_as_bytes('<?xml version="', doc.version || "1.0", '" encoding="', encoding, '" standalone="', standalone, "\"?>\n")
              else
                buf.append_as_bytes('<?xml version="', doc.version || "1.0", '" encoding="', encoding, "\"?>\n")
              end
            elsif standalone
              buf.append_as_bytes('<?xml version="', doc.version || "1.0", '" standalone="', standalone, "\"?>\n")
            else
              buf.append_as_bytes('<?xml version="', doc.version || "1.0", "\"?>\n")
            end
          end

          c = doc._first_child
          while c
            serialize_xhtml1_node(c, doc, encoding)
            buf << "\n"
            c = c._next_sibling
          end
          buf.gsub!("\r", "&#13;") if @check_cr == 0 && buf.byteindex("\r")
          Pure::BinaryBuffer.to_utf8_string(buf)
        end

        def serialize_xhtml1_node(node, doc, encoding)
          stack = nil
          cur = node
          while true
            if cur
              t = cur._node_type
              if t == XML::Node::ELEMENT_NODE
                first = emit_xhtml1_element_open(cur, doc, encoding)
                if first
                  ns = cur._namespace
                  prefix = ns ? ns.prefix : nil
                  (stack ||= []) << [cur._next_sibling, prefix, cur._name]
                  cur = first
                  next
                end
              else
                serialize_node(cur, 0)
              end
              break unless stack
              cur = cur._next_sibling
            else
              break if stack.nil? || stack.empty?
              nxt, prefix, name = stack.pop
              if prefix
                @buf.append_as_bytes("</", prefix, ":", name, ">")
              else
                @buf.append_as_bytes("</", name, ">")
              end
              cur = nxt
            end
          end
        end

        def emit_xhtml1_element_open(node, doc, encoding)
          buf = @buf
          ns = node._namespace
          prefix = ns ? ns.prefix : nil
          name = node._name
          if prefix
            buf.append_as_bytes("<", prefix, ":", name)
          else
            buf.append_as_bytes("<", name)
          end

          defs = node._ns_defs
          serialize_ns_defs(node, defs, buf) if defs
          if name == "html" && ns.nil? && defs.nil?
            buf << ' xmlns="http://www.w3.org/1999/xhtml"'
          end

          attrs = node._attrs
          if attrs
            has_id = false
            name_val = nil
            has_lang = false
            lang_val = nil
            has_xml_lang = false
            xml_lang_val = nil

            i = 0
            alen = attrs.length
            while i < alen
              an = attrs[i]
              av = attrs[i + 1]
              ans = attrs[i + 2]
              ap = ans ? ans.prefix : nil
              if ap.nil?
                if an == "id"
                  has_id = true
                elsif an == "name"
                  name_val = av
                elsif an == "lang"
                  has_lang = true
                  lang_val = av
                end
                if (av.nil? || av.empty?) && XHTML_BOOLEAN_ATTRS[an]
                  av = an
                end
                buf.append_as_bytes(" ", an, '="')
              else
                if ap == "xml" && an == "lang"
                  has_xml_lang = true
                  xml_lang_val = av
                end
                buf.append_as_bytes(" ", ap, ":", an, '="')
              end
              append_attr(buf, av) if av && !av.empty?
              buf << '"'
              i += 4
            end

            if name_val && !has_id && XHTML_NAME_TO_ID_ELEMENTS[name]
              buf << ' id="'
              append_attr(buf, name_val) unless name_val.empty?
              buf << '"'
            end
            if has_lang && !has_xml_lang
              buf << ' xml:lang="'
              append_attr(buf, lang_val) if lang_val && !lang_val.empty?
              buf << '"'
            elsif has_xml_lang && !has_lang
              buf << ' lang="'
              append_attr(buf, xml_lang_val) if xml_lang_val && !xml_lang_val.empty?
              buf << '"'
            end
          end

          addmeta = false
          parent_el = node._parent
          if name == "head" && parent_el && parent_el._node_type == XML::Node::ELEMENT_NODE &&
             parent_el._name == "html" && parent_el._parent.equal?(doc)
            has_meta = false
            mc = node._first_child
            while mc
              if mc._node_type == XML::Node::ELEMENT_NODE && mc._name == "meta"
                he = mc["http-equiv"]
                if he && he.casecmp?("Content-Type")
                  has_meta = true
                  break
                end
              end
              mc = mc._next_sibling
            end
            addmeta = !has_meta
          end

          first = node._first_child
          if first.nil?
            if prefix.nil? && XHTML_VOID_ELEMENTS[name] && !addmeta
              buf << " />"
              return nil
            end
            buf << ">"
            if addmeta
              meta_enc = (encoding && !encoding.empty?) ? encoding : "UTF-8"
              buf.append_as_bytes('<meta http-equiv="Content-Type" content="text/html; charset=', meta_enc, '" />')
            end
            if prefix
              buf.append_as_bytes("</", prefix, ":", name, ">")
            else
              buf.append_as_bytes("</", name, ">")
            end
            return nil
          end

          buf << ">"
          if addmeta
            meta_enc = (encoding && !encoding.empty?) ? encoding : "UTF-8"
            buf.append_as_bytes('<meta http-equiv="Content-Type" content="text/html; charset=', meta_enc, '" />')
          end
          first
        end

        def finalize_node_buf
          buf = @buf
          buf.gsub!("\r", "&#13;") if @check_cr == 0 && buf.byteindex("\r")
          Pure::BinaryBuffer.to_utf8_string(buf)
        end

        def serialize_node(node, depth)
          kc = node.class
          if ELEM_CLASS.equal?(kc)
            @fmt_depth = depth
            serialize_element_fast(node, @buf, 0)
            return
          elsif TEXT_CLASS.equal?(kc)
            s = node._content
            append_text(@buf, s) if s && !s.empty?
            return
          end

          t = node._node_type
          if t == XML::Node::ELEMENT_NODE
            @fmt_depth = depth
            serialize_element_fast(node, @buf, 0)
          elsif t == XML::Node::TEXT_NODE
            s = node._content
            if s && !s.empty?
              if TEXTNOENC_NAME.equal?(node._name)
                enable_per_node_cr_check if s.byteindex("\r")
                @buf.append_as_bytes(s)
              else
                append_text(@buf, s)
              end
            end
          elsif t == XML::Node::CDATA_SECTION_NODE
            s = node._content
            if s
              enable_per_node_cr_check if s.byteindex("\r")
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
              enable_per_node_cr_check if s.byteindex("\r")
              @buf.append_as_bytes("<!--", s, "-->")
            else
              @buf << "<!---->"
            end
          elsif t == XML::Node::PI_NODE
            s = node._content
            if s
              enable_per_node_cr_check if !s.empty? && s.byteindex("\r")
              @buf.append_as_bytes("<?", node._name, " ", s, "?>")
            else
              @buf.append_as_bytes("<?", node._name, "?>")
            end
          elsif t == XML::Node::ENTITY_REF_NODE
            @buf.append_as_bytes("&", node._name, ";")
          elsif t == XML::Node::DTD_NODE
            serialize_dtd(node)
          elsif t == XML::Node::ENTITY_DECL || t == XML::Node::ELEMENT_DECL || t == XML::Node::ATTRIBUTE_DECL
            @buf.append_as_bytes(node.to_s, "\n")
          elsif t == XML::Node::ATTRIBUTE_NODE
            ns = node._namespace
            s = node._content
            es = (s && !s.empty?) ? escape_attr_val(s) : ""
            if ns && ns.prefix
              @buf.append_as_bytes(" ", ns.prefix, ":", node._name, '="', es, '"')
            else
              @buf.append_as_bytes(" ", node._name, '="', es, '"')
            end
          elsif t == XML::Node::DOCUMENT_FRAG_NODE
            c = node._first_child
            while c
              serialize_node(c, depth)
              c = c._next_sibling
            end
          end
        end

        private

        def lookup_tag(slot, name)
          tag_cache = @cache.tag_cache
          entry = tag_cache[name]
          unless entry
            return nil if tag_cache.size >= 4096
            open_s  = -"<#{name}>"
            attr_s  = -"<#{name}"
            close_s = -"</#{name}>"
            empty_s = -"<#{name}/>"
            entry = Array.new(72)
            entry[0]  = open_s
            entry[18] = attr_s
            entry[36] = close_s
            entry[54] = empty_s
            indents = INDENTS
            k = 0
            while k < 17
              ind = indents[k]
              idx = k + 1
              entry[idx]      = -"#{ind}#{open_s}"
              entry[18 + idx] = -"#{ind}#{attr_s}"
              entry[36 + idx] = -"#{ind}#{close_s}"
              entry[54 + idx] = -"#{ind}#{empty_s}"
              k += 1
            end
            entry.freeze
            tag_cache[-name] = entry
          end
          if name.frozen?
            @tag_entries[slot] = entry
            @tag_keys[slot]    = name
          end
          entry
        end

        def lookup_ns_tag(slot, prefix, name)
          ns_tag_cache = @cache.ns_tag_cache
          sub = ns_tag_cache[prefix]
          unless sub
            return nil if ns_tag_cache.size >= 128
            sub = {}
            ns_tag_cache[-prefix] = sub
          end
          entry = sub[name]
          unless entry
            return nil if sub.size >= 512
            qname   = "#{prefix}:#{name}"
            open_s  = -"<#{qname}>"
            attr_s  = -"<#{qname}"
            close_s = -"</#{qname}>"
            empty_s = -"<#{qname}/>"
            entry = Array.new(72)
            entry[0]  = open_s
            entry[18] = attr_s
            entry[36] = close_s
            entry[54] = empty_s
            indents = INDENTS
            k = 0
            while k < 17
              ind = indents[k]
              idx = k + 1
              entry[idx]      = -"#{ind}#{open_s}"
              entry[18 + idx] = -"#{ind}#{attr_s}"
              entry[36 + idx] = -"#{ind}#{close_s}"
              entry[54 + idx] = -"#{ind}#{empty_s}"
              k += 1
            end
            entry.freeze
            sub[-name] = entry
          end
          if name.frozen? && prefix.frozen?
            @ns_tag_entries[slot] = entry
            @ns_tag_prefs[slot]   = prefix
            @ns_tag_keys[slot]    = name
          end
          entry
        end

        def lookup_attr_str(slot, name, is_first)
          attr_cache = @cache.attr_cache
          pair = attr_cache[name]
          unless pair
            return (is_first ? " #{name}=\"" : "\" #{name}=\"") if attr_cache.size >= 4096
            pair = [-" #{name}=\"", -"\" #{name}=\""].freeze
            attr_cache[-name] = pair
          end
          if name.frozen?
            @attr_first[slot] = pair[0]
            @attr_next[slot]  = pair[1]
            @attr_keys[slot]  = name
          end
          is_first ? pair[0] : pair[1]
        end

        def lookup_attr_ns_str(nslot, ap, an, is_first)
          attr_ns_cache = @cache.attr_ns_cache
          sub = attr_ns_cache[ap]
          unless sub
            return (is_first ? " #{ap}:#{an}=\"" : "\" #{ap}:#{an}=\"") if attr_ns_cache.size >= 128
            sub = {}
            attr_ns_cache[-ap] = sub
          end
          pair = sub[an]
          unless pair
            return (is_first ? " #{ap}:#{an}=\"" : "\" #{ap}:#{an}=\"") if sub.size >= 512
            pair = [-" #{ap}:#{an}=\"", -"\" #{ap}:#{an}=\""].freeze
            sub[-an] = pair
          end
          if an.frozen? && ap.frozen?
            @attr_ns_first[nslot] = pair[0]
            @attr_ns_next[nslot]  = pair[1]
            @attr_ns_prefs[nslot] = ap
            @attr_ns_keys[nslot]  = an
          end
          is_first ? pair[0] : pair[1]
        end

        def lookup_attr_into(slot, name, is_first, buf)
          attr_cache = @cache.attr_cache
          pair = attr_cache[name]
          unless pair
            if attr_cache.size >= 4096
              buf.append_as_bytes(is_first ? " " : '" ', name, '="')
              return
            end
            pair = [-" #{name}=\"", -"\" #{name}=\""].freeze
            attr_cache[-name] = pair
          end
          if name.frozen?
            @attr_first[slot] = pair[0]
            @attr_next[slot]  = pair[1]
            @attr_keys[slot]  = name
          end
          buf.append_as_bytes(is_first ? pair[0] : pair[1])
        end

        def lookup_attr_ns_into(nslot, ap, an, is_first, buf)
          attr_ns_cache = @cache.attr_ns_cache
          sub = attr_ns_cache[ap]
          unless sub
            if attr_ns_cache.size >= 128
              buf.append_as_bytes(is_first ? " " : '" ', ap, ":", an, '="')
              return
            end
            sub = {}
            attr_ns_cache[-ap] = sub
          end
          pair = sub[an]
          unless pair
            if sub.size >= 512
              buf.append_as_bytes(is_first ? " " : '" ', ap, ":", an, '="')
              return
            end
            pair = [-" #{ap}:#{an}=\"", -"\" #{ap}:#{an}=\""].freeze
            sub[-an] = pair
          end
          if an.frozen? && ap.frozen?
            @attr_ns_first[nslot] = pair[0]
            @attr_ns_next[nslot]  = pair[1]
            @attr_ns_prefs[nslot] = ap
            @attr_ns_keys[nslot]  = an
          end
          buf.append_as_bytes(is_first ? pair[0] : pair[1])
        end

        # Hot element serializer (3 args, minimal branches so ZJIT NEVER hits no_side_exits!):
        # - lead_off: 0 = no leading indent, 1..17 = INDENTS[lead_off - 1] fused into open tag!
        # - Handles both unprefixed AND prefixed elements (when no ns_defs / raw attrs) via flat 72-slot tag cache!
        # - Batches 3..9 adjacent strings into single buf.append_as_bytes calls to cut rb_str_buf_append C-call overhead.
        def serialize_element_fast(elem, buf, lead_off)
          ns   = elem._namespace
          defs = elem._ns_defs
          if defs || @has_raw_attrs == 1
            serialize_element_ns(elem, ns, defs, buf, lead_off)
            return
          end

          name = elem._name
          nlen = name.bytesize
          if nlen == 0
            serialize_element_ns(elem, ns, defs, buf, lead_off)
            return
          end

          if ns && (prefix = ns.prefix)
            plen = prefix.bytesize
            if plen == 0
              serialize_element_ns(elem, ns, defs, buf, lead_off)
              return
            end
            slot = ((prefix.getbyte(0) * 17) ^ (name.getbyte(0) * 33) ^ (name.getbyte(nlen - 1) * 7) ^ nlen) & 127
            if @ns_tag_keys[slot].equal?(name) && @ns_tag_prefs[slot].equal?(prefix)
              entry = @ns_tag_entries[slot]
            else
              entry = lookup_ns_tag(slot, prefix, name)
              unless entry
                serialize_element_ns(elem, ns, nil, buf, lead_off)
                return
              end
            end
          else
            slot = ((name.getbyte(0) * 33) ^ (name.getbyte(nlen >> 1) * 17) ^ (name.getbyte(nlen - 1) * 7) ^ nlen) & 255
            if @tag_keys[slot].equal?(name)
              entry = @tag_entries[slot]
            else
              entry = lookup_tag(slot, name)
              unless entry
                serialize_element_ns(elem, nil, nil, buf, lead_off)
                return
              end
            end
          end

          attrs = elem._attrs
          first = elem._first_child

          unless first
            serialize_empty_element(entry, attrs, buf, lead_off, slot)
            return
          end

          unless attrs
            if TEXT_CLASS.equal?(first.class)
              unless first._next_sibling
                s = first._content
                if s && s.bytesize > 0
                  buf.append_as_bytes(entry[lead_off], escape_text_val(s), entry[36])
                else
                  buf.append_as_bytes(entry[lead_off], entry[36])
                end
                return
              end
              buf.append_as_bytes(entry[lead_off])
              if @indent_active == 0
                trail_off = serialize_children_unformatted(first, buf)
              else
                @indent_active = 0
                trail_off = serialize_children_unformatted(first, buf)
                @indent_active = 1
              end
              buf.append_as_bytes(entry[trail_off + 36])
              return
            end
            buf.append_as_bytes(entry[lead_off])
            if @indent_active == 0
              trail_off = serialize_children_unformatted(first, buf)
              buf.append_as_bytes(entry[trail_off + 36])
            elsif can_indent_children?(first)
              serialize_children_formatted(first, buf)
              buf.append_as_bytes(entry[36])
            else
              @indent_active = 0
              trail_off = serialize_children_unformatted(first, buf)
              @indent_active = 1
              buf.append_as_bytes(entry[trail_off + 36])
            end
            return
          end

          if attrs.length == 4 && attrs[2].nil?
            an0 = attrs[0]
            nlen0 = an0.bytesize
            if nlen0 > 0
              open_str = entry[lead_off + 18]
              aslot = ((slot * 7) ^ (an0.getbyte(0) * 17) ^ nlen0) & 255
              oa0 = (@ea0_open[aslot].equal?(open_str) && @ea0_key[aslot].equal?(an0)) ? @ea0_str[aslot] : lookup_elem_a0_str(aslot, open_str, an0)
              av0 = attrs[1]
              eav0 = (av0 && av0.bytesize > 0) ? escape_attr_val(av0) : ""
              if TEXT_CLASS.equal?(first.class) && first._next_sibling.nil?
                s = first._content
                if s && s.bytesize > 0
                  buf.append_as_bytes(oa0, eav0, '">', escape_text_val(s), entry[36])
                else
                  buf.append_as_bytes(oa0, eav0, '">', entry[36])
                end
                return
              end
              buf.append_as_bytes(oa0, eav0, '">')
            else
              serialize_attrs_multi(slot, entry[lead_off + 18], attrs, buf, 0)
            end
          else
            serialize_attrs_multi(slot, entry[lead_off + 18], attrs, buf, 0)
          end

          if TEXT_CLASS.equal?(first.class)
            if first._next_sibling
              if @indent_active == 0
                trail_off = serialize_children_unformatted(first, buf)
              else
                @indent_active = 0
                trail_off = serialize_children_unformatted(first, buf)
                @indent_active = 1
              end
              buf.append_as_bytes(entry[trail_off + 36])
            else
              s = first._content
              if s && s.bytesize > 0
                buf.append_as_bytes(escape_text_val(s), entry[36])
              else
                buf.append_as_bytes(entry[36])
              end
            end
            return
          end

          if @indent_active == 0
            trail_off = serialize_children_unformatted(first, buf)
            buf.append_as_bytes(entry[trail_off + 36])
          elsif can_indent_children?(first)
            serialize_children_formatted(first, buf)
            buf.append_as_bytes(entry[36])
          else
            @indent_active = 0
            trail_off = serialize_children_unformatted(first, buf)
            @indent_active = 1
            buf.append_as_bytes(entry[trail_off + 36])
          end
        end

        def serialize_empty_element(entry, attrs, buf, lead_off, slot)
          if attrs
            if @no_empty_tags == 1
              serialize_attrs_multi(slot, entry[lead_off + 18], attrs, buf, 0)
              buf.append_as_bytes(entry[36])
            else
              serialize_attrs_multi(slot, entry[lead_off + 18], attrs, buf, 1)
            end
          elsif @no_empty_tags == 1
            buf.append_as_bytes(entry[lead_off], entry[36])
          else
            buf.append_as_bytes(entry[lead_off + 54])
          end
        end

        def can_indent_children?(first)
          c = first
          while c
            ct = c._node_type
            return false if ct == XML::Node::TEXT_NODE || ct == XML::Node::CDATA_SECTION_NODE || ct == XML::Node::ENTITY_REF_NODE
            c = c._next_sibling
          end
          true
        end

        def indent_line_for(depth)
          d = depth > @max_indent_depth ? @max_indent_depth : depth
          lines = (@custom_indents ||= [])
          lines[d] || (lines[d] = -("\n" + (@indentation * d)))
        end

        def serialize_children_formatted(first, buf)
          rec = @rec_depth
          if rec >= MAX_RECURSION_DEPTH
            serialize_subtree_iterative(first, buf, true)
            return
          end
          @rec_depth = rec + 1
          depth = @fmt_depth
          next_depth = depth + 1
          @fmt_depth = next_depth
          c = first
          if @default_ind == 1
            ind_lines = DEFAULT_INDENT_LINES
            child_ind = ind_lines[next_depth > 30 ? 30 : next_depth]
            parent_ind = ind_lines[depth > 30 ? 30 : depth]
            while c
              buf << child_ind
              if ELEM_CLASS.equal?(c.class)
                serialize_element_fast(c, buf, 0)
              else
                serialize_node(c, next_depth)
              end
              c = c._next_sibling
            end
            buf << parent_ind
          else
            child_ind = indent_line_for(next_depth)
            parent_ind = indent_line_for(depth)
            while c
              buf.append_as_bytes(child_ind)
              if ELEM_CLASS.equal?(c.class)
                serialize_element_fast(c, buf, 0)
              else
                serialize_node(c, next_depth)
              end
              c = c._next_sibling
            end
            buf.append_as_bytes(parent_ind)
          end
          @fmt_depth = depth
          @rec_depth = rec
        end

        # Unformatted child walker with pending INDENTS fusion:
        # Keeps hot loop strictly monomorphic on TEXT_CLASS / ELEM_CLASS (0 side exits, 0 no_side_exits!).
        def serialize_children_unformatted(first, buf)
          rec = @rec_depth
          if rec >= MAX_RECURSION_DEPTH
            return serialize_subtree_iterative(first, buf, false)
          end
          @rec_depth = rec + 1
          indents = INDENTS
          tab_indents = TAB_INDENTS
          c = first
          pending = 0
          while c
            kc = c.class
            if TEXT_CLASS.equal?(kc)
              s = c._content
              if s
                slen = s.bytesize
                if slen > 0
                  if slen <= 17 && s.equal?(indents[slen - 1])
                    buf << indents[pending - 1] if pending > 0
                    pending = slen
                  elsif slen <= 17 && s.equal?(tab_indents[slen - 1])
                    if pending > 0
                      buf << indents[pending - 1]
                      pending = 0
                    end
                    buf << s
                  else
                    if pending > 0
                      buf << indents[pending - 1]
                      pending = 0
                    end
                    append_text(buf, s)
                  end
                end
              end
              c = c._next_sibling
            elsif ELEM_CLASS.equal?(kc)
              serialize_element_fast(c, buf, pending)
              pending = 0
              c = c._next_sibling
            else
              c = serialize_other_child(c, buf, pending)
              pending = 0
            end
          end
          @rec_depth = rec
          pending
        end

        # Explicit-stack iterative fallback for deep subtrees (>= MAX_RECURSION_DEPTH):
        # zero overhead on normal shallow DOMs, 100% stack-safe at depth 5,000-50,000+.
        def serialize_subtree_iterative(first, buf, formatted)
          indents = INDENTS
          cur = first
          cur_fmt = formatted
          cur_pending = 0
          cur_parent_fmt_depth = @fmt_depth
          @fmt_depth = cur_parent_fmt_depth + 1 if cur_fmt
          stack = []

          while true
            if cur
              kc = cur.class
              if cur_fmt
                nd = @fmt_depth
                buf << (@default_ind != 0 ? DEFAULT_INDENT_LINES[nd > 30 ? 30 : nd] : indent_line_for(nd))
              end

              if ELEM_CLASS.equal?(kc) || (!TEXT_CLASS.equal?(kc) && cur._node_type == XML::Node::ELEMENT_NODE)
                lead_off = cur_fmt ? 0 : cur_pending
                cur_pending = 0
                first_child = emit_element_open_for_iterative(cur, buf, lead_off)
                if first_child
                  ns = cur._namespace
                  prefix = ns ? ns.prefix : nil
                  child_saved_indent = @indent_active
                  if child_saved_indent != 0 && can_indent_children?(first_child)
                    child_fmt = true
                  else
                    child_fmt = false
                    @indent_active = 0 if child_saved_indent != 0
                  end
                  stack.push([cur._next_sibling, cur_fmt, cur_pending, cur_parent_fmt_depth, @fmt_depth, child_saved_indent, prefix, cur._name])
                  cur = first_child
                  cur_fmt = child_fmt
                  cur_pending = 0
                  cur_parent_fmt_depth = @fmt_depth
                  @fmt_depth = cur_parent_fmt_depth + 1 if cur_fmt
                  next
                else
                  cur = cur._next_sibling
                  next
                end
              elsif TEXT_CLASS.equal?(kc)
                s = cur._content
                if s
                  slen = s.bytesize
                  if slen > 0
                    if !cur_fmt && slen <= 17 && s.equal?(indents[slen - 1])
                      buf << indents[cur_pending - 1] if cur_pending > 0
                      cur_pending = slen
                    else
                      if cur_pending > 0
                        buf << indents[cur_pending - 1]
                        cur_pending = 0
                      end
                      append_text(buf, s)
                    end
                  end
                end
                cur = cur._next_sibling
                next
              else
                if cur_pending > 0
                  buf << indents[cur_pending - 1]
                  cur_pending = 0
                end
                if cur._node_type == XML::Node::DOCUMENT_FRAG_NODE
                  fc = cur._first_child
                  if fc
                    stack.push([cur._next_sibling, cur_fmt, cur_pending, cur_parent_fmt_depth, @fmt_depth, @indent_active, nil, nil])
                    cur = fc
                    next
                  end
                else
                  serialize_node(cur, @fmt_depth)
                end
                cur = cur._next_sibling
                next
              end
            end

            if stack.empty?
              if cur_fmt
                buf << (@default_ind != 0 ? DEFAULT_INDENT_LINES[cur_parent_fmt_depth > 30 ? 30 : cur_parent_fmt_depth] : indent_line_for(cur_parent_fmt_depth))
                @fmt_depth = cur_parent_fmt_depth
              end
              return cur_pending
            end

            nxt_sib, parent_fmt, parent_pending, parent_pfmt_depth, saved_fmt_depth, saved_indent, close_prefix, close_name = stack.pop
            if cur_fmt
              buf << (@default_ind != 0 ? DEFAULT_INDENT_LINES[cur_parent_fmt_depth > 30 ? 30 : cur_parent_fmt_depth] : indent_line_for(cur_parent_fmt_depth))
            elsif cur_pending > 0
              buf << indents[cur_pending - 1]
            end
            @fmt_depth = saved_fmt_depth
            @indent_active = saved_indent
            if close_name
              if close_prefix
                buf.append_as_bytes("</", close_prefix, ":", close_name, ">")
              else
                buf.append_as_bytes("</", close_name, ">")
              end
            end
            cur = nxt_sib
            cur_fmt = parent_fmt
            cur_pending = parent_pending
            cur_parent_fmt_depth = parent_pfmt_depth
          end
        end

        def emit_element_open_for_iterative(elem, buf, lead_off)
          buf << INDENTS[lead_off - 1] if lead_off > 0
          ns = elem._namespace
          prefix = ns ? ns.prefix : nil
          name = elem._name
          if prefix
            buf.append_as_bytes("<", prefix, ":", name)
          else
            buf.append_as_bytes("<", name)
          end

          defs = elem._ns_defs
          serialize_ns_defs(elem, defs, buf) if defs

          attrs = elem._attrs
          first = elem._first_child
          if attrs
            if @has_raw_attrs != 0
              serialize_attrs_with_raw(elem, attrs, buf, (!first && @no_empty_tags == 0) ? 1 : 0)
              return nil unless first || @no_empty_tags != 0
              unless first
                if prefix
                  buf.append_as_bytes("</", prefix, ":", name, ">")
                else
                  buf.append_as_bytes("</", name, ">")
                end
                return nil
              end
            elsif first
              serialize_attrs_multi(0, "", attrs, buf, 0)
            elsif @no_empty_tags != 0
              serialize_attrs_multi(0, "", attrs, buf, 0)
              if prefix
                buf.append_as_bytes("</", prefix, ":", name, ">")
              else
                buf.append_as_bytes("</", name, ">")
              end
              return nil
            else
              serialize_attrs_multi(0, "", attrs, buf, 1)
              return nil
            end
          elsif first
            buf << ">"
          elsif @no_empty_tags != 0
            if prefix
              buf.append_as_bytes("></", prefix, ":", name, ">")
            else
              buf.append_as_bytes("></", name, ">")
            end
            return nil
          else
            buf << "/>"
            return nil
          end

          first
        end

        def serialize_other_child(c, buf, pending)
          buf << INDENTS[pending - 1] if pending > 0
          serialize_node(c, @fmt_depth)
          c._next_sibling
        end

        def lookup_elem_a0_str(aslot, open_str, an)
          if an.frozen?
            ea0_cache = @cache.ea0_cache
            sub = ea0_cache[open_str]
            fused = sub ? sub[an] : nil
            unless fused
              return "#{open_str} #{an}=\"" if ea0_cache.size >= 1024 || (sub && sub.size >= 64)
              fused = -"#{open_str} #{an}=\""
              sub ||= (ea0_cache[open_str] = {})
              sub[-an] = fused
            end
            @ea0_str[aslot]  = fused
            @ea0_open[aslot] = open_str
            @ea0_key[aslot]  = an
            fused
          else
            "#{open_str} #{an}=\""
          end
        end

        def attr_next_str(an, ans)
          if ans && (ap = ans.prefix)
            nslot = ((ap.getbyte(0) * 17) ^ an.getbyte(0) ^ an.bytesize) & 63
            if @attr_ns_keys[nslot].equal?(an) && @attr_ns_prefs[nslot].equal?(ap)
              @attr_ns_next[nslot]
            else
              lookup_attr_ns_str(nslot, ap, an, false)
            end
          else
            nlen = an.bytesize
            if nlen > 0
              slot = ((an.getbyte(0) * 33) ^ (an.getbyte(nlen >> 1) * 17) ^ (an.getbyte(nlen - 1) * 7) ^ nlen) & 511
              if @attr_keys[slot].equal?(an)
                @attr_next[slot]
              else
                lookup_attr_str(slot, an, false)
              end
            else
              '" ="'
            end
          end
        end

        # General-purpose multi-attr serializer with append_as_bytes batching: zero value-keyed caches!
        # Cold branches (prefixed first attr / empty open_str) live out-of-line so ZJIT keeps
        # serialize_attrs_multi under inline_budget and inlines escape_attr_val / attr_next_str!
        def serialize_attrs_multi(tslot, open_str, attrs, buf, is_empty)
          alen = attrs.length
          an0  = attrs[0]
          av0  = attrs[1]
          ans0 = attrs[2]
          if open_str.bytesize == 0 || ans0
            serialize_attrs_multi_cold(open_str, attrs, buf, is_empty, alen, an0, av0, ans0)
            return
          end

          nlen0 = an0.bytesize
          if nlen0 > 0
            aslot = ((tslot * 7) ^ (an0.getbyte(0) * 17) ^ nlen0) & 255
            oa0 = (@ea0_open[aslot].equal?(open_str) && @ea0_key[aslot].equal?(an0)) ? @ea0_str[aslot] : lookup_elem_a0_str(aslot, open_str, an0)
          else
            oa0 = "#{open_str} =\""
          end
          eav0 = (av0 && av0.bytesize > 0) ? escape_attr_val(av0) : ""

          if alen == 4
            buf.append_as_bytes(oa0, eav0, is_empty == 0 ? '">' : '"/>')
            return
          end

          p1   = attr_next_str(attrs[4], attrs[6])
          av1  = attrs[5]
          eav1 = (av1 && av1.bytesize > 0) ? escape_attr_val(av1) : ""
          if alen == 8
            buf.append_as_bytes(oa0, eav0, p1, eav1, is_empty == 0 ? '">' : '"/>')
            return
          elsif alen == 16
            p2   = attr_next_str(attrs[8], attrs[10])
            av2  = attrs[9]
            eav2 = (av2 && av2.bytesize > 0) ? escape_attr_val(av2) : ""
            p3   = attr_next_str(attrs[12], attrs[14])
            av3  = attrs[13]
            eav3 = (av3 && av3.bytesize > 0) ? escape_attr_val(av3) : ""
            buf.append_as_bytes(oa0, eav0, p1, eav1, p2, eav2, p3, eav3, is_empty == 0 ? '">' : '"/>')
            return
          end

          buf.append_as_bytes(oa0, eav0, p1, eav1)
          serialize_attrs_tail(attrs, 8, alen, buf, is_empty)
        end

        def serialize_attrs_multi_cold(open_str, attrs, buf, is_empty, alen, an0, av0, ans0)
          if open_str.bytesize > 0
            ap0 = ans0.prefix
            p0 = if ap0
              nslot0 = ((ap0.getbyte(0) * 17) ^ an0.getbyte(0) ^ an0.bytesize) & 63
              (@attr_ns_keys[nslot0].equal?(an0) && @attr_ns_prefs[nslot0].equal?(ap0)) ? @attr_ns_first[nslot0] : lookup_attr_ns_str(nslot0, ap0, an0, true)
            else
              nlen0 = an0.bytesize
              if nlen0 > 0
                s0 = ((an0.getbyte(0) * 33) ^ (an0.getbyte(nlen0 >> 1) * 17) ^ (an0.getbyte(nlen0 - 1) * 7) ^ nlen0) & 511
                @attr_keys[s0].equal?(an0) ? @attr_first[s0] : lookup_attr_str(s0, an0, true)
              else
                ' ="'
              end
            end
            eav0 = (av0 && av0.bytesize > 0) ? escape_attr_val(av0) : ""
            if alen == 4
              buf.append_as_bytes(open_str, p0, eav0, is_empty == 0 ? '">' : '"/>')
              return
            end
            buf.append_as_bytes(open_str, p0, eav0)
          else
            serialize_attr_first_cold(an0, av0, ans0, buf)
          end
          serialize_attrs_tail(attrs, 4, alen, buf, is_empty)
        end

        def serialize_attrs_tail(attrs, i, alen, buf, is_empty)
          while i < alen
            p0   = attr_next_str(attrs[i], attrs[i + 2])
            av   = attrs[i + 1]
            eav  = (av && av.bytesize > 0) ? escape_attr_val(av) : ""
            if i + 4 == alen
              buf.append_as_bytes(p0, eav, is_empty == 0 ? '">' : '"/>')
              return
            elsif i + 8 <= alen
              p1   = attr_next_str(attrs[i + 4], attrs[i + 6])
              av1  = attrs[i + 5]
              eav1 = (av1 && av1.bytesize > 0) ? escape_attr_val(av1) : ""
              if i + 8 == alen
                buf.append_as_bytes(p0, eav, p1, eav1, is_empty == 0 ? '">' : '"/>')
                return
              end
              buf.append_as_bytes(p0, eav, p1, eav1)
              i += 8
            else
              buf.append_as_bytes(p0, eav)
              i += 4
            end
          end
          buf << (is_empty == 0 ? '">' : '"/>')
        end

        def serialize_attr_first_cold(an, av, ans, buf)
          if ans && (ap = ans.prefix)
            nslot = ((ap.getbyte(0) * 17) ^ an.getbyte(0) ^ an.bytesize) & 63
            if @attr_ns_keys[nslot].equal?(an) && @attr_ns_prefs[nslot].equal?(ap)
              buf.append_as_bytes(@attr_ns_first[nslot])
            else
              lookup_attr_ns_into(nslot, ap, an, true, buf)
            end
          else
            nlen = an.bytesize
            if nlen > 0
              slot = ((an.getbyte(0) * 33) ^ (an.getbyte(nlen >> 1) * 17) ^ (an.getbyte(nlen - 1) * 7) ^ nlen) & 511
              if @attr_keys[slot].equal?(an)
                buf.append_as_bytes(@attr_first[slot])
              else
                lookup_attr_into(slot, an, true, buf)
              end
            else
              buf << ' ="'
            end
          end
          append_attr(buf, av) if av && !av.empty?
        end

        def serialize_element_ns(elem, ns, defs, buf, lead_off)
          buf << INDENTS[lead_off - 1] if lead_off > 0
          prefix = ns ? ns.prefix : nil
          name   = elem._name
          if prefix
            buf.append_as_bytes("<", prefix, ":", name)
          else
            buf.append_as_bytes("<", name)
          end

          serialize_ns_defs(elem, defs, buf) if defs

          attrs = elem._attrs
          first = elem._first_child
          if attrs
            if @has_raw_attrs != 0
              serialize_attrs_with_raw(elem, attrs, buf, (!first && @no_empty_tags == 0) ? 1 : 0)
              return unless first || @no_empty_tags != 0
              unless first
                if prefix
                  buf.append_as_bytes("</", prefix, ":", name, ">")
                else
                  buf.append_as_bytes("</", name, ">")
                end
                return
              end
            elsif first
              serialize_attrs_multi(0, "", attrs, buf, 0)
            elsif @no_empty_tags != 0
              serialize_attrs_multi(0, "", attrs, buf, 0)
              if prefix
                buf.append_as_bytes("</", prefix, ":", name, ">")
              else
                buf.append_as_bytes("</", name, ">")
              end
              return
            else
              serialize_attrs_multi(0, "", attrs, buf, 1)
              return
            end
          elsif first
            buf << ">"
          elsif @no_empty_tags != 0
            if prefix
              buf.append_as_bytes("></", prefix, ":", name, ">")
            else
              buf.append_as_bytes("></", name, ">")
            end
            return
          else
            buf << "/>"
            return
          end

          if @indent_active != 0 && can_indent_children?(first)
            serialize_children_formatted(first, buf)
          else
            saved_indent = @indent_active
            @indent_active = 0 if saved_indent != 0
            trail_off = serialize_children_unformatted(first, buf)
            @indent_active = saved_indent
            buf << INDENTS[trail_off - 1] if trail_off > 0
          end

          if prefix
            buf.append_as_bytes("</", prefix, ":", name, ">")
          else
            buf.append_as_bytes("</", name, ">")
          end
        end

        def serialize_ns_defs(elem, defs, buf)
          i = 0
          dlen = defs.length
          while i < dlen
            d = defs[i]
            dp = d.prefix
            dh = d.href
            edh = (dh && !dh.empty?) ? escape_attr_val(dh) : ""
            if dp
              buf.append_as_bytes(" xmlns:", dp, '="', edh, '"')
            else
              buf.append_as_bytes(' xmlns="', edh, '"')
            end
            i += 1
          end
        end

        def serialize_attrs_with_raw(elem, attrs, buf, is_empty)
          i = 0
          alen = attrs.length
          while i < alen
            an  = attrs[i]
            av  = attrs[i + 1]
            ans = attrs[i + 2]
            if ans && (ap = ans.prefix)
              buf.append_as_bytes(" ", ap, ":", an, '="')
            else
              buf.append_as_bytes(" ", an, '="')
            end
            raw = @doc._get_attr_raw_value(elem, an, ans)
            if raw
              append_attr_raw(buf, raw)
            elsif av && !av.empty?
              append_attr(buf, av)
            end
            buf << '"'
            i += 4
          end
          buf << (is_empty != 0 ? "/>" : ">")
        end

        def append_attr_raw(buf, s)
          len = s.bytesize
          i = 0
          while i < len
            b = s.getbyte(i)
            if b == 60 || b == 62 || b == 34 || b == 13 || b == 10 || b == 9
              seg = 0
              j = i
              while j < len
                c = s.getbyte(j)
                if c == 60 || c == 62 || c == 34 || c == 13 || c == 10 || c == 9
                  buf.append_as_bytes(s.byteslice(seg, j - seg)) if j > seg
                  if c == 60
                    buf << "&lt;"
                  elsif c == 62
                    buf << "&gt;"
                  elsif c == 34
                    buf << "&quot;"
                  elsif c == 13
                    buf << "&#13;"
                  elsif c == 10
                    buf << "&#10;"
                  else
                    buf << "&#9;"
                  end
                  seg = j + 1
                end
                j += 1
              end
              buf.append_as_bytes(s.byteslice(seg, len - seg)) if seg < len
              return
            end
            i += 1
          end
          buf.append_as_bytes(s)
        end

        def enable_per_node_cr_check
          if @check_cr == 0
            @buf.gsub!("\r", "&#13;") if @buf.byteindex("\r")
            @check_cr = 1
            @text_flags |= 2
            @attr_flags |= 4
          end
        end

        if HAS_ERB_ESCAPE
          def escape_text_val(s)
            return escape_text_val_slow(s) unless @text_flags == 0
            len = s.bytesize
            if len > 16
              if s.byteindex("&").nil? && s.byteindex("<").nil? && s.byteindex(">").nil?
                return s
              elsif s.byteindex('"').nil? && s.byteindex("'").nil?
                return ERB_ESCAPE.html_escape(s)
              else
                return escape_text_slow_str(s, 0, len)
              end
            end
            i = 0
            while i < len
              b = s.getbyte(i)
              if b <= 62 && (b == 38 || b == 60 || b == 62)
                return escape_text_slow_str(s, i, len)
              end
              i += 1
            end
            s
          end

          def escape_text_val_slow(s)
            return escape_text_non_ascii(s) if @escape_non_ascii == 1 && !s.ascii_only?
            len = s.bytesize
            if len > 16
              if s.byteindex("&").nil? && s.byteindex("<").nil? && s.byteindex(">").nil?
                return (@check_cr == 0 || s.byteindex("\r").nil?) ? s : escape_text_slow_str(s, 0, len)
              elsif s.byteindex('"').nil? && s.byteindex("'").nil? && (@check_cr == 0 || s.byteindex("\r").nil?)
                return ERB_ESCAPE.html_escape(s)
              else
                return escape_text_slow_str(s, 0, len)
              end
            end
            i = 0
            while i < len
              b = s.getbyte(i)
              if b <= 62 && (b == 38 || b == 60 || b == 62 || b == 13)
                return escape_text_slow_str(s, i, len)
              end
              i += 1
            end
            s
          end

          def escape_attr_val(s)
            return escape_attr_val_slow(s) unless @attr_flags == 0
            es = ERB_ESCAPE.html_escape(s)
            return s if es.equal?(s)
            return es if s.byteindex("'").nil?
            escape_attr_slow_str(s, 0, s.bytesize)
          end

          def escape_attr_val_slow(s)
            return escape_attr_non_ascii(s) if @escape_non_ascii == 1 && !s.ascii_only?
            return escape_attr_val_ctrl(s) if @has_ctrl_attr == 1
            es = ERB_ESCAPE.html_escape(s)
            if es.equal?(s)
              (@check_cr == 0 || s.byteindex("\r").nil?) ? s : escape_attr_slow_str(s, 0, s.bytesize)
            elsif s.byteindex("'").nil? && (@check_cr == 0 || s.byteindex("\r").nil?)
              es
            else
              escape_attr_slow_str(s, 0, s.bytesize)
            end
          end

          def escape_attr_val_ctrl(s)
            len = s.bytesize
            if len > 20
              es = ERB_ESCAPE.html_escape(s)
              if es.equal?(s)
                if s.byteindex("\n").nil? && s.byteindex("\t").nil? && (@check_cr == 0 || s.byteindex("\r").nil?)
                  return s
                else
                  return escape_attr_slow_str(s, 0, len)
                end
              elsif s.byteindex("'").nil? && s.byteindex("\n").nil? && s.byteindex("\t").nil? && (@check_cr == 0 || s.byteindex("\r").nil?)
                return es
              else
                return escape_attr_slow_str(s, 0, len)
              end
            end
            i = 0
            while i < len
              b = s.getbyte(i)
              if b <= 62
                if b > 38
                  return escape_attr_slow_str(s, i, len) if b == 60 || b == 62
                elsif b == 38 || b == 34 || (b <= 13 && (b == 13 || b == 10 || b == 9))
                  return escape_attr_slow_str(s, i, len)
                end
              end
              i += 1
            end
            s
          end

          def append_text(buf, s)
            len = s.bytesize
            return if len == 0
            buf.append_as_bytes(escape_text_val(s))
          end

          def append_attr(buf, s)
            len = s.bytesize
            return if len == 0
            buf.append_as_bytes(escape_attr_val(s))
          end
        else
          def escape_text_val(s)
            return escape_text_non_ascii(s) if @escape_non_ascii == 1 && !s.ascii_only?
            len = s.bytesize
            i = 0
            while i < len
              b = s.getbyte(i)
              if b <= 62 && (b == 38 || b == 60 || b == 62 || b == 13)
                return escape_text_slow_str(s, i, len)
              end
              i += 1
            end
            s
          end

          def escape_attr_val(s)
            return escape_attr_non_ascii(s) if @escape_non_ascii == 1 && !s.ascii_only?
            len = s.bytesize
            i = 0
            while i < len
              b = s.getbyte(i)
              if b <= 62 && (b == 60 || b == 62 || (b <= 38 && (b == 38 || b == 34 || b == 13 || b == 10 || b == 9)))
                return escape_attr_slow_str(s, i, len)
              end
              i += 1
            end
            s
          end

          def append_text(buf, s)
            len = s.bytesize
            return if len == 0
            buf.append_as_bytes(escape_text_val(s))
          end

          def append_attr(buf, s)
            len = s.bytesize
            return if len == 0
            buf.append_as_bytes(escape_attr_val(s))
          end
        end

        def escape_text_slow_str(s, first_esc, len)
          if len <= 2048
            esc = @esc
            esc.replace(s)
            esc.force_encoding(Encoding::ASCII_8BIT)
            shift = 0
            i = first_esc
            while i < len
              b = s.getbyte(i)
              if b <= 62 && (b == 38 || b == 60 || b == 62 || b == 13)
                if b == 38
                  esc.bytesplice(i + shift, 1, "&amp;")
                  shift += 4
                elsif b == 60
                  esc.bytesplice(i + shift, 1, "&lt;")
                  shift += 3
                elsif b == 62
                  esc.bytesplice(i + shift, 1, "&gt;")
                  shift += 3
                else
                  esc.bytesplice(i + shift, 1, "&#13;")
                  shift += 4
                end
              end
              i += 1
            end
            esc.force_encoding(Encoding::UTF_8)
            esc
          else
            out = String.new("", capacity: len + 16)
            Serializer.escape_text_slow(out, s, first_esc, len)
            out
          end
        end

        def escape_attr_slow_str(s, first_esc, len)
          out = String.new("", capacity: len + 16)
          Serializer.escape_attr_slow(out, s, first_esc, len)
          out
        end

        def escape_text_non_ascii(s)
          out = String.new("", capacity: s.bytesize + 32, encoding: Encoding::UTF_8)
          s.each_codepoint do |cp|
            if cp == 38
              out << "&amp;"
            elsif cp == 60
              out << "&lt;"
            elsif cp == 62
              out << "&gt;"
            elsif cp == 13
              out << "&#13;"
            elsif cp >= 128
              out << "&#x" << cp.to_s(16).upcase << ";"
            else
              out << cp
            end
          end
          out
        end

        def escape_attr_non_ascii(s)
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
            elsif cp == 13
              out << "&#13;"
            elsif cp == 10
              out << "&#10;"
            elsif cp == 9
              out << "&#9;"
            elsif cp >= 128
              out << "&#x" << cp.to_s(16).upcase << ";"
            else
              out << cp
            end
          end
          out
        end

        def serialize_dtd(dtd)
          buf = @buf
          buf.append_as_bytes("<!DOCTYPE ", dtd._name)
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

          notations = dtd._notations_hash
          first_child = dtd._first_child
          if (notations && !notations.empty?) || first_child || dtd._has_declarations?
            buf << " [\n"
            if notations && !notations.empty?
              notations.each_value do |n|
                if n.public_id
                  if n.system_id
                    buf.append_as_bytes("<!NOTATION ", n.name, ' PUBLIC "', n.public_id, '" "', n.system_id, "\" >\n")
                  else
                    buf.append_as_bytes("<!NOTATION ", n.name, ' PUBLIC "', n.public_id, "\" >\n")
                  end
                elsif n.system_id
                  buf.append_as_bytes("<!NOTATION ", n.name, ' SYSTEM "', n.system_id, "\" >\n")
                else
                  buf.append_as_bytes("<!NOTATION ", n.name, " >\n")
                end
              end
            end
            c = first_child
            while c
              serialize_node(c, 0)
              c = c._next_sibling
            end
            buf << "]>"
          else
            buf << ">"
          end
        end
      end
    end
  end
end
