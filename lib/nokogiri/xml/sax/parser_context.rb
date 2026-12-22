# frozen_string_literal: true

module Nokogiri
  module XML
    module SAX
      class ParserContext
        class << self
          def new(input, encoding = nil)
            if input.respond_to?(:read) && input.respond_to?(:close)
              io(input, encoding)
            else
              memory(input, encoding)
            end
          end

          def io(input, encoding = nil)
            enc = resolve_encoding(encoding)
            unless input.respond_to?(:read)
              raise TypeError, "argument expected to respond to :read"
            end

            ctx = allocate
            ctx._init_context(:io, input, enc)
            ctx
          end

          def memory(input, encoding = nil)
            enc = resolve_encoding(encoding)
            unless input.is_a?(String)
              type_name = input.nil? ? "nil" : input.class.name
              raise TypeError, "wrong argument type #{type_name} (expected String)"
            end
            if input.empty?
              raise RuntimeError, "input string cannot be empty"
            end

            ctx = allocate
            ctx._init_context(:memory, input, enc)
            ctx
          end

          def file(input, encoding = nil)
            enc = resolve_encoding(encoding)
            unless input.is_a?(String)
              type_name = input.nil? ? "nil" : input.class.name
              raise TypeError, "wrong argument type #{type_name} (expected String)"
            end

            ctx = allocate
            ctx._init_context(:file, input, enc)
            ctx
          end

          private

          def resolve_encoding(encoding)
            case encoding
            when Encoding
              encoding
            when nil
              nil
            when Integer
              warn(
                "Passing an integer to Nokogiri::XML::SAX::ParserContext.io is deprecated. Use an Encoding object instead. This will become an error in a future release.",
                uplevel: 2,
                category: :deprecated,
              )
              return nil if encoding == 0

              name = Parser::REVERSE_ENCODINGS[encoding]
              raise ArgumentError, "Invalid libxml2 encoding id #{encoding}" if name.nil?

              EncodingHandler.resolve_encoding(name) || Encoding.find(name)
            when String
              EncodingHandler.resolve_encoding(encoding) || Encoding.find(encoding)
            else
              raise ArgumentError, "Cannot resolve #{encoding.inspect} to an Encoding"
            end
          end
        end

        def _init_context(source_type, source, encoding)
          @source_type      = source_type
          @source           = source
          @encoding         = encoding
          @replace_entities = false
          @recovery         = false
          @engine           = nil
        end

        def replace_entities
          @replace_entities
        end

        def replace_entities=(value)
          @replace_entities = value ? true : false
        end

        def recovery
          @recovery
        end

        def recovery=(value)
          @recovery = value ? true : false
        end

        def line
          @engine ? @engine.line : 0
        end

        def column
          @engine ? @engine.column : 0
        end

        def parse_with(sax_parser)
          unless sax_parser.is_a?(Nokogiri::XML::SAX::Parser)
            raise ArgumentError, "argument must be a Nokogiri::XML::SAX::Parser"
          end

          doc = sax_parser.document
          engine = Pure::XmlSaxParser.new(
            doc,
            @encoding,
            @replace_entities,
            @recovery,
            false,
          )
          @engine = engine

          case @source_type
          when :memory
            engine.parse_memory(@source)
          when :file
            File.open(@source, "rb") do |f|
              engine.parse_io(f, @source)
            end
          when :io
            engine.parse_io(@source)
          end

          nil
        end
      end
    end
  end
end
