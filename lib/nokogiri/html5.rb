# coding: utf-8
# frozen_string_literal: true

require_relative "pure/html5/entities"
require_relative "pure/html5/constants"
require_relative "pure/html5/serializer"
require_relative "pure/html5/tokenizer"
require_relative "pure/html5/tree_builder"
require_relative "gumbo"
require_relative "html5/document"
require_relative "html5/document_fragment"
require_relative "html5/node"
require_relative "html5/builder"

module Nokogiri
  def self.HTML5(...)
    Nokogiri::HTML5::Document.parse(...)
  end

  module HTML5
    class << self
      def parse(...)
        Document.parse(...)
      end

      def fragment(...)
        DocumentFragment.parse(...)
      end

      def read_and_encode(string, encoding)
        if string.respond_to?(:read)
          if encoding.nil?
            string = string.read
          elsif defined?(StringIO) && string.is_a?(StringIO)
            string = string.read
            string.force_encoding(encoding)
          else
            begin
              string = string.read(encoding: encoding)
            rescue ArgumentError
              string = string.read
              string.force_encoding(encoding)
            end
          end
        else
          string = string.to_s
          if encoding && !(string.encoding == Encoding::UTF_8 && (encoding == "UTF-8" || encoding == Encoding::UTF_8))
            string = string.dup
            string.force_encoding(encoding)
          end
        end

        string = reencode(string) if string.encoding != Encoding::UTF_8
        string
      end

      private

      def reencode(body, content_type = nil)
        if body.encoding == Encoding::ASCII_8BIT
          encoding = nil

          initial_bytes = body[0..2].bytes
          if initial_bytes[0..2] == [0xEF, 0xBB, 0xBF]
            encoding = Encoding::UTF_8
          elsif initial_bytes[0..1] == [0xFE, 0xFF]
            encoding = Encoding::UTF_16BE
          elsif initial_bytes[0..1] == [0xFF, 0xFE]
            encoding = Encoding::UTF_16LE
          end

          if content_type
            encoding ||= content_type[/charset=[\"']?(.*?)($|[\"';\s])/i, 1]
          end

          unless encoding
            data = body[0..1023].gsub(/<!--.*?(-->|\Z)/m, "")
            data.scan(/<meta.*?>/im).each do |meta|
              encoding ||= meta[/charset=[\"']?([^>]*?)($|[\"'\s>])/im, 1]
            end
          end

          encoding ||= Encoding::ISO_8859_1
          body = body.dup
          begin
            body.force_encoding(encoding)
          rescue ArgumentError
            body.force_encoding(Encoding::ISO_8859_1)
          end
        end

        body.encode(Encoding::UTF_8)
      end
    end
  end
end

Nokogiri::HTML5::Document.allocate._init_document
