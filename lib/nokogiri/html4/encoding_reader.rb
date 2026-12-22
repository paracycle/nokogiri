# frozen_string_literal: true

module Nokogiri
  module HTML4
    # :nodoc: all
    class EncodingReader
      class EncodingFound < StandardError
        attr_reader :found_encoding

        def initialize(encoding)
          @found_encoding = encoding
          super(format("encoding found: %s", encoding))
        end
      end

      class SAXHandler < Nokogiri::XML::SAX::Document
        attr_reader :encoding

        def initialize
          @encoding = nil
          super
        end

        def start_element(name, attrs = [])
          return unless name == "meta"

          attr = Hash[attrs]
          (charset = attr["charset"]) &&
            (@encoding = charset)
          (http_equiv = attr["http-equiv"]) &&
            http_equiv.match?(/\AContent-Type\z/i) &&
            (content = attr["content"]) &&
            (m = content.match(/;\s*charset\s*=\s*([\w-]+)/i)) &&
            (@encoding = m[1])
        end
      end

      class JumpSAXHandler < SAXHandler
        def initialize(jumptag)
          @jumptag = jumptag
          super()
        end

        def start_element(name, attrs = [])
          super
          throw(@jumptag, @encoding) if @encoding
          throw(@jumptag, nil) if /\A(?:div|h1|img|p|br)\z/.match?(name)
        end
      end

      def self.detect_encoding(chunk)
        return nil if chunk.nil? || chunk.empty?

        bin = chunk.b
        if (m = bin.match(/\A<\?xml[ \t\r\n][^>]*encoding\s*=\s*["']([^"']+)["']/i))
          return m[1].force_encoding(Encoding::UTF_8)
        end

        handler = SAXHandler.new
        parser = Nokogiri::HTML4::SAX::PushParser.new(handler)
        # Native reports invalid bytes only after parsing the chunk, so they must not hide a later <meta>
        parser.options = Nokogiri::XML::ParseOptions::RECOVER
        begin
          parser << bin
        rescue Nokogiri::SyntaxError
          # Ignore syntax errors during encoding sniffing
        end
        handler.encoding
      end

      def initialize(io)
        @io = io
        @firstchunk = nil
        @encoding_found = nil
      end

      attr_reader :encoding_found

      def read(len)
        unless @firstchunk
          (@firstchunk = @io.read(len)) || return

          if (encoding = EncodingReader.detect_encoding(@firstchunk))
            raise @encoding_found = EncodingFound.new(encoding)
          end
        end
        @encoding_found = nil

        ret = @firstchunk.slice!(0, len)
        if (len -= ret.length) > 0
          (rest = @io.read(len)) && ret << rest
        end
        if ret.empty?
          nil
        else
          ret
        end
      end
    end
  end
end
