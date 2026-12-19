# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      XSLT_NS       = "http://www.w3.org/1999/XSL/Transform".freeze
      XML_NS        = "http://www.w3.org/XML/1998/namespace".freeze
      XMLNS_NS      = "http://www.w3.org/2000/xmlns/".freeze
      EXSLT_COMMON  = "http://exslt.org/common".freeze
      EXSLT_FUNC    = "http://exslt.org/functions".freeze
      EXSLT_MATH    = "http://exslt.org/math".freeze
      EXSLT_DATE    = "http://exslt.org/dates-and-times".freeze
      EXSLT_STR     = "http://exslt.org/strings".freeze
      EXSLT_SET     = "http://exslt.org/sets".freeze

      # Result Tree Fragment wrapper (XSLT 1.0 Section 11.1).
      # Holds a DocumentFragment whose owner is a synthetic XML::Document so
      # exsl:node-set() can return a real root node and to_s extracts its string value.
      class ResultTreeFragment
        attr_reader :doc

        def initialize(doc)
          @doc = doc
        end

        def string_value
          @doc.content
        end
        alias_method :to_s, :string_value
      end

      # Expanded QName helper: "{uri}local" when uri non-empty, else "local"
      def self.expanded_name(uri, local)
        if uri && !uri.empty?
          "{#{uri}}#{local}"
        else
          local
        end
      end

      # Parse a QName using an in-scope namespace prefix map (for attribute values
      # like template name, mode, variable name, key name, decimal-format name).
      # Per W3C XSLT 1.0 Section 2.4, the default namespace is NOT used for QNames in XSLT attributes.
      def self.resolve_qname(qname, ns_map, allow_default: false)
        q = qname.strip
        if (colon = q.byteindex(":"))
          prefix = q.byteslice(0, colon)
          local = q.byteslice(colon + 1, q.bytesize - colon - 1)
          if local.empty? || prefix.empty? || local.include?(":")
            raise RuntimeError, "Invalid QName: '#{qname}'"
          end
          uri = ns_map[prefix]
          uri = XML_NS if uri.nil? && prefix == "xml"
          raise RuntimeError, "Undefined namespace prefix '#{prefix}' in QName '#{qname}'" unless uri
          [uri, local]
        else
          raise RuntimeError, "Invalid QName: '#{qname}'" if q.empty?
          uri = allow_default ? ns_map[nil] : nil
          [uri, q]
        end
      end

      def self.xml_whitespace?(str)
        len = str.bytesize
        i = 0
        while i < len
          b = str.getbyte(i)
          return false unless b == 32 || b == 9 || b == 10 || b == 13
          i += 1
        end
        true
      end
    end
  end
end

require_relative "xslt/pattern"
require_relative "xslt/compiler"
require_relative "xslt/functions"
require_relative "xslt/evaluator"
require_relative "xslt/processor"
require_relative "xslt/serializer"
