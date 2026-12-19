# frozen_string_literal: true

module Nokogiri
  module HTML4
    class DocumentFragment < Nokogiri::XML::DocumentFragment
      def self.parse(
        input,
        encoding_ = nil, options_ = XML::ParseOptions::DEFAULT_HTML,
        encoding: encoding_, options: options_,
        &block
      )
        doc = HTML4::Document.new

        if input.respond_to?(:read)
          input.set_encoding(encoding) if encoding && input.respond_to?(:set_encoding)
          input = input.read
        end

        encoding ||= if input.respond_to?(:encoding)
          enc = input.encoding
          if enc == ::Encoding::ASCII_8BIT
            "UTF-8"
          else
            enc.name
          end
        else
          "UTF-8"
        end

        doc.encoding = encoding

        new(doc, input, options: options, &block)
      end

      def initialize(
        document, input = nil,
        context_ = nil, options_ = XML::ParseOptions::DEFAULT_HTML,
        context: context_, options: options_
      )
        return self unless input

        options = Nokogiri::XML::ParseOptions.new(options) if Integer === options
        @parse_options = options
        yield options if block_given?

        if context
          preexisting_errors = document.errors.dup
          node_set = context.parse("<div>#{input}</div>", options)
          unless node_set.empty?
            first_div = node_set.first
            first_div.children.each { |child| child.parent = self }
          end
          self.errors = document.errors - preexisting_errors
        else
          body_tag = begin
            /^\s*?<body/i.match?(input)
          rescue Encoding::CompatibilityError, ArgumentError
            /^\s*?<body/i.match?(input.b)
          end

          wrapped = begin
            "<html><body>#{input}"
          rescue Encoding::CompatibilityError
            "<html><body>".b + input.b
          end

          temp_doc = HTML4::Document.parse(wrapped, nil, document.encoding, options)

          # Collect all /html/body elements directly (O(N), zero XPath overhead)
          bodies = []
          c = temp_doc._first_child
          while c
            if c._node_type == XML::Node::ELEMENT_NODE && c._name == "html"
              hc = c._first_child
              while hc
                if hc._node_type == XML::Node::ELEMENT_NODE && hc._name == "body"
                  bodies << hc
                end
                hc = hc._next_sibling
              end
            end
            c = c._next_sibling
          end

          nodes = body_tag ? bodies : bodies.flat_map { |body| body.children.to_a }
          nodes.each { |child| child.parent = self }
          self.errors = temp_doc.errors
        end
        children
      end
    end
  end
end
