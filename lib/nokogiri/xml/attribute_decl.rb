# frozen_string_literal: true

module Nokogiri
  module XML
    class AttributeDecl < Nokogiri::XML::Node
      CDATA       = 1
      ID          = 2
      IDREF       = 3
      IDREFS      = 4
      ENTITY      = 5
      ENTITIES    = 6
      NMTOKEN     = 7
      NMTOKENS    = 8
      ENUMERATION = 9
      NOTATION    = 10

      TYPE_MAP = {
        "CDATA"       => CDATA,
        "ID"          => ID,
        "IDREF"       => IDREF,
        "IDREFS"      => IDREFS,
        "ENTITY"      => ENTITY,
        "ENTITIES"    => ENTITIES,
        "NMTOKEN"     => NMTOKEN,
        "NMTOKENS"    => NMTOKENS,
        "ENUMERATION" => ENUMERATION,
        "NOTATION"    => NOTATION,
      }.freeze

      attr_reader :attribute_type
      attr_reader :default
      attr_reader :enumeration

      def self._fast_new(doc, name, attribute_type, default_value = nil, enumeration = nil, elem_name = nil, raw_decl = nil)
        node = allocate
        node._init_attribute_decl(doc, name, attribute_type, default_value, enumeration, elem_name, raw_decl)
        node
      end

      def _init_attribute_decl(doc, name, attribute_type, default_value, enumeration, elem_name, raw_decl)
        _init_node(doc, ATTRIBUTE_DECL, name, raw_decl, 0)
        @attribute_type = attribute_type
        @default        = default_value
        @enumeration    = enumeration || []
        @elem_name      = elem_name
        self
      end

      def to_s
        return @content if @content.is_a?(String)
        "<!ATTLIST #{@elem_name} #{@name}>"
      end

      undef_method :attribute_nodes
      undef_method :attributes
      undef_method :content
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
