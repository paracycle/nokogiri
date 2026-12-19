# frozen_string_literal: true

module Nokogiri
  module XML
    module SAX
      class Parser
        include Nokogiri::ClassResolver

        class Attribute < Struct.new(:localname, :prefix, :uri, :value)
        end

        ENCODINGS = { # :nodoc:
          "NONE" => 0,
          "UTF-8" => 1,
          "UTF16LE" => 2,
          "UTF16BE" => 3,
          "UCS4LE" => 4,
          "UCS4BE" => 5,
          "EBCDIC" => 6,
          "UCS4-2143" => 7,
          "UCS4-3412" => 8,
          "UCS2" => 9,
          "ISO-8859-1" => 10,
          "ISO-8859-2" => 11,
          "ISO-8859-3" => 12,
          "ISO-8859-4" => 13,
          "ISO-8859-5" => 14,
          "ISO-8859-6" => 15,
          "ISO-8859-7" => 16,
          "ISO-8859-8" => 17,
          "ISO-8859-9" => 18,
          "ISO-2022-JP" => 19,
          "SHIFT-JIS" => 20,
          "EUC-JP" => 21,
          "ASCII" => 22,
        }.freeze
        REVERSE_ENCODINGS = ENCODINGS.invert.freeze # :nodoc:
        deprecate_constant :ENCODINGS

        attr_accessor :document
        attr_accessor :encoding

        def initialize(doc = Nokogiri::XML::SAX::Document.new, encoding = nil)
          @encoding = encoding
          @document = doc
          @warned   = false
        end

        def parse(input, &block)
          if input.respond_to?(:read) && input.respond_to?(:close)
            parse_io(input, &block)
          else
            parse_memory(input, &block)
          end
        end

        def parse_io(io, encoding = @encoding)
          ctx = related_class("ParserContext").io(io, encoding)
          yield ctx if block_given?
          ctx.parse_with(self)
        end

        def parse_memory(input, encoding = @encoding)
          ctx = related_class("ParserContext").memory(input, encoding)
          yield ctx if block_given?
          ctx.parse_with(self)
        end

        def parse_file(filename, encoding = @encoding)
          raise ArgumentError, "no filename provided" unless filename
          raise Errno::ENOENT unless File.exist?(filename)
          raise Errno::EISDIR if File.directory?(filename)

          ctx = related_class("ParserContext").file(filename, encoding)
          yield ctx if block_given?
          ctx.parse_with(self)
        end
      end
    end
  end
end
