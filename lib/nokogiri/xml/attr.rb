# frozen_string_literal: true

module Nokogiri
  module XML
    class Attr < Nokogiri::XML::Node
      class << self
        def new(doc_or_node, name, *rest, &block)
          unless doc_or_node.is_a?(Document)
            raise ArgumentError, "Expected a Nokogiri::XML::Document, got #{doc_or_node.class}"
          end
          node = equal?(Attr) ? Attr.allocate : allocate
          node._init_node(doc_or_node, Node::ATTRIBUTE_NODE, name.to_s, "", 0)
          node.send(:initialize, doc_or_node, name, *rest)
          doc_or_node.decorate(node) if doc_or_node._has_decorators?
          yield node if block_given?
          node
        end

        def _from_element(element, name, value, ns)
          node = Attr.allocate
          doc = element._document
          node._init_node(doc, Node::ATTRIBUTE_NODE, name, value, element._line)
          node._parent = element
          node._namespace = ns
          doc.decorate(node) if doc._has_decorators?
          node
        end
      end

      def initialize(_document, _name, *_rest)
      end

      def content
        @content || ""
      end

      def value=(val)
        raise RuntimeError, "uninitialized Attr" unless @document

        _unlink_all_children
        @document._clear_attr_raw_value(@parent, @name, @namespace) if @parent
        s = val.nil? ? nil : val.to_s
        if s && (!s.frozen? || s.byteindex("\n") || s.byteindex("\t") || s.byteindex("\r"))
          @document._mark_has_ctrl_attr
        end
        @content = s
        _sync_attr_to_parent
        val
      end

      alias_method :value, :content
      alias_method :to_s, :content
      alias_method :content=, :value=

      def children
        _ensure_attr_children
        super
      end

      def child
        _ensure_attr_children
        @first_child
      end
      alias_method :first_child, :child

      def last_child
        _ensure_attr_children
        @last_child
      end

      undef_method :line= if method_defined?(:line=)

      def deconstruct_keys(_keys)
        { name: name, value: value, namespace: namespace }
      end

      private

      def _ensure_attr_children
        return if @first_child || @content.nil?

        raw = (@parent && @document) ? @document._get_attr_raw_value(@parent, @name, @namespace) : nil
        if raw
          _populate_children_from_raw(raw)
        elsif !@content.empty?
          txt = Text._fast_new(@document, @content, @line)
          @document.decorate(txt) if @document && @document._has_decorators?
          _append_child_fast(txt)
        end
      end

      def _populate_children_from_raw(raw)
        entities = @document._entities
        has_dec = @document._has_decorators?
        len = raw.bytesize
        pos = 0
        buf = +""
        amp = raw.byteindex("&")
        while amp
          buf << raw.byteslice(pos, amp - pos) if amp > pos
          semi = raw.byteindex(";", amp + 1)
          if semi && semi - amp <= 64
            ref_start = amp + 1
            ref_len = semi - ref_start
            if ref_len > 0 && raw.getbyte(ref_start) == 35 # '#'
              cp = Pure::XmlParser._parse_char_ref(raw, ref_start + 1, semi)
              if cp && Pure::XmlParser._valid_xml_char?(cp)
                buf << cp.chr(Encoding::UTF_8)
                pos = semi + 1
                amp = raw.byteindex("&", pos)
                next
              end
            elsif ref_len > 0
              ename = raw.byteslice(ref_start, ref_len)
              if (pre = Pure::XmlParser::PREDEFINED_ENTITIES[ename])
                buf << pre
                pos = semi + 1
                amp = raw.byteindex("&", pos)
                next
              elsif entities && (decl = entities[ename])
                unless buf.empty?
                  txt = Text._fast_new(@document, buf, @line)
                  @document.decorate(txt) if has_dec
                  _append_child_fast(txt)
                  buf = +""
                end
                resolved = decl.content ? Pure::XmlParser._decode_entities_into(decl.content, @document, true, nil) : nil
                eref = EntityReference._fast_new(@document, ename, resolved, @line)
                @document.decorate(eref) if has_dec
                _append_child_fast(eref)
                pos = semi + 1
                amp = raw.byteindex("&", pos)
                next
              end
            end
          end
          buf << "&"
          pos = amp + 1
          amp = raw.byteindex("&", pos)
        end
        buf << raw.byteslice(pos, len - pos) if pos < len
        unless buf.empty?
          txt = Text._fast_new(@document, buf, @line)
          @document.decorate(txt) if has_dec
          _append_child_fast(txt)
        end
      end

      def inspect_attributes
        [:name, :namespace, :value]
      end
    end
  end
end
