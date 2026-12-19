# frozen_string_literal: true

module Nokogiri
  module HTML4
    class ElementDescription
      class << self
        def [](tag_name)
          return nil if tag_name.nil?

          key = tag_name.to_s.downcase
          INSTANCES[key]
        end
      end

      attr_reader :name

      def initialize(desc)
        @desc = desc
        @name = desc.name
      end

      def implied_start_tag?
        @desc.startTag
      end

      def implied_end_tag?
        @desc.endTag
      end

      def save_end_tag?
        @desc.saveEndTag
      end

      def empty?
        @desc.empty
      end

      def deprecated?
        @desc.depr
      end

      def inline?
        @desc.isinline
      end

      def block?
        !inline?
      end

      def description
        @desc.desc
      end

      def sub_elements
        []
      end

      def default_sub_element
        nil
      end

      def optional_attributes
        []
      end

      def deprecated_attributes
        []
      end

      def required_attributes
        []
      end

      def to_s
        "#{name}: #{description}"
      end

      def inspect
        "#<#{self.class.name}: #{name} #{description}>"
      end
    end
  end
end
