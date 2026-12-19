# frozen_string_literal: true

module Nokogiri
  module XML
    class ElementDecl < Nokogiri::XML::Node
      UNDEFINED = 0
      EMPTY     = 1
      ANY       = 2
      MIXED     = 3
      ELEMENT   = 4

      attr_reader :element_type
      attr_reader :prefix

      def self._fast_new(doc, name, element_type, content_model = nil, prefix = nil, raw_decl = nil)
        node = allocate
        node._init_element_decl(doc, name, element_type, content_model, prefix, raw_decl)
        node
      end

      def _init_element_decl(doc, name, element_type, content_model, prefix, raw_decl)
        _init_node(doc, ELEMENT_DECL, name, raw_decl, 0)
        @element_type  = element_type
        @content_model = content_model
        @prefix        = prefix
        @attr_decls    = []
        self
      end

      def _add_attr_decl(decl)
        @attr_decls << decl
      end

      def attribute_nodes
        @attr_decls.dup
      end

      def content
        @content_model
      end

      def to_s
        return @content if @content.is_a?(String)
        "<!ELEMENT #{@name} ANY>"
      end

      undef_method :namespace
      undef_method :namespace_definitions
      undef_method :line
      undef_method :line= if method_defined?(:line=)

      private

      def inspect_attributes
        [:to_s]
      end
    end
  end
end
