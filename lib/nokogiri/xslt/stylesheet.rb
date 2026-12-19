# frozen_string_literal: true

module Nokogiri
  module XSLT
    class Stylesheet
      class << self
        def parse_stylesheet_doc(doc)
          unless doc.is_a?(XML::Document)
            raise TypeError, "expected Nokogiri::XML::Document, got #{doc.class}"
          end

          compiled = Pure::XSLT::Compiler.compile(doc)
          sheet = allocate
          sheet.send(:initialize, compiled)
          sheet
        end
      end

      def initialize(compiled = nil)
        @compiled = compiled
      end

      def _compiled # :nodoc:
        @compiled
      end

      def transform(document, params = [])
        unless document.is_a?(XML::Document)
          raise ArgumentError, "argument must be a Nokogiri::XML::Document"
        end

        param_ary = if params.nil?
          []
        elsif params.is_a?(Hash)
          params.to_a.flatten
        elsif params.is_a?(Array)
          params
        else
          raise TypeError, "wrong argument type #{params.class} (expected Array)"
        end

        # Convert every entry via StringValueCStr semantics (supports #to_str & rejects NUL bytes)
        len = param_ary.length
        cparams = Array.new(len)
        i = 0
        while i < len
          entry = param_ary[i]
          str = if entry.is_a?(String)
            entry
          elsif entry.respond_to?(:to_str)
            entry.to_str
          else
            raise TypeError, "no implicit conversion of #{entry.class} into String"
          end
          unless str.is_a?(String)
            raise TypeError, "can't convert #{entry.class} to String (#{entry.class}#to_str gives #{str.class})"
          end
          if str.include?("\0")
            raise ArgumentError, "string contains null byte"
          end
          cparams[i] = str.dup
          i += 1
        end

        Pure::XSLT::Processor.transform(@compiled, document, cparams)
      end

      def serialize(document)
        unless document.is_a?(XML::Document)
          raise TypeError, "expected Nokogiri::XML::Document, got #{document.class}"
        end

        Pure::XSLT::Serializer.serialize(document, @compiled.output)
      end

      def apply_to(document, params = [])
        serialize(transform(document, params))
      end

      def dup
        copy = self.class.allocate
        copy.send(:initialize, @compiled)
        copy
      end

      def clone(freeze: nil)
        copy = dup
        copy.freeze if freeze.nil? ? frozen? : freeze
        copy
      end
    end
  end
end
