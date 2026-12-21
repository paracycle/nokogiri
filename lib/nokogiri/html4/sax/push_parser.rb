# frozen_string_literal: true

module Nokogiri
  module HTML4
    module SAX
      class PushParser
        attr_accessor :document
        attr_accessor :options

        def initialize(doc = Nokogiri::XML::SAX::Document.new, _file_name = nil, encoding = "UTF-8")
          @document = doc
          @options  = 0

          resolved_enc = if encoding.nil?
            nil
          elsif encoding.is_a?(Encoding)
            encoding
          else
            enc = Nokogiri::EncodingHandler.resolve_encoding(encoding.to_s)
            raise ArgumentError, "Unsupported Encoding" unless enc
            enc
          end

          @encoding   = resolved_enc
          @sax_parser = HTML4::SAX::Parser.new(doc, encoding)
          @runner     = Pure::Html4SaxParser.new(doc, resolved_enc, replace_entities: true, push_mode: true)
        end

        def write(chunk, last_chunk = false)
          @runner.options = @options
          @runner.feed_chunk(chunk, last_chunk)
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
