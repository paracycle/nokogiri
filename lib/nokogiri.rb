# frozen_string_literal: true

require_relative "nokogiri/version"
require_relative "nokogiri/class_resolver"
require_relative "nokogiri/syntax_error"
require_relative "nokogiri/encoding_handler"
require_relative "nokogiri/decorators/slop"
require_relative "nokogiri/xml"
require_relative "nokogiri/css"
require_relative "nokogiri/html4"
require_relative "nokogiri/html"
require_relative "nokogiri/html5"
require_relative "nokogiri/xslt"

module Nokogiri
  class << self
    def XSLT(...)
      XSLT.parse(...)
    end

    def parse(string, url = nil, encoding = nil, options = nil)
      if string.respond_to?(:read) ||
          /^\s*<(?:!DOCTYPE\s+)?html[\s>]/i.match?(string[0, 512])
        Nokogiri.HTML4(
          string,
          url,
          encoding,
          options || XML::ParseOptions::DEFAULT_HTML,
        )
      else
        Nokogiri.XML(
          string,
          url,
          encoding,
          options || XML::ParseOptions::DEFAULT_XML,
        )
      end.tap do |doc|
        yield doc if block_given?
      end
    end

    def make(input = nil, opts = {}, &blk)
      if input
        Nokogiri::HTML4.fragment(input).children.first
      else
        Nokogiri(&blk)
      end
    end

    def Slop(*args, &block)
      Nokogiri(*args, &block).slop!
    end

    def install_default_aliases
      warn(
        "Nokogiri.install_default_aliases is deprecated. Please call Nokogiri::EncodingHandler.install_default_aliases instead. This will become an error in Nokogiri v1.17.0.",
        uplevel: 1,
        category: :deprecated,
      )
      Nokogiri::EncodingHandler.install_default_aliases
    end
  end
end

def Nokogiri(*args, &block)
  if block
    Nokogiri::HTML4::Builder.new(&block).doc.root
  else
    Nokogiri.parse(*args)
  end
end
