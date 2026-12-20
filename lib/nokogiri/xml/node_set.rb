# frozen_string_literal: true

module Nokogiri
  module XML
    class NodeSet
      include Nokogiri::XML::Searchable
      include Enumerable

      IMPLIED_XPATH_CONTEXTS = [".//", "self::"].freeze # :nodoc:

      attr_accessor :document

      def self._from_array(document, arr)
        ns = equal?(NodeSet) ? NodeSet.allocate : allocate
        ns._init_from_array(document, arr)
        document.decorate(ns) if document && document._has_decorators?
        ns
      end

      def _init_from_array(document, arr)
        @document = document
        @nodes    = arr
        @seen     = nil
        self
      end

      def initialize(document, list = [])
        @document = document
        @nodes    = []
        @seen     = nil
        document.decorate(self) if document && document._has_decorators?
        list.each { |x| push(x) } unless list.empty?
        yield self if block_given?
      end

      def initialize_copy(other)
        super
        @document = other.document
        @nodes    = other.to_a
        @seen     = nil
        @document.decorate(self) if @document && @document._has_decorators?
      end

      def length
        @nodes.length
      end
      alias_method :size, :length

      def empty?
        @nodes.empty?
      end

      def to_a
        @nodes.dup
      end
      alias_method :to_ary, :to_a

      def [](index, length = nil)
        if length
          sub = @nodes[index, length]
          return nil if sub.nil?
          NodeSet._from_array(@document, sub)
        elsif index.is_a?(Range)
          sub = @nodes[index]
          return nil if sub.nil?
          NodeSet._from_array(@document, sub)
        else
          @nodes[index]
        end
      end
      alias_method :slice, :[]

      def push(node)
        unless node.is_a?(Node) || node.is_a?(Namespace)
          raise ArgumentError, "node must be a Nokogiri::XML::Node or Nokogiri::XML::Namespace"
        end
        return self if include?(node)

        @nodes << node
        if @seen
          @seen[node] = true
        elsif @nodes.length > 32
          _build_seen
        end
        self
      end
      alias_method :<<, :push

      def include?(node)
        return false unless node.is_a?(Node) || node.is_a?(Namespace)

        if @seen
          !@seen[node].nil?
        else
          i = 0
          nodes = @nodes
          len = nodes.length
          while i < len
            return true if nodes[i].equal?(node)
            i += 1
          end
          false
        end
      end

      def delete(node)
        unless node.is_a?(Node) || node.is_a?(Namespace)
          raise ArgumentError, "node must be a Nokogiri::XML::Node or Nokogiri::XML::Namespace"
        end
        i = 0
        nodes = @nodes
        len = nodes.length
        while i < len
          if nodes[i].equal?(node)
            removed = nodes.delete_at(i)
            @seen.delete(removed) if @seen
            return removed
          end
          i += 1
        end
        nil
      end

      def |(other)
        raise ArgumentError, "node_set must be a Nokogiri::XML::NodeSet" unless other.is_a?(NodeSet)

        res = NodeSet.new(@document)
        @nodes.each { |n| res.push(n) }
        other.each { |n| res.push(n) }
        res
      end
      alias_method :+, :|

      def &(other)
        raise ArgumentError, "node_set must be a Nokogiri::XML::NodeSet" unless other.is_a?(NodeSet)

        other_ids = {}.compare_by_identity
        other.each { |n| other_ids[n] = true }
        res = []
        @nodes.each { |n| res << n if other_ids[n] }
        NodeSet._from_array(@document, res)
      end

      def -(other)
        raise ArgumentError, "node_set must be a Nokogiri::XML::NodeSet" unless other.is_a?(NodeSet)

        other_ids = {}.compare_by_identity
        other.each { |n| other_ids[n] = true }
        res = []
        @nodes.each { |n| res << n unless other_ids[n] }
        NodeSet._from_array(@document, res)
      end

      def unlink
        @nodes.each { |n| n.unlink if n.respond_to?(:unlink) }
        self
      end
      alias_method :remove, :unlink

      def first(n = nil)
        return @nodes[0] unless n

        @nodes.first(n)
      end

      def last
        @nodes[-1]
      end

      def pop
        return nil if @nodes.empty?

        removed = @nodes.pop
        @seen.delete(removed) if @seen
        removed
      end

      def shift
        return nil if @nodes.empty?

        removed = @nodes.shift
        @seen.delete(removed) if @seen
        removed
      end

      def each
        return to_enum(:each) unless block_given?

        i = 0
        nodes = @nodes
        len = nodes.length
        while i < len
          yield nodes[i]
          i += 1
        end
        self
      end

      def index(node = nil)
        if node
          warn("given block not used") if block_given?
          each_with_index { |member, j| return j if member == node }
        elsif block_given?
          each_with_index { |member, j| return j if yield(member) }
        end
        nil
      end

      def before(datum)
        first.before(datum)
      end

      def after(datum)
        last.after(datum)
      end

      def css(*args)
        rules, handler, ns, _ = extract_params(args)

        if handler.nil? && rules.length == 1 && rules[0].is_a?(String) && @document
          plan = Pure::CssMatcher.lookup_or_compile(rules[0], @document, ns, true)
          unless plan.equal?(Pure::CssMatcher::FALLBACK)
            result = NodeSet.new(@document)
            i = 0
            len = @nodes.length
            while i < len
              node = @nodes[i]
              if node.is_a?(Node)
                matches = Pure::CssMatcher.exec_match_all(node, plan, true)
                j = 0
                mlen = matches.length
                while j < mlen
                  result.push(matches[j])
                  j += 1
                end
              end
              i += 1
            end
            return result
          end
        end

        paths = css_rules_to_xpath(rules, ns)

        inject(NodeSet.new(@document)) do |set, node|
          set + xpath_internal(node, paths, handler, ns, nil)
        end
      end

      def at_css(*args)
        rules, handler, ns, _ = extract_params(args)

        if handler.nil? && rules.length == 1 && rules[0].is_a?(String) && @document
          plan = Pure::CssMatcher.lookup_or_compile(rules[0], @document, ns, true)
          unless plan.equal?(Pure::CssMatcher::FALLBACK)
            i = 0
            len = @nodes.length
            while i < len
              node = @nodes[i]
              if node.is_a?(Node)
                found = Pure::CssMatcher.exec_match_first(node, plan, true)
                return found if found
              end
              i += 1
            end
            return nil
          end
        end

        css(*args).first
      end

      def xpath(*args)
        paths, handler, ns, binds = extract_params(args)

        inject(NodeSet.new(@document)) do |set, node|
          set + xpath_internal(node, paths, handler, ns, binds)
        end
      end

      def at(*args)
        if args.length == 1 && args.first.is_a?(Numeric)
          return self[args.first]
        end

        super
      end
      alias_method :%, :at

      def filter(expr)
        find_all { |node| node.matches?(expr) }
      end

      def add_class(name)
        each { |el| el.add_class(name) }
        self
      end

      def append_class(name)
        each { |el| el.append_class(name) }
        self
      end

      def remove_class(name = nil)
        each { |el| el.remove_class(name) }
        self
      end

      def attr(key, value = nil, &block)
        unless key.is_a?(Hash) || (key && (value || block))
          return first&.attribute(key)
        end

        hash = key.is_a?(Hash) ? key : { key => value }

        hash.each do |k, v|
          each do |node|
            node[k] = v || yield(node)
          end
        end

        self
      end
      alias_method :set, :attr
      alias_method :attribute, :attr

      def remove_attr(name)
        each { |el| el.delete(name) }
        self
      end
      alias_method :remove_attribute, :remove_attr

      def inner_text
        collect(&:inner_text).join("")
      end
      alias_method :text, :inner_text

      def inner_html(*args)
        collect { |j| j.inner_html(*args) }.join("")
      end

      def wrap(node_or_tags)
        each { |node| node.wrap(node_or_tags) }
        self
      end

      def to_s
        map(&:to_s).join
      end

      def to_html(*args)
        if empty?
          encoding = (args.first.is_a?(Hash) ? args.first[:encoding] : nil)
          encoding ||= @document&.encoding
          encoding.nil? ? "" : "".encode(encoding)
        else
          map { |x| x.to_html(*args) }.join
        end
      end

      def to_xhtml(*args)
        map { |x| x.to_xhtml(*args) }.join
      end

      def to_xml(*args)
        map { |x| x.to_xml(*args) }.join
      end

      def ==(other)
        return false unless other.is_a?(Nokogiri::XML::NodeSet)
        return false unless length == other.length

        i = 0
        len = @nodes.length
        while i < len
          return false unless @nodes[i] == other[i]
          i += 1
        end
        true
      end

      def children
        res = []
        doc = @document
        @nodes.each do |node|
          c = node._first_child
          while c
            res << c
            doc._pin_node_in_cache(c) if c._node_type == Node::TEXT_NODE && doc && c.blank?
            c = c._next_sibling
          end
        end
        NodeSet._from_array(doc, res)
      end

      def reverse
        NodeSet._from_array(@document, @nodes.reverse)
      end

      def inspect
        "[#{map(&:inspect).join(", ")}]"
      end

      def deconstruct
        to_a
      end

      private

      def _build_seen
        s = {}.compare_by_identity
        @nodes.each { |n| s[n] = true }
        @seen = s
      end
    end
  end
end
