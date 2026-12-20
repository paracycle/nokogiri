# frozen_string_literal: true

module Nokogiri
  module XML
    class EntityReference < Nokogiri::XML::Node
      class << self
        def new(doc_or_node, name, *rest, &block)
          doc = _extract_document(doc_or_node)
          node = equal?(EntityReference) ? EntityReference.allocate : allocate
          node._init_node(doc, Node::ENTITY_REF_NODE, name.to_s, nil, 0)
          node.send(:initialize, doc, name, *rest)
          doc.decorate(node) if doc._has_decorators?
          yield node if block_given?
          node
        end

        def _fast_new(doc, name, content, line)
          node = EntityReference.allocate
          node._init_node(doc, Node::ENTITY_REF_NODE, name, content, line)
          node
        end
      end

      def initialize(_document, _name, *_rest)
      end

      def children
        NodeSet.new(@document)
      end

      private

      def inspect_attributes
        [:name]
      end
    end
  end
end
