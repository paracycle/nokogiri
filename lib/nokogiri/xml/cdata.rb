# frozen_string_literal: true

module Nokogiri
  module XML
    class CDATA < Nokogiri::XML::Text
      class << self
        def new(doc_or_node, content, *rest, &block)
          unless doc_or_node.is_a?(Node)
            raise TypeError, "Expected a Nokogiri::XML::Document or Nokogiri::XML::Node, got #{doc_or_node.class}"
          end
          if !doc_or_node.is_a?(Document)
            warn("Passing a Node as the first parameter to CDATA.new is deprecated. Please pass a Document instead, or prefer an alternative constructor like Node#add_child. This will become an error in Nokogiri v1.17.0.", uplevel: 1, category: :deprecated)
          end
          doc = doc_or_node.document
          unless content.is_a?(String)
            unless content.respond_to?(:to_str)
              raise TypeError, "no implicit conversion of #{content.class} into String"
            end
            content = content.to_str
          end
          node = equal?(CDATA) ? CDATA.allocate : allocate
          node._init_node(doc, Node::CDATA_SECTION_NODE, "#cdata-section", +content, 0)
          node.send(:initialize, doc, content, *rest)
          doc.decorate(node) if doc._has_decorators?
          yield node if block_given?
          node
        end

        def _fast_new(doc, content, line)
          node = CDATA.allocate
          node._init_node(doc, Node::CDATA_SECTION_NODE, "#cdata-section", content, line)
          node
        end
      end

      def initialize(_document, _content = "", *_rest)
      end

      def name
        "#cdata-section"
      end
    end
  end
end
