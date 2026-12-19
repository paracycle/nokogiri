# frozen_string_literal: true

require "nokogiri"

module XSD
  module XMLParser
    class Nokogiri < XSD::XMLParser::Parser
      def initialize(host, opt = {})
        super
        @parser = ::Nokogiri::XML::SAX::Parser.new(self, @charset || "UTF-8")
      end

      def do_parse(string_or_readable)
        @parser.parse(string_or_readable)
      end

      def start_element(name, attrs = [])
        super(name, Hash[*attrs.flatten])
      end

      def end_element(name)
        super
      end

      def error(msg)
        raise ParseError, msg
      end
      alias_method :warning, :error

      def cdata_block(string)
        characters(string)
      end

      def start_element_namespace(name, attrs = [], prefix = nil, _uri = nil, ns = [])
        qname = prefix ? "#{prefix}:#{name}" : name
        attributes = ns.map do |ns_prefix, ns_uri|
          [ns_prefix ? "xmlns:#{ns_prefix}" : "xmlns", ns_uri]
        end + attrs.map do |attr|
          [attr.prefix ? "#{attr.prefix}:#{attr.localname}" : attr.localname, attr.value]
        end.flatten
        start_element(qname, attributes)
      end

      def end_element_namespace(name, prefix = nil, _uri = nil)
        end_element(prefix ? "#{prefix}:#{name}" : name)
      end

      ["xmldecl", "start_document", "end_document", "comment"].each do |name|
        class_eval <<~RUBY, __FILE__, __LINE__ + 1
          def #{name}(*args); end
        RUBY
      end

      add_factory(self)
    end
  end
end
