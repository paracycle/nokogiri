# frozen_string_literal: true

require_relative "../pure/xml_schema"

module Nokogiri
  module XML
    class << self
      # :call-seq:
      #   Schema(input) -> Nokogiri::XML::Schema
      #   Schema(input, parse_options) -> Nokogiri::XML::Schema
      #
      # Convenience method for Nokogiri::XML::Schema.new
      def Schema(...)
        Schema.new(...)
      end
    end

    # Nokogiri::XML::Schema is used for validating XML against a W3C XML Schema (XSD 1.0) definition.
    class Schema
      # The errors found while parsing the XSD
      attr_accessor :errors

      # The options used to parse the schema
      attr_accessor :parse_options

      class << self
        def new(input, parse_options_ = ParseOptions::DEFAULT_SCHEMA, parse_options: parse_options_)
          from_document(Nokogiri::XML::Document.parse(input), parse_options)
        end

        def read_memory(...)
          new(...)
        end

        def from_document(document, parse_options = ParseOptions::DEFAULT_SCHEMA)
          unless document.is_a?(Nokogiri::XML::Node)
            raise TypeError, "expected parameter to be a Nokogiri::XML::Document, received #{document.class}"
          end

          unless document.is_a?(Nokogiri::XML::Document)
            warn(
              "Passing a Node as the first parameter to Schema.from_document is deprecated. Please pass a Document instead. This will become an error in Nokogiri v1.17.0.",
              uplevel: 1,
              category: :deprecated,
            )
            document = document.document
          end

          parse_options = ParseOptions::DEFAULT_SCHEMA if parse_options.nil?
          compiled = Pure::XmlSchema.compile(document, parse_options)

          schema = allocate
          schema._init_schema(compiled, compiled.errors.dup, parse_options)
          schema
        end

        private

        def local_resource?(system_id, base_uri = nil)
          Pure::XsdDatatypes.local_resource?(system_id, base_uri)
        end
      end

      def _init_schema(compiled, errors, parse_options)
        @compiled      = compiled
        @errors        = errors
        @parse_options = parse_options
        self
      end

      def validate(input)
        if input.is_a?(Nokogiri::XML::Document)
          validate_document(input)
        elsif (input.is_a?(String) || input.respond_to?(:to_path)) && File.file?(input)
          validate_file(input)
        else
          raise ArgumentError, "Must provide Nokogiri::XML::Document or the name of an existing file"
        end
      end

      def valid?(input)
        validate(input).empty?
      end

      private

      def validate_document(document)
        @compiled.validate_document(document)
      end

      def validate_file(filename)
        @compiled.validate_file(filename)
      end
    end
  end
end
