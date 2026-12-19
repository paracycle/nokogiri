# frozen_string_literal: true

module Nokogiri
  module XML
    class EntityDecl < Nokogiri::XML::Node
      INTERNAL_GENERAL          = 1
      EXTERNAL_GENERAL_PARSED   = 2
      EXTERNAL_GENERAL_UNPARSED = 3
      INTERNAL_PARAMETER        = 4
      EXTERNAL_PARAMETER        = 5
      INTERNAL_PREDEFINED       = 6

      attr_reader :original_content
      attr_reader :entity_type
      attr_reader :external_id
      attr_reader :system_id

      def self.new(name, doc, *args)
        doc.create_entity(name, *args)
      end

      def self._fast_new(doc, name, entity_type, external_id, system_id, content)
        node = allocate
        node._init_entity_decl(doc, name, entity_type, external_id, system_id, content)
        node
      end

      def _init_entity_decl(doc, name, entity_type, external_id, system_id, content)
        _init_node(doc, ENTITY_DECL, name, content, 0)
        @original_content = content
        @entity_type      = entity_type
        @external_id      = external_id
        @system_id        = system_id
        self
      end

      def content
        @content
      end

      def to_s
        if @external_id && @system_id
          "<!ENTITY #{@name} PUBLIC \"#{@external_id}\" \"#{@system_id}\">"
        elsif @system_id
          "<!ENTITY #{@name} SYSTEM \"#{@system_id}\">"
        elsif @original_content
          "<!ENTITY #{@name} \"#{@original_content}\">"
        else
          "<!ENTITY #{@name}>"
        end
      end

      undef_method :attribute_nodes
      undef_method :attributes
      undef_method :namespace
      undef_method :namespace_definitions
      undef_method :line
      undef_method :line= if method_defined?(:line=)

      private

      def inspect_attributes
        [:to_s]
      end
    end
  end
end
