# frozen_string_literal: true

module Nokogiri
  module XML
    class Namespace
      include Nokogiri::XML::PP::Node

      attr_reader :document
      attr_reader :prefix
      attr_reader :href

      def initialize(document, prefix, href)
        @document = document
        @prefix   = prefix
        @href     = href
      end

      def deconstruct_keys(_keys)
        { prefix: @prefix, href: @href }
      end

      private

      def inspect_attributes
        [:prefix, :href]
      end
    end
  end
end
