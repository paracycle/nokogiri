# frozen_string_literal: true

module Nokogiri
  module XSLT
    @modules = {}.freeze

    class << self
      # Parse an XSLT stylesheet string or IO, registering optional custom extension +modules+.
      def parse(string, modules = {})
        modules.each do |url, klass|
          XSLT.register(url, klass)
        end

        doc = XML::Document.parse(string, nil, nil, XML::ParseOptions::DEFAULT_XSLT)
        Stylesheet.parse_stylesheet_doc(doc)
      end

      # Quote parameters in +params+ for safe XPath string evaluation during XSLT transform.
      def quote_params(params)
        params.flatten.each_slice(2).with_object([]) do |kv, quoted_params|
          key, value = kv.map(&:to_s)
          value = if value.include?("'")
            "concat('#{value.gsub("'", %q{', "'", '})}')"
          else
            "'#{value}'"
          end
          quoted_params << key
          quoted_params << value
        end
      end

      # Register a Ruby class implementing custom XSLT extension functions for +uri+.
      # Replaces and freezes @modules so non-main Ractors can safely read it.
      def register(uri, custom_handler_class)
        uri_str = if uri.is_a?(String)
          uri
        elsif uri.respond_to?(:to_str)
          uri.to_str
        else
          raise TypeError, "no implicit conversion of #{uri.class} into String"
        end
        if uri_str.include?("\0")
          raise ArgumentError, "string contains null byte"
        end

        updated = @modules.dup
        updated[uri_str.dup.freeze] = custom_handler_class
        @modules = updated.freeze
        self
      end

      def _modules # :nodoc:
        @modules
      end
    end
  end
end

require_relative "pure/xslt"
require_relative "xslt/stylesheet"
