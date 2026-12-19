# frozen_string_literal: true

require "set"

module Nokogiri
  module ClassResolver
    VALID_NAMESPACES = Set.new(["HTML", "HTML4", "HTML5", "XML", "SAX"]).freeze

    def related_class(class_name)
      klass = nil
      inspecting = self.class

      while inspecting
        name = inspecting.name
        inspecting = inspecting.superclass
        next unless name

        namespace_path = name.split("::")[0..-2]
        next unless VALID_NAMESPACES.include?(namespace_path.last)

        related_class_name = (namespace_path << class_name).join("::")
        klass = begin
          Object.const_get(related_class_name)
        rescue NameError
          nil
        end
        break if klass
      end
      klass
    end
  end
end
