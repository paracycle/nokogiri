# frozen_string_literal: true

module Nokogiri
  module XML
    class Builder
      include Nokogiri::ClassResolver

      DEFAULT_DOCUMENT_OPTIONS = { namespace_inheritance: true }.freeze
      CACHE_LIMIT = 1024

      attr_accessor :doc
      attr_accessor :parent
      attr_accessor :context
      attr_accessor :arity

      def self.with(root, &block)
        new({}, root, &block)
      end

      def initialize(options = {}, root = nil, &block)
        if root
          @doc = root.document
          @parent = root
        else
          @parent = @doc = related_class("Document").new
        end

        @context              = nil
        @arity                = nil
        @ns_prefix            = nil
        @last_needs_reconcile = false
        @tag_name_cache       = Thread.current[:nokogiri_builder_tag_cache] || (Thread.current[:nokogiri_builder_tag_cache] = {})
        @plain_attr_cache     = Thread.current[:nokogiri_builder_attr_cache] || (Thread.current[:nokogiri_builder_attr_cache] = {})

        if options.empty?
          @doc.namespace_inheritance = true
        else
          @doc.namespace_inheritance = true unless options.key?(:namespace_inheritance)
          options.each do |k, v|
            @doc.send(:"#{k}=", v)
          end
        end

        return unless block

        @arity = block.arity
        if @arity <= 0
          @context = eval("self", block.binding)
          instance_eval(&block)
        else
          yield self
        end

        @parent = @doc
      end

      def text(string)
        insert(@doc.create_text_node(string))
      end

      def cdata(string)
        insert(@doc.create_cdata(string))
      end

      def comment(string)
        insert(@doc.create_comment(string))
      end

      def [](ns_prefix)
        @ns_prefix = ns_prefix.to_s
        self
      end

      def to_xml(*args)
        @doc.to_xml(*args)
      end

      def <<(string)
        @doc.fragment(string).children.each { |x| insert(x) }
      end

      def method_missing(method, *args, &block)
        if @context && @context.respond_to?(method)
          @context.send(method, *args, &block)
        else
          cache = @tag_name_cache
          tag = cache[method]
          unless tag
            s = method.name
            last_b = s.getbyte(s.bytesize - 1)
            tag = (last_b == 95 || last_b == 33) ? -s.byteslice(0, s.bytesize - 1) : s
            cache.clear if cache.size >= CACHE_LIMIT
            cache[method] = tag
          end
          node = _create_element_fast(tag, args)
          bind_ns(node) if @ns_prefix
          insert(node, &block)
        end
      end

      private

      def _create_element_fast(tag, args)
        @last_needs_reconcile = false
        elm = Element._fast_new(@doc, tag, 0)
        @doc.decorate(elm) if @doc._has_decorators?

        attrs_arr = nil
        attr_cache = @plain_attr_cache
        doc = @doc
        i = 0
        alen = args.length
        while i < alen
          arg = args[i]
          if Hash === arg
            arg.each do |k, v|
              plain_key = Symbol === k ? attr_cache[k] : nil
              unless plain_key
                key = Symbol === k ? k.name : k.to_s
                if key.getbyte(0) == 120 && (key == "xmlns" || key.start_with?("xmlns:"))
                  elm._attrs = attrs_arr if attrs_arr
                  attrs_arr = nil
                  ns_name = key.bytesize == 5 ? nil : key.byteslice(6, key.bytesize - 6)
                  elm.add_namespace_definition(ns_name, v)
                  next
                elsif (Symbol === k || String === k) && key.byteindex(":").nil?
                  if Symbol === k
                    attr_cache.clear if attr_cache.size >= CACHE_LIMIT
                    attr_cache[k] = key
                  end
                  plain_key = key
                else
                  elm._attrs = attrs_arr if attrs_arr
                  attrs_arr = nil
                  @last_needs_reconcile = true
                  elm[key] = v.to_s
                  next
                end
              end
              attrs_arr ||= elm._attrs
              attr_value = String === v ? v : v.to_s
              if !doc._has_ctrl_attr? && (!attr_value.frozen? || attr_value.byteindex("\n") || attr_value.byteindex("\t") || attr_value.byteindex("\r"))
                doc._mark_has_ctrl_attr
              end
              if attrs_arr
                attr_idx = 0
                attr_len = attrs_arr.length
                while attr_idx < attr_len
                  ak = attrs_arr[attr_idx]
                  if (ak.equal?(plain_key) || ak == plain_key) && attrs_arr[attr_idx + 2].nil?
                    attrs_arr[attr_idx + 1] = attr_value
                    break
                  end
                  attr_idx += 4
                end
                attrs_arr.push(plain_key, attr_value, nil, nil) if attr_idx == attr_len
              else
                attrs_arr = [plain_key, attr_value, nil, nil]
              end
            end
          else
            s = String === arg ? arg : arg.to_s
            unless s.empty?
              txt = Text._fast_new(doc, s, 0)
              doc.decorate(txt) if doc._has_decorators?
              elm._append_child_fast(txt)
            end
          end
          i += 1
        end
        elm._attrs = attrs_arr if attrs_arr

        if (defs = elm._ns_defs)
          j = 0
          dlen = defs.length
          while j < dlen
            d = defs[j]
            if d.prefix.nil? || d.prefix.empty?
              elm._namespace = d
              break
            end
            j += 1
          end
        end

        elm
      end

      def bind_ns(node)
        prefix = @ns_prefix
        return if prefix.nil?

        cur = node
        while cur && !cur.equal?(@doc)
          if (defs = cur._ns_defs)
            i = 0
            dlen = defs.length
            while i < dlen
              if defs[i].prefix == prefix
                @ns_prefix = nil
                node.namespace = defs[i]
                return
              end
              i += 1
            end
          end
          cur = cur.equal?(node) ? @parent : cur._parent
        end

        @ns_prefix = nil
        raise ArgumentError, "Namespace prefix #{prefix.inspect} has not been defined"
      end

      def insert(node, &block)
        parent = @parent
        needs_reconcile = @last_needs_reconcile
        @last_needs_reconcile = false if needs_reconcile
        fast_attach = !needs_reconcile && node._parent.nil? && node._document.equal?(@doc)
        if fast_attach
          if node._node_type == Node::TEXT_NODE && parent._last_child && parent._last_child._node_type == Node::TEXT_NODE
            fast_attach = false
          else
            parent_type = parent._node_type
            if parent_type == Node::ELEMENT_NODE
              if node._node_type == Node::ELEMENT_NODE
                fast_attach = node._ns_defs.nil? && node._namespace.nil? && !node._name.include?(":")
                if fast_attach
                  parent_ns = parent._lookup_namespace(nil)
                  if parent_ns && !parent_ns.href.empty?
                    node._namespace = parent_ns
                  elsif @doc.namespace_inheritance && parent._namespace
                    node._namespace = parent._namespace
                  end
                end
              end
            elsif parent_type == Node::DOCUMENT_NODE
              fast_attach = parent.root.nil?
            else
              fast_attach = false
            end
          end
        end
        node = fast_attach ? parent._append_child_fast(node) : parent.add_child(node)
        if block
          begin
            old_parent = @parent
            @parent = node
            @arity ||= block.arity
            if @arity <= 0
              instance_eval(&block)
            else
              yield(self)
            end
          ensure
            @parent = old_parent
          end
        end
        NodeBuilder.new(node, self)
      end

      class NodeBuilder # :nodoc:
        def initialize(node, doc_builder)
          @node = node
          @doc_builder = doc_builder
        end

        def []=(k, v)
          @node[k] = v
        end

        def [](k)
          @node[k]
        end

        def method_missing(method, *args, &block)
          opts = args.last.is_a?(Hash) ? args.pop : {}
          mstr = method.to_s
          last_b = mstr.getbyte(mstr.bytesize - 1)
          if last_b == 33 # '!'
            @node["id"] = mstr.byteslice(0, mstr.bytesize - 1)
            @node.content = args.first if args.first
          elsif last_b == 61 # '='
            @node[mstr.byteslice(0, mstr.bytesize - 1)] = args.first
          else
            existing = @node["class"]
            @node["class"] = existing ? "#{existing} #{mstr}" : mstr
            @node.content = args.first if args.first
          end

          opts.each do |k, v|
            ks = k.to_s
            existing = @node[ks]
            @node[ks] = existing ? "#{existing} #{v}" : v.to_s
          end

          if block
            old_parent = @doc_builder.parent
            @doc_builder.parent = @node

            arity = @doc_builder.arity || block.arity
            value = if arity <= 0
              @doc_builder.instance_eval(&block)
            else
              yield(@doc_builder)
            end

            @doc_builder.parent = old_parent
            return value
          end
          self
        end
      end
    end
  end
end
