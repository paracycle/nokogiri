# frozen_string_literal: true

require_relative "../xml/node"

module Nokogiri
  module HTML5
    module Node
      module EscapeChar
        def self.[](char)
          "&#x#{char.ord.to_s(16)};"
        end
      end
      private_constant :EscapeChar

      def inner_html(options = {})
        return super unless document.is_a?(HTML5::Document)

        result = options[:preserve_newline] && prepend_newline? ? +"\n" : +""
        child = _first_child
        if options.empty?
          while child
            result << child.to_html
            child = child._next_sibling
          end
        else
          while child
            result << child.to_html(options)
            child = child._next_sibling
          end
        end
        result
      end

      def to_html(options = nil)
        return super(options || {}) unless document.is_a?(HTML5::Document)

        return Pure::Html5::Serializer.serialize(self, false, document.parse_noscript_content_as_text) if options.nil? || options.empty?

        serialize(options)
      end

      def serialize(*args, &block)
        return super unless document.is_a?(HTML5::Document)
        return Pure::Html5::Serializer.serialize(self, false, document.parse_noscript_content_as_text) if args.empty? && !block

        options = if args.first.is_a?(Hash)
          args.first
        else
          { encoding: args[0], save_with: args[1] }
        end
        save_options = options[:save_with] || XML::Node::SaveOptions::FORMAT
        config = XML::Node::SaveOptions.new(save_options.to_i)
        yield config if block

        config_options = config.options
        if config_options & (XML::Node::SaveOptions::AS_XML | XML::Node::SaveOptions::AS_XHTML) != 0
          super(options.merge(save_with: config_options), &nil)
        else
          html = Pure::Html5::Serializer.serialize(
            self,
            options[:preserve_newline] || false,
            document.parse_noscript_content_as_text,
          )
          encoding = options[:encoding] || options[0]
          encoding = encoding.name if encoding.is_a?(Encoding)
          encoding ? html.encode(encoding, fallback: EscapeChar) : html
        end
      end

      def write_to(io, *options, &block)
        return super unless document.is_a?(HTML5::Document)

        options = options.first.is_a?(Hash) ? options.shift : {}
        encoding = options[:encoding] || options[0]
        if Nokogiri.jruby?
          save_options = options[:save_with] || options[1]
          indent_times = options[:indent] || 0
        else
          save_options = options[:save_with] || options[1] || XML::Node::SaveOptions::FORMAT
          indent_times = options[:indent] || 2
        end
        indent_string = (options[:indent_text] || " ") * indent_times

        config = XML::Node::SaveOptions.new(save_options.to_i)
        block.call(config) if block
        encoding = encoding.name if encoding.is_a?(Encoding)

        config_options = config.options
        if config_options & (XML::Node::SaveOptions::AS_XML | XML::Node::SaveOptions::AS_XHTML) != 0
          native_write_to(io, encoding, indent_string, config_options)
        else
          html = html_standard_serialize(options[:preserve_newline] || false, document.parse_noscript_content_as_text)
          encoding ||= document.encoding || Encoding::UTF_8
          io << html.encode(encoding, fallback: EscapeChar)
        end
      end

      def fragment(tags)
        return super unless document.is_a?(HTML5::Document)

        DocumentFragment.new(document, tags, self)
      end

      private

      def prepend_newline?
        Pure::Html5::Serializer.prepend_newline?(self)
      end

      def html_standard_serialize(preserve_newline, noscript_as_text)
        Pure::Html5::Serializer.serialize(self, preserve_newline, noscript_as_text)
      end

      def set(name, value)
        return super unless document.is_a?(HTML5::Document)

        if (colon = name.byteindex(":"))
          prefix = name.byteslice(0, colon)
          local = name.byteslice(colon + 1, name.bytesize - colon - 1)
          ns = _lookup_namespace(prefix)
          return ns ? _set_attr_with_ns_raw(local, value, ns) : _set_attr_with_ns_raw(name, value, nil)
        end

        _set_attr_with_ns_raw(name, value, nil)
      end

      def add_child_node_and_reparent_attrs(node)
        return super unless document.is_a?(HTML5::Document)

        add_child_node(node)
      end
    end

    XML::Node.prepend(Node)
  end
end
