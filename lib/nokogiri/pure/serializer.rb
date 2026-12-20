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

      # Distinct subclass of XML::Text for disable-output-escaping nodes so hot
      # `TEXT_CLASS.equal?(kc)` checks in Writer route them straight to serialize_node
      # with zero branches or extra arguments on the normal XML::Text fast path.
      class TextNoEnc < XML::Text
      end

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
          doc = is_doc ? node : node._document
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
          writer = Writer.new(indentation, save_options, cap, doc)
          if is_doc
            writer.serialize_document(node, encoding)
          else
            writer.serialize_node(node, 0)
            writer.finalize_node_buf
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

        # Per-Thread/Ractor direct-mapped tag-name and attribute-name caches (never value-keyed).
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
                      :ea0_cache, :ea0_open, :ea0_key, :ea0_str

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

            @ea0_cache     = {}
            @ea0_open      = Array.new(256)
            @ea0_key       = Array.new(256)
            @ea0_str       = Array.new(256)
          end
        end

        attr_reader :buf

        def initialize(indentation, save_options, cap, doc = nil)
          @buf           = String.new("", capacity: cap)
          @esc           = String.new("", capacity: 256)
          @indentation   = indentation
          @indent_active = ((save_options & SO::FORMAT) != 0 && !indentation.empty?) ? 1 : 0
          @default_ind   = (@indent_active != 0 && indentation == "  ") ? 1 : 0
          @no_decl       = (save_options & SO::NO_DECLARATION) != 0 ? 1 : 0
          @no_empty_tags = (save_options & SO::NO_EMPTY_TAGS) != 0 ? 1 : 0
          @fmt_depth     = 0
          @doc           = doc
          @has_raw_attrs = (doc && doc._has_attr_raw_values?) ? 1 : 0
          @check_cr      = 0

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
          @ea0_open      = c.ea0_open
          @ea0_key       = c.ea0_key
          @ea0_str       = c.ea0_str
        end

        def serialize_document(doc, encoding)
          buf = @buf
          if @no_decl == 0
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
          buf.gsub!("\r", "&#13;") if @check_cr == 0 && buf.byteindex("\r")
          buf
        end

        def finalize_node_buf
          buf = @buf
          buf.gsub!("\r", "&#13;") if @check_cr == 0 && buf.byteindex("\r")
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
                enable_per_node_cr_check if s.byteindex("\r")
                @buf << s
              else
                append_text(@buf, s)
              end
            end
          elsif t == XML::Node::CDATA_SECTION_NODE
            @buf << "<![CDATA["
            s = node._content
            if s
              enable_per_node_cr_check if s.byteindex("\r")
              @buf << s
            end
            @buf << "]]>"
          elsif t == XML::Node::COMMENT_NODE
            @buf << "<!--"
            s = node._content
            if s
              enable_per_node_cr_check if s.byteindex("\r")
              @buf << s
            end
            @buf << "-->"
          elsif t == XML::Node::PI_NODE
            @buf << "<?"
            @buf << node._name
            s = node._content
            if s && !s.empty?
              enable_per_node_cr_check if s.byteindex("\r")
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
          elsif t == XML::Node::ENTITY_DECL || t == XML::Node::ELEMENT_DECL || t == XML::Node::ATTRIBUTE_DECL
            @buf << node.to_s
            @buf << "\n"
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

        def lookup_attr_into(slot, name, is_first, buf)
          attr_cache = @cache.attr_cache
          pair = attr_cache[name]
          unless pair
            if attr_cache.size >= 4096
              buf << (is_first ? " " : '" ')
              buf << name
              buf << '="'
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
          buf << (is_first ? pair[0] : pair[1])
        end

        def lookup_attr_ns_into(nslot, ap, an, is_first, buf)
          attr_ns_cache = @cache.attr_ns_cache
          sub = attr_ns_cache[ap]
          unless sub
            if attr_ns_cache.size >= 128
              buf << (is_first ? " " : '" ')
              buf << ap
              buf << ":"
              buf << an
              buf << '="'
              return
            end
            sub = {}
            attr_ns_cache[-ap] = sub
          end
          pair = sub[an]
          unless pair
            if sub.size >= 512
              buf << (is_first ? " " : '" ')
              buf << ap
              buf << ":"
              buf << an
              buf << '="'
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
          buf << (is_first ? pair[0] : pair[1])
        end

        # Hot element serializer (3 args, minimal branches so ZJIT NEVER hits no_side_exits!):
        # - lead_off: 0 = no leading indent, 1..17 = INDENTS[lead_off - 1] fused into open tag!
        # - Saves `entry` in a local variable before recursion (100% collision-safe!).
        # - Single Array#[] per open/close tag via flat 72-element entry.
        def serialize_element_fast(elem, buf, lead_off)
          ns   = elem._namespace
          defs = elem._ns_defs
          if defs || (ns && ns.prefix) || @has_raw_attrs != 0
            serialize_element_ns(elem, ns, defs, buf, lead_off)
            return
          end

          name = elem._name
          nlen = name.bytesize
          if nlen == 0
            serialize_element_ns(elem, ns, defs, buf, lead_off)
            return
          end

          slot = ((name.getbyte(0) * 33) ^ nlen) & 255
          if @tag_keys[slot].equal?(name)
            entry = @tag_entries[slot]
          else
            entry = lookup_tag(slot, name)
            unless entry
              serialize_element_ns(elem, nil, nil, buf, lead_off)
              return
            end
          end

          attrs = elem._attrs
          first = elem._first_child

          unless first
            serialize_empty_element(entry, attrs, buf, lead_off, slot)
            return
          end

          if attrs
            if attrs.length == 4 && attrs[2].nil?
              an0 = attrs[0]
              nlen0 = an0.bytesize
              if nlen0 > 0
                open_str = entry[18 + lead_off]
                aslot = ((slot * 7) ^ (an0.getbyte(0) * 17) ^ nlen0) & 255
                if @ea0_open[aslot].equal?(open_str) && @ea0_key[aslot].equal?(an0)
                  buf << @ea0_str[aslot]
                else
                  lookup_elem_a0_into(aslot, open_str, an0, buf)
                end
                av0 = attrs[1]
                append_attr(buf, av0) if av0
                buf << '">'
              else
                serialize_attrs_multi(slot, entry[18 + lead_off], attrs, buf, 0)
              end
            else
              serialize_attrs_multi(slot, entry[18 + lead_off], attrs, buf, 0)
            end
          else
            if TEXT_CLASS.equal?(first.class)
              unless first._next_sibling
                s = first._content
                buf << entry[lead_off]
                append_text(buf, s) if s
                buf << entry[36]
                return
              end
              buf << entry[lead_off]
              saved_indent = @indent_active
              @indent_active = 0 if saved_indent != 0
              trail_off = serialize_children_unformatted(first, buf)
              @indent_active = saved_indent
              buf << entry[36 + trail_off]
              return
            end
            buf << entry[lead_off]
          end

          if TEXT_CLASS.equal?(first.class)
            if first._next_sibling
              saved_indent = @indent_active
              @indent_active = 0 if saved_indent != 0
              trail_off = serialize_children_unformatted(first, buf)
              @indent_active = saved_indent
              buf << entry[36 + trail_off]
            else
              s = first._content
              append_text(buf, s) if s
              buf << entry[36]
            end
            return
          end

          if @indent_active != 0 && can_indent_children?(first)
            serialize_children_formatted(first, buf)
            buf << entry[36]
          else
            saved_indent = @indent_active
            @indent_active = 0 if saved_indent != 0
            trail_off = serialize_children_unformatted(first, buf)
            @indent_active = saved_indent
            buf << entry[36 + trail_off]
          end
        end

        def serialize_empty_element(entry, attrs, buf, lead_off, slot)
          if attrs
            if @no_empty_tags != 0
              serialize_attrs_multi(slot, entry[18 + lead_off], attrs, buf, 0)
              buf << entry[36]
            else
              serialize_attrs_multi(slot, entry[18 + lead_off], attrs, buf, 1)
            end
          elsif @no_empty_tags != 0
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
          if @default_ind != 0 && next_depth < 33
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

        def lookup_elem_a0_into(aslot, open_str, an, buf)
          if an.frozen?
            ea0_cache = @cache.ea0_cache
            sub = ea0_cache[open_str]
            fused = sub ? sub[an] : nil
            unless fused
              if ea0_cache.size >= 1024 || (sub && sub.size >= 64)
                buf << open_str
                buf << " "
                buf << an
                buf << '="'
                return
              end
              fused = -"#{open_str} #{an}=\""
              sub ||= (ea0_cache[open_str] = {})
              sub[-an] = fused
            end
            @ea0_str[aslot]  = fused
            @ea0_open[aslot] = open_str
            @ea0_key[aslot]  = an
            buf << fused
          else
            buf << open_str
            buf << " "
            buf << an
            buf << '="'
          end
        end

        # General-purpose multi-attr serializer: zero value-keyed caches, zero miss allocations!
        def serialize_attrs_multi(tslot, open_str, attrs, buf, is_empty)
          alen = attrs.length
          olen = open_str.bytesize
          an0  = attrs[0]
          av0  = attrs[1]
          ans0 = attrs[2]

          if olen > 0 && ans0.nil?
            nlen0 = an0.bytesize
            if nlen0 > 0
              aslot = ((tslot * 7) ^ (an0.getbyte(0) * 17) ^ nlen0) & 255
              if @ea0_open[aslot].equal?(open_str) && @ea0_key[aslot].equal?(an0)
                buf << @ea0_str[aslot]
              else
                lookup_elem_a0_into(aslot, open_str, an0, buf)
              end
            else
              buf << open_str
              buf << ' ="'
            end
            append_attr(buf, av0) if av0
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
                lookup_attr_ns_into(nslot, ap, an, false, buf)
              end
            else
              nlen = an.bytesize
              if nlen > 0
                slot = ((an.getbyte(0) * 33) ^ nlen) & 255
                if @attr_keys[slot].equal?(an)
                  buf << @attr_next[slot]
                else
                  lookup_attr_into(slot, an, false, buf)
                end
              else
                buf << '" ="'
              end
            end
            append_attr(buf, av) if av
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
              lookup_attr_ns_into(nslot, ap, an, true, buf)
            end
          else
            nlen = an.bytesize
            if nlen > 0
              slot = ((an.getbyte(0) * 33) ^ nlen) & 255
              if @attr_keys[slot].equal?(an)
                buf << @attr_first[slot]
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
            if @has_raw_attrs != 0
              serialize_attrs_with_raw(elem, attrs, buf, (!first && @no_empty_tags == 0) ? 1 : 0)
              return unless first || @no_empty_tags != 0
              unless first
                buf << "</"
                if prefix
                  buf << prefix
                  buf << ":"
                end
                buf << name
                buf << ">"
                return
              end
            elsif first
              serialize_attrs_multi(0, "", attrs, buf, 0)
            elsif @no_empty_tags != 0
              serialize_attrs_multi(0, "", attrs, buf, 0)
              buf << "</"
              if prefix
                buf << prefix
                buf << ":"
              end
              buf << name
              buf << ">"
              return
            else
              serialize_attrs_multi(0, "", attrs, buf, 1)
              return
            end
          elsif first
            buf << ">"
          elsif @no_empty_tags != 0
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

          if @indent_active != 0 && can_indent_children?(first)
            serialize_children_formatted(first, buf)
          else
            saved_indent = @indent_active
            @indent_active = 0 if saved_indent != 0
            trail_off = serialize_children_unformatted(first, buf)
            @indent_active = saved_indent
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

        def serialize_attrs_with_raw(elem, attrs, buf, is_empty)
          i = 0
          alen = attrs.length
          while i < alen
            an  = attrs[i]
            av  = attrs[i + 1]
            ans = attrs[i + 2]
            buf << " "
            if ans && (ap = ans.prefix)
              buf << ap
              buf << ":"
            end
            buf << an
            buf << '="'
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
                  buf << s.byteslice(seg, j - seg) if j > seg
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
              buf << s.byteslice(seg, len - seg) if seg < len
              return
            end
            i += 1
          end
          buf << s
        end

        def enable_per_node_cr_check
          if @check_cr == 0
            @buf.gsub!("\r", "&#13;") if @buf.byteindex("\r")
            @check_cr = 1
          end
        end

        if HAS_ERB_ESCAPE
          def append_text(buf, s)
            len = s.bytesize
            return if len == 0
            if len > 16
              if !s.byteindex("&") && !s.byteindex("<") && !s.byteindex(">")
                if @check_cr != 0 && s.byteindex("\r")
                  append_text_slow(buf, s, 0, len)
                else
                  buf << s
                end
              elsif !s.byteindex('"') && !s.byteindex("'") && (@check_cr == 0 || !s.byteindex("\r"))
                buf << ERB_ESCAPE.html_escape(s)
              else
                append_text_slow(buf, s, 0, len)
              end
              return
            end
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

          def append_attr(buf, s)
            len = s.bytesize
            return if len == 0
            if len > 20
              es = ERB_ESCAPE.html_escape(s)
              if es.equal?(s)
                if s.byteindex("\n") || s.byteindex("\t") || (@check_cr != 0 && s.byteindex("\r"))
                  append_attr_slow(buf, s, 0, len)
                else
                  buf << s
                end
              elsif !s.byteindex("'") && !s.byteindex("\n") && !s.byteindex("\t") && (@check_cr == 0 || !s.byteindex("\r"))
                buf << es
              else
                append_attr_slow(buf, s, 0, len)
              end
              return
            end
            i = 0
            while i < len
              b = s.getbyte(i)
              if b <= 62
                if b > 38
                  if b == 60 || b == 62
                    append_attr_slow(buf, s, i, len)
                    return
                  end
                elsif b == 38 || b == 34 || (b <= 13 && (b == 13 || b == 10 || b == 9))
                  append_attr_slow(buf, s, i, len)
                  return
                end
              end
              i += 1
            end
            buf << s
          end
        else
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
        end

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

          notations = dtd._notations_hash
          first_child = dtd._first_child
          if (notations && !notations.empty?) || first_child
            buf << " [\n"
            if notations && !notations.empty?
              notations.each_value do |n|
                buf << "<!NOTATION "
                buf << n.name
                if n.public_id
                  buf << ' PUBLIC "'
                  buf << n.public_id
                  buf << '"'
                  if n.system_id
                    buf << ' "'
                    buf << n.system_id
                    buf << '"'
                  end
                elsif n.system_id
                  buf << ' SYSTEM "'
                  buf << n.system_id
                  buf << '"'
                end
                buf << " >\n"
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
