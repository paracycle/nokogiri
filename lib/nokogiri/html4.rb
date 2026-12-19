# frozen_string_literal: true

module Nokogiri
  class << self
    def HTML4(...)
      Nokogiri::HTML4::Document.parse(...)
    end
  end

  module HTML4
    class << self
      def parse(...)
        Document.parse(...)
      end

      def fragment(...)
        HTML4::DocumentFragment.parse(...)
      end
    end
  end
end

require_relative "html4/entity_lookup"
require_relative "pure/html4_parser"
require_relative "pure/html4_sax_parser"
require_relative "pure/html4_serializer"
require_relative "html4/document"
require_relative "html4/document_fragment"
require_relative "html4/builder"
require_relative "html4/encoding_reader"
require_relative "html4/sax/parser_context"
require_relative "html4/sax/parser"
require_relative "html4/sax/push_parser"
require_relative "html4/element_description"
require_relative "html4/element_description_defaults"

module Nokogiri
  module HTML4
    NamedCharacters = EntityLookup.new.freeze
  end
end

Nokogiri::HTML4::Document.allocate._init_document
