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

      def self._fast_new(doc, name, entity_type, external_id, system_id, content, original_content = :__same__)
        node = allocate
        node._init_entity_decl(doc, name, entity_type, external_id, system_id, content, original_content)
        node
      end

      def _init_entity_decl(doc, name, entity_type, external_id, system_id, content, original_content = :__same__)
        _init_node(doc, ENTITY_DECL, name, content, 0)
        @original_content = if entity_type == EXTERNAL_GENERAL_UNPARSED
          nil
        elsif original_content.equal?(:__same__)
          content
        else
          original_content
        end
        @entity_type      = entity_type
        @external_id      = external_id
        @system_id        = system_id
        self
      end

      def content
        @content
      end

      def to_s
        is_param = (@entity_type == INTERNAL_PARAMETER || @entity_type == EXTERNAL_PARAMETER)
        head = is_param ? "<!ENTITY % #{@name}" : "<!ENTITY #{@name}"
        if @external_id && @system_id
          if @entity_type == EXTERNAL_GENERAL_UNPARSED && @content
            "#{head} PUBLIC \"#{@external_id}\" \"#{@system_id}\" NDATA #{@content}>"
          else
            "#{head} PUBLIC \"#{@external_id}\" \"#{@system_id}\">"
          end
        elsif @system_id
          if @entity_type == EXTERNAL_GENERAL_UNPARSED && @content
            "#{head} SYSTEM \"#{@system_id}\" NDATA #{@content}>"
          else
            "#{head} SYSTEM \"#{@system_id}\">"
          end
        elsif @original_content
          q = @original_content.include?('"') ? "'" : '"'
          "#{head} #{q}#{@original_content}#{q}>"
        else
          "#{head}>"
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
