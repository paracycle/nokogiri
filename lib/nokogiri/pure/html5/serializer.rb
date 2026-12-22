# frozen_string_literal: true

require_relative "constants"

module Nokogiri
  module Pure
    module Html5
      # ZJIT-optimized HTML5 fragment/document serializer using a single UTF-8 output buffer.
      module Serializer
        ELEMENT_NODE = 1
        ATTRIBUTE_NODE = 2
        TEXT_NODE = 3
        CDATA_SECTION_NODE = 4
        PI_NODE = 7
        COMMENT_NODE = 8
        DOCUMENT_NODE = 9
        DOCUMENT_FRAG_NODE = 11
        HTML_DOCUMENT_NODE = 13
        DTD_NODE = 14

        XML_NS_URI = Constants::XML_NS_URI
        XMLNS_NS_URI = Constants::XMLNS_NS_URI
        XLINK_NS_URI = Constants::XLINK_NS_URI

        # Single-lookup classification for the 29 HTML tags with special serialization behavior.
        # 1 = void, 2 = rawtext, 3 = noscript (conditional rawtext), 4 = pre/textarea/listing.
        # All other HTML tags return nil in one hash lookup.
        KIND_VOID = 1
        KIND_RAWTEXT = 2
        KIND_NOSCRIPT = 3
        KIND_PRE = 4

        HTML_TAG_KIND = {
          "area" => KIND_VOID,
          "base" => KIND_VOID,
          "basefont" => KIND_VOID,
          "bgsound" => KIND_VOID,
          "br" => KIND_VOID,
          "col" => KIND_VOID,
          "embed" => KIND_VOID,
          "frame" => KIND_VOID,
          "hr" => KIND_VOID,
          "img" => KIND_VOID,
          "input" => KIND_VOID,
          "keygen" => KIND_VOID,
          "link" => KIND_VOID,
          "meta" => KIND_VOID,
          "param" => KIND_VOID,
          "source" => KIND_VOID,
          "track" => KIND_VOID,
          "wbr" => KIND_VOID,
          "style" => KIND_RAWTEXT,
          "script" => KIND_RAWTEXT,
          "xmp" => KIND_RAWTEXT,
          "iframe" => KIND_RAWTEXT,
          "noembed" => KIND_RAWTEXT,
          "noframes" => KIND_RAWTEXT,
          "plaintext" => KIND_RAWTEXT,
          "noscript" => KIND_NOSCRIPT,
          "pre" => KIND_PRE,
          "textarea" => KIND_PRE,
          "listing" => KIND_PRE,
        }.freeze

        # Single-lookup metadata table per known HTML tag:
        # [kind (0=normal, 1=void, 2=rawtext, 3=noscript, 4=pre), "<tag>", "<tag", "</tag>"]
        # Gives tag classification AND pre-interned open/close strings in ONE hash lookup!
        TAG_META = begin
          h = {}
          Constants::TAG_NAMES.each_with_index do |n, idx|
            next if idx == 0
            kind = HTML_TAG_KIND[n] || 0
            h[n] = [kind, -"<#{n}>", -"<#{n}", -"</#{n}>"].freeze
          end
          h.freeze
        end

        TEXT_ESCAPE_BYTE = begin
          table = Array.new(256, false)
          table[38] = true # &
          table[60] = true # <
          table[62] = true # >
          table[194] = true # first byte of UTF-8 U+00A0
          table.freeze
        end

        ATTR_ESCAPE_BYTE = begin
          table = Array.new(256, false)
          table[34] = true # "
          table[38] = true # &
          table[60] = true # <
          table[62] = true # >
          table[194] = true # first byte of UTF-8 U+00A0
          table.freeze
        end

        class << self
          def serialize(node, preserve_newline = false, noscript_as_text = false)
            node_type = node._node_type
            is_doc = node_type == DOCUMENT_NODE || node_type == HTML_DOCUMENT_NODE || node_type == DOCUMENT_FRAG_NODE
            writer = Writer.new(is_doc ? 32_768 : 256, preserve_newline, noscript_as_text)
            writer.serialize(node)
          end

          def prepend_newline?(node)
            return false unless node._node_type == ELEMENT_NODE
            return false unless node._namespace.nil?
            return false unless HTML_TAG_KIND[node._name] == KIND_PRE

            child = node._first_child
            return false unless child && child._node_type == TEXT_NODE

            content = child._content
            return false unless content && content.bytesize > 0

            content.getbyte(0) == 10
          end
        end

        # Shape-stable writer: all state is created here, in a fixed order.
        class Cache
          attr_reader :tag_keys, :tag_metas

          def initialize
            @tag_keys  = Array.new(128)
            @tag_metas = Array.new(128)
          end
        end

        class Writer
          MAX_RECURSION_DEPTH = 128

          attr_reader :buf

          def initialize(capacity, preserve_newline, noscript_as_text)
            @buf  = Pure::BinaryBuffer.new(capacity)
            @esc  = Pure::BinaryBuffer.new(256)
            @aesc = Pure::BinaryBuffer.new(256)
            @preserve_newline = preserve_newline
            @noscript_as_text = noscript_as_text
            @rec_depth = 0
            c = Thread.current[:nokogiri_html5_serializer_cache] || (Thread.current[:nokogiri_html5_serializer_cache] = Cache.new)
            @tag_keys  = c.tag_keys
            @tag_metas = c.tag_metas
          end

          def serialize(node)
            node_type = node._node_type
            if node_type == DOCUMENT_NODE || node_type == HTML_DOCUMENT_NODE || node_type == DOCUMENT_FRAG_NODE
              serialize_children(node._first_child, false)
            elsif node_type == ELEMENT_NODE
              serialize_element(node)
            elsif node_type == TEXT_NODE
              content = node._content
              if content && !content.empty?
                parent = node._parent
                if parent && parent._node_type == ELEMENT_NODE && parent._namespace.nil?
                  kind = HTML_TAG_KIND[parent._name]
                  if kind == KIND_RAWTEXT || (kind == KIND_NOSCRIPT && @noscript_as_text)
                    @buf.append_as_bytes(content)
                    return Pure::BinaryBuffer.to_utf8_string(@buf)
                  end
                end
                append_text(content)
              end
            else
              serialize_other(node, node_type)
            end
            Pure::BinaryBuffer.to_utf8_string(@buf)
          end

          private

          def serialize_children(child, rawtext)
            d = @rec_depth
            if d >= MAX_RECURSION_DEPTH
              serialize_children_iterative(child, rawtext)
              return
            end
            @rec_depth = d + 1
            buf = @buf
            while child
              node_type = child._node_type
              if node_type == ELEMENT_NODE
                serialize_element(child)
              elsif node_type == TEXT_NODE
                content = child._content
                if content && !content.empty?
                  if rawtext
                    buf.append_as_bytes(content)
                  else
                    append_text(content)
                  end
                end
              else
                serialize_other(child, node_type)
              end
              child = child._next_sibling
            end
            @rec_depth = d
          end

          def serialize_children_iterative(first_child, first_rawtext)
            buf = @buf
            stack = []
            cur = first_child
            rawtext = first_rawtext

            while true
              if cur
                node_type = cur._node_type
                if node_type == ELEMENT_NODE
                  name = cur._name
                  namespace = cur._namespace
                  attrs = cur._attrs
                  meta = TAG_META[name]
                  fc = cur._first_child

                  if meta
                    kind = namespace.nil? ? meta[0] : 0
                    if attrs
                      buf << meta[2]
                      append_attrs(attrs)
                      buf << ">"
                    else
                      buf << meta[1]
                    end
                    if kind == KIND_VOID
                      cur = cur._next_sibling
                      next
                    end
                    child_raw = false
                    if kind == KIND_PRE
                      if @preserve_newline && fc && fc._node_type == TEXT_NODE
                        c = fc._content
                        buf << "\n" if c && c.bytesize > 0 && c.getbyte(0) == 10
                      end
                    elsif kind != 0
                      child_raw = kind == KIND_RAWTEXT || @noscript_as_text
                    end
                    if fc
                      stack.push([cur._next_sibling, meta[3], rawtext])
                      cur = fc
                      rawtext = child_raw
                      next
                    else
                      buf << meta[3]
                    end
                  else
                    buf.append_as_bytes("<", name)
                    append_attrs(attrs) if attrs
                    buf << ">"
                    if fc
                      stack.push([cur._next_sibling, "</#{name}>", rawtext])
                      cur = fc
                      rawtext = false
                      next
                    else
                      buf.append_as_bytes("</", name, ">")
                    end
                  end
                elsif node_type == TEXT_NODE
                  content = cur._content
                  if content && !content.empty?
                    if rawtext
                      buf.append_as_bytes(content)
                    else
                      append_text(content)
                    end
                  end
                elsif node_type == DOCUMENT_NODE || node_type == HTML_DOCUMENT_NODE || node_type == DOCUMENT_FRAG_NODE
                  fc = cur._first_child
                  if fc
                    stack.push([cur._next_sibling, nil, rawtext])
                    cur = fc
                    rawtext = false
                    next
                  end
                else
                  serialize_other(cur, node_type)
                end
                cur = cur._next_sibling
              else
                break if stack.empty?
                nxt, close_tag, parent_raw = stack.pop
                buf << close_tag if close_tag
                cur = nxt
                rawtext = parent_raw
              end
            end
          end

          def serialize_other(node, node_type)
            buf = @buf
            if node_type == COMMENT_NODE
              content = node._content
              if content
                buf.append_as_bytes("<!--", content, "-->")
              else
                buf << "<!---->"
              end
            elsif node_type == DTD_NODE
              buf.append_as_bytes("<!DOCTYPE ", node._name, ">")
            elsif node_type == ATTRIBUTE_NODE
              append_attribute_name(node._name, node._namespace)
              buf << '="'
              content = node._content
              append_attr(content) if content && !content.empty?
              buf << '"'
            elsif node_type == CDATA_SECTION_NODE
              content = node._content
              if content
                buf.append_as_bytes("<![CDATA[", content, "]]>")
              else
                buf << "<![CDATA[]]>"
              end
            elsif node_type == PI_NODE
              content = node._content
              if content && !content.empty?
                buf.append_as_bytes("<?", node._name, " ", content, ">")
              else
                buf.append_as_bytes("<?", node._name, ">")
              end
            elsif node_type == DOCUMENT_NODE || node_type == HTML_DOCUMENT_NODE || node_type == DOCUMENT_FRAG_NODE
              serialize_children(node._first_child, false)
            end
          end

          def serialize_element(elem)
            name = elem._name
            namespace = elem._namespace
            buf = @buf
            attrs = elem._attrs
            nlen = name.bytesize
            meta = if nlen > 0
              slot = ((name.getbyte(0) * 33) ^ (name.getbyte(nlen - 1) * 7) ^ nlen) & 127
              if @tag_keys[slot].equal?(name)
                @tag_metas[slot]
              else
                m = TAG_META[name]
                if m && name.frozen?
                  @tag_keys[slot]  = name
                  @tag_metas[slot] = m
                end
                m
              end
            end

            if meta
              first_child = elem._first_child
              if namespace.nil? && meta[0] != 0
                if attrs
                  buf << meta[2]
                  append_attrs(attrs)
                  buf << ">"
                else
                  buf << meta[1]
                end
                serialize_special_body(elem, meta[3], meta[0])
                return
              end

              if attrs.nil?
                if first_child.nil?
                  buf.append_as_bytes(meta[1], meta[3])
                  return
                elsif first_child._node_type == TEXT_NODE && first_child._next_sibling.nil?
                  content = first_child._content
                  if content && !content.empty?
                    buf.append_as_bytes(meta[1], escape_text_val(content), meta[3])
                  else
                    buf.append_as_bytes(meta[1], meta[3])
                  end
                  return
                end
                buf << meta[1]
                serialize_children(first_child, false)
                buf << meta[3]
              else
                if attrs.length == 4 && attrs[2].nil?
                  av0 = attrs[1]
                  eav0 = (av0 && !av0.empty?) ? escape_attr_val(av0) : ""
                  if first_child.nil?
                    buf.append_as_bytes(meta[2], " ", attrs[0], '="', eav0, '">', meta[3])
                    return
                  elsif first_child._node_type == TEXT_NODE && first_child._next_sibling.nil?
                    content = first_child._content
                    if content && !content.empty?
                      buf.append_as_bytes(meta[2], " ", attrs[0], '="', eav0, '">', escape_text_val(content), meta[3])
                    else
                      buf.append_as_bytes(meta[2], " ", attrs[0], '="', eav0, '">', meta[3])
                    end
                    return
                  end
                  buf.append_as_bytes(meta[2], " ", attrs[0], '="', eav0, '">')
                else
                  buf << meta[2]
                  append_attrs(attrs)
                  buf << ">"
                end
                serialize_children(first_child, false) if first_child
                buf << meta[3]
              end
            else
              buf.append_as_bytes("<", name)
              append_attrs(attrs) if attrs
              buf << ">"
              first_child = elem._first_child
              serialize_children(first_child, false) if first_child
              buf.append_as_bytes("</", name, ">")
            end
          end

          def append_attrs(attrs)
            buf = @buf
            index = 0
            attrs_length = attrs.length
            while index < attrs_length
              ans = attrs[index + 2]
              value = attrs[index + 1]
              if ans.nil?
                eav = (value && !value.empty?) ? escape_attr_val(value) : ""
                buf.append_as_bytes(" ", attrs[index], '="', eav, '"')
              else
                buf << " "
                append_attribute_name(attrs[index], ans)
                buf << '="'
                append_attr(value) if value && !value.empty?
                buf << '"'
              end
              index += 4
            end
          end

          def serialize_special_body(elem, close_tag, kind)
            return if kind == KIND_VOID

            buf = @buf
            if kind == KIND_PRE
              if @preserve_newline
                fc = elem._first_child
                if fc && fc._node_type == TEXT_NODE
                  c = fc._content
                  buf << "\n" if c && c.bytesize > 0 && c.getbyte(0) == 10
                end
              end
              first_child = elem._first_child
              serialize_children(first_child, false) if first_child
            else
              rawtext = kind == KIND_RAWTEXT || @noscript_as_text
              first_child = elem._first_child
              serialize_children(first_child, rawtext) if first_child
            end
            buf << close_tag
          end

          def append_attribute_name(name, namespace)
            buf = @buf
            unless namespace
              buf.append_as_bytes(name)
              return
            end

            href = namespace.href
            if href == XML_NS_URI
              append_fixed_prefix_local("xml", name)
            elsif href == XMLNS_NS_URI
              if name == "xmlns"
                buf << "xmlns"
              else
                buf.append_as_bytes("xmlns:", name)
              end
            elsif href == XLINK_NS_URI
              append_fixed_prefix_local("xlink", name)
            else
              prefix = namespace.prefix
              if prefix
                buf.append_as_bytes(prefix, ":", name)
              else
                buf.append_as_bytes(name)
              end
            end
          end

          def append_fixed_prefix_local(prefix, name)
            buf = @buf
            colon = name.byteindex(":")
            if colon
              buf.append_as_bytes(prefix, ":", name.byteslice(colon + 1, name.bytesize - colon - 1))
            else
              buf.append_as_bytes(prefix, ":", name)
            end
          end

          def escape_text_val(str)
            length = str.bytesize
            index = 0
            while index < length
              byte = str.getbyte(index)
              if byte <= 62
                return escape_text_slow_str(str, index, length) if byte == 38 || byte == 60 || byte == 62
              elsif byte == 194 && index + 1 < length && str.getbyte(index + 1) == 160
                return escape_text_slow_str(str, index, length)
              end
              index += 1
            end
            str
          end

          def escape_text_slow_str(str, first_escape, length)
            out = @esc
            out.clear
            append_text_escaped_into(out, str, first_escape, length)
            out
          end

          def append_text(str)
            length = str.bytesize
            index = 0
            while index < length
              byte = str.getbyte(index)
              if byte <= 62
                if byte == 38 || byte == 60 || byte == 62
                  append_text_escaped_into(@buf, str, index, length)
                  return
                end
              elsif byte == 194 && index + 1 < length && str.getbyte(index + 1) == 160
                append_text_escaped_into(@buf, str, index, length)
                return
              end
              index += 1
            end
            @buf.append_as_bytes(str)
          end

          def append_text_escaped_into(buf, str, first_escape, length)
            buf.append_as_bytes(str.byteslice(0, first_escape)) if first_escape > 0
            segment_start = first_escape
            index = first_escape
            while index < length
              byte = str.getbyte(index)
              if byte <= 62
                if byte == 38 || byte == 60 || byte == 62
                  buf.append_as_bytes(str.byteslice(segment_start, index - segment_start)) if index > segment_start
                  if byte == 38
                    buf << "&amp;"
                  elsif byte == 60
                    buf << "&lt;"
                  else
                    buf << "&gt;"
                  end
                  index += 1
                  segment_start = index
                  next
                end
              elsif byte == 194 && index + 1 < length && str.getbyte(index + 1) == 160
                buf.append_as_bytes(str.byteslice(segment_start, index - segment_start)) if index > segment_start
                buf << "&nbsp;"
                index += 2
                segment_start = index
                next
              end
              index += 1
            end
            buf.append_as_bytes(str.byteslice(segment_start, length - segment_start)) if segment_start < length
          end

          def escape_attr_val(str)
            length = str.bytesize
            index = 0
            while index < length
              byte = str.getbyte(index)
              if byte <= 62
                return escape_attr_slow_str(str, index, length) if byte == 38 || byte == 34 || byte == 60 || byte == 62
              elsif byte == 194 && index + 1 < length && str.getbyte(index + 1) == 160
                return escape_attr_slow_str(str, index, length)
              end
              index += 1
            end
            str
          end

          def escape_attr_slow_str(str, first_escape, length)
            out = @aesc
            out.clear
            append_attr_escaped_into(out, str, first_escape, length)
            out
          end

          def append_attr(str)
            length = str.bytesize
            index = 0
            while index < length
              byte = str.getbyte(index)
              if byte <= 62
                if byte == 38 || byte == 34 || byte == 60 || byte == 62
                  append_attr_escaped_into(@buf, str, index, length)
                  return
                end
              elsif byte == 194 && index + 1 < length && str.getbyte(index + 1) == 160
                append_attr_escaped_into(@buf, str, index, length)
                return
              end
              index += 1
            end
            @buf.append_as_bytes(str)
          end

          def append_attr_escaped_into(buf, str, first_escape, length)
            buf.append_as_bytes(str.byteslice(0, first_escape)) if first_escape > 0
            segment_start = first_escape
            index = first_escape
            while index < length
              byte = str.getbyte(index)
              if byte <= 62
                if byte == 38 || byte == 34 || byte == 60 || byte == 62
                  buf.append_as_bytes(str.byteslice(segment_start, index - segment_start)) if index > segment_start
                  if byte == 38
                    buf << "&amp;"
                  elsif byte == 34
                    buf << "&quot;"
                  elsif byte == 60
                    buf << "&lt;"
                  else
                    buf << "&gt;"
                  end
                  index += 1
                  segment_start = index
                  next
                end
              elsif byte == 194 && index + 1 < length && str.getbyte(index + 1) == 160
                buf.append_as_bytes(str.byteslice(segment_start, index - segment_start)) if index > segment_start
                buf << "&nbsp;"
                index += 2
                segment_start = index
                next
              end
              index += 1
            end
            buf.append_as_bytes(str.byteslice(segment_start, length - segment_start)) if segment_start < length
          end
        end
      end
    end
  end
end
