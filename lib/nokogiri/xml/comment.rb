# frozen_string_literal: true

module Nokogiri
  module XML
    class Comment < Nokogiri::XML::CharacterData
      class << self
        def new(doc_or_node, content = "", *rest, &block)
          doc = _extract_document(doc_or_node)
          node = equal?(Comment) ? Comment.allocate : allocate
          node._init_node(doc, Node::COMMENT_NODE, "comment", content.to_s, 0)
          node.send(:initialize, doc, content, *rest)
          doc.decorate(node) if doc._has_decorators?
          yield node if block_given?
          node
        end

        def _fast_new(doc, content, line)
          node = Comment.allocate
          node._init_node(doc, Node::COMMENT_NODE, "comment", content, line)
          node
        end
      end

      def initialize(_document, _content = "", *_rest)
      end
    end
  end
end
