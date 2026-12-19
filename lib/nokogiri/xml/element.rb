# frozen_string_literal: true

module Nokogiri
  module XML
    class Element < Nokogiri::XML::Node
      def self._fast_new(doc, name, line)
        node = XML::Element.allocate
        node._init_node(doc, ELEMENT_NODE, name, nil, line)
        node
      end

      # Single-shot shape-stable XML element child initializer matching XML::Node#_init_node ivar order exactly.
      def _init_xml_elem_child(doc, name, attrs, ns, ns_defs, line, parent, prev)
        @document     = doc
        @node_type    = Node::ELEMENT_NODE
        @name         = name
        @parent       = parent
        @first_child  = nil
        @last_child   = nil
        @prev_sibling = prev
        @next_sibling = nil
        @content      = nil
        @attrs        = attrs
        @namespace    = ns
        @ns_defs      = ns_defs
        @line         = line
        self
      end

      # Monomorphic XML Element child creation + linking (compiles XML::Element.allocate to ZJIT GC bump-pointer!).
      def _link_xml_elem_child(doc, name, attrs, ns, ns_defs, line)
        last = @last_child
        elem = XML::Element.allocate
        elem._init_xml_elem_child(doc, name, attrs, ns, ns_defs, line, self, last)
        if last
          last._next_sibling = elem
          @last_child = elem
        else
          @first_child = elem
          @last_child = elem
        end
        elem
      end

      # Monomorphic XML Text child creation + linking (compiles XML::Text.allocate to ZJIT GC bump-pointer!).
      def _link_xml_text_child(doc, content, line)
        last = @last_child
        txt = XML::Text.allocate
        txt._init_xml_text_child(doc, content, line, self, last)
        if last
          last._next_sibling = txt
          @last_child = txt
        else
          @first_child = txt
          @last_child = txt
        end
        txt
      end
    end
  end
end
