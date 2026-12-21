# frozen_string_literal: true

module Nokogiri
  module XML
    class Text < Nokogiri::XML::CharacterData
      class << self
        def _record_merge(merged_node, target)
          map = Thread.current[:_nokogiri_merged_text_targets]
          unless map
            map = ObjectSpace::WeakMap.new
            Thread.current[:_nokogiri_merged_text_targets] = map
          end
          map[merged_node] = target
        end

        def new(content, doc_or_node, *rest, &block)
          unless doc_or_node.is_a?(Node)
            raise TypeError, "Expected a Nokogiri::XML::Document or Nokogiri::XML::Node, got #{doc_or_node.class}"
          end
          if !doc_or_node.is_a?(Document)
            warn("Passing a Node as the second parameter to Text.new is deprecated. Please pass a Document instead, or prefer an alternative constructor like Node#add_child. This will become an error in Nokogiri v1.17.0.", uplevel: 1, category: :deprecated)
          end
          doc = doc_or_node.document
          node = allocate
          node._init_node(doc, Node::TEXT_NODE, "text", +content.to_s, 0)
          node.send(:initialize, content, doc, *rest)
          doc.decorate(node) if doc._has_decorators?
          yield node if block_given?
          node
        end

        def _fast_new(doc, content, line)
          node = XML::Text.allocate
          node._init_node(doc, Node::TEXT_NODE, "text", content, line)
          node
        end
      end

      # Single-shot shape-stable XML Text child initializer matching XML::Node#_init_node ivar order exactly.
      def _init_xml_text_child(doc, content, line, parent, prev)
        @document     = doc
        @node_type    = Node::TEXT_NODE
        @name         = "text"
        @parent       = parent
        @first_child  = nil
        @last_child   = nil
        @prev_sibling = prev
        @next_sibling = nil
        @content      = content
        @attrs        = nil
        @namespace    = nil
        @ns_defs      = nil
        @line         = line
        self
      end

      def initialize(_content, _document, *_rest)
      end

      attr_reader :content
      alias_method :text, :content
      alias_method :inner_text, :content
      alias_method :to_str, :content

      def content=(string)
        self.native_content = string.to_s
      end

      def pointer_id
        map = Thread.current[:_nokogiri_merged_text_targets]
        target = map ? map[self] : nil
        target ? target.pointer_id : object_id
      end
    end
  end
end
