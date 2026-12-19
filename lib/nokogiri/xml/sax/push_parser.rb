# frozen_string_literal: true

module Nokogiri
  module XML
    module SAX
      class PushParser
        attr_accessor :document
        attr_accessor :options

        def initialize(doc = XML::SAX::Document.new, file_name = nil, encoding = "UTF-8")
          @document         = doc
          @file_name        = file_name
          @encoding         = encoding
          @options          = 0
          @replace_entities = false
          @sax_parser       = XML::SAX::Parser.new(doc)

          enc = if encoding.is_a?(Encoding)
            encoding
          elsif encoding.is_a?(String)
            EncodingHandler.resolve_encoding(encoding) || Encoding.find(encoding)
          end

          @engine = Pure::XmlSaxParser.new(
            doc,
            enc,
            @replace_entities,
            false,
            true,
          )
        end

        def replace_entities
          @replace_entities
        end

        def replace_entities=(value)
          @replace_entities = value ? true : false
        end

        def write(chunk, last_chunk = false)
          @engine.set_push_options(@options, @replace_entities, @document)
          @engine.push_write(chunk, last_chunk)
          self
        end
        alias_method :<<, :write

        def finish
          write("", true)
        end
      end
    end
  end
end
