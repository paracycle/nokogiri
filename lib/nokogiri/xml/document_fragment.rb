# frozen_string_literal: true

module Nokogiri
  module XML
    class DocumentFragment < Nokogiri::XML::Node
      attr_reader :parse_options

      class << self
        def parse(tags, options_ = ParseOptions::DEFAULT_XML, options: options_, &block)
          new(XML::Document.new, tags, options: options, &block)
        end

        def new(document, *args, **kwargs, &block)
          unless document.is_a?(Document)
            raise ArgumentError, "Expected a Nokogiri::XML::Document, got #{document.class}"
          end
          instance = allocate
          instance._init_fragment(document)
          if kwargs.empty?
            instance.send(:initialize, document, *args, &block)
          else
            instance.send(:initialize, document, *args, **kwargs, &block)
          end
          document.decorate(instance) if document._has_decorators?
          instance
        end
      end

      def _init_fragment(document)
        _init_node(document, DOCUMENT_FRAG_NODE, "#document-fragment", nil, 0)
        @parse_options = nil
        self
      end

      def initialize(
        document, tags = nil,
        context_ = nil, options_ = ParseOptions::DEFAULT_XML,
        context: context_, options: options_
      )
        return self unless tags

        options = Nokogiri::XML::ParseOptions.new(options) if Integer === options
        @parse_options = options
        yield options if block_given?

        nodes = if context
          context.parse(tags, options)
        else
          wrapper_doc = XML::Document.parse("<root>#{tags}</root>", nil, nil, options)
          self.errors = wrapper_doc.errors
          Array(wrapper_doc.root&.children).reject do |child|
            child.type == Node::XINCLUDE_START || child.type == Node::XINCLUDE_END
          end
        end
        nodes.each do |child|
          child.parent = self
          if document._has_decorators?
            child.traverse { |n| document.decorate(n) }
          end
        end
      end

      def dup(level = 1, _new_parent_doc = nil)
        new_document = @document.dup
        new_fragment = self.class.new(new_document)
        if level != 0
          c = @first_child
          while c
            new_fragment.add_child(c.dup(level, new_document))
            c = c._next_sibling
          end
        end
        new_fragment
      end
      alias_method :clone, :dup

      def name
        "#document-fragment"
      end

      def path
        "?"
      end

      def to_s
        children.to_s
      end

      def to_html(*args)
        children.to_html(*args)
      end

      def to_xhtml(*args)
        children.to_xhtml(*args)
      end

      def to_xml(*args)
        children.to_xml(*args)
      end

      def css(*args)
        if @first_child
          children.css(*args)
        else
          NodeSet.new(@document)
        end
      end

      def at_css(*args)
        if @first_child
          children.at_css(*args)
        end
      end

      def search(*rules)
        rules, handler, ns, binds = extract_params(rules)

        rules.inject(NodeSet.new(document)) do |set, rule|
          set + if Searchable::LOOKS_LIKE_XPATH.match?(rule.to_s)
            xpath(rule, ns, handler, binds)
          else
            children.css(rule, ns, handler)
          end
        end
      end

      alias_method :serialize, :to_s

      def errors
        @document.errors
      end

      def errors=(things)
        @document.errors = things
      end

      def fragment(data)
        @document.fragment(data)
      end

      def deconstruct
        children.to_a
      end
    end
  end
end
