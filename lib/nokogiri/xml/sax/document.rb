# frozen_string_literal: true

module Nokogiri
  module XML
    module SAX
      class Document
        def xmldecl(version, encoding, standalone); end

        def start_document; end

        def end_document; end

        def start_element(name, attrs = []); end

        def end_element(name); end

        def start_element_namespace(name, attrs = [], prefix = nil, uri = nil, ns = [])
          qname = prefix ? "#{prefix}:#{name}" : name
          attributes = ns.map do |ns_prefix, ns_uri|
            [ns_prefix ? "xmlns:#{ns_prefix}" : "xmlns", ns_uri]
          end
          attrs.each do |attr|
            attr_name = attr.prefix ? "#{attr.prefix}:#{attr.localname}" : attr.localname
            attributes << [attr_name, attr.value]
          end
          start_element(qname, attributes)
        end

        def end_element_namespace(name, prefix = nil, _uri = nil)
          end_element(prefix ? "#{prefix}:#{name}" : name)
        end

        def characters(string); end

        def reference(name, content); end

        def comment(string); end

        def warning(string); end

        def error(string); end

        def cdata_block(string); end

        def processing_instruction(name, content); end
      end
    end
  end
end
