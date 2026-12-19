# frozen_string_literal: true

module Nokogiri
  module XML
    class XPathContext
      NOKOGIRI_PREFIX         = "nokogiri"
      NOKOGIRI_URI            = "http://www.nokogiri.org/default_ns/ruby/extensions_functions"
      NOKOGIRI_BUILTIN_PREFIX = "nokogiri-builtin"
      NOKOGIRI_BUILTIN_URI    = "https://www.nokogiri.org/default_ns/ruby/builtins"

      def initialize(node)
        unless node.is_a?(Nokogiri::XML::Node)
          raise TypeError, "expected a Nokogiri::XML::Node, received #{node.class}"
        end

        @node       = node
        @document   = node.document
        @namespaces = {
          NOKOGIRI_PREFIX => NOKOGIRI_URI,
          NOKOGIRI_BUILTIN_PREFIX => NOKOGIRI_BUILTIN_URI,
        }
        @variables = nil
      end

      def node=(node)
        unless node.is_a?(Nokogiri::XML::Node)
          raise TypeError, "expected a Nokogiri::XML::Node, received #{node.class}"
        end

        @node = node
        @document = node.document
        node
      end

      def register_ns(prefix, uri)
        pref = prefix.to_s
        if uri.nil?
          @namespaces.delete(pref)
        else
          @namespaces[pref] = uri.to_s
        end
        self
      end

      def register_namespaces(namespaces)
        return self if namespaces.nil?

        namespaces.each do |key, value|
          k = key.to_s
          if (colon = k.byteindex(":"))
            k = k.byteslice(colon + 1, k.bytesize - colon - 1)
          end
          register_ns(k, value)
        end
        self
      end

      def register_variable(name, value)
        var = name.to_s
        if value.nil?
          @variables.delete(var) if @variables
        else
          (@variables ||= {})[var] = value.to_s
        end
        self
      end

      def register_variables(binds)
        return if binds.nil?

        binds.each do |key, value|
          register_variable(key.to_s, value)
        end
      end

      def evaluate(search_path, handler = nil)
        unless search_path.is_a?(String)
          unless search_path.respond_to?(:to_str)
            raise TypeError, "no implicit conversion of #{search_path.class} into String"
          end
          search_path = search_path.to_str
        end

        ast = Pure::XPathParser.parse(search_path)
        Pure::XPathEvaluator.evaluate_ast(
          ast,
          @node,
          @document,
          @namespaces,
          true,
          @variables,
          handler,
        )
      end
    end
  end
end
