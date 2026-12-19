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
            writer.buf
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
        class Writer
          attr_reader :buf

          def initialize(capacity, preserve_newline, noscript_as_text)
            @buf = String.new(capacity: capacity, encoding: Encoding::UTF_8)
            @preserve_newline = preserve_newline
            @noscript_as_text = noscript_as_text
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
                    @buf << content
                    return @buf
                  end
                end
                append_text(content)
              end
            else
              serialize_other(node, node_type)
            end
            @buf
          end

          private

          def serialize_children(child, rawtext)
            buf = @buf
            while child
              node_type = child._node_type
              if node_type == ELEMENT_NODE
                serialize_element(child)
              elsif node_type == TEXT_NODE
                content = child._content
                if content && !content.empty?
                  if rawtext
                    buf << content
                  else
                    append_text(content)
                  end
                end
              else
                serialize_other(child, node_type)
              end
              child = child._next_sibling
            end
          end

          def serialize_other(node, node_type)
            buf = @buf
            if node_type == COMMENT_NODE
              buf << "<!--"
              content = node._content
              buf << content if content
              buf << "-->"
            elsif node_type == DTD_NODE
              buf << "<!DOCTYPE "
              buf << node._name
              buf << ">"
            elsif node_type == ATTRIBUTE_NODE
              append_attribute_name(node._name, node._namespace)
              buf << '="'
              content = node._content
              append_attr(content) if content && !content.empty?
              buf << '"'
            elsif node_type == CDATA_SECTION_NODE
              buf << "<![CDATA["
              content = node._content
              buf << content if content
              buf << "]]>"
            elsif node_type == PI_NODE
              buf << "<?"
              buf << node._name
              content = node._content
              if content && !content.empty?
                buf << " "
                buf << content
              end
              buf << ">"
            elsif node_type == DOCUMENT_NODE || node_type == HTML_DOCUMENT_NODE || node_type == DOCUMENT_FRAG_NODE
              serialize_children(node._first_child, false)
            end
          end

          def serialize_element(elem)
            name = elem._name
            namespace = elem._namespace
            buf = @buf
            attrs = elem._attrs
            meta = TAG_META[name]
            if meta
              if attrs
                buf << meta[2]
                append_attrs(attrs)
                buf << ">"
              else
                buf << meta[1]
              end
              if namespace.nil?
                kind = meta[0]
                if kind != 0
                  serialize_special_body(elem, meta[3], kind)
                  return
                end
              end
              first_child = elem._first_child
              serialize_children(first_child, false) if first_child
              buf << meta[3]
            else
              buf << "<"
              buf << name
              if attrs
                append_attrs(attrs)
              end
              buf << ">"
              first_child = elem._first_child
              serialize_children(first_child, false) if first_child
              buf << "</"
              buf << name
              buf << ">"
            end
          end

          def append_attrs(attrs)
            buf = @buf
            index = 0
            attrs_length = attrs.length
            while index < attrs_length
              buf << " "
              ans = attrs[index + 2]
              if ans.nil?
                buf << attrs[index]
              else
                append_attribute_name(attrs[index], ans)
              end
              buf << '="'
              value = attrs[index + 1]
              append_attr(value) if value && !value.empty?
              buf << '"'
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
              buf << name
              return
            end

            href = namespace.href
            if href == XML_NS_URI
              append_fixed_prefix_local("xml", name)
            elsif href == XMLNS_NS_URI
              if name == "xmlns"
                buf << "xmlns"
              else
                buf << "xmlns:"
                buf << name
              end
            elsif href == XLINK_NS_URI
              append_fixed_prefix_local("xlink", name)
            else
              prefix = namespace.prefix
              if prefix
                buf << prefix
                buf << ":"
              end
              buf << name
            end
          end

          def append_fixed_prefix_local(prefix, name)
            buf = @buf
            colon = name.byteindex(":")
            buf << prefix
            buf << ":"
            if colon
              buf << name.byteslice(colon + 1, name.bytesize - colon - 1)
            else
              buf << name
            end
          end

          def append_text(str)
            length = str.bytesize
            table = TEXT_ESCAPE_BYTE
            index = 0
            while index < length
              byte = str.getbyte(index)
              if table[byte] && (byte != 194 || (index + 1 < length && str.getbyte(index + 1) == 160))
                append_text_escaped(str, index, length)
                return
              end
              index += 1
            end
            @buf << str
          end

          def append_text_escaped(str, first_escape, length)
            buf = @buf
            table = TEXT_ESCAPE_BYTE
            buf << str.byteslice(0, first_escape) if first_escape > 0
            segment_start = first_escape
            index = first_escape
            while index < length
              byte = str.getbyte(index)
              if table[byte]
                if byte == 194
                  if index + 1 < length && str.getbyte(index + 1) == 160
                    buf << str.byteslice(segment_start, index - segment_start) if index > segment_start
                    buf << "&nbsp;"
                    index += 2
                    segment_start = index
                    next
                  end
                else
                  buf << str.byteslice(segment_start, index - segment_start) if index > segment_start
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
              end
              index += 1
            end
            buf << str.byteslice(segment_start, length - segment_start) if segment_start < length
          end

          def append_attr(str)
            length = str.bytesize
            table = ATTR_ESCAPE_BYTE
            index = 0
            while index < length
              byte = str.getbyte(index)
              if table[byte] && (byte != 194 || (index + 1 < length && str.getbyte(index + 1) == 160))
                append_attr_escaped(str, index, length)
                return
              end
              index += 1
            end
            @buf << str
          end

          def append_attr_escaped(str, first_escape, length)
            buf = @buf
            table = ATTR_ESCAPE_BYTE
            buf << str.byteslice(0, first_escape) if first_escape > 0
            segment_start = first_escape
            index = first_escape
            while index < length
              byte = str.getbyte(index)
              if table[byte]
                if byte == 194
                  if index + 1 < length && str.getbyte(index + 1) == 160
                    buf << str.byteslice(segment_start, index - segment_start) if index > segment_start
                    buf << "&nbsp;"
                    index += 2
                    segment_start = index
                    next
                  end
                else
                  buf << str.byteslice(segment_start, index - segment_start) if index > segment_start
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
              end
              index += 1
            end
            buf << str.byteslice(segment_start, length - segment_start) if segment_start < length
          end
        end
      end
    end
  end
end
