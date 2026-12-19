# frozen_string_literal: true

module Nokogiri
  module XML
    class ElementContent
      include Nokogiri::XML::PP::Node

      PCDATA  = 1
      ELEMENT = 2
      SEQ     = 3
      OR      = 4

      ONCE = 1
      OPT  = 2
      MULT = 3
      PLUS = 4

      attr_reader :document
      attr_reader :name
      attr_reader :type
      attr_reader :occur
      attr_reader :prefix
      attr_reader :c1
      attr_reader :c2

      def initialize(document, type:, occur: ONCE, name: nil, prefix: nil, c1: nil, c2: nil)
        @document = document
        @type     = type
        @occur    = occur
        @name     = name
        @prefix   = prefix
        @c1       = c1
        @c2       = c2
      end

      def children
        [@c1, @c2].compact
      end

      private

      def inspect_attributes
        [:prefix, :name, :type, :occur, :children]
      end
    end
  end
end
