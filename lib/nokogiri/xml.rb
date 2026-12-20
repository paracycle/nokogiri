# frozen_string_literal: true

module Nokogiri
  class << self
    def XML(...)
      Nokogiri::XML::Document.parse(...)
    end
  end

  module XML
    XML_C14N_1_0           = 0
    XML_C14N_EXCLUSIVE_1_0 = 1
    XML_C14N_1_1           = 2

    class << self
      def Reader(...)
        XML::Reader.new(...)
      end

      def parse(...)
        Document.parse(...)
      end

      def fragment(...)
        XML::DocumentFragment.parse(...)
      end
    end
  end
end

require_relative "pure/binary_buffer"
require_relative "xml/pp"
require_relative "xml/parse_options"
require_relative "xml/sax"
require_relative "xml/searchable"
require_relative "xml/syntax_error"
require_relative "xml/xpath"
require_relative "xml/xpath_context"
require_relative "xml/node"
require_relative "xml/element"
require_relative "xml/attribute_decl"
require_relative "xml/element_decl"
require_relative "xml/element_content"
require_relative "xml/character_data"
require_relative "xml/namespace"
require_relative "xml/attr"
require_relative "xml/dtd"
require_relative "xml/text"
require_relative "xml/cdata"
require_relative "xml/comment"
require_relative "xml/document"
require_relative "xml/document_fragment"
require_relative "xml/processing_instruction"
require_relative "xml/node_set"
require_relative "xml/builder"
require_relative "xml/notation"
require_relative "xml/entity_decl"
require_relative "xml/entity_reference"
require_relative "xml/reader"
require_relative "pure/xml_parser"
require_relative "pure/xml_sax_parser"
require_relative "pure/xml_reader"
require_relative "pure/c14n"
require_relative "pure/xinclude"
require_relative "pure/serializer"
require_relative "pure/xpath_parser"
require_relative "pure/xpath_evaluator"
require_relative "pure/css_matcher"
require_relative "pure/dtd_validator"
require_relative "xml/schema"
require_relative "xml/relax_ng"

# Prime Ruby's variable-width allocator (VWA) ivar counts once at load time so the very
# first real Document's root Element/Text/Comment/CDATA/PI/Attr all allocate in embedded
# size-pool slots with a single uniform ZJIT shape (preventing extended/embedded shape splits).
Nokogiri::XML::Document.allocate._init_document
Nokogiri::XML::Element.allocate._init_node(nil, 1, nil, nil, 0)
Nokogiri::XML::Text.allocate._init_node(nil, 3, nil, nil, 0)
Nokogiri::XML::Comment.allocate._init_node(nil, 8, nil, nil, 0)
Nokogiri::XML::CDATA.allocate._init_node(nil, 4, nil, nil, 0)
Nokogiri::XML::ProcessingInstruction.allocate._init_node(nil, 7, nil, nil, 0)
Nokogiri::XML::Attr.allocate._init_node(nil, 2, nil, nil, 0)
Nokogiri::XML::EntityReference.allocate._init_node(nil, 5, nil, nil, 0)
Nokogiri::XML::NodeSet.allocate._init_from_array(nil, [])
