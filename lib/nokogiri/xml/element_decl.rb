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
        qname = (@prefix && !@prefix.empty?) ? "#{@prefix}:#{@name}" : @name
        case @element_type
        when EMPTY
          "<!ELEMENT #{qname} EMPTY>"
        when ANY
          "<!ELEMENT #{qname} ANY>"
        when MIXED, ELEMENT
          if @content_model
            buf = +"<!ELEMENT #{qname} "
            _dump_content(buf, @content_model, true)
            buf << ">"
            buf
          elsif @content.is_a?(String)
            @content
          else
            "<!ELEMENT #{qname} ANY>"
          end
        else
          return @content if @content.is_a?(String)
          "<!ELEMENT #{qname} ANY>"
        end
      end

      undef_method :namespace
      undef_method :namespace_definitions
      undef_method :line
      undef_method :line= if method_defined?(:line=)

      private

      def _dump_content(buf, node, englob)
        return unless node

        buf << "(" if englob
        case node.type
        when ElementContent::PCDATA
          buf << "#PCDATA"
        when ElementContent::ELEMENT
          if node.prefix && !node.prefix.empty?
            buf << node.prefix << ":"
          end
          buf << node.name if node.name
        when ElementContent::SEQ
          c1 = node.c1
          c2 = node.c2
          if c1
            _dump_content(buf, c1, c1.type == ElementContent::OR || c1.type == ElementContent::SEQ)
          end
          buf << " , "
          if c2
            wrap2 = ((c2.type == ElementContent::OR || c2.occur != ElementContent::ONCE) &&
                     c2.type != ElementContent::ELEMENT)
            _dump_content(buf, c2, wrap2)
          end
        when ElementContent::OR
          c1 = node.c1
          c2 = node.c2
          if c1
            _dump_content(buf, c1, c1.type == ElementContent::OR || c1.type == ElementContent::SEQ)
          end
          buf << " | "
          if c2
            wrap2 = ((c2.type == ElementContent::SEQ || c2.occur != ElementContent::ONCE) &&
                     c2.type != ElementContent::ELEMENT)
            _dump_content(buf, c2, wrap2)
          end
        end
        buf << ")" if englob
        case node.occur
        when ElementContent::OPT  then buf << "?"
        when ElementContent::MULT then buf << "*"
        when ElementContent::PLUS then buf << "+"
        end
      end

      def inspect_attributes
        [:to_s]
      end
    end
  end
end
