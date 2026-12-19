# frozen_string_literal: true

require_relative "schema"
require_relative "../pure/relax_ng"

module Nokogiri
  module XML
    class << self
      # :call-seq:
      #   RelaxNG(input) -> Nokogiri::XML::RelaxNG
      #   RelaxNG(input, options:) -> Nokogiri::XML::RelaxNG
      #
      # Convenience method for Nokogiri::XML::RelaxNG.new
      def RelaxNG(...)
        RelaxNG.new(...)
      end
    end

    # Nokogiri::XML::RelaxNG is used for validating XML against a RELAX NG schema definition.
    class RelaxNG < Nokogiri::XML::Schema
      class << self
        def new(input, parse_options_ = ParseOptions::DEFAULT_SCHEMA, options: parse_options_)
          from_document(Nokogiri::XML::Document.parse(input), options)
        end

        def read_memory(...)
          new(...)
        end

        def from_document(document, parse_options = ParseOptions::DEFAULT_SCHEMA)
          unless document.is_a?(Nokogiri::XML::Node)
            raise TypeError, "expected parameter to be a Nokogiri::XML::Document, received #{document.class}"
          end

          document = document.document unless document.is_a?(Nokogiri::XML::Document)
          parse_options = ParseOptions::DEFAULT_SCHEMA if parse_options.nil?

          compiled = Pure::RelaxNG.compile(document, parse_options)

          schema = allocate
          schema._init_schema(compiled, compiled.errors.dup, parse_options)
          schema
        end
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
