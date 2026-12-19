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
          @line             = 1
          @column           = 1
          self
        end

        def line
          @line
        end

        def column
          @column
        end

        def parse_with(sax_parser)
          unless sax_parser.is_a?(Nokogiri::XML::SAX::Parser)
            raise ArgumentError, "argument must be a Nokogiri::XML::SAX::Parser"
          end

          data = case @kind
          when :memory
            @source
          when :file
            File.binread(@source)
          when :io
            read_all_io(@source)
          else
            ""
          end

          runner = Pure::Html4SaxParser.new(
            sax_parser.document,
            @encoding,
            replace_entities: @replace_entities,
          )
          runner.parse_complete(data)
          @line   = runner.line
          @column = runner.column
          nil
        end

        private

        def read_all_io(io)
          chunks = []
          arity = io.method(:read).arity
          if arity == 0
            data = io.read
            chunks << data if data && !data.empty?
          else
            while true
              chunk = io.read(4096)
              break if chunk.nil? || chunk.empty?
              chunks << chunk
            end
          end
          chunks.empty? ? "" : chunks.join
        end
      end
    end
  end
end
