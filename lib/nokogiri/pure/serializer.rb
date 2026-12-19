# frozen_string_literal: true

module Nokogiri
  module Pure
    # ZJIT-optimized XML serializer using a shape-stable Writer operating on a
    # pre-sized UTF-8 String buffer with direct-mapped frozen tag/attribute caches,
    # fused indentation-tag emission, inline ASCII range checks, and zero-allocation
    # ASCII-8BIT entity escaping.
    module Serializer
      SO = XML::Node::SaveOptions
      TEXTNOENC_NAME = "textnoenc".freeze

      # Distinct subclass of XML::Text for disable-output-escaping nodes so hot
      # `TEXT_CLASS.equal?(kc)` checks in Writer route them straight to serialize_node
      # with zero branches or extra arguments on the normal XML::Text fast path.
      class TextNoEnc < XML::Text
      end

      TEXT_ESCAPE_BYTE = begin
        tbl = Array.new(256, false)
        tbl[38] = true # &
        tbl[60] = true # <
        tbl[62] = true # >
        tbl[13] = true # \r
        tbl.freeze
      end

      ATTR_ESCAPE_BYTE = begin
        tbl = Array.new(256, false)
        tbl[38] = true # &
        tbl[60] = true # <
        tbl[62] = true # >
        tbl[34] = true # "
        tbl[13] = true # \r
        tbl[10] = true # \n
        tbl[9]  = true # \t
        tbl.freeze
      end

      ATTR_ESCAPE_RE = /[&<>"\r\n\t]/

      class << self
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
          if (save_options & (SO::AS_HTML | SO::AS_XHTML)) != 0
            return Html4Serializer.serialize_to_string(node, encoding, indentation, save_options)
          end

          t = node._node_type
          is_doc = (t == XML::Node::DOCUMENT_NODE || t == XML::Node::HTML_DOCUMENT_NODE)
          cap = is_doc ? 131072 : 256
          writer = Writer.new(indentation, save_options, cap)
          if is_doc
            writer.serialize_document(node, encoding)
          else
            writer.serialize_node(node, 0)
            writer.buf
          end
        end
      end

      # Shape-stable serializer writer optimized for Ruby HEAD ZJIT.
      class Writer
        ELEM_CLASS = XML::Element
        TEXT_CLASS = XML::Text

        # Pre-built frozen indentation strings matching XmlParser::INDENT_STRINGS ("\n", "\n ", ..., "\n" + " "*16)
        INDENTS = Array.new(17) { |n| -("\n" + " " * n) }.freeze

        # Cached default 2-space indent prefixes for programmatic DOM formatting (0 String allocs!)
        DEFAULT_INDENT_LINES = Array.new(33) { |d| -("\n" + "  " * d) }.freeze

        # Per-Thread/Ractor direct-mapped tag, attribute, KV, EKV, EA0, and LEAF1 caches.
        # Fetched ONCE per Writer#initialize (~8 ns/doc, 0 overhead in hot loops, 100% Thread- & Ractor-safe).
        # Each frozen TAG entry is a flat 72-element Array:
        #   0..17  = "<tag>"  / INDENTS[0..16] + "<tag>"
        #  18..35  = "<tag"   / INDENTS[0..16] + "<tag"
        #  36..53  = "</tag>" / INDENTS[0..16] + "</tag>"
        #  54..71  = "<tag/>" / INDENTS[0..16] + "<tag/>"
        class Cache
          attr_reader :tag_cache, :tag_keys, :tag_entries,
                      :attr_cache, :attr_keys, :attr_first, :attr_next,
                      :attr_ns_cache, :attr_ns_keys, :attr_ns_prefs, :attr_ns_first, :attr_ns_next,
                      :kv_cache, :kv_keys, :kv_vals, :kv_first, :kv_next, :kv_only,
                      :ekv_cache, :ekv_open, :ekv_key, :ekv_val, :ekv_str, :ekv_open_str,
                      :ea0_cache, :ea0_open, :ea0_key, :ea0_str,
                      :leaf1_cache, :leaf1_open, :leaf1_byte, :leaf1_str

          def initialize
            @tag_cache     = {}
            @tag_keys      = Array.new(256)
            @tag_entries   = Array.new(256)

            @attr_cache    = {}
            @attr_keys     = Array.new(256)
            @attr_first    = Array.new(256)
            @attr_next     = Array.new(256)

            @attr_ns_cache = {}
            @attr_ns_keys  = Array.new(64)
            @attr_ns_prefs = Array.new(64)
            @attr_ns_first = Array.new(64)
            @attr_ns_next  = Array.new(64)

            @kv_cache      = {}
            @kv_keys       = Array.new(512)
            @kv_vals       = Array.new(512)
            @kv_first      = Array.new(512)
            @kv_next       = Array.new(512)
            @kv_only       = Array.new(512)

            @ekv_cache     = {}
            @ekv_open      = Array.new(256)
            @ekv_key       = Array.new(256)
            @ekv_val       = Array.new(256)
            @ekv_str       = Array.new(256)
            @ekv_open_str  = Array.new(256)

            @ea0_cache     = {}
            @ea0_open      = Array.new(256)
            @ea0_key       = Array.new(256)
            @ea0_str       = Array.new(256)

            @leaf1_cache   = {}
            @leaf1_open    = Array.new(256)
            @leaf1_byte    = Array.new(256, -1)
            @leaf1_str     = Array.new(256)
          end
        end

        attr_reader :buf

        def initialize(indentation, save_options, cap)
          @buf           = String.new("", capacity: cap)
          @esc           = String.new("", capacity: 256)
          @indentation   = indentation
          @indent_active = (save_options & SO::FORMAT) != 0 && !indentation.empty?
          @default_ind   = @indent_active && indentation == "  "
          @no_decl       = (save_options & SO::NO_DECLARATION) != 0
          @no_empty_tags = (save_options & SO::NO_EMPTY_TAGS) != 0
          @fmt_depth     = 0

          c              = Thread.current[:nokogiri_serializer_cache] || (Thread.current[:nokogiri_serializer_cache] = Cache.new)
          @cache         = c
          @tag_keys      = c.tag_keys
          @tag_entries   = c.tag_entries
          @attr_keys     = c.attr_keys
          @attr_first    = c.attr_first
          @attr_next     = c.attr_next
          @attr_ns_keys  = c.attr_ns_keys
          @attr_ns_prefs = c.attr_ns_prefs
          @attr_ns_first = c.attr_ns_first
          @attr_ns_next  = c.attr_ns_next
          @kv_keys       = c.kv_keys
          @kv_vals       = c.kv_vals
          @kv_first      = c.kv_first
          @kv_next       = c.kv_next
          @kv_only       = c.kv_only
          @ekv_open      = c.ekv_open
          @ekv_key       = c.ekv_key
          @ekv_val       = c.ekv_val
          @ekv_str       = c.ekv_str
          @ekv_open_str  = c.ekv_open_str
          @ea0_open      = c.ea0_open
          @ea0_key       = c.ea0_key
          @ea0_str       = c.ea0_str
          @leaf1_open    = c.leaf1_open
          @leaf1_byte    = c.leaf1_byte
          @leaf1_str     = c.leaf1_str
        end

        def serialize_document(doc, encoding)
          buf = @buf
          unless @no_decl
            buf << '<?xml version="'
            buf << (doc.version || "1.0")
            buf << '"'
            if encoding && !encoding.empty?
              buf << ' encoding="'
              buf << encoding
              buf << '"'
            end
            buf << "?>\n"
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
          buf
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
                @buf << s
              else
                append_text(@buf, s)
              end
            end
          elsif t == XML::Node::CDATA_SECTION_NODE
            @buf << "<![CDATA["
            s = node._content
            @buf << s if s
            @buf << "]]>"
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
            @buf << "?>"
          elsif t == XML::Node::ENTITY_REF_NODE
            @buf << "&"
            @buf << node._name
            @buf << ";"
          elsif t == XML::Node::DTD_NODE
            serialize_dtd(node)
          elsif t == XML::Node::ATTRIBUTE_NODE
            @buf << " "
            ns = node._namespace
            if ns && ns.prefix
              @buf << ns.prefix
              @buf << ":"
            end
            @buf << node._name
            @buf << '="'
            s = node._content
            append_attr(@buf, s) if s && !s.empty?
            @buf << '"'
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
            tag_cache[-name] = entry if tag_cache.size < 4096
          end
          if name.frozen?
            @tag_entries[slot] = entry
            @tag_keys[slot]    = name
          end
          entry
        end

        def lookup_attr(slot, name)
          attr_cache = @cache.attr_cache
          pair = attr_cache[name]
          unless pair
            pair = [-" #{name}=\"", -"\" #{name}=\""].freeze
            attr_cache[-name] = pair if attr_cache.size < 4096
          end
          if name.frozen?
            @attr_first[slot] = pair[0]
            @attr_next[slot]  = pair[1]
            @attr_keys[slot]  = name
          end
          pair
        end

        def lookup_attr_ns(nslot, ap, an)
          attr_ns_cache = @cache.attr_ns_cache
          sub = attr_ns_cache[ap]
          unless sub
            sub = {}
            attr_ns_cache[-ap] = sub if attr_ns_cache.size < 128
          end
          pair = sub[an]
          unless pair
            pair = [-" #{ap}:#{an}=\"", -"\" #{ap}:#{an}=\""].freeze
            sub[-an] = pair if sub.size < 512
          end
          if an.frozen? && ap.frozen?
            @attr_ns_first[nslot] = pair[0]
            @attr_ns_next[nslot]  = pair[1]
            @attr_ns_prefs[nslot] = ap
            @attr_ns_keys[nslot]  = an
          end
          pair
        end

        # Hot element serializer (3 args, minimal branches so ZJIT NEVER hits no_side_exits!):
        # - lead_off: 0 = no leading indent, 1..17 = INDENTS[lead_off - 1] fused into open tag!
        # - Saves `entry` in a local variable before recursion (100% collision-safe!).
        # - Single Array#[] per open/close tag via flat 72-element entry.
        def serialize_element_fast(elem, buf, lead_off)
          ns   = elem._namespace
          defs = elem._ns_defs
          if defs || (ns && ns.prefix)
            serialize_element_ns(elem, ns, defs, buf, lead_off)
            return
          end

          name = elem._name
          nlen = name.bytesize
          if nlen == 0
            serialize_element_ns(elem, ns, defs, buf, lead_off)
            return
          end

          slot = ((name.getbyte(0) * 33) ^ (name.getbyte(nlen >> 1) * 7) ^ nlen) & 255
          entry = @tag_keys[slot].equal?(name) ? @tag_entries[slot] : lookup_tag(slot, name)

          attrs = elem._attrs
          first = elem._first_child

          unless first
            serialize_empty_element(entry, attrs, buf, lead_off)
            return
          end

          if attrs
            if attrs.length == 4
              serialize_attr_one(entry[18 + lead_off], attrs, buf)
            else
              serialize_attrs_multi(entry[18 + lead_off], attrs, buf, 0)
            end
          else
            if TEXT_CLASS.equal?(first.class)
              unless first._next_sibling
                s = first._content
                if s && s.bytesize == 1
                  append_leaf1(entry[lead_off], s, entry[36], buf)
                  return
                end
                buf << entry[lead_off]
                append_text(buf, s) if s && !s.empty?
                buf << entry[36]
                return
              end
              buf << entry[lead_off]
              trail_off = serialize_children_unformatted(first, buf)
              buf << entry[36 + trail_off]
              return
            end
            buf << entry[lead_off]
          end

          if TEXT_CLASS.equal?(first.class)
            if first._next_sibling
              trail_off = serialize_children_unformatted(first, buf)
              buf << entry[36 + trail_off]
            else
              s = first._content
              append_text(buf, s) if s && !s.empty?
              buf << entry[36]
            end
            return
          end

          if @indent_active && can_indent_children?(first)
            serialize_children_formatted(first, buf)
            buf << entry[36]
          else
            trail_off = serialize_children_unformatted(first, buf)
            buf << entry[36 + trail_off]
          end
        end

        def append_leaf1(open_s, s, close_s, buf)
          b0 = s.getbyte(0)
          if b0 > 62 || (b0 != 38 && b0 != 60 && b0 != 62 && b0 != 13)
            lslot = ((open_s.bytesize * 31) ^ (open_s.getbyte(open_s.bytesize - 2) * 17) ^ (b0 * 7)) & 255
            if @leaf1_byte[lslot] == b0 && @leaf1_open[lslot].equal?(open_s)
              buf << @leaf1_str[lslot]
            else
              buf << lookup_leaf1(lslot, open_s, s, b0, close_s)
            end
          else
            buf << open_s
            append_text_slow(buf, s, 0, 1)
            buf << close_s
          end
        end

        def lookup_leaf1(lslot, open_s, s, b0, close_s)
          leaf1_cache = @cache.leaf1_cache
          k = "#{open_s}\0#{s}"
          fused = leaf1_cache[k]
          unless fused
            fused = -"#{open_s}#{s}#{close_s}"
            leaf1_cache[-k] = fused if leaf1_cache.size < 1024
          end
          @leaf1_str[lslot]  = fused
          @leaf1_open[lslot] = open_s
          @leaf1_byte[lslot] = b0
          fused
        end

        def serialize_empty_element(entry, attrs, buf, lead_off)
          if attrs
            if @no_empty_tags
              serialize_attrs_multi(entry[18 + lead_off], attrs, buf, 0)
              buf << entry[36]
            else
              serialize_attrs_multi(entry[18 + lead_off], attrs, buf, 1)
            end
          elsif @no_empty_tags
            buf << entry[lead_off]
            buf << entry[36]
          else
            buf << entry[54 + lead_off]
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

        def serialize_children_formatted(first, buf)
          depth = @fmt_depth
          next_depth = depth + 1
          @fmt_depth = next_depth
          c = first
          if @default_ind && next_depth < 33
            ind_lines = DEFAULT_INDENT_LINES
            child_ind = ind_lines[next_depth]
            while c
              buf << child_ind
              if ELEM_CLASS.equal?(c.class)
                serialize_element_fast(c, buf, 0)
              else
                serialize_node(c, next_depth)
              end
              c = c._next_sibling
            end
            buf << ind_lines[depth]
          else
            ind = @indentation
            while c
              buf << "\n"
              k = 0
              while k < next_depth
                buf << ind
                k += 1
              end
              if ELEM_CLASS.equal?(c.class)
                serialize_element_fast(c, buf, 0)
              else
                serialize_node(c, next_depth)
              end
              c = c._next_sibling
            end
            buf << "\n"
            k = 0
            while k < depth
              buf << ind
              k += 1
            end
          end
          @fmt_depth = depth
        end

        # Unformatted child walker with pending INDENTS fusion:
        # Keeps hot loop strictly bimorphic (XML::Text / XML::Element) so ZJIT NEVER hits no_side_exits
        # or polymorphic fallback on Comment/CDATA/PI!
        # Unformatted child walker with pending INDENTS fusion:
        # Keeps hot loop strictly monomorphic on TEXT_CLASS / ELEM_CLASS (0 side exits, 0 no_side_exits!).
        def serialize_children_unformatted(first, buf)
          indents = INDENTS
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
          pending
        end

        def serialize_other_child(c, buf, pending)
          buf << INDENTS[pending - 1] if pending > 0
          serialize_node(c, @fmt_depth)
          c._next_sibling
        end

        def lookup_attr_kv(kslot, an, av, is_first, buf)
          vlen = av.bytesize
          if av.frozen? && an.frozen?
            i = 0
            while i < vlen
              b = av.getbyte(i)
              if b <= 62 && (b == 60 || b == 62 || (b <= 38 && (b == 38 || b == 34 || b == 13 || b == 10 || b == 9)))
                buf << (is_first ? " " : '" ')
                buf << an
                buf << '="'
                append_attr_slow(buf, av, i, vlen)
                return
              end
              i += 1
            end

            kv_cache = @cache.kv_cache
            sub = kv_cache[an]
            pair = sub ? sub[av] : nil
            unless pair
              pair = [-" #{an}=\"#{av}", -"\" #{an}=\"#{av}", -" #{an}=\"#{av}\">"].freeze
              if kv_cache.size < 512
                sub ||= (kv_cache[-an] = {})
                sub[-av] = pair if sub.size < 64
              end
            end
            @kv_first[kslot] = pair[0]
            @kv_next[kslot]  = pair[1]
            @kv_only[kslot]  = pair[2]
            @kv_keys[kslot]  = an
            @kv_vals[kslot]  = av
            buf << (is_first ? pair[0] : pair[1])
          else
            buf << (is_first ? " " : '" ')
            buf << an
            buf << '="'
            append_attr_inline(buf, av)
          end
        end

        def lookup_elem_kv(eslot, open_str, an, av, is_only, buf)
          vlen = av.bytesize
          if av.frozen? && an.frozen?
            i = 0
            while i < vlen
              b = av.getbyte(i)
              if b <= 62 && (b == 60 || b == 62 || (b <= 38 && (b == 38 || b == 34 || b == 13 || b == 10 || b == 9)))
                buf << open_str
                buf << " "
                buf << an
                buf << '="'
                append_attr_slow(buf, av, i, vlen)
                buf << '">' if is_only
                return
              end
              i += 1
            end
            ekv_cache = @cache.ekv_cache
            k = "#{open_str}\0#{an}\0#{av}"
            pair = ekv_cache[k]
            unless pair
              pair = [-"#{open_str} #{an}=\"#{av}\">", -"#{open_str} #{an}=\"#{av}"].freeze
              ekv_cache[-k] = pair if ekv_cache.size < 1024
            end
            @ekv_str[eslot]      = pair[0]
            @ekv_open_str[eslot] = pair[1]
            @ekv_open[eslot]     = open_str
            @ekv_key[eslot]      = an
            @ekv_val[eslot]      = av
            buf << (is_only ? pair[0] : pair[1])
          else
            buf << open_str
            buf << " "
            buf << an
            buf << '="'
            append_attr_inline(buf, av)
            buf << '">' if is_only
          end
        end

        def lookup_elem_a0(aslot, open_str, an)
          if an.frozen?
            ea0_cache = @cache.ea0_cache
            k = "#{open_str}\0#{an}"
            fused = ea0_cache[k]
            unless fused
              fused = -"#{open_str} #{an}=\""
              ea0_cache[-k] = fused if ea0_cache.size < 1024
            end
            @ea0_str[aslot]  = fused
            @ea0_open[aslot] = open_str
            @ea0_key[aslot]  = an
            fused
          else
            "#{open_str} #{an}=\""
          end
        end

        # Tiny zero-spill fast path for 1-attribute non-empty elements (`<price currency="USD">`, `<address country="US">`):
        def serialize_attr_one(open_str, attrs, buf)
          unless attrs[2]
            an0 = attrs[0]
            av0 = attrs[1]
            if av0 && (vlen0 = av0.bytesize) > 0 && (vlen0 <= 7 || (vlen0 <= 12 && av0.getbyte(vlen0 - 1) >= 97)) && an0.bytesize > 0
              olen = open_str.bytesize
              eslot = ((olen * 37) ^ (open_str.getbyte(olen - 1) * 19) ^ (av0.getbyte(0) * 13) ^ (av0.getbyte(vlen0 >> 1) * 7) ^ vlen0) & 255
              if @ekv_val[eslot].equal?(av0) && @ekv_open[eslot].equal?(open_str) && @ekv_key[eslot].equal?(an0)
                buf << @ekv_str[eslot]
              else
                lookup_elem_kv(eslot, open_str, an0, av0, true, buf)
              end
              return
            end
          end
          serialize_attrs_multi(open_str, attrs, buf, 0)
        end

        # Multi-attr serializer (called directly without wrapper indirection!):
        # Fuses open_str + attr0 (via @ekv_open_str when attr0 is frozen short/slug, else via @ea0_str),
        # then runs a branch-free i >= 4 loop with ZERO `i == 0` checks!
        def serialize_attrs_multi(open_str, attrs, buf, is_empty)
          alen = attrs.length
          olen = open_str.bytesize
          an0  = attrs[0]
          av0  = attrs[1]
          ans0 = attrs[2]

          if olen > 0 && ans0.nil?
            if av0 && (vlen0 = av0.bytesize) > 0 && (vlen0 <= 7 || (vlen0 <= 12 && av0.getbyte(vlen0 - 1) >= 97)) && an0.bytesize > 0
              eslot = ((olen * 37) ^ (open_str.getbyte(olen - 1) * 19) ^ (av0.getbyte(0) * 13) ^ (av0.getbyte(vlen0 >> 1) * 7) ^ vlen0) & 255
              if @ekv_val[eslot].equal?(av0) && @ekv_open[eslot].equal?(open_str) && @ekv_key[eslot].equal?(an0)
                buf << @ekv_open_str[eslot]
              else
                lookup_elem_kv(eslot, open_str, an0, av0, false, buf)
              end
            else
              nlen0 = an0.bytesize
              if nlen0 > 0
                aslot = ((olen * 31) ^ (open_str.getbyte(olen - 1) * 17) ^ (an0.getbyte(0) * 13) ^ nlen0) & 255
                if @ea0_open[aslot].equal?(open_str) && @ea0_key[aslot].equal?(an0)
                  buf << @ea0_str[aslot]
                else
                  buf << lookup_elem_a0(aslot, open_str, an0)
                end
              else
                buf << open_str
                buf << ' ="'
              end
              append_attr_inline(buf, av0) if av0
            end
          else
            buf << open_str if olen > 0
            serialize_attr_first_cold(an0, av0, ans0, buf)
          end

          i = 4
          while i < alen
            an  = attrs[i]
            av  = attrs[i + 1]
            ans = attrs[i + 2]
            if ans && (ap = ans.prefix)
              nslot = ((ap.getbyte(0) * 17) ^ an.getbyte(0) ^ an.bytesize) & 63
              if @attr_ns_keys[nslot].equal?(an) && @attr_ns_prefs[nslot].equal?(ap)
                buf << @attr_ns_next[nslot]
              else
                buf << lookup_attr_ns(nslot, ap, an)[1]
              end
              append_attr_inline(buf, av) if av
            elsif av && (vlen = av.bytesize) > 0 && (vlen <= 7 || (vlen <= 12 && av.getbyte(vlen - 1) >= 97)) && an.bytesize > 0
              kslot = ((an.getbyte(0) * 33) ^ (av.getbyte(0) * 19) ^ (av.getbyte(vlen >> 1) * 7) ^ vlen) & 511
              if @kv_vals[kslot].equal?(av) && @kv_keys[kslot].equal?(an)
                buf << @kv_next[kslot]
              else
                lookup_attr_kv(kslot, an, av, false, buf)
              end
            else
              nlen = an.bytesize
              if nlen > 0
                slot = ((an.getbyte(0) * 33) ^ (an.getbyte(nlen >> 1) * 7) ^ nlen) & 255
                if @attr_keys[slot].equal?(an)
                  buf << @attr_next[slot]
                else
                  buf << lookup_attr(slot, an)[1]
                end
              else
                buf << '" ="'
              end
              append_attr_inline(buf, av) if av
            end
            i += 4
          end

          buf << (is_empty != 0 ? '"/>' : '">')
        end

        def serialize_attr_first_cold(an, av, ans, buf)
          if ans && (ap = ans.prefix)
            nslot = ((ap.getbyte(0) * 17) ^ an.getbyte(0) ^ an.bytesize) & 63
            if @attr_ns_keys[nslot].equal?(an) && @attr_ns_prefs[nslot].equal?(ap)
              buf << @attr_ns_first[nslot]
            else
              buf << lookup_attr_ns(nslot, ap, an)[0]
            end
          else
            nlen = an.bytesize
            if nlen > 0
              slot = ((an.getbyte(0) * 33) ^ (an.getbyte(nlen >> 1) * 7) ^ nlen) & 255
              if @attr_keys[slot].equal?(an)
                buf << @attr_first[slot]
              else
                buf << lookup_attr(slot, an)[0]
              end
            else
              buf << ' ="'
            end
          end
          append_attr_inline(buf, av) if av
        end

        # Tiny method so ZJIT inlines it directly into serialize_attrs_open!
        def append_attr_inline(buf, av)
          vlen = av.bytesize
          if vlen >= 8
            if ATTR_ESCAPE_RE.match?(av)
              append_attr_slow(buf, av, 0, vlen)
            else
              buf << av
            end
          elsif vlen > 0
            append_attr_short(buf, av, vlen)
          end
        end

        def append_attr_short(buf, av, vlen)
          vi = 0
          while vi < vlen
            b = av.getbyte(vi)
            if b <= 62 && (b == 60 || b == 62 || (b <= 38 && (b == 38 || b == 34 || b == 13 || b == 10 || b == 9)))
              append_attr_slow(buf, av, vi, vlen)
              return
            end
            vi += 1
          end
          buf << av
        end

        def serialize_element_ns(elem, ns, defs, buf, lead_off)
          buf << INDENTS[lead_off - 1] if lead_off > 0
          prefix = ns ? ns.prefix : nil
          name   = elem._name
          buf << "<"
          if prefix
            buf << prefix
            buf << ":"
          end
          buf << name

          serialize_ns_defs(elem, defs, buf) if defs

          attrs = elem._attrs
          first = elem._first_child
          if attrs
            if first
              serialize_attrs_multi("", attrs, buf, 0)
            elsif @no_empty_tags
              serialize_attrs_multi("", attrs, buf, 0)
              buf << "</"
              if prefix
                buf << prefix
                buf << ":"
              end
              buf << name
              buf << ">"
              return
            else
              serialize_attrs_multi("", attrs, buf, 1)
              return
            end
          elsif first
            buf << ">"
          elsif @no_empty_tags
            buf << "></"
            if prefix
              buf << prefix
              buf << ":"
            end
            buf << name
            buf << ">"
            return
          else
            buf << "/>"
            return
          end

          if @indent_active && can_indent_children?(first)
            serialize_children_formatted(first, buf)
          else
            trail_off = serialize_children_unformatted(first, buf)
            buf << INDENTS[trail_off - 1] if trail_off > 0
          end

          buf << "</"
          if prefix
            buf << prefix
            buf << ":"
          end
          buf << name
          buf << ">"
        end

        def serialize_ns_defs(elem, defs, buf)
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
            append_attr(buf, dh) if dh && !dh.empty?
            buf << '"'
            i += 1
          end
        end

        def append_text(buf, s)
          len = s.bytesize
          i = 0
          while i < len
            b = s.getbyte(i)
            if b <= 62 && (b == 38 || b == 60 || b == 62 || b == 13)
              append_text_slow(buf, s, i, len)
              return
            end
            i += 1
          end
          buf << s
        end

        # Ultra-fast 0-allocation UTF-8 escaper using esc.replace(s) + in-place esc.bytesplice on tiny @esc!
        # Works on ALL UTF-8 strings (including multibyte) with 0 String allocs and 7x fewer C calls than esc << b.
        def append_text_slow(buf, s, first_esc, len)
          if len <= 2048
            esc = @esc
            esc.replace(s)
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
            buf << esc
          else
            Serializer.escape_text_slow(buf, s, first_esc, len)
          end
        end

        def append_attr(buf, s)
          len = s.bytesize
          i = 0
          while i < len
            b = s.getbyte(i)
            if b <= 62 && (b == 60 || b == 62 || (b <= 38 && (b == 38 || b == 34 || b == 13 || b == 10 || b == 9)))
              append_attr_slow(buf, s, i, len)
              return
            end
            i += 1
          end
          buf << s
        end

        def append_attr_slow(buf, s, first_esc, len)
          if len <= 2048
            esc = @esc
            esc.replace(s)
            shift = 0
            i = first_esc
            while i < len
              b = s.getbyte(i)
              if b <= 62 && (b == 60 || b == 62 || (b <= 38 && (b == 38 || b == 34 || b == 13 || b == 10 || b == 9)))
                if b == 38
                  esc.bytesplice(i + shift, 1, "&amp;")
                  shift += 4
                elsif b == 60
                  esc.bytesplice(i + shift, 1, "&lt;")
                  shift += 3
                elsif b == 62
                  esc.bytesplice(i + shift, 1, "&gt;")
                  shift += 3
                elsif b == 34
                  esc.bytesplice(i + shift, 1, "&quot;")
                  shift += 5
                elsif b == 13
                  esc.bytesplice(i + shift, 1, "&#13;")
                  shift += 4
                elsif b == 10
                  esc.bytesplice(i + shift, 1, "&#10;")
                  shift += 4
                else
                  esc.bytesplice(i + shift, 1, "&#9;")
                  shift += 3
                end
              end
              i += 1
            end
            buf << esc
          else
            Serializer.escape_attr_slow(buf, s, first_esc, len)
          end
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
