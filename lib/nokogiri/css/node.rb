# frozen_string_literal: true

module Nokogiri
  module CSS
    class Node # :nodoc:
      ALLOW_COMBINATOR_ON_SELF = [:DIRECT_ADJACENT_SELECTOR, :FOLLOWING_SELECTOR, :CHILD_SELECTOR].freeze

      attr_accessor :type
      attr_accessor :value

      def initialize(type, value)
        @type = type
        @value = value
      end

      def accept(visitor)
        visitor.send(:"visit_#{@type.to_s.downcase}", self)
      end

      def to_xpath(visitor)
        prefix = if ALLOW_COMBINATOR_ON_SELF.include?(@type) && @value.first.nil?
          "."
        else
          visitor.prefix
        end
        prefix + visitor.accept(self)
      end

      def find_by_type(types)
        matches = []
        matches << self if to_type == types
        @value.each do |v|
          matches.concat(v.find_by_type(types)) if v.respond_to?(:find_by_type)
        end
        matches
      end

      def to_type
        [@type] + @value.filter_map do |n|
          n.to_type if n.respond_to?(:to_type)
        end
      end

      def to_a
        [@type] + @value.map { |n| n.respond_to?(:to_a) ? n.to_a : [n] }
      end
    end
  end
end
