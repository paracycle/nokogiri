# frozen_string_literal: true

module Nokogiri
  module XML
    module Searchable
      LOOKS_LIKE_XPATH = %r{^(\./|/|\.\.|\.$)}
      UNDEF = Object.new.freeze
      private_constant :UNDEF

      def search(*args)
        paths, handler, ns, binds = extract_params(args)

        xpaths = paths.map(&:to_s).map do |path|
          LOOKS_LIKE_XPATH.match?(path) ? path : xpath_query_from_css_rule(path, ns)
        end.flatten.uniq

        xpath(*(xpaths + [ns, handler, binds].compact))
      end
      alias_method :/, :search

      def at(*args)
        search(*args).first
      end
      alias_method :%, :at

      def css(p1 = UNDEF, p2 = UNDEF, *rest)
        if p2.equal?(UNDEF) && p1.is_a?(String) && is_a?(Node)
          doc = document
          return NodeSet.new(doc) unless doc

          res = Pure::CssMatcher.match_all(self, p1, doc, nil, false, false)
          return NodeSet._from_array(doc, res) unless res.equal?(Pure::CssMatcher::FALLBACK)

          return css_internal(self, [p1], nil, doc.root&.namespaces || {})
        end

        args = []
        args << p1 unless p1.equal?(UNDEF)
        args << p2 unless p2.equal?(UNDEF)
        args.concat(rest) unless rest.empty?
        rules, handler, ns, _ = extract_params(args)

        if handler.nil? && rules.length == 1 && rules[0].is_a?(String) && is_a?(Node)
          doc = document
          return NodeSet.new(doc) unless doc
          res = Pure::CssMatcher.match_all(self, rules[0], doc, ns, true, false)
          return NodeSet._from_array(doc, res) unless res.equal?(Pure::CssMatcher::FALLBACK)
        end

        css_internal(self, rules, handler, ns)
      end

      def at_css(p1 = UNDEF, p2 = UNDEF, *rest)
        if p2.equal?(UNDEF) && p1.is_a?(String) && is_a?(Node)
          doc = document
          return nil unless doc

          res = Pure::CssMatcher.match_first(self, p1, doc, nil, false, false)
          return res unless res.equal?(Pure::CssMatcher::FALLBACK)

          return css_internal(self, [p1], nil, doc.root&.namespaces || {}).first
        end

        args = []
        args << p1 unless p1.equal?(UNDEF)
        args << p2 unless p2.equal?(UNDEF)
        args.concat(rest) unless rest.empty?
        if is_a?(Node)
          rules, handler, ns, _ = extract_params(args)
          if handler.nil? && rules.length == 1 && rules[0].is_a?(String)
            doc = document
            return nil unless doc
            res = Pure::CssMatcher.match_first(self, rules[0], doc, ns, true, false)
            return res unless res.equal?(Pure::CssMatcher::FALLBACK)
          end
          return css_internal(self, rules, handler, ns).first
        end

        css(*args).first
      end

      def xpath(p1 = UNDEF, p2 = UNDEF, *rest)
        if p2.equal?(UNDEF) && p1.is_a?(String)
          doc = document
          return NodeSet.new(doc) unless doc

          ast = Pure::XPathParser.parse(p1)
          return Pure::XPathEvaluator.evaluate_ast(ast, self, doc, nil, false, nil, nil)
        end

        args = []
        args << p1 unless p1.equal?(UNDEF)
        args << p2 unless p2.equal?(UNDEF)
        args.concat(rest) unless rest.empty?
        paths, handler, ns, binds = extract_params(args)
        xpath_internal(self, paths, handler, ns, binds)
      end

      def at_xpath(p1 = UNDEF, p2 = UNDEF, *rest)
        if p2.equal?(UNDEF) && p1.is_a?(String)
          res = xpath(p1)
          return res.first if res.respond_to?(:first)
          return res
        end

        args = []
        args << p1 unless p1.equal?(UNDEF)
        args << p2 unless p2.equal?(UNDEF)
        args.concat(rest) unless rest.empty?
        xpath(*args).first
      end

      def >(selector) # rubocop:disable Naming/BinaryOperatorParameterName
        ns = document.root&.namespaces || {}
        xpath(CSS.xpath_for(selector, prefix: "./", ns: ns).first)
      end

      private

      def extract_params(params) # :nodoc:
        params = params.dup
        handler = params.find do |param|
          ![Hash, String, Symbol].include?(param.class) && !param.nil?
        end
        params.delete(handler) if handler

        hashes = []
        while Hash === params.last || params.last.nil?
          hashes << params.pop
          break if params.empty?
        end
        ns, binds = hashes.reverse

        ns ||= document&.root&.namespaces || {}

        [params, handler, ns, binds]
      end

      def css_internal(node, rules, handler, ns)
        xpath_internal(node, css_rules_to_xpath(rules, ns), handler, ns, nil)
      end

      def css_rules_to_xpath(rules, ns)
        rules.map { |rule| xpath_query_from_css_rule(rule, ns) }
      end

      def xpath_query_from_css_rule(rule, ns)
        self.class::IMPLIED_XPATH_CONTEXTS.map do |implied_xpath_context|
          visitor = Nokogiri::CSS::XPathVisitor.new(
            builtins: Nokogiri::CSS::XPathVisitor::BuiltinsConfig::OPTIMAL,
            doctype: document.xpath_doctype,
            prefix: implied_xpath_context,
            namespaces: ns,
          )
          CSS.xpath_for(rule.to_s, visitor: visitor)
        end.join(" | ")
      end

      def xpath_internal(node, paths, handler, ns, binds)
        doc = node.document
        return NodeSet.new(doc) unless doc

        if paths.length == 1
          return xpath_impl(node, paths.first, handler, ns, binds)
        end

        NodeSet.new(doc) do |combined|
          paths.each do |path|
            res = xpath_impl(node, path, handler, ns, binds)
            res.each { |set| combined << set } if res.respond_to?(:each)
          end
        end
      end

      def xpath_impl(node, path, handler, ns, binds)
        context = XPathContext.new(node)
        context.register_namespaces(ns)
        context.register_variables(binds)
        context.evaluate(path.to_s, handler)
      end
    end
  end
end
