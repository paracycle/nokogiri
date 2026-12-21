# frozen_string_literal: true

module Nokogiri
  module XML
    class ProcessingInstruction < Nokogiri::XML::Node
      class << self
        def new(doc_or_node, name, content = "", *rest, &block)
          doc = _extract_document(doc_or_node)
          node = equal?(ProcessingInstruction) ? ProcessingInstruction.allocate : allocate
          node._init_node(doc, Node::PI_NODE, name.to_s, content.to_s, 0)
          node.send(:initialize, doc, name, content, *rest)
          doc.decorate(node) if doc._has_decorators?
          yield node if block_given?
          node
        end

        def _fast_new(doc, name, content, line)
          node = ProcessingInstruction.allocate
          node._init_node(doc, Node::PI_NODE, name, content, line)
          node
        end
      end

      def initialize(_document, _name, _content = "", *_rest)
      end

      def content
        @content || ""
      end
      alias_method :text, :content
      alias_method :inner_text, :content
      alias_method :to_str, :content
    end
  end
end
