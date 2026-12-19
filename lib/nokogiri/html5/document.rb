# frozen_string_literal: true

require_relative "../html4"

module Nokogiri
  module HTML5
    module QuirksMode
      NO_QUIRKS = 0
      QUIRKS = 1
      LIMITED_QUIRKS = 2
    end

    class Document < Nokogiri::HTML4::Document
      attr_reader :url, :quirks_mode
      attr_accessor :parse_noscript_content_as_text

      class << self
        def new(*args, &block)
          doc = allocate
          doc._init_document("1.0")
          doc.send(:initialize, *args)
          doc.create_internal_subset("html", args[1], args[0])
          yield doc if block
          doc
        end

        def parse(
          string_or_io,
          url_ = nil, encoding_ = nil,
          url: url_, encoding: encoding_,
          **options, &block
        )
          yield options if block
          string_or_io = "" unless string_or_io

          if string_or_io.respond_to?(:encoding) && string_or_io.encoding != Encoding::ASCII_8BIT
            encoding ||= string_or_io.encoding.name
          end
          if string_or_io.respond_to?(:read) && string_or_io.respond_to?(:path)
            url ||= string_or_io.path
          end
          unless string_or_io.respond_to?(:read) || string_or_io.respond_to?(:to_str)
            raise ArgumentError, "not a string or IO object"
          end

          do_parse(string_or_io, url, encoding, **options)
        end

        def read_io(io, url_ = nil, encoding_ = nil, url: url_, encoding: encoding_, **options)
          raise ArgumentError, "io object doesn't respond to :read" unless io.respond_to?(:read)

          do_parse(io, url, encoding, **options)
        end

        def read_memory(string, url_ = nil, encoding_ = nil, url: url_, encoding: encoding_, **options)
          raise ArgumentError, "string object doesn't respond to :to_str" unless string.respond_to?(:to_str)

          do_parse(string, url, encoding, **options)
        end

        private

        def do_parse(string_or_io, url, encoding, **options)
          string = HTML5.read_and_encode(string_or_io, encoding)
          options[:max_attributes] ||= Nokogiri::Gumbo::DEFAULT_MAX_ATTRIBUTES
          options[:max_errors] ||= options.delete(:max_parse_errors) || Nokogiri::Gumbo::DEFAULT_MAX_ERRORS
          options[:max_tree_depth] ||= Nokogiri::Gumbo::DEFAULT_MAX_TREE_DEPTH

          noscript_content_as_text = options[:parse_noscript_content_as_text] ? true : false
          doc = Nokogiri::Gumbo.parse(string, url, self, **options)
          doc.encoding = "UTF-8"
          doc.parse_noscript_content_as_text = noscript_content_as_text
          doc
        end
      end

      def _init_document(version = "1.0", _node_type = HTML_DOCUMENT_NODE)
        super(version, HTML_DOCUMENT_NODE)
        @quirks_mode = nil
        @parse_noscript_content_as_text = nil
        self
      end

      def _quirks_mode=(value)
        @quirks_mode = value
      end

      def fragment(markup = nil)
        DocumentFragment.new(self, markup)
      end

      def to_xml(options = {}, &block)
        options = options.dup
        options[:save_with] ||= XML::Node::SaveOptions::DEFAULT_XML
        XML::Node.instance_method(:serialize).bind_call(self, options, &block)
      end

      def xpath_doctype
        if defined?(Nokogiri::CSS::XPathVisitor::DoctypeConfig::HTML5)
          Nokogiri::CSS::XPathVisitor::DoctypeConfig::HTML5
        else
          :html5
        end
      end

      protected

      def initialize_copy_with_args(orig, level)
        super
        @quirks_mode = orig.quirks_mode
        @parse_noscript_content_as_text = orig.parse_noscript_content_as_text
        self
      end
    end
  end
end
