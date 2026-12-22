# frozen_string_literal: true

module Nokogiri
  module HTML4
    module SAX
      class ParserContext < Nokogiri::XML::SAX::ParserContext
        attr_accessor :replace_entities
        attr_accessor :recovery

        class << self
          def new(input, encoding = nil)
            if [:read, :close].all? { |x| input.respond_to?(x) }
              io(input, encoding)
            else
              memory(input, encoding)
            end
          end

          def io(input, encoding = nil)
            unless input.respond_to?(:read)
              raise TypeError, "expected an IO-like object responding to #read, got #{input.class}"
            end
            enc = resolve_encoding(encoding)
            ctx = allocate
            ctx._init_context(:io, input, enc)
            ctx
          end

          def memory(input, encoding = nil)
            unless input.is_a?(String)
              raise TypeError, "no implicit conversion of #{input.class} into String"
            end
            if input.empty?
              raise RuntimeError, "input string cannot be empty"
            end
            enc = resolve_encoding(encoding)
            ctx = allocate
            ctx._init_context(:memory, input, enc)
            ctx
          end

          def file(path, encoding = nil)
            unless path.is_a?(String)
              raise TypeError, "no implicit conversion of #{path.class} into String"
            end
            enc = resolve_encoding(encoding)
            ctx = allocate
            ctx._init_context(:file, path, enc)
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
              enc_name = Parser::REVERSE_ENCODINGS[encoding]
              raise ArgumentError, "Invalid libxml2 encoding id #{encoding}" if enc_name.nil?
              Encoding.find(enc_name)
            when String
              Nokogiri::EncodingHandler.resolve_encoding(encoding) || Encoding.find(encoding)
            else
              raise ArgumentError, "Cannot resolve #{encoding.inspect} to an Encoding"
            end
          end
        end

        def _init_context(kind, source, encoding)
          @kind             = kind
          @source           = source
          @encoding         = encoding
          @replace_entities = true
          @recovery         = true
          @runner           = nil
          self
        end

        def line
          @runner ? @runner.line : 1
        end

        def column
          @runner ? @runner.column : 1
        end

        def parse_with(sax_parser)
          unless sax_parser.is_a?(Nokogiri::XML::SAX::Parser)
            raise ArgumentError, "argument must be a Nokogiri::XML::SAX::Parser"
          end

          runner = Pure::Html4SaxParser.new(
            sax_parser.document,
            @encoding,
            replace_entities: @replace_entities,
          )
          @runner = runner

          case @kind
          when :memory
            runner.parse_complete(@source)
          when :file
            File.open(@source, "rb") do |f|
              runner.parse_io(f)
            end
          when :io
            runner.parse_io(@source)
          end
          nil
        end
      end
    end
  end
end
