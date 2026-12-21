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

      TYPE_NAMES = {
        CDATA       => "CDATA",
        ID          => "ID",
        IDREF       => "IDREF",
        IDREFS      => "IDREFS",
        ENTITY      => "ENTITY",
        ENTITIES    => "ENTITIES",
        NMTOKEN     => "NMTOKEN",
        NMTOKENS    => "NMTOKENS",
      }.freeze

      attr_reader :attribute_type
      attr_reader :default
      attr_reader :enumeration

      def self._fast_new(doc, name, attribute_type, default_value = nil, enumeration = nil, elem_name = nil, raw_decl = nil, default_decl_type = nil)
        node = allocate
        node._init_attribute_decl(doc, name, attribute_type, default_value, enumeration, elem_name, raw_decl, default_decl_type)
        node
      end

      def _init_attribute_decl(doc, name, attribute_type, default_value, enumeration, elem_name, raw_decl, default_decl_type = nil)
        _init_node(doc, ATTRIBUTE_DECL, name, raw_decl, 0)
        @attribute_type    = attribute_type
        @default           = default_value
        @enumeration       = enumeration || []
        @elem_name         = elem_name
        @default_decl_type = default_decl_type
        self
      end

      def _elem_name
        @elem_name
      end

      def _default_decl_type
        @default_decl_type
      end

      def to_s
        return @content if @elem_name.nil? && @content.is_a?(String)

        buf = +"<!ATTLIST #{@elem_name} #{@name}"
        if @attribute_type == ENUMERATION
          buf << " (" << @enumeration.join(" | ") << ")"
        elsif @attribute_type == NOTATION
          buf << " NOTATION (" << @enumeration.join(" | ") << ")"
        else
          buf << " " << (TYPE_NAMES[@attribute_type] || "CDATA")
        end

        case @default_decl_type
        when :required
          buf << " #REQUIRED"
        when :implied
          buf << " #IMPLIED"
        when :fixed
          buf << " #FIXED \"" << _escape_default(@default.to_s) << '"'
        else
          if !@default.nil?
            buf << ' "' << _escape_default(@default.to_s) << '"'
          end
        end
        buf << ">"
        buf
      end

      undef_method :attribute_nodes
      undef_method :attributes
      undef_method :content
      undef_method :namespace
      undef_method :namespace_definitions
      undef_method :line
      undef_method :line= if method_defined?(:line=)

      private

      def _escape_default(s)
        return s unless s.match?(/[&<>"\r\n\t]/)
        s.gsub(/[&<>"\r\n\t]/) do |ch|
          case ch
          when "&"  then "&amp;"
          when "<"  then "&lt;"
          when ">"  then "&gt;"
          when '"'  then "&quot;"
          when "\r" then "&#13;"
          when "\n" then "&#10;"
          when "\t" then "&#9;"
          end
        end
      end

      def inspect_attributes
        [:to_s]
      end
    end
  end
end
