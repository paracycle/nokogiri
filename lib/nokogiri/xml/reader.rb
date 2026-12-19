# frozen_string_literal: true

module Nokogiri
  module XML
    class Reader
      include Enumerable

      TYPE_NONE                   = 0
      TYPE_ELEMENT                = 1
      TYPE_ATTRIBUTE              = 2
      TYPE_TEXT                   = 3
      TYPE_CDATA                  = 4
      TYPE_ENTITY_REFERENCE       = 5
      TYPE_ENTITY                 = 6
      TYPE_PROCESSING_INSTRUCTION = 7
      TYPE_COMMENT                = 8
      TYPE_DOCUMENT               = 9
      TYPE_DOCUMENT_TYPE          = 10
      TYPE_DOCUMENT_FRAGMENT      = 11
      TYPE_NOTATION               = 12
      TYPE_WHITESPACE             = 13
      TYPE_SIGNIFICANT_WHITESPACE = 14
      TYPE_END_ELEMENT            = 15
      TYPE_END_ENTITY             = 16
      TYPE_XML_DECLARATION        = 17

      attr_accessor :errors
      attr_reader   :source

      class << self
        def new(
          string_or_io,
          url_ = nil, encoding_ = nil, options_ = ParseOptions::STRICT,
          url: url_, encoding: encoding_, options: options_
        )
          options = Nokogiri::XML::ParseOptions.new(options) if Integer === options
          yield options if block_given?

          if string_or_io.respond_to?(:read)
            return Reader.from_io(string_or_io, url, encoding, options.to_i)
          end

          Reader.from_memory(string_or_io, url, encoding, options.to_i)
        end

        def from_memory(string, url = nil, encoding = nil, options = 0)
          raise ArgumentError, "string cannot be nil" if string.nil?

          orig_source = string
          unless string.is_a?(String)
            unless string.respond_to?(:to_str)
              raise TypeError, "no implicit conversion of #{string.class} into String"
            end
            string = string.to_str
          end

          reader = allocate
          reader._init_reader(orig_source, string, false, url, encoding, options.to_i)
          reader
        end

        def from_io(io, url = nil, encoding = nil, options = 0)
          raise ArgumentError, "io cannot be nil" if io.nil?

          reader = allocate
          reader._init_reader(io, nil, true, url, encoding, options.to_i)
          reader
        end
      end

      def attributes
        attribute_hash.merge(namespaces)
      end

      def each
        return enum_for(:each) unless block_given?

        while (cursor = read)
          yield cursor
        end
      end
    end
  end
end
