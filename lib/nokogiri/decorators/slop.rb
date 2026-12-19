# frozen_string_literal: true

module Nokogiri
  module Decorators
    module Slop
      XPATH_PREFIX = "./"

      def method_missing(name, *args, &block)
        if args.empty?
          list = xpath("#{XPATH_PREFIX}#{name.to_s.sub(/^_/, "")}")
        elsif args.first.is_a?(Hash)
          hash = args.first
          if hash[:css]
            list = css("#{name}#{hash[:css]}")
          elsif hash[:xpath]
            conds = Array(hash[:xpath]).join(" and ")
            list = xpath("#{XPATH_PREFIX}#{name}[#{conds}]")
          else
            list = XML::NodeSet.new(document)
          end
        else
          list = xpath(
            *CSS.xpath_for("#{name}#{args.first}", prefix: XPATH_PREFIX, cache: false),
          )
        end

        super if list.empty?
        list.length == 1 ? list.first : list
      end

      def respond_to_missing?(name, include_private = false)
        list = xpath("#{XPATH_PREFIX}#{name.to_s.sub(/^_/, "")}")
        !list.empty?
      end
    end
  end
end
